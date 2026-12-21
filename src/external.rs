//! SMB / WebDAV external movie libraries.
//!
//! The server acts as a gateway for the clients: they only talk to the existing
//! encrypted `/v1/call` endpoint and send `{"op":"external","request":{...}}`.
//! Source credentials are stored in SQLite with the password sealed by an
//! AES-256-GCM key derived from the server secret; passwords are never returned
//! by the API and never written to logs.
//!
//! Protocol description: `docs/cinema-experience.md` section 5.
use aes_gcm::{
    Aes256Gcm, KeyInit, Nonce,
    aead::{Aead, Payload},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use hkdf::Hkdf;
use percent_encoding::percent_decode_str;
use rand::{RngCore, rngs::OsRng};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::Sha256;
use sqlx::{Row, SqlitePool};
use std::{
    io,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use url::Url;

const MAX_SOURCES: i64 = 16;
const MAX_NAME_CHARS: usize = 48;
const MAX_URL_CHARS: usize = 2048;
const MAX_ROOT_CHARS: usize = 1024;
const MAX_USERNAME_CHARS: usize = 256;
const MAX_PASSWORD_CHARS: usize = 1024;
const MAX_PATH_CHARS: usize = 2048;
const MAX_ENTRIES: usize = 50_000;
const PAGE_LIMIT: i64 = 100;
const DEFAULT_READ_LIMIT: i64 = 4 * 1024 * 1024;
const MAX_READ_LIMIT: i64 = 8 * 1024 * 1024;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(8);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(20);
/// HKDF info for the per-deployment password encryption key.
const KEY_INFO: &[u8] = b"xingxun/external-sources/password/v1";
const PASSWORD_AAD: &[u8] = b"xingxun/external-sources/password/v1";

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum Request {
    ListSources,
    SaveSource {
        #[serde(default)]
        id: Option<String>,
        name: String,
        protocol: String,
        url: String,
        #[serde(default)]
        username: Option<String>,
        #[serde(default)]
        password: Option<String>,
        #[serde(default)]
        root: Option<String>,
    },
    DeleteSource {
        id: String,
    },
    Page {
        id: String,
        #[serde(default)]
        path: Option<String>,
        #[serde(default)]
        after: Option<String>,
        #[serde(default)]
        limit: Option<i64>,
    },
    Stat {
        id: String,
        path: String,
    },
    Read {
        id: String,
        path: String,
        #[serde(default)]
        offset: Option<i64>,
        #[serde(default)]
        limit: Option<i64>,
    },
}

fn error(message: &str) -> io::Error {
    io::Error::other(message)
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// One persisted external source. `password_enc` must never be serialised.
struct Source {
    id: String,
    name: String,
    protocol: String,
    url: String,
    root: String,
    username: String,
    password_enc: String,
    created_at: i64,
    updated_at: i64,
}

impl Source {
    fn from_row(row: &sqlx::sqlite::SqliteRow) -> Result<Self, sqlx::Error> {
        Ok(Self {
            id: row.try_get("id")?,
            name: row.try_get("name")?,
            protocol: row.try_get("protocol")?,
            url: row.try_get("url")?,
            root: row.try_get("root")?,
            username: row.try_get("username")?,
            password_enc: row.try_get("password_enc")?,
            created_at: row.try_get("created_at")?,
            updated_at: row.try_get("updated_at")?,
        })
    }

    fn json(&self) -> Value {
        json!({
            "id": self.id,
            "name": self.name,
            "protocol": self.protocol,
            "url": self.url,
            "root": self.root,
            "username": self.username,
            "has_password": !self.password_enc.is_empty(),
            "created_at": self.created_at,
            "updated_at": self.updated_at,
        })
    }
}

const SELECT_SOURCE: &str = "SELECT id,name,protocol,url,root,username,password_enc,created_at,updated_at FROM external_sources";

pub async fn initialize(db: &SqlitePool) -> io::Result<()> {
    sqlx::query(
        "CREATE TABLE IF NOT EXISTS external_sources(\
            id TEXT PRIMARY KEY,\
            name TEXT NOT NULL,\
            protocol TEXT NOT NULL,\
            url TEXT NOT NULL,\
            root TEXT NOT NULL DEFAULT '',\
            username TEXT NOT NULL DEFAULT '',\
            password_enc TEXT NOT NULL DEFAULT '',\
            created_at INTEGER NOT NULL,\
            updated_at INTEGER NOT NULL)",
    )
    .execute(db)
    .await
    .map_err(io::Error::other)?;
    Ok(())
}

fn password_key(secret: &[u8; 32]) -> [u8; 32] {
    let mut key = [0u8; 32];
    Hkdf::<Sha256>::new(Some(b"xingxun/external-sources/v1"), secret)
        .expand(KEY_INFO, &mut key)
        .expect("32-byte HKDF output always fits");
    key
}

/// `base64(nonce[12] || AES-256-GCM ciphertext || tag[16])`.
fn encrypt_password(secret: &[u8; 32], password: &str) -> io::Result<String> {
    let cipher = Aes256Gcm::new_from_slice(&password_key(secret))
        .map_err(|_| error("无法加密外部片库密码"))?;
    let mut nonce = [0u8; 12];
    OsRng.fill_bytes(&mut nonce);
    let sealed = cipher
        .encrypt(
            Nonce::from_slice(&nonce),
            Payload {
                msg: password.as_bytes(),
                aad: PASSWORD_AAD,
            },
        )
        .map_err(|_| error("无法加密外部片库密码"))?;
    let mut blob = Vec::with_capacity(nonce.len() + sealed.len());
    blob.extend_from_slice(&nonce);
    blob.extend_from_slice(&sealed);
    Ok(STANDARD.encode(blob))
}

fn decrypt_password(secret: &[u8; 32], encoded: &str) -> io::Result<String> {
    if encoded.is_empty() {
        return Ok(String::new());
    }
    let failed = || error("外部片库密码无法解密，请重新保存该片库的密码");
    let blob = STANDARD.decode(encoded).map_err(|_| failed())?;
    if blob.len() < 12 + 16 {
        return Err(failed());
    }
    let (nonce, sealed) = blob.split_at(12);
    let cipher = Aes256Gcm::new_from_slice(&password_key(secret)).map_err(|_| failed())?;
    let plain = cipher
        .decrypt(
            Nonce::from_slice(nonce),
            Payload {
                msg: sealed,
                aad: PASSWORD_AAD,
            },
        )
        .map_err(|_| failed())?;
    String::from_utf8(plain).map_err(|_| failed())
}

async fn load_source(db: &SqlitePool, id: &str) -> io::Result<Source> {
    if id.is_empty() || id.len() > 64 {
        return Err(error("外部片库不存在"));
    }
    let row = sqlx::query(&format!("{SELECT_SOURCE} WHERE id=?"))
        .bind(id)
        .fetch_optional(db)
        .await
        .map_err(io::Error::other)?
        .ok_or_else(|| error("外部片库不存在"))?;
    Source::from_row(&row).map_err(io::Error::other)
}

fn has_control_chars(text: &str) -> bool {
    text.chars().any(|c| c.is_control())
}

fn validate_name(name: &str) -> io::Result<String> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > MAX_NAME_CHARS {
        return Err(error("名称长度必须在 1 到 48 个字符之间"));
    }
    if has_control_chars(name) {
        return Err(error("名称不能包含控制字符"));
    }
    Ok(name.to_owned())
}

fn validate_username(username: &str) -> io::Result<String> {
    if username.chars().count() > MAX_USERNAME_CHARS || has_control_chars(username) {
        return Err(error("用户名无效或过长"));
    }
    Ok(username.to_owned())
}

fn validate_password(password: &str) -> io::Result<()> {
    if password.chars().count() > MAX_PASSWORD_CHARS {
        return Err(error("密码过长"));
    }
    Ok(())
}

/// Normalise a `root` or request `path` to "/"-joined relative segments.
fn normalize_rel_path(raw: &str, what: &str) -> io::Result<String> {
    if raw.chars().count() > MAX_PATH_CHARS {
        return Err(error(&format!("{what} 过长")));
    }
    if has_control_chars(raw) {
        return Err(error(&format!("{what} 不能包含控制字符")));
    }
    if raw.starts_with('/') || raw.starts_with('\\') {
        return Err(error(&format!("{what} 必须是相对路径")));
    }
    let mut segments = Vec::new();
    for part in raw.split(['/', '\\']) {
        match part {
            "" | "." => continue,
            ".." => return Err(error(&format!("{what} 不能包含 .."))),
            _ => segments.push(part),
        }
    }
    Ok(segments.join("/"))
}

fn validate_root(root: &str) -> io::Result<String> {
    if root.chars().count() > MAX_ROOT_CHARS {
        return Err(error("root 过长"));
    }
    normalize_rel_path(root, "root")
}

/// Canonicalise the stored WebDAV URL (scheme/host lowercased, no trailing slash).
fn normalize_webdav_url(raw: &str) -> Result<String, String> {
    let text = raw.trim();
    if text.is_empty() {
        return Err("url 不能为空".into());
    }
    if text.chars().count() > MAX_URL_CHARS {
        return Err("url 过长".into());
    }
    if has_control_chars(text) {
        return Err("url 不能包含控制字符".into());
    }
    let mut url = Url::parse(text).map_err(|_| "url 格式无效".to_string())?;
    if !matches!(url.scheme(), "http" | "https") {
        return Err("WebDAV 地址必须以 http:// 或 https:// 开头".into());
    }
    if url.host_str().is_none() {
        return Err("url 缺少主机名".into());
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err("url 不能包含用户名或密码，请使用 username/password 字段".into());
    }
    if url.query().is_some() {
        return Err("url 不能包含查询参数".into());
    }
    if url.fragment().is_some() {
        return Err("url 不能包含片段".into());
    }
    url.path_segments_mut()
        .map_err(|_| "url 格式无效".to_string())?
        .pop_if_empty();
    let mut normalized = url.to_string();
    if url.path() == "/" {
        normalized = normalized.trim_end_matches('/').to_owned();
    }
    Ok(normalized)
}

/// Canonical SMB target parsed from `smb://host[:port]/share` or `\\host\share`.
#[derive(Clone, Debug, PartialEq, Eq)]
struct SmbParts {
    host: String,
    port: Option<u16>,
    share: String,
    url: String,
}

fn valid_unc_host(host: &str) -> bool {
    !host.is_empty()
        && host.len() <= 253
        && host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
}

fn valid_share(share: &str) -> bool {
    !share.is_empty()
        && share.chars().count() <= 128
        && !share.contains(['/', '\\'])
        && !has_control_chars(share)
        && share != "."
        && share != ".."
}

fn parse_smb_url(raw: &str) -> Result<SmbParts, String> {
    let text = raw.trim();
    if text.is_empty() {
        return Err("url 不能为空".into());
    }
    if text.chars().count() > MAX_URL_CHARS {
        return Err("url 过长".into());
    }
    if has_control_chars(text) {
        return Err("url 不能包含控制字符".into());
    }
    if let Some(rest) = text.strip_prefix("\\\\") {
        let mut parts = rest.split(['\\', '/']);
        let host = parts.next().unwrap_or("").trim();
        let share = parts.next().unwrap_or("").trim();
        if parts.any(|part| !part.is_empty()) {
            return Err("SMB 地址只接受 \\\\主机\\共享，子目录请写在 root 中".into());
        }
        if !valid_unc_host(host) {
            return Err("SMB 地址缺少有效的主机名".into());
        }
        if !valid_share(share) {
            return Err("SMB 地址缺少有效的共享名".into());
        }
        let mut url =
            Url::parse(&format!("smb://{host}")).map_err(|_| "url 格式无效".to_string())?;
        url.path_segments_mut()
            .map_err(|_| "url 格式无效".to_string())?
            .pop_if_empty()
            .push(share);
        return Ok(SmbParts {
            host: host.to_owned(),
            port: None,
            share: share.to_owned(),
            url: url.to_string(),
        });
    }
    let mut url = Url::parse(text).map_err(|_| "url 格式无效".to_string())?;
    if url.scheme() != "smb" {
        return Err("SMB 地址必须以 smb:// 开头".into());
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err("url 不能包含用户名或密码，请使用 username/password 字段".into());
    }
    if url.query().is_some() {
        return Err("url 不能包含查询参数".into());
    }
    if url.fragment().is_some() {
        return Err("url 不能包含片段".into());
    }
    let host = match url.host() {
        Some(url::Host::Domain(domain)) => domain.to_owned(),
        Some(url::Host::Ipv4(ip)) => ip.to_string(),
        Some(url::Host::Ipv6(ip)) => ip.to_string(),
        None => return Err("SMB 地址缺少主机名".into()),
    };
    if let Some(url::Host::Domain(domain)) = url.host() {
        let lower = domain.to_ascii_lowercase();
        if lower != domain {
            let _ = url.set_host(Some(&lower));
        }
    }
    if host.is_empty() {
        return Err("SMB 地址缺少主机名".into());
    }
    let port = url.port();
    if port == Some(0) {
        return Err("SMB 端口无效".into());
    }
    let segments: Vec<String> = url
        .path_segments()
        .map(|segments| {
            segments
                .filter(|segment| !segment.is_empty())
                .map(|segment| percent_decode_str(segment).decode_utf8_lossy().into_owned())
                .collect()
        })
        .unwrap_or_default();
    let [share] = segments.as_slice() else {
        return Err("SMB 地址格式应为 smb://主机[:端口]/共享名，子目录请写在 root 中".into());
    };
    if !valid_share(share) {
        return Err("SMB 地址缺少有效的共享名".into());
    }
    url.path_segments_mut()
        .map_err(|_| "url 格式无效".to_string())?
        .pop_if_empty();
    Ok(SmbParts {
        host: host.to_ascii_lowercase(),
        port,
        share: share.clone(),
        url: url.to_string(),
    })
}

fn normalize_url(protocol: &str, raw: &str) -> io::Result<String> {
    match protocol {
        "webdav" => normalize_webdav_url(raw).map_err(|message| error(&message)),
        "smb" => parse_smb_url(raw)
            .map(|parts| parts.url)
            .map_err(|message| error(&message)),
        _ => Err(error("protocol 仅支持 webdav 或 smb")),
    }
}

fn page_limit(limit: Option<i64>) -> io::Result<usize> {
    match limit {
        None => Ok(PAGE_LIMIT as usize),
        Some(limit) if (1..=PAGE_LIMIT).contains(&limit) => Ok(limit as usize),
        Some(_) => Err(error("limit 必须在 1 到 100 之间")),
    }
}

fn read_limit(limit: Option<i64>) -> io::Result<u64> {
    match limit {
        None => Ok(DEFAULT_READ_LIMIT as u64),
        Some(limit) if (1..=MAX_READ_LIMIT).contains(&limit) => Ok(limit as u64),
        Some(_) => Err(error("limit 必须在 1 到 8388608 之间")),
    }
}

fn read_offset(offset: Option<i64>) -> io::Result<u64> {
    match offset {
        None => Ok(0),
        Some(offset) if offset >= 0 => Ok(offset as u64),
        Some(_) => Err(error("offset 必须为非负整数")),
    }
}

fn paginate(
    mut entries: Vec<Entry>,
    after: Option<&str>,
    limit: usize,
) -> (Vec<Entry>, Option<String>) {
    entries.sort_by(|a, b| a.name.cmp(&b.name));
    if let Some(after) = after.filter(|after| !after.is_empty()) {
        entries.retain(|entry| entry.name.as_str() > after);
    }
    let next = (entries.len() > limit).then(|| entries[limit - 1].name.clone());
    entries.truncate(limit);
    (entries, next)
}

/// A directory entry returned by `page`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
struct Entry {
    name: String,
    kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    modified: Option<i64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct StatInfo {
    total: u64,
    modified: Option<i64>,
    version: String,
}

impl StatInfo {
    fn json(&self) -> Value {
        let mut value = json!({"total": self.total, "version": self.version});
        if let Some(modified) = self.modified {
            value["modified"] = json!(modified);
        }
        value
    }
}

pub async fn handle(db: &SqlitePool, secret: &[u8; 32], request: Request) -> io::Result<Value> {
    match request {
        Request::ListSources => {
            let rows = sqlx::query(&format!(
                "{SELECT_SOURCE} ORDER BY created_at ASC, rowid ASC"
            ))
            .fetch_all(db)
            .await
            .map_err(io::Error::other)?;
            let mut sources = Vec::with_capacity(rows.len());
            for row in &rows {
                sources.push(Source::from_row(row).map_err(io::Error::other)?.json());
            }
            Ok(json!({"sources": sources}))
        }
        Request::SaveSource {
            id,
            name,
            protocol,
            url,
            username,
            password,
            root,
        } => {
            let name = validate_name(&name)?;
            let protocol = protocol.trim().to_ascii_lowercase();
            if !matches!(protocol.as_str(), "webdav" | "smb") {
                return Err(error("protocol 仅支持 webdav 或 smb"));
            }
            let url = normalize_url(&protocol, &url)?;
            let root = root.as_deref().map(validate_root).transpose()?;
            let username = username.as_deref().map(validate_username).transpose()?;
            if let Some(password) = password.as_deref() {
                validate_password(password)?;
            }
            let now = now_ms();
            let Some(id) = id else {
                let password_enc = match password.as_deref() {
                    Some(password) if !password.is_empty() => encrypt_password(secret, password)?,
                    _ => String::new(),
                };
                let id = {
                    let mut bytes = [0u8; 8];
                    OsRng.fill_bytes(&mut bytes);
                    hex::encode(bytes)
                };
                let inserted = sqlx::query(
                    "INSERT INTO external_sources(id,name,protocol,url,root,username,password_enc,created_at,updated_at) \
                     SELECT ?,?,?,?,?,?,?,?,? WHERE (SELECT COUNT(*) FROM external_sources) < ?",
                )
                .bind(&id)
                .bind(&name)
                .bind(&protocol)
                .bind(&url)
                .bind(root.unwrap_or_default())
                .bind(username.unwrap_or_default())
                .bind(password_enc)
                .bind(now)
                .bind(now)
                .bind(MAX_SOURCES)
                .execute(db)
                .await
                .map_err(io::Error::other)?;
                if inserted.rows_affected() == 0 {
                    return Err(error("最多只能保存 16 个外部片库"));
                }
                let source = load_source(db, &id).await?;
                return Ok(json!({"source": source.json()}));
            };
            let existing = load_source(db, &id).await?;
            let password_enc = match password.as_deref() {
                None => existing.password_enc,
                Some("") => String::new(),
                Some(password) => encrypt_password(secret, password)?,
            };
            let root = root.unwrap_or(existing.root);
            let username = username.unwrap_or(existing.username);
            let updated = sqlx::query(
                "UPDATE external_sources SET name=?,protocol=?,url=?,root=?,username=?,password_enc=?,updated_at=? WHERE id=?",
            )
            .bind(&name)
            .bind(&protocol)
            .bind(&url)
            .bind(&root)
            .bind(&username)
            .bind(&password_enc)
            .bind(now)
            .bind(&id)
            .execute(db)
            .await
            .map_err(io::Error::other)?;
            if updated.rows_affected() == 0 {
                return Err(error("外部片库不存在"));
            }
            let source = load_source(db, &id).await?;
            Ok(json!({"source": source.json()}))
        }
        Request::DeleteSource { id } => {
            let deleted = sqlx::query("DELETE FROM external_sources WHERE id=?")
                .bind(&id)
                .execute(db)
                .await
                .map_err(io::Error::other)?;
            if deleted.rows_affected() == 0 {
                return Err(error("外部片库不存在"));
            }
            Ok(json!({"deleted": true}))
        }
        Request::Page {
            id,
            path,
            after,
            limit,
        } => {
            let limit = page_limit(limit)?;
            let path = normalize_rel_path(&path.unwrap_or_default(), "path")?;
            let source = load_source(db, &id).await?;
            let password = decrypt_password(secret, &source.password_enc)?;
            match source.protocol.as_str() {
                "webdav" => webdav_page(&source, &password, &path, after.as_deref(), limit).await,
                "smb" => smb_page(&source, &password, &path, after.as_deref(), limit).await,
                _ => Err(error("外部片库协议无效")),
            }
        }
        Request::Stat { id, path } => {
            let path = normalize_rel_path(&path, "path")?;
            if path.is_empty() {
                return Err(error("需要文件路径"));
            }
            let source = load_source(db, &id).await?;
            let password = decrypt_password(secret, &source.password_enc)?;
            match source.protocol.as_str() {
                "webdav" => Ok(webdav_stat(&source, &password, &path).await?.json()),
                "smb" => Ok(smb_stat(&source, &password, &path).await?.json()),
                _ => Err(error("外部片库协议无效")),
            }
        }
        Request::Read {
            id,
            path,
            offset,
            limit,
        } => {
            let offset = read_offset(offset)?;
            let limit = read_limit(limit)?;
            let path = normalize_rel_path(&path, "path")?;
            if path.is_empty() {
                return Err(error("需要文件路径"));
            }
            let source = load_source(db, &id).await?;
            let password = decrypt_password(secret, &source.password_enc)?;
            match source.protocol.as_str() {
                "webdav" => webdav_read(&source, &password, &path, offset, limit).await,
                "smb" => smb_read(&source, &password, &path, offset, limit).await,
                _ => Err(error("外部片库协议无效")),
            }
        }
    }
}

// ---------------------------------------------------------------------------
// WebDAV
// ---------------------------------------------------------------------------

const PROPFIND_BODY: &str = r#"<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:displayname/><d:getcontentlength/><d:getlastmodified/><d:getetag/><d:resourcetype/></d:prop></d:propfind>"#;

fn http_client() -> io::Result<reqwest::Client> {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            let Some(previous) = attempt.previous().last() else {
                return attempt.follow();
            };
            // Only follow redirects that stay on the same origin; never let a
            // WebDAV server bounce the gateway's credentials elsewhere.
            let same_origin = attempt.url().host_str() == previous.host_str()
                && attempt.url().port_or_known_default() == previous.port_or_known_default()
                && attempt.url().scheme() == previous.scheme();
            if same_origin && attempt.previous().len() < 3 {
                attempt.follow()
            } else {
                attempt.error("WebDAV 服务器返回了不受支持的重定向")
            }
        }))
        .connect_timeout(CONNECT_TIMEOUT)
        .timeout(REQUEST_TIMEOUT)
        .user_agent("xingxun-aiops")
        .build()
        .map_err(|_| error("无法创建 WebDAV 客户端"))
}

fn webdav_net_error(failure: reqwest::Error) -> io::Error {
    if failure.is_timeout() {
        error("WebDAV 请求超时，请检查服务器地址和网络")
    } else if failure.is_connect() {
        error("无法连接 WebDAV 服务器，请检查地址和网络")
    } else if failure.is_redirect() {
        error("WebDAV 服务器返回了不受支持的重定向")
    } else if failure.is_builder() {
        error("WebDAV 地址无效")
    } else {
        error("WebDAV 请求失败，请检查服务器地址和网络")
    }
}

fn dav_status_error(status: reqwest::StatusCode) -> io::Error {
    match status.as_u16() {
        401 => error("WebDAV 认证失败，请检查用户名和密码"),
        403 => error("无权访问该 WebDAV 文件或目录"),
        404 => error("WebDAV 文件或目录不存在"),
        405 | 501 => error("WebDAV 服务器不支持该操作"),
        416 => error("请求的读取范围超出文件大小"),
        423 => error("WebDAV 资源被锁定"),
        429 => error("WebDAV 请求过于频繁，请稍后再试"),
        500..=599 => error("WebDAV 服务暂时不可用"),
        _ => error(&format!("WebDAV 请求失败（HTTP {}）", status.as_u16())),
    }
}

fn basic_auth(
    mut request: reqwest::RequestBuilder,
    username: &str,
    password: &str,
) -> reqwest::RequestBuilder {
    if !username.is_empty() || !password.is_empty() {
        request = request.basic_auth(username, Some(password));
    }
    request
}

/// Join the configured WebDAV base URL, the source root and a relative path.
fn dav_join(base: &Url, root: &str, path: &str, directory: bool) -> io::Result<Url> {
    let mut url = base.clone();
    {
        let mut segments = url
            .path_segments_mut()
            .map_err(|_| error("WebDAV 地址无效"))?;
        segments.pop_if_empty();
        segments.extend(root.split('/').filter(|segment| !segment.is_empty()));
        segments.extend(path.split('/').filter(|segment| !segment.is_empty()));
        if directory {
            segments.push("");
        }
    }
    Ok(url)
}

fn dav_base(source: &Source) -> io::Result<Url> {
    let url = Url::parse(&source.url).map_err(|_| error("外部片库地址无效，请重新保存"))?;
    if !matches!(url.scheme(), "http" | "https") {
        return Err(error("外部片库地址无效，请重新保存"));
    }
    Ok(url)
}

async fn dav_propfind(
    client: &reqwest::Client,
    url: &Url,
    username: &str,
    password: &str,
    depth: u8,
) -> io::Result<reqwest::Response> {
    let method = reqwest::Method::from_bytes(b"PROPFIND").map_err(|_| error("WebDAV 请求失败"))?;
    let request = client
        .request(method, url.clone())
        .header("depth", depth.to_string())
        .header(
            reqwest::header::CONTENT_TYPE,
            "application/xml; charset=utf-8",
        )
        .body(PROPFIND_BODY);
    basic_auth(request, username, password)
        .send()
        .await
        .map_err(webdav_net_error)
}

async fn dav_head(
    client: &reqwest::Client,
    url: &Url,
    username: &str,
    password: &str,
) -> io::Result<StatInfo> {
    let response = basic_auth(client.head(url.clone()), username, password)
        .send()
        .await
        .map_err(webdav_net_error)?;
    let status = response.status();
    if status != reqwest::StatusCode::OK {
        return Err(dav_status_error(status));
    }
    let total = response
        .headers()
        .get(reqwest::header::CONTENT_LENGTH)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.trim().parse::<u64>().ok())
        .ok_or_else(|| error("WebDAV 服务器未返回文件大小"))?;
    let modified = response
        .headers()
        .get(reqwest::header::LAST_MODIFIED)
        .and_then(|value| value.to_str().ok())
        .and_then(parse_http_date_ms);
    let etag = response
        .headers()
        .get(reqwest::header::ETAG)
        .and_then(|value| value.to_str().ok())
        .map(str::to_owned);
    let version = dav_version(etag.as_deref(), total, modified);
    Ok(StatInfo {
        total,
        modified,
        version,
    })
}

fn parse_http_date_ms(value: &str) -> Option<i64> {
    let parsed = httpdate::parse_http_date(value.trim()).ok()?;
    let elapsed = parsed.duration_since(UNIX_EPOCH).ok()?;
    i64::try_from(elapsed.as_millis()).ok()
}

fn dav_version(etag: Option<&str>, total: u64, modified: Option<i64>) -> String {
    match etag {
        Some(etag) if !etag.is_empty() => etag.to_owned(),
        _ => format!("{total}-{}", modified.unwrap_or(0)),
    }
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
struct DavEntry {
    href: String,
    collection: bool,
    bytes: Option<u64>,
    modified: Option<i64>,
    etag: Option<String>,
}

fn parse_multistatus(xml: &str) -> io::Result<Vec<DavEntry>> {
    use quick_xml::events::Event;
    let mut reader = quick_xml::Reader::from_str(xml);
    reader.config_mut().check_end_names = true;
    let mut entries = Vec::new();
    let mut current: Option<DavEntry> = None;
    let mut field: Option<&'static str> = None;
    let mut text = String::new();
    let mut in_resource_type = false;
    let mut depth = 0usize;
    loop {
        let event = reader
            .read_event()
            .map_err(|_| error("WebDAV 响应格式无效"))?;
        match event {
            Event::Start(element) => {
                depth += 1;
                match element.local_name().as_ref() {
                    "response" => {
                        current = Some(DavEntry::default());
                        text.clear();
                        field = None;
                        in_resource_type = false;
                    }
                    "resourcetype" if current.is_some() => in_resource_type = true,
                    "collection" if in_resource_type => {
                        if let Some(entry) = current.as_mut() {
                            entry.collection = true;
                        }
                    }
                    "href" => field = Some("href"),
                    "getcontentlength" => field = Some("length"),
                    "getlastmodified" => field = Some("modified"),
                    "getetag" => field = Some("etag"),
                    _ => {}
                }
            }
            Event::Empty(element) => {
                if in_resource_type && element.local_name().as_ref() == "collection" {
                    if let Some(entry) = current.as_mut() {
                        entry.collection = true;
                    }
                }
            }
            Event::End(element) => {
                depth = depth.saturating_sub(1);
                let name = element.local_name();
                match name.as_ref() {
                    "response" => {
                        if let Some(entry) = current.take() {
                            entries.push(entry);
                        }
                        field = None;
                        in_resource_type = false;
                    }
                    "resourcetype" => in_resource_type = false,
                    "href" | "getcontentlength" | "getlastmodified" | "getetag" => {
                        if let Some(entry) = current.as_mut() {
                            let value = text.trim();
                            match name.as_ref() {
                                "href" => entry.href = value.to_owned(),
                                "getcontentlength" => entry.bytes = value.parse().ok(),
                                "getlastmodified" => entry.modified = parse_http_date_ms(value),
                                "getetag" => {
                                    entry.etag = (!value.is_empty()).then(|| value.to_owned())
                                }
                                _ => {}
                            }
                        }
                        text.clear();
                        field = None;
                    }
                    _ => {}
                }
            }
            Event::Text(value) => {
                if field.is_some() {
                    text.push_str(&value.xml10_content());
                }
            }
            Event::CData(value) => {
                if field.is_some() {
                    text.push_str(&value.into_inner());
                }
            }
            Event::GeneralRef(reference) => {
                if field.is_some() {
                    if let Ok(Some(character)) = reference.resolve_char_ref() {
                        text.push(character);
                    } else if let Some(resolved) =
                        quick_xml::escape::resolve_xml_entity(&reference.xml10_content())
                    {
                        text.push_str(resolved);
                    } else {
                        text.push('&');
                        text.push_str(&reference.xml10_content());
                        text.push(';');
                    }
                }
            }
            Event::Eof => {
                if depth != 0 {
                    return Err(error("WebDAV 响应格式无效"));
                }
                break;
            }
            _ => {}
        }
    }
    Ok(entries)
}

fn decoded_segments(path: &str) -> Vec<String> {
    path.split('/')
        .filter(|segment| !segment.is_empty())
        .map(|segment| percent_decode_str(segment).decode_utf8_lossy().into_owned())
        .collect()
}

/// Turn a multistatus response for the directory at `path` into direct-child
/// entries. Hrefs may be absolute paths, full URLs or relative references.
fn dav_children(
    base: &Url,
    request_url: &Url,
    root: &str,
    path: &str,
    entries: Vec<DavEntry>,
) -> Vec<Entry> {
    let mut prefix = decoded_segments(base.path());
    prefix.extend(
        root.split('/')
            .filter(|segment| !segment.is_empty())
            .map(str::to_owned),
    );
    prefix.extend(
        path.split('/')
            .filter(|segment| !segment.is_empty())
            .map(str::to_owned),
    );
    let mut children = Vec::new();
    for entry in entries {
        if entry.href.is_empty() {
            continue;
        }
        let Ok(resolved) = request_url.join(entry.href.trim()) else {
            continue;
        };
        let segments = decoded_segments(resolved.path());
        if segments.len() != prefix.len() + 1 || segments[..prefix.len()] != prefix[..] {
            continue;
        }
        let name = segments[prefix.len()].clone();
        if name.is_empty() || name.starts_with('.') || name.contains('/') || name == ".." {
            continue;
        }
        let kind = if entry.collection { "dir" } else { "file" };
        children.push(Entry {
            name,
            kind,
            bytes: (!entry.collection).then_some(entry.bytes).flatten(),
            modified: entry.modified,
        });
    }
    children
}

async fn webdav_page(
    source: &Source,
    password: &str,
    path: &str,
    after: Option<&str>,
    limit: usize,
) -> io::Result<Value> {
    let base = dav_base(source)?;
    let client = http_client()?;
    let url = dav_join(&base, &source.root, path, true)?;
    let response = dav_propfind(&client, &url, &source.username, password, 1).await?;
    let status = response.status();
    if status != reqwest::StatusCode::MULTI_STATUS {
        return Err(dav_status_error(status));
    }
    let body = response.text().await.map_err(webdav_net_error)?;
    let entries = parse_multistatus(&body)?;
    let children = dav_children(&base, &url, &source.root, path, entries);
    let (entries, next) = paginate(children, after, limit);
    Ok(json!({"entries": entries, "next": next}))
}

async fn webdav_stat(source: &Source, password: &str, path: &str) -> io::Result<StatInfo> {
    let base = dav_base(source)?;
    let client = http_client()?;
    let url = dav_join(&base, &source.root, path, false)?;
    let response = dav_propfind(&client, &url, &source.username, password, 0).await?;
    let status = response.status();
    match status {
        reqwest::StatusCode::MULTI_STATUS => {
            let body = response.text().await.map_err(webdav_net_error)?;
            let entries = parse_multistatus(&body)?;
            if let Some(entry) = entries.into_iter().next() {
                if entry.collection {
                    return Err(error("只支持普通文件"));
                }
                if let Some(total) = entry.bytes {
                    let modified = entry.modified;
                    let version = dav_version(entry.etag.as_deref(), total, modified);
                    return Ok(StatInfo {
                        total,
                        modified,
                        version,
                    });
                }
            }
            dav_head(&client, &url, &source.username, password).await
        }
        reqwest::StatusCode::METHOD_NOT_ALLOWED | reqwest::StatusCode::NOT_IMPLEMENTED => {
            dav_head(&client, &url, &source.username, password).await
        }
        _ => Err(dav_status_error(status)),
    }
}

async fn webdav_read(
    source: &Source,
    password: &str,
    path: &str,
    offset: u64,
    limit: u64,
) -> io::Result<Value> {
    let stat = webdav_stat(source, password, path).await?;
    if offset >= stat.total {
        return Ok(json!({
            "data": "",
            "offset": offset,
            "bytes": 0,
            "total": stat.total,
            "version": stat.version,
        }));
    }
    let base = dav_base(source)?;
    let client = http_client()?;
    let url = dav_join(&base, &source.root, path, false)?;
    let want = limit.min(stat.total - offset);
    let request = basic_auth(client.get(url), &source.username, password).header(
        reqwest::header::RANGE,
        format!("bytes={}-{}", offset, offset + want - 1),
    );
    let mut response = request.send().await.map_err(webdav_net_error)?;
    let status = response.status();
    let mut data = Vec::new();
    match status {
        reqwest::StatusCode::PARTIAL_CONTENT => {
            let total = response
                .headers()
                .get(reqwest::header::CONTENT_RANGE)
                .and_then(|value| value.to_str().ok())
                .and_then(content_range_total)
                .unwrap_or(stat.total);
            while (data.len() as u64) < want {
                let Some(chunk) = response.chunk().await.map_err(webdav_net_error)? else {
                    break;
                };
                let take = ((want - data.len() as u64) as usize).min(chunk.len());
                data.extend_from_slice(&chunk[..take]);
            }
            Ok(json!({
                "data": STANDARD.encode(&data),
                "offset": offset,
                "bytes": data.len(),
                "total": total,
                "version": stat.version,
            }))
        }
        reqwest::StatusCode::OK => {
            // The server ignored Range. Skip the prefix without buffering it
            // and take at most `want` bytes from the stream.
            let total = response.content_length().unwrap_or(stat.total);
            let mut skipped = 0u64;
            while (data.len() as u64) < want {
                let Some(chunk) = response.chunk().await.map_err(webdav_net_error)? else {
                    break;
                };
                let mut chunk: &[u8] = &chunk;
                if skipped < offset {
                    let skip = ((offset - skipped) as usize).min(chunk.len());
                    skipped += skip as u64;
                    chunk = &chunk[skip..];
                }
                if chunk.is_empty() {
                    continue;
                }
                let take = ((want - data.len() as u64) as usize).min(chunk.len());
                data.extend_from_slice(&chunk[..take]);
            }
            Ok(json!({
                "data": STANDARD.encode(&data),
                "offset": offset,
                "bytes": data.len(),
                "total": total,
                "version": stat.version,
            }))
        }
        _ => Err(dav_status_error(status)),
    }
}

fn content_range_total(value: &str) -> Option<u64> {
    let total = value.rsplit('/').next()?.trim();
    if total == "*" {
        return None;
    }
    total.parse().ok()
}

// ---------------------------------------------------------------------------
// SMB 2/3
// ---------------------------------------------------------------------------

fn smb_parts(source: &Source) -> io::Result<SmbParts> {
    parse_smb_url(&source.url).map_err(|message| error(&message))
}

fn smb_join_path(root: &str, path: &str) -> String {
    let mut segments: Vec<&str> = Vec::new();
    for segment in root.split('/').chain(path.split('/')) {
        if !segment.is_empty() {
            segments.push(segment);
        }
    }
    segments.join("\\")
}

fn file_time_ms(time: smb::binrw_util::file_time::FileTime) -> i64 {
    // FILETIME counts 100ns intervals since 1601-01-01 UTC.
    const UNIX_EPOCH_MS: i64 = 11_644_473_600_000;
    let since_1601 = i64::try_from(time.since_epoch().as_millis()).unwrap_or(i64::MAX);
    since_1601.saturating_sub(UNIX_EPOCH_MS).max(0)
}

fn smb_status_error(code: u32) -> io::Error {
    let is = |status: smb::Status| status as u32 == code;
    if is(smb::Status::LogonFailure) {
        error("SMB 登录失败，请检查用户名和密码")
    } else if is(smb::Status::AccessDenied) {
        error("SMB 拒绝访问该文件或目录")
    } else if is(smb::Status::ObjectNameNotFound) || is(smb::Status::ObjectPathNotFound) {
        error("SMB 文件或目录不存在")
    } else if is(smb::Status::BadNetworkName) {
        error("SMB 共享不存在")
    } else {
        error(&format!("SMB 操作失败（状态码 0x{code:08X}）"))
    }
}

fn smb_error(failure: smb::Error) -> io::Error {
    use smb::Error as E;
    match failure {
        E::UnexpectedMessageStatus(code) | E::ReceivedErrorMessage(code, _) => {
            smb_status_error(code)
        }
        E::OperationTimeout(..) | E::AcquireError(..) => {
            error("SMB 请求超时，请检查服务器地址和网络")
        }
        E::NotFound(_) => error("SMB 文件或目录不存在"),
        E::MissingPermissions(_) => error("SMB 权限不足"),
        E::UnsupportedOperation(_) => error("SMB 服务器不支持该操作"),
        E::InvalidArgument(_) | E::InvalidMessage(_) | E::InvalidState(_) => error("SMB 请求无效"),
        _ => error("SMB 操作失败，请检查服务器地址、共享名和用户名密码"),
    }
}

async fn smb_connect(
    parts: &SmbParts,
    username: &str,
    password: &str,
) -> io::Result<(smb::Client, smb::UncPath)> {
    let config = smb::ClientConfig {
        connection: smb::ConnectionConfig {
            port: parts.port,
            timeout: Some(CONNECT_TIMEOUT),
            allow_unsigned_guest_access: true,
            ..Default::default()
        },
        ..Default::default()
    };
    let client = smb::Client::new(config);
    let base = smb::UncPath::new(&parts.host)
        .map_err(|_| error("SMB 主机名无效"))?
        .with_share(&parts.share)
        .map_err(|_| error("SMB 共享名无效"))?;
    if let Err(failure) = client
        .share_connect(&base, username, password.to_owned())
        .await
    {
        let _ = client.close().await;
        return Err(smb_error(failure));
    }
    Ok((client, base))
}

fn smb_unc(base: &smb::UncPath, root: &str, path: &str) -> smb::UncPath {
    let full = smb_join_path(root, path);
    if full.is_empty() {
        base.clone()
    } else {
        base.clone().with_path(&full)
    }
}

async fn smb_open_file(client: &smb::Client, unc: &smb::UncPath) -> io::Result<smb::File> {
    let access = smb::FileAccessMask::new().with_generic_read(true);
    let resource = client
        .create_file(unc, &smb::FileCreateArgs::make_open_existing(access))
        .await
        .map_err(smb_error)?;
    match resource.try_into() {
        Ok(file) => Ok(file),
        Err((_, resource)) if resource.is_dir() => Err(error("只支持普通文件")),
        Err(_) => Err(error("SMB 目标不是普通文件")),
    }
}

async fn smb_meta(
    client: &smb::Client,
    unc: &smb::UncPath,
) -> io::Result<(smb::File, u64, Option<i64>)> {
    let file = smb_open_file(client, unc).await?;
    let query = async {
        let standard = file
            .query_info::<smb::FileStandardInformation>()
            .await
            .map_err(smb_error)?;
        if bool::from(standard.directory) {
            return Err(error("只支持普通文件"));
        }
        let basic = file
            .query_info::<smb::FileBasicInformation>()
            .await
            .map_err(smb_error)?;
        Ok((
            standard.end_of_file,
            Some(file_time_ms(basic.last_write_time)),
        ))
    }
    .await;
    match query {
        Ok((total, modified)) => Ok((file, total, modified)),
        Err(failure) => {
            let _ = file.close().await;
            Err(failure)
        }
    }
}

async fn smb_list_inner(
    client: &smb::Client,
    base: &smb::UncPath,
    root: &str,
    path: &str,
) -> io::Result<Vec<Entry>> {
    let unc = smb_unc(base, root, path);
    let access: smb::FileAccessMask = smb::DirAccessMask::new()
        .with_list_directory(true)
        .with_synchronize(true)
        .into();
    let resource = client
        .create_file(&unc, &smb::FileCreateArgs::make_open_existing(access))
        .await
        .map_err(smb_error)?;
    let directory: smb::Directory = match resource.try_into() {
        Ok(directory) => directory,
        Err((_, resource)) if resource.is_file() => return Err(error("需要目录路径")),
        Err(_) => return Err(error("SMB 目标不是目录")),
    };
    let directory = std::sync::Arc::new(directory);
    let mut stream = Box::pin(
        smb::Directory::query::<smb::FileFullDirectoryInformation>(&directory, "*")
            .await
            .map_err(smb_error)?,
    );
    use tokio_stream::StreamExt;
    let mut entries = Vec::new();
    while let Some(item) = stream.next().await {
        let info = item.map_err(smb_error)?;
        if entries.len() >= MAX_ENTRIES {
            return Err(error("SMB 目录条目过多"));
        }
        let name = info.file_name.to_string();
        if name.is_empty()
            || name.starts_with('.')
            || name.contains(['/', '\\'])
            || has_control_chars(&name)
        {
            continue;
        }
        let is_dir = info.file_attributes.directory();
        entries.push(Entry {
            name,
            kind: if is_dir { "dir" } else { "file" },
            bytes: (!is_dir).then_some(info.end_of_file),
            modified: Some(file_time_ms(info.last_write_time)),
        });
    }
    Ok(entries)
}

async fn smb_page(
    source: &Source,
    password: &str,
    path: &str,
    after: Option<&str>,
    limit: usize,
) -> io::Result<Value> {
    let parts = smb_parts(source)?;
    let run = async {
        let (client, base) = smb_connect(&parts, &source.username, password).await?;
        let result = smb_list_inner(&client, &base, &source.root, path).await;
        let _ = client.close().await;
        result
    };
    let entries = tokio::time::timeout(REQUEST_TIMEOUT, run)
        .await
        .map_err(|_| error("SMB 请求超时，请检查服务器地址和网络"))??;
    let (entries, next) = paginate(entries, after, limit);
    Ok(json!({"entries": entries, "next": next}))
}

async fn smb_stat(source: &Source, password: &str, path: &str) -> io::Result<StatInfo> {
    let parts = smb_parts(source)?;
    let run = async {
        let (client, base) = smb_connect(&parts, &source.username, password).await?;
        let unc = smb_unc(&base, &source.root, path);
        let result = smb_meta(&client, &unc).await;
        let _ = client.close().await;
        result
    };
    let (file, total, modified) = tokio::time::timeout(REQUEST_TIMEOUT, run)
        .await
        .map_err(|_| error("SMB 请求超时，请检查服务器地址和网络"))??;
    let _ = file.close().await;
    let version = format!("{total}-{}", modified.unwrap_or(0));
    Ok(StatInfo {
        total,
        modified,
        version,
    })
}

async fn smb_read(
    source: &Source,
    password: &str,
    path: &str,
    offset: u64,
    limit: u64,
) -> io::Result<Value> {
    let parts = smb_parts(source)?;
    let run = async {
        let (client, base) = smb_connect(&parts, &source.username, password).await?;
        let unc = smb_unc(&base, &source.root, path);
        let result = async {
            use smb::ReadAt as _;
            let (file, total, modified) = smb_meta(&client, &unc).await?;
            let result = async {
                let version = format!("{total}-{}", modified.unwrap_or(0));
                let mut data = Vec::new();
                if offset < total {
                    let want = limit.min(total - offset) as usize;
                    data.resize(want, 0);
                    let mut filled = 0usize;
                    while filled < want {
                        let read = file
                            .read_at(&mut data[filled..], offset + filled as u64)
                            .await
                            .map_err(smb_error)?;
                        if read == 0 {
                            break;
                        }
                        filled += read;
                    }
                    data.truncate(filled);
                }
                Ok(json!({
                    "data": STANDARD.encode(&data),
                    "offset": offset,
                    "bytes": data.len(),
                    "total": total,
                    "version": version,
                }))
            }
            .await;
            let _ = file.close().await;
            result
        }
        .await;
        let _ = client.close().await;
        result
    };
    tokio::time::timeout(REQUEST_TIMEOUT, run)
        .await
        .map_err(|_| error("SMB 请求超时，请检查服务器地址和网络"))?
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{
        body::Bytes,
        extract::State,
        http::{HeaderMap, Method, StatusCode, Uri, header},
        response::{IntoResponse, Response},
    };
    use std::{
        collections::{HashMap, HashSet},
        sync::{
            Arc, Mutex as StdMutex,
            atomic::{AtomicBool, Ordering},
        },
    };
    use tokio::task::JoinHandle;

    async fn test_db() -> SqlitePool {
        let db = sqlx::sqlite::SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        initialize(&db).await.unwrap();
        db
    }

    fn request(value: Value) -> Request {
        serde_json::from_value(value).unwrap()
    }

    async fn save(db: &SqlitePool, secret: &[u8; 32], value: Value) -> Value {
        handle(db, secret, request(value)).await.unwrap()["source"].clone()
    }

    async fn failure(db: &SqlitePool, secret: &[u8; 32], value: Value) -> String {
        match handle(db, secret, request(value)).await {
            Ok(reply) => panic!("expected an error, got {reply}"),
            Err(failure) => failure.to_string(),
        }
    }

    async fn stored_password(db: &SqlitePool, id: &str) -> String {
        let row = sqlx::query("SELECT password_enc FROM external_sources WHERE id=?")
            .bind(id)
            .fetch_one(db)
            .await
            .unwrap();
        row.try_get::<String, _>("password_enc").unwrap()
    }

    #[tokio::test]
    async fn source_lifecycle_validates_and_encrypts_passwords() {
        let db = test_db().await;
        let secret = [7u8; 32];
        assert_eq!(
            handle(&db, &secret, request(json!({"action": "list_sources"})))
                .await
                .unwrap(),
            json!({"sources": []})
        );

        // name / protocol / url / root validation, with nothing persisted.
        let valid = || {
            json!({
                "action": "save_source",
                "name": "NAS",
                "protocol": "webdav",
                "url": "https://nas.example.com/dav",
                "username": "alice",
                "password": "s3cret",
                "root": "Movies"
            })
        };
        for (field, value, expected) in [
            ("name", json!(""), "名称长度"),
            ("name", json!("x".repeat(49)), "名称长度"),
            ("protocol", json!("ftp"), "protocol"),
            (
                "url",
                json!("ftp://nas.example.com/dav"),
                "http:// 或 https://",
            ),
            (
                "url",
                json!("https://alice:s3cret@nas.example.com/dav"),
                "用户名或密码",
            ),
            ("url", json!("https://nas.example.com/dav?x=1"), "查询参数"),
            ("url", json!("https://nas.example.com/dav#part"), "片段"),
            (
                "url",
                json!("https://nas.example.com/dav\nX: 1"),
                "控制字符",
            ),
            (
                "url",
                json!(format!("https://nas.example.com/{}", "a".repeat(2100))),
                "过长",
            ),
            ("root", json!("/Movies"), "相对路径"),
            ("root", json!("Movies/../Private"), ".."),
            ("root", json!("..\\Private"), ".."),
        ] {
            let mut payload = valid();
            payload[field] = value;
            let message = failure(&db, &secret, payload).await;
            assert!(message.contains(expected), "{field}: {message}");
        }
        let not_found = failure(&db, &secret, {
            let mut request = valid();
            request["id"] = json!("ffffffffffffffff");
            request
        })
        .await;
        assert!(not_found.contains("不存在"));
        let credential_error = failure(&db, &secret, {
            let mut request = valid();
            request["url"] = json!("https://alice:s3cret@nas.example.com/dav");
            request
        })
        .await;
        assert!(!credential_error.contains("s3cret") && !credential_error.contains("alice"));
        assert_eq!(
            handle(&db, &secret, request(json!({"action": "list_sources"})))
                .await
                .unwrap(),
            json!({"sources": []})
        );

        // Create: response shape, normalized url/root, password never returned.
        let created = save(&db, &secret, {
            let mut request = valid();
            request["url"] = json!("https://nas.example.com/dav/");
            request["root"] = json!("Movies/");
            request
        })
        .await;
        let mut keys: Vec<&str> = created
            .as_object()
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect();
        keys.sort_unstable();
        assert_eq!(
            keys,
            [
                "created_at",
                "has_password",
                "id",
                "name",
                "protocol",
                "root",
                "updated_at",
                "url",
                "username"
            ]
        );
        let id = created["id"].as_str().unwrap().to_owned();
        assert_eq!(id.len(), 16);
        assert!(id.chars().all(|c| c.is_ascii_hexdigit()));
        assert_eq!(created["name"], "NAS");
        assert_eq!(created["protocol"], "webdav");
        assert_eq!(created["url"], "https://nas.example.com/dav");
        assert_eq!(created["root"], "Movies");
        assert_eq!(created["username"], "alice");
        assert_eq!(created["has_password"], true);
        assert!(created["created_at"].as_i64().unwrap() > 0);
        assert_eq!(created["created_at"], created["updated_at"]);
        let text = created.to_string();
        assert!(!text.contains("s3cret"));
        assert!(!text.contains("password_enc"));
        assert!(!text.contains("\"password\":"));
        let listed = handle(&db, &secret, request(json!({"action": "list_sources"})))
            .await
            .unwrap();
        assert!(!listed.to_string().contains("s3cret"));

        // Encryption at rest: a random nonce + GCM tag, decryptable with the
        // server secret only.
        let stored = stored_password(&db, &id).await;
        assert_ne!(stored, "s3cret");
        assert_ne!(stored, STANDARD.encode("s3cret"));
        assert!(!stored.contains("s3cret"));
        let blob = STANDARD.decode(&stored).unwrap();
        assert!(blob.len() > 12 + 16);
        assert_eq!(decrypt_password(&secret, &stored).unwrap(), "s3cret");
        assert!(decrypt_password(&[8u8; 32], &stored).is_err());
        let other = save(
            &db,
            &secret,
            json!({
                "action": "save_source", "name": "NAS 2", "protocol": "webdav",
                "url": "https://nas.example.com/dav2", "password": "s3cret"
            }),
        )
        .await;
        assert_ne!(
            stored_password(&db, other["id"].as_str().unwrap()).await,
            stored
        );

        // Update without a password keeps it (same ciphertext, same created_at).
        let updated = save(
            &db,
            &secret,
            json!({
                "action": "save_source", "id": id, "name": "NAS 改名", "protocol": "webdav",
                "url": "https://nas.example.com/dav", "root": "Films"
            }),
        )
        .await;
        assert_eq!(updated["name"], "NAS 改名");
        assert_eq!(updated["root"], "Films");
        assert_eq!(updated["username"], "alice");
        assert_eq!(updated["has_password"], true);
        assert_eq!(updated["created_at"], created["created_at"]);
        assert!(updated["updated_at"].as_i64().unwrap() >= created["updated_at"].as_i64().unwrap());
        assert_eq!(stored_password(&db, &id).await, stored);
        assert_eq!(decrypt_password(&secret, &stored).unwrap(), "s3cret");

        // Empty password clears; a new password replaces only the ciphertext.
        let cleared = save(&db, &secret, {
            let mut request = valid();
            request["id"] = json!(id);
            request["root"] = json!("Films");
            request["password"] = json!("");
            request
        })
        .await;
        assert_eq!(cleared["has_password"], false);
        assert_eq!(stored_password(&db, &id).await, "");
        assert_eq!(cleared["username"], "alice");
        let replaced = save(&db, &secret, {
            let mut request = valid();
            request["id"] = json!(id);
            request["root"] = json!("Films");
            request["username"] = json!("bob");
            request["password"] = json!("n3w-pass");
            request
        })
        .await;
        assert_eq!(replaced["has_password"], true);
        assert_eq!(replaced["username"], "bob");
        assert!(!replaced.to_string().contains("n3w-pass"));
        let stored = stored_password(&db, &id).await;
        assert_eq!(decrypt_password(&secret, &stored).unwrap(), "n3w-pass");
        assert_ne!(
            stored,
            stored_password(&db, other["id"].as_str().unwrap()).await
        );

        // Omitted username/root keep their old values; explicit "" clears them.
        let kept = save(
            &db,
            &secret,
            json!({
                "action": "save_source", "id": id, "name": "NAS", "protocol": "webdav",
                "url": "https://nas.example.com/dav"
            }),
        )
        .await;
        assert_eq!(kept["username"], "bob");
        assert_eq!(kept["root"], "Films");
        let cleared_fields = save(
            &db,
            &secret,
            json!({
                "action": "save_source", "id": id, "name": "NAS", "protocol": "webdav",
                "url": "https://nas.example.com/dav", "username": "", "root": ""
            }),
        )
        .await;
        assert_eq!(cleared_fields["username"], "");
        assert_eq!(cleared_fields["root"], "");
        assert_eq!(cleared_fields["has_password"], true);

        // SMB forms: smb:// URL and backslash UNC input both normalize.
        let smb = save(
            &db,
            &secret,
            json!({
                "action": "save_source", "name": "TV", "protocol": "smb",
                "url": "\\\\nas.local\\Media\\", "root": "tv\\shows", "username": "guest"
            }),
        )
        .await;
        assert_eq!(smb["url"], "smb://nas.local/Media");
        assert_eq!(smb["root"], "tv/shows");
        assert_eq!(smb["has_password"], false);
        for bad in [
            json!({"action": "save_source", "name": "X", "protocol": "smb", "url": "smb://nas.local"}),
            json!({"action": "save_source", "name": "X", "protocol": "smb", "url": "smb://nas.local/share/sub"}),
            json!({"action": "save_source", "name": "X", "protocol": "smb", "url": "smb://user@nas.local/share"}),
            json!({"action": "save_source", "name": "X", "protocol": "smb", "url": "smb://nas.local/share?x=1"}),
            json!({"action": "save_source", "name": "X", "protocol": "smb", "url": "smb://nas.local:0/share"}),
            json!({"action": "save_source", "name": "X", "protocol": "smb", "url": "\\\\nas.local"}),
            json!({"action": "save_source", "name": "X", "protocol": "smb", "url": "\\\\nas.local\\share\\sub"}),
        ] {
            let message = failure(&db, &secret, bad).await;
            assert!(
                message.contains("SMB") || message.contains("url"),
                "{message}"
            );
        }

        // Delete + unknown-id errors.
        assert_eq!(
            handle(
                &db,
                &secret,
                request(json!({"action": "delete_source", "id": id}))
            )
            .await
            .unwrap(),
            json!({"deleted": true})
        );
        assert!(
            failure(&db, &secret, json!({"action": "delete_source", "id": id}))
                .await
                .contains("不存在")
        );
        assert_eq!(
            handle(&db, &secret, request(json!({"action": "list_sources"})))
                .await
                .unwrap()["sources"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
    }

    #[tokio::test]
    async fn enforces_source_limit_and_random_ids() {
        let db = test_db().await;
        let secret = [9u8; 32];
        let mut ids = HashSet::new();
        for i in 0..16 {
            let source = save(
                &db,
                &secret,
                json!({
                    "action": "save_source", "name": format!("Source {i}"),
                    "protocol": "webdav", "url": "http://127.0.0.1:1/dav"
                }),
            )
            .await;
            let id = source["id"].as_str().unwrap().to_owned();
            assert_eq!(id.len(), 16);
            assert!(id.chars().all(|c| c.is_ascii_hexdigit()));
            ids.insert(id);
        }
        assert_eq!(ids.len(), 16);
        let message = failure(
            &db,
            &secret,
            json!({
                "action": "save_source", "name": "One too many", "protocol": "webdav",
                "url": "http://127.0.0.1:2/dav"
            }),
        )
        .await;
        assert!(message.contains("16"), "{message}");
        let list = handle(&db, &secret, request(json!({"action": "list_sources"})))
            .await
            .unwrap();
        let sources = list["sources"].as_array().unwrap();
        assert_eq!(sources.len(), 16);
        for source in sources {
            assert!(source.get("password_enc").is_none());
            assert!(source.get("password").is_none());
            assert!(source["has_password"].is_boolean());
        }
        let first = sources[0]["id"].as_str().unwrap().to_owned();
        handle(
            &db,
            &secret,
            request(json!({"action": "delete_source", "id": first})),
        )
        .await
        .unwrap();
        let created = save(
            &db,
            &secret,
            json!({
                "action": "save_source", "name": "Replacement", "protocol": "webdav",
                "url": "http://127.0.0.1:3/dav"
            }),
        )
        .await;
        assert!(!ids.contains(created["id"].as_str().unwrap()));
    }

    #[test]
    fn validates_urls_roots_and_paths() {
        assert_eq!(
            normalize_webdav_url("https://nas.example.com/dav/").unwrap(),
            "https://nas.example.com/dav"
        );
        assert_eq!(
            normalize_webdav_url("HTTPS://NAS.Example.com:8443/").unwrap(),
            "https://nas.example.com:8443"
        );
        assert_eq!(
            normalize_webdav_url("http://nas.example.com/dav/index.html").unwrap(),
            "http://nas.example.com/dav/index.html"
        );
        for bad in [
            "",
            "nas.example.com/dav",
            "ftp://nas.example.com/dav",
            "https://user:pass@nas.example.com/dav",
            "https://nas.example.com/dav?x=1",
            "https://nas.example.com/dav#frag",
        ] {
            assert!(normalize_webdav_url(bad).is_err(), "{bad}");
        }
        assert_eq!(validate_root("").unwrap(), "");
        assert_eq!(validate_root(".").unwrap(), "");
        assert_eq!(validate_root("Movies/2024/").unwrap(), "Movies/2024");
        assert_eq!(validate_root("tv\\shows").unwrap(), "tv/shows");
        for bad in ["/Movies", "\\Movies", "Movies/../x", "..", "a/..\\b"] {
            assert!(validate_root(bad).is_err(), "{bad}");
        }
        assert_eq!(normalize_rel_path("a//b/./c", "path").unwrap(), "a/b/c");
        assert_eq!(normalize_rel_path("", "path").unwrap(), "");
        assert_eq!(normalize_rel_path("a\\b", "path").unwrap(), "a/b");
        for bad in ["/a", "\\a", "a/../b", "..", "a\u{0000}b", "a\nb"] {
            assert!(normalize_rel_path(bad, "path").is_err(), "{bad}");
        }
        assert_eq!(
            parse_smb_url("smb://nas.local/share").unwrap(),
            SmbParts {
                host: "nas.local".into(),
                port: None,
                share: "share".into(),
                url: "smb://nas.local/share".into()
            }
        );
        assert_eq!(
            parse_smb_url("smb://NAS.local:1445/Media/").unwrap(),
            SmbParts {
                host: "nas.local".into(),
                port: Some(1445),
                share: "Media".into(),
                url: "smb://nas.local:1445/Media".into()
            }
        );
        assert_eq!(
            parse_smb_url("smb://[::1]:1445/Media").unwrap(),
            SmbParts {
                host: "::1".into(),
                port: Some(1445),
                share: "Media".into(),
                url: "smb://[::1]:1445/Media".into()
            }
        );
        assert_eq!(
            parse_smb_url("\\\\nas.local\\Media\\").unwrap(),
            SmbParts {
                host: "nas.local".into(),
                port: None,
                share: "Media".into(),
                url: "smb://nas.local/Media".into()
            }
        );
        assert_eq!(
            smb_join_path("tv/shows", "Show/Episode 1.mkv"),
            "tv\\shows\\Show\\Episode 1.mkv"
        );
        assert_eq!(smb_join_path("", ""), "");
        for bad in [
            "smb://nas.local",
            "smb://nas.local/",
            "smb://nas.local/share/sub",
            "smb://user:pass@nas.local/share",
            "smb://nas.local/share?x=1",
            "smb://nas.local/share#frag",
            "https://nas.local/share",
            "smb://nas.local:0/share",
            "\\\\nas.local",
            "\\\\nas.local\\share\\sub",
            "",
        ] {
            assert!(parse_smb_url(bad).is_err(), "{bad}");
        }
        assert_eq!(page_limit(None).unwrap(), 100);
        assert_eq!(page_limit(Some(1)).unwrap(), 1);
        assert!(page_limit(Some(0)).is_err());
        assert!(page_limit(Some(101)).is_err());
        assert_eq!(read_limit(None).unwrap(), 4 * 1024 * 1024);
        assert_eq!(read_limit(Some(8 * 1024 * 1024)).unwrap(), 8 * 1024 * 1024);
        assert!(read_limit(Some(8 * 1024 * 1024 + 1)).is_err());
        assert!(read_limit(Some(0)).is_err());
        assert_eq!(read_offset(None).unwrap(), 0);
        assert_eq!(read_offset(Some(17)).unwrap(), 17);
        assert!(read_offset(Some(-1)).is_err());
    }

    #[test]
    fn paginates_sorted_names_and_parses_multistatus_hrefs() {
        let entries = |names: &[&str]| -> Vec<Entry> {
            names
                .iter()
                .map(|name| Entry {
                    name: (*name).to_owned(),
                    kind: "file",
                    bytes: Some(1),
                    modified: None,
                })
                .collect()
        };
        let (page, next) = paginate(entries(&["c", "a", "d", "b"]), None, 2);
        assert_eq!(
            page.iter()
                .map(|entry| entry.name.as_str())
                .collect::<Vec<_>>(),
            ["a", "b"]
        );
        assert_eq!(next.as_deref(), Some("b"));
        let (page, next) = paginate(entries(&["c", "a", "d", "b"]), Some("b"), 2);
        assert_eq!(
            page.iter()
                .map(|entry| entry.name.as_str())
                .collect::<Vec<_>>(),
            ["c", "d"]
        );
        assert!(next.is_none());
        let (page, next) = paginate(entries(&["a", "b"]), Some("b"), 2);
        assert!(page.is_empty() && next.is_none());

        let xml = r#"<?xml version="1.0" encoding="utf-8"?>
<multistatus xmlns="DAV:">
  <response>
    <href>/dav/Movies/</href>
    <propstat><prop>
      <resourcetype><collection/></resourcetype>
      <getlastmodified>Wed, 15 Nov 2023 12:00:00 GMT</getlastmodified>
    </prop><status>HTTP/1.1 200 OK</status></propstat>
  </response>
  <response>
    <href>/dav/Movies/A%20B.mkv</href>
    <propstat><prop>
      <getcontentlength>12</getcontentlength>
      <getlastmodified>Wed, 15 Nov 2023 12:00:00 GMT</getlastmodified>
      <getetag>"abc"</getetag>
      <resourcetype/>
    </prop></propstat>
  </response>
  <response>
    <href>/dav/Movies/Sub/</href>
    <propstat><prop><resourcetype><collection/></resourcetype></prop></propstat>
  </response>
  <response>
    <href>/dav/Movies/Tom &amp; Jerry/</href>
    <propstat><prop><resourcetype><collection></collection></resourcetype></prop></propstat>
  </response>
  <response>
    <href>http://host:8080/dav/Movies/Full.mkv</href>
    <propstat><prop><getcontentlength>7</getcontentlength><resourcetype/></prop></propstat>
  </response>
  <response>
    <href>Rel.mkv</href>
    <propstat><prop><getcontentlength>3</getcontentlength><resourcetype/></prop></propstat>
  </response>
  <response>
    <href>/dav/Movies/.hidden.mkv</href>
    <propstat><prop><getcontentlength>9</getcontentlength><resourcetype/></prop></propstat>
  </response>
  <response>
    <href>/dav/Movies/Sub/Deep.mkv</href>
    <propstat><prop><getcontentlength>2</getcontentlength><resourcetype/></prop></propstat>
  </response>
  <response>
    <href>/other/Elsewhere.mkv</href>
    <propstat><prop><getcontentlength>2</getcontentlength><resourcetype/></prop></propstat>
  </response>
</multistatus>"#;
        let dav_entries = parse_multistatus(xml).unwrap();
        assert_eq!(dav_entries.len(), 9);
        assert!(dav_entries[0].collection);
        assert_eq!(dav_entries[0].href, "/dav/Movies/");
        assert_eq!(dav_entries[1].href, "/dav/Movies/A%20B.mkv");
        assert_eq!(dav_entries[1].bytes, Some(12));
        let expected_ms = parse_http_date_ms("Wed, 15 Nov 2023 12:00:00 GMT").unwrap();
        assert_eq!(dav_entries[1].modified, Some(expected_ms));
        assert_eq!(dav_entries[1].etag.as_deref(), Some("\"abc\""));
        assert_eq!(dav_entries[3].href, "/dav/Movies/Tom & Jerry/");

        let base = Url::parse("http://host/dav").unwrap();
        let request_url = dav_join(&base, "Movies", "", true).unwrap();
        assert_eq!(request_url.as_str(), "http://host/dav/Movies/");
        let children = dav_children(&base, &request_url, "Movies", "", dav_entries);
        assert_eq!(
            children
                .iter()
                .map(|entry| (entry.name.as_str(), entry.kind, entry.bytes))
                .collect::<Vec<_>>(),
            [
                ("A B.mkv", "file", Some(12)),
                ("Sub", "dir", None),
                ("Tom & Jerry", "dir", None),
                ("Full.mkv", "file", Some(7)),
                ("Rel.mkv", "file", Some(3)),
            ]
        );
        assert_eq!(children[0].modified, Some(expected_ms));
        assert!(parse_multistatus("<multistatus><response>").is_err());

        assert_eq!(content_range_total("bytes 0-4/123"), Some(123));
        assert_eq!(content_range_total("bytes 0-4/*"), None);
        assert_eq!(content_range_total("garbage"), None);
        assert_eq!(dav_version(Some("\"e1\""), 12, Some(5)), "\"e1\"");
        assert_eq!(dav_version(None, 12, Some(5)), "12-5");
        assert_eq!(dav_version(Some(""), 12, None), "12-0");
    }

    // ---- in-process WebDAV mock server -----------------------------------

    #[derive(Clone)]
    struct MockFile {
        data: Vec<u8>,
        mtime_ms: i64,
        etag: String,
    }

    struct MockDav {
        files: StdMutex<HashMap<String, MockFile>>,
        auth: StdMutex<Option<(String, String)>>,
        ignore_range: AtomicBool,
        full_urls: AtomicBool,
        relative_hrefs: AtomicBool,
        propfind_disabled: AtomicBool,
        last_range: StdMutex<Option<String>>,
    }

    impl MockDav {
        fn new(files: &[(&str, &[u8], i64, &str)]) -> Arc<Self> {
            let mut map = HashMap::new();
            for (path, data, mtime_ms, etag) in files {
                map.insert(
                    (*path).to_owned(),
                    MockFile {
                        data: data.to_vec(),
                        mtime_ms: *mtime_ms,
                        etag: (*etag).to_owned(),
                    },
                );
            }
            Arc::new(Self {
                files: StdMutex::new(map),
                auth: StdMutex::new(None),
                ignore_range: AtomicBool::new(false),
                full_urls: AtomicBool::new(false),
                relative_hrefs: AtomicBool::new(false),
                propfind_disabled: AtomicBool::new(false),
                last_range: StdMutex::new(None),
            })
        }
    }

    fn dav_encode(segment: &str) -> String {
        percent_encoding::utf8_percent_encode(segment, percent_encoding::NON_ALPHANUMERIC)
            .to_string()
    }

    fn dav_encode_path(path: &str) -> String {
        path.split('/')
            .map(dav_encode)
            .collect::<Vec<_>>()
            .join("/")
    }

    fn xml_escape(text: &str) -> String {
        text.replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;")
            .replace('"', "&quot;")
    }

    fn mock_href(
        state: &MockDav,
        host: &str,
        request_dir: &str,
        path: &str,
        is_dir: bool,
    ) -> String {
        if state.relative_hrefs.load(Ordering::Relaxed) {
            if path == request_dir {
                return "./".into();
            }
            let name = path.rsplit('/').next().unwrap_or("");
            let encoded = dav_encode(name);
            return if is_dir {
                format!("{encoded}/")
            } else {
                encoded
            };
        }
        let mut target = dav_encode_path(path);
        if is_dir {
            target.push('/');
        }
        if state.full_urls.load(Ordering::Relaxed) {
            format!("http://{host}{target}")
        } else {
            target
        }
    }

    fn mock_entry_xml(
        state: &MockDav,
        host: &str,
        request_dir: &str,
        path: &str,
        is_dir: bool,
        file: Option<&MockFile>,
    ) -> String {
        let name = path.rsplit('/').next().unwrap_or("");
        let href = mock_href(state, host, request_dir, path, is_dir);
        let mut props = String::new();
        if let Some(file) = file {
            if !is_dir {
                props.push_str(&format!(
                    "<d:getcontentlength>{}</d:getcontentlength>",
                    file.data.len()
                ));
                props.push_str(&format!(
                    "<d:getetag>{}</d:getetag>",
                    xml_escape(&file.etag)
                ));
            }
            let time = UNIX_EPOCH + Duration::from_millis(file.mtime_ms.max(0) as u64);
            props.push_str(&format!(
                "<d:getlastmodified>{}</d:getlastmodified>",
                httpdate::fmt_http_date(time)
            ));
        }
        let resource = if is_dir {
            "<d:resourcetype><d:collection/></d:resourcetype>"
        } else {
            "<d:resourcetype/>"
        };
        format!(
            "<d:response><d:href>{}</d:href><d:propstat><d:prop><d:displayname>{}</d:displayname>{} {}</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>",
            xml_escape(&href),
            xml_escape(name),
            resource,
            props
        )
    }

    fn dav_propfind_response(state: &MockDav, path: &str, depth: u8, host: &str) -> Response {
        if state.propfind_disabled.load(Ordering::Relaxed) {
            return StatusCode::METHOD_NOT_ALLOWED.into_response();
        }
        let files = state.files.lock().unwrap();
        let file_here = files.get(path);
        let prefix = format!("{path}/");
        let dir_here = file_here.is_none()
            && (files.keys().any(|key| key.starts_with(&prefix)) || path == "/dav");
        if file_here.is_none() && !dir_here {
            return StatusCode::NOT_FOUND.into_response();
        }
        let request_dir = if dir_here {
            path.to_owned()
        } else {
            path.rsplit_once('/')
                .map(|(dir, _)| dir.to_owned())
                .unwrap_or_default()
        };
        let mut entries: Vec<(String, bool, Option<MockFile>)> = Vec::new();
        if dir_here {
            entries.push((path.to_owned(), true, None));
            if depth > 0 {
                let mut dirs: HashSet<String> = HashSet::new();
                for (candidate, file) in files.iter() {
                    if let Some(rest) = candidate.strip_prefix(&prefix) {
                        if rest.is_empty() {
                            continue;
                        }
                        match rest.split_once('/') {
                            None => entries.push((candidate.clone(), false, Some(file.clone()))),
                            Some((child, _)) => {
                                let child_path = format!("{prefix}{child}");
                                if dirs.insert(child_path.clone()) {
                                    entries.push((child_path, true, None));
                                }
                            }
                        }
                    }
                }
            }
        } else if let Some(file) = file_here {
            entries.push((path.to_owned(), false, Some(file.clone())));
        }
        entries.sort_by(|a, b| a.0.cmp(&b.0));
        let mut xml = String::from(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?><d:multistatus xmlns:d=\"DAV:\">",
        );
        for (entry_path, is_dir, file) in &entries {
            xml.push_str(&mock_entry_xml(
                state,
                host,
                &request_dir,
                entry_path,
                *is_dir,
                file.as_ref(),
            ));
        }
        xml.push_str("</d:multistatus>");
        Response::builder()
            .status(StatusCode::MULTI_STATUS)
            .header(header::CONTENT_TYPE, "application/xml; charset=utf-8")
            .body(axum::body::Body::from(xml))
            .unwrap()
    }

    fn dav_get_response(
        state: &MockDav,
        path: &str,
        headers: &HeaderMap,
        head_only: bool,
    ) -> Response {
        let files = state.files.lock().unwrap();
        let Some(file) = files.get(path) else {
            return StatusCode::NOT_FOUND.into_response();
        };
        let range = headers
            .get(header::RANGE)
            .and_then(|value| value.to_str().ok())
            .map(str::to_owned);
        *state.last_range.lock().unwrap() = range.clone();
        let total = file.data.len();
        let mut status = StatusCode::OK;
        let mut start = 0usize;
        let mut end = total;
        if let Some(range) = range
            .as_deref()
            .filter(|_| !state.ignore_range.load(Ordering::Relaxed))
        {
            if let Some(spec) = range.strip_prefix("bytes=") {
                let (from, to) = spec.split_once('-').unwrap_or(("", ""));
                if let Ok(from) = from.parse::<usize>() {
                    if from >= total {
                        return StatusCode::RANGE_NOT_SATISFIABLE.into_response();
                    }
                    start = from;
                    end = to
                        .parse::<usize>()
                        .map(|to| to.saturating_add(1).min(total))
                        .unwrap_or(total);
                    end = end.max(start + 1).min(total);
                    status = StatusCode::PARTIAL_CONTENT;
                }
            }
        }
        let body = if head_only {
            Vec::new()
        } else {
            file.data[start..end].to_vec()
        };
        let time = UNIX_EPOCH + Duration::from_millis(file.mtime_ms.max(0) as u64);
        let mut response = Response::builder()
            .status(status)
            .header(header::CONTENT_TYPE, "application/octet-stream")
            .header(header::CONTENT_LENGTH, (end - start).to_string())
            .header(header::ACCEPT_RANGES, "bytes")
            .header(header::ETAG, &file.etag)
            .header(header::LAST_MODIFIED, httpdate::fmt_http_date(time));
        if status == StatusCode::PARTIAL_CONTENT {
            response = response.header(
                header::CONTENT_RANGE,
                format!("bytes {start}-{}/{total}", end - 1),
            );
        }
        response.body(axum::body::Body::from(body)).unwrap()
    }

    async fn dav_handler(
        State(state): State<Arc<MockDav>>,
        method: Method,
        uri: Uri,
        headers: HeaderMap,
        _body: Bytes,
    ) -> Response {
        if let Some((user, password)) = state.auth.lock().unwrap().clone() {
            let expected = format!("Basic {}", STANDARD.encode(format!("{user}:{password}")));
            let provided = headers
                .get(header::AUTHORIZATION)
                .and_then(|value| value.to_str().ok())
                .unwrap_or("");
            if provided != expected {
                return Response::builder()
                    .status(StatusCode::UNAUTHORIZED)
                    .header("www-authenticate", "Basic realm=\"dav\"")
                    .body(axum::body::Body::empty())
                    .unwrap();
            }
        }
        let decoded = percent_decode_str(uri.path()).decode_utf8_lossy();
        let trimmed = decoded.trim_end_matches('/');
        let path = if trimmed.is_empty() { "/" } else { trimmed };
        let host = headers
            .get(header::HOST)
            .and_then(|value| value.to_str().ok())
            .unwrap_or("127.0.0.1")
            .to_owned();
        match method.as_str() {
            "PROPFIND" => {
                let depth = headers
                    .get("depth")
                    .and_then(|value| value.to_str().ok())
                    .and_then(|value| value.trim().parse::<u8>().ok())
                    .unwrap_or(1);
                dav_propfind_response(&state, path, depth, &host)
            }
            "GET" => dav_get_response(&state, path, &headers, false),
            "HEAD" => dav_get_response(&state, path, &headers, true),
            _ => StatusCode::METHOD_NOT_ALLOWED.into_response(),
        }
    }

    async fn start_mock(state: Arc<MockDav>) -> (String, JoinHandle<()>) {
        let app = axum::Router::new()
            .fallback(axum::routing::any(dav_handler))
            .with_state(state);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let task = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        (format!("http://{address}/dav"), task)
    }

    fn mock_state() -> Arc<MockDav> {
        MockDav::new(&[
            ("/dav/Movies/A.mp4", b"aaaa", 1_700_000_000_000, "\"a1\""),
            ("/dav/Movies/B.txt", b"bbbbbb", 1_700_000_000_000, "\"b1\""),
            (
                "/dav/Movies/Movie One.mkv",
                b"0123456789abcdef",
                1_700_000_000_000,
                "\"m1\"",
            ),
            (
                "/dav/Movies/Sub/Episode.mp4",
                b"ep",
                1_700_000_000_000,
                "\"e1\"",
            ),
            (
                "/dav/Movies/.hidden.mkv",
                b"hidden",
                1_700_000_000_000,
                "\"h1\"",
            ),
        ])
    }

    async fn page_names(
        db: &SqlitePool,
        secret: &[u8; 32],
        payload: Value,
    ) -> (Vec<String>, Value) {
        let page = handle(db, secret, request(payload)).await.unwrap();
        let names = page["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| entry["name"].as_str().unwrap().to_owned())
            .collect();
        (names, page)
    }

    #[tokio::test]
    async fn webdav_page_stat_read_cursor_and_auth() {
        let state = mock_state();
        let (base, server) = start_mock(state.clone()).await;
        let db = test_db().await;
        let secret = [3u8; 32];
        let source = save(
            &db,
            &secret,
            json!({
                "action": "save_source", "name": "Mock NAS", "protocol": "webdav",
                "url": format!("{base}/"), "username": "alice", "password": "s3cret", "root": "Movies"
            }),
        )
        .await;
        let id = source["id"].as_str().unwrap().to_owned();
        assert_eq!(source["url"], base);
        assert_eq!(source["root"], "Movies");

        // First page: sorted, hidden entries excluded, cursor is the last name.
        let (names, page) = page_names(
            &db,
            &secret,
            json!({"action": "page", "id": id, "limit": 2}),
        )
        .await;
        assert_eq!(names, ["A.mp4", "B.txt"]);
        assert_eq!(page["next"], "B.txt");
        let first = &page["entries"][0];
        assert_eq!(first["kind"], "file");
        assert_eq!(first["bytes"], 4);
        assert_eq!(first["modified"], 1_700_000_000_000i64);
        let (names, page) = page_names(
            &db,
            &secret,
            json!({"action": "page", "id": id, "limit": 2, "after": "B.txt"}),
        )
        .await;
        assert_eq!(names, ["Movie One.mkv", "Sub"]);
        assert!(page["next"].is_null());
        let dir_entry = &page["entries"][1];
        assert_eq!(dir_entry["kind"], "dir");
        assert!(dir_entry.get("bytes").is_none());
        let (names, page) = page_names(
            &db,
            &secret,
            json!({"action": "page", "id": id, "after": "Sub"}),
        )
        .await;
        assert!(names.is_empty());
        assert!(page["next"].is_null());

        // Href styles: full URLs and relative references both resolve.
        state.full_urls.store(true, Ordering::Relaxed);
        let (names, _) = page_names(&db, &secret, json!({"action": "page", "id": id})).await;
        assert_eq!(names, ["A.mp4", "B.txt", "Movie One.mkv", "Sub"]);
        state.full_urls.store(false, Ordering::Relaxed);
        state.relative_hrefs.store(true, Ordering::Relaxed);
        let (names, _) = page_names(&db, &secret, json!({"action": "page", "id": id})).await;
        assert_eq!(names, ["A.mp4", "B.txt", "Movie One.mkv", "Sub"]);
        state.relative_hrefs.store(false, Ordering::Relaxed);

        // stat / read roundtrip using Range.
        let stat = handle(
            &db,
            &secret,
            request(json!({"action": "stat", "id": id, "path": "Movie One.mkv"})),
        )
        .await
        .unwrap();
        assert_eq!(stat["total"], 16);
        assert_eq!(stat["modified"], 1_700_000_000_000i64);
        assert_eq!(stat["version"], "\"m1\"");
        let read = handle(
            &db,
            &secret,
            request(json!({
                "action": "read", "id": id, "path": "Movie One.mkv", "offset": 5, "limit": 5
            })),
        )
        .await
        .unwrap();
        assert_eq!(
            STANDARD.decode(read["data"].as_str().unwrap()).unwrap(),
            b"56789"
        );
        assert_eq!(read["offset"], 5);
        assert_eq!(read["bytes"], 5);
        assert_eq!(read["total"], 16);
        assert_eq!(read["version"], "\"m1\"");
        assert!(
            state
                .last_range
                .lock()
                .unwrap()
                .as_deref()
                .unwrap()
                .starts_with("bytes=5-")
        );
        let read = handle(
            &db,
            &secret,
            request(json!({"action": "read", "id": id, "path": "Movie One.mkv", "offset": 12})),
        )
        .await
        .unwrap();
        assert_eq!(
            STANDARD.decode(read["data"].as_str().unwrap()).unwrap(),
            b"cdef"
        );
        let read = handle(
            &db,
            &secret,
            request(json!({"action": "read", "id": id, "path": "Movie One.mkv"})),
        )
        .await
        .unwrap();
        assert_eq!(
            STANDARD.decode(read["data"].as_str().unwrap()).unwrap(),
            b"0123456789abcdef"
        );
        assert_eq!(read["bytes"], 16);
        let read = handle(
            &db,
            &secret,
            request(json!({"action": "read", "id": id, "path": "Movie One.mkv", "offset": 100})),
        )
        .await
        .unwrap();
        assert_eq!(read["data"], "");
        assert_eq!(read["bytes"], 0);
        assert_eq!(read["total"], 16);
        assert_eq!(read["version"], "\"m1\"");

        // A server that ignores Range: the gateway slices the 200 body itself.
        state.ignore_range.store(true, Ordering::Relaxed);
        let read = handle(
            &db,
            &secret,
            request(json!({
                "action": "read", "id": id, "path": "Movie One.mkv", "offset": 5, "limit": 5
            })),
        )
        .await
        .unwrap();
        assert_eq!(
            STANDARD.decode(read["data"].as_str().unwrap()).unwrap(),
            b"56789"
        );
        assert_eq!(read["bytes"], 5);
        assert_eq!(read["total"], 16);
        let read = handle(
            &db,
            &secret,
            request(json!({"action": "read", "id": id, "path": "Movie One.mkv"})),
        )
        .await
        .unwrap();
        assert_eq!(
            STANDARD.decode(read["data"].as_str().unwrap()).unwrap(),
            b"0123456789abcdef"
        );
        state.ignore_range.store(false, Ordering::Relaxed);

        // Directories and missing files are readable errors.
        let message = failure(
            &db,
            &secret,
            json!({"action": "stat", "id": id, "path": "Sub"}),
        )
        .await;
        assert!(message.contains("只支持普通文件"), "{message}");
        let message = failure(
            &db,
            &secret,
            json!({"action": "read", "id": id, "path": "Sub"}),
        )
        .await;
        assert!(message.contains("只支持普通文件"), "{message}");
        let message = failure(
            &db,
            &secret,
            json!({"action": "stat", "id": id, "path": "Missing.mkv"}),
        )
        .await;
        assert!(message.contains("不存在"), "{message}");
        let message = failure(
            &db,
            &secret,
            json!({"action": "page", "id": id, "path": "Missing"}),
        )
        .await;
        assert!(message.contains("不存在"), "{message}");

        // Validation of limit/offset happens before any network access.
        for bad in [
            json!({"action": "read", "id": id, "path": "A.mp4", "limit": 8 * 1024 * 1024 + 1}),
            json!({"action": "read", "id": id, "path": "A.mp4", "limit": 0}),
            json!({"action": "read", "id": id, "path": "A.mp4", "offset": -1}),
            json!({"action": "page", "id": id, "limit": 0}),
            json!({"action": "page", "id": id, "limit": 101}),
            json!({"action": "read", "id": id, "path": "../secret"}),
            json!({"action": "stat", "id": id, "path": "/etc/passwd"}),
            json!({"action": "page", "id": "ffffffffffffffff"}),
        ] {
            let message = failure(&db, &secret, bad).await;
            assert!(!message.is_empty());
        }

        // Basic auth: correct credentials work, wrong/cleared ones are readable
        // errors that never echo the password.
        *state.auth.lock().unwrap() = Some(("alice".into(), "s3cret".into()));
        let (names, _) = page_names(&db, &secret, json!({"action": "page", "id": id})).await;
        assert_eq!(names.len(), 4);
        save(
            &db,
            &secret,
            json!({
                "action": "save_source", "id": id, "name": "Mock NAS", "protocol": "webdav",
                "url": base, "root": "Movies", "password": "wrong-password"
            }),
        )
        .await;
        let message = failure(&db, &secret, json!({"action": "page", "id": id})).await;
        assert!(message.contains("认证失败"), "{message}");
        assert!(!message.contains("wrong-password"));
        save(
            &db,
            &secret,
            json!({
                "action": "save_source", "id": id, "name": "Mock NAS", "protocol": "webdav",
                "url": base, "root": "Movies", "password": "s3cret"
            }),
        )
        .await;
        let (names, _) = page_names(&db, &secret, json!({"action": "page", "id": id})).await;
        assert_eq!(names.len(), 4);

        // HEAD fallback when PROPFIND is not implemented.
        state.propfind_disabled.store(true, Ordering::Relaxed);
        let stat = handle(
            &db,
            &secret,
            request(json!({"action": "stat", "id": id, "path": "Movie One.mkv"})),
        )
        .await
        .unwrap();
        assert_eq!(stat["total"], 16);
        assert_eq!(stat["version"], "\"m1\"");
        assert_eq!(stat["modified"], 1_700_000_000_000i64);
        let read = handle(
            &db,
            &secret,
            request(json!({
                "action": "read", "id": id, "path": "Movie One.mkv", "offset": 1, "limit": 3
            })),
        )
        .await
        .unwrap();
        assert_eq!(
            STANDARD.decode(read["data"].as_str().unwrap()).unwrap(),
            b"123"
        );
        state.propfind_disabled.store(false, Ordering::Relaxed);

        // Deleting the source makes it unreachable.
        handle(
            &db,
            &secret,
            request(json!({"action": "delete_source", "id": id})),
        )
        .await
        .unwrap();
        let message = failure(&db, &secret, json!({"action": "page", "id": id})).await;
        assert!(message.contains("外部片库不存在"), "{message}");
        server.abort();
    }
}
