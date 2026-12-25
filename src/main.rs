use aes_gcm::{Aes256Gcm, KeyInit, aead::Aead};
use axum::{
    Json, Router,
    extract::{
        DefaultBodyLimit, Query, State,
        ws::{Message, WebSocket, WebSocketUpgrade},
    },
    http::{HeaderMap, StatusCode, header},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use base64::{Engine, engine::general_purpose::STANDARD};
#[cfg(unix)]
use cap_std::fs::{Dir, OpenOptions};
use hkdf::Hkdf;
use rand::{RngCore, rngs::OsRng};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::Sha256;
use std::{
    collections::HashMap,
    env, fs,
    io,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
#[cfg(unix)]
use std::{
    io::{Read, Write},
    path::{Component, Path, PathBuf},
    process::{Command, Stdio},
    thread,
};

mod browser_proxy;
mod channel;
mod native_desktop;
#[cfg(any(windows, test))]
mod windows_desktop;

#[cfg(windows)]
pub(crate) struct App {
    secret: [u8; 32],
    challenges: Mutex<HashMap<String, Instant>>,
}

#[cfg(unix)]
mod authorization;
#[cfg(unix)]
mod cinema;
#[cfg(unix)]
mod dashboard;
#[cfg(unix)]
mod external;
#[cfg(target_os = "linux")]
mod linux_desktop;
#[cfg(any(target_os = "macos", all(test, unix)))]
mod mac_desktop;
#[cfg(unix)]
mod mcp;
#[cfg(unix)]
mod playground;
#[cfg(unix)]
mod terminal;
#[cfg(unix)]
mod thumbnail;
#[cfg(unix)]
mod video;

#[cfg(unix)]
const MAX_TOTAL: u64 = 10 * 1024 * 1024 * 1024;
// Uploads use signed 64-bit file offsets on the desktop and in the legacy journal.
#[cfg(unix)]
const MAX_UPLOAD: u64 = i64::MAX as u64;
#[cfg(unix)]
const FILE_LIMIT: usize = 4 * 1024 * 1024;
/// A single command session is killed after this long.
#[cfg(unix)]
const SHELL_TIMEOUT: Duration = Duration::from_secs(30);
/// How much stdout/stderr a single command may return.
#[cfg(unix)]
const SHELL_OUTPUT_LIMIT: usize = 1024 * 1024;
/// How long a browser may take to attach to a freshly opened terminal.
#[cfg(unix)]
const TERMINAL_GRACE: Duration = Duration::from_secs(60);
#[cfg(unix)]
const TERMINAL_MAX_PENDING: usize = 16;
#[cfg(unix)]
const TERMINAL_MAX_LIVE: usize = 4;

#[cfg(unix)]
pub(crate) struct App {
    pub(crate) db: sqlx::SqlitePool,
    secret: [u8; 32],
    transfers: Mutex<HashMap<String, (Instant, Transfer)>>,
    root: Dir,
    home: Dir,
    home_path: PathBuf,
    terminal_home: PathBuf,
    workspace: Option<String>,
    home_label: String,
    home_preview: bool,
    challenges: Mutex<HashMap<String, Instant>>,
    /// One-time terminal tickets: id -> (key salt, created).
    tickets: Mutex<HashMap<String, ([u8; 32], Instant)>>,
    live_terminals: Mutex<usize>,
}
pub(crate) type Shared = Arc<App>;

pub(crate) fn random_id() -> String {
    let mut bytes = [0; 32];
    OsRng.fill_bytes(&mut bytes);
    hex::encode(bytes)
}

async fn challenge(State(app): State<Shared>) -> Response {
    let mut pending = app.challenges.lock().unwrap();
    pending.retain(|_, start| start.elapsed() < Duration::from_secs(60));
    if pending.len() >= 4096 {
        return StatusCode::TOO_MANY_REQUESTS.into_response();
    }
    let id = random_id();
    pending.insert(id.clone(), Instant::now());
    (
        [(header::CACHE_CONTROL, "no-store")],
        Json(json!({"challenge": id})),
    )
        .into_response()
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Envelope {
    challenge: String,
    iv: String,
    data: String,
}

pub(crate) fn cipher(secret: &[u8], challenge: &str, direction: &[u8]) -> Aes256Gcm {
    let mut key = [0; 32];
    Hkdf::<Sha256>::new(Some(challenge.as_bytes()), secret)
        .expand(direction, &mut key)
        .unwrap();
    Aes256Gcm::new((&key).into())
}

async fn call(
    axum::extract::OriginalUri(_uri): axum::extract::OriginalUri,
    State(app): State<Shared>,
    Json(msg): Json<Envelope>,
) -> Result<Json<Envelope>, StatusCode> {
    let unauthorized = StatusCode::UNAUTHORIZED;
    let start = app
        .challenges
        .lock()
        .unwrap()
        .remove(&msg.challenge)
        .ok_or(unauthorized)?;
    if start.elapsed() >= Duration::from_secs(60) {
        return Err(unauthorized);
    }
    let iv: [u8; 12] = STANDARD
        .decode(msg.iv)
        .ok()
        .and_then(|v| v.try_into().ok())
        .ok_or(unauthorized)?;
    let data = STANDARD.decode(msg.data).map_err(|_| unauthorized)?;
    let plain = cipher(&app.secret, &msg.challenge, b"api-ssh/v1/request")
        .decrypt((&iv).into(), data.as_slice())
        .map_err(|_| unauthorized)?;
    #[cfg(windows)]
    let result = windows_desktop::operate(&plain);
    #[cfg(unix)]
    let result: io::Result<Value> = if _uri.path() == "/history/v1/call" {
        journal(&app.db, &plain).await
    } else {
        match serde_json::from_slice::<Operation>(&plain) {
            Ok(Operation::Admin { request }) => authorization::handle(&app.db, request).await,
            Ok(Operation::Cinema { request }) => cinema::handle(&app.db, request).await,
            Ok(Operation::External { request }) => {
                external::handle(&app.db, &app.secret, request).await
            }
            Ok(Operation::BrowserProxyTickets { count }) => browser_proxy::batch(count),
            Ok(Operation::BrowserProxy { host, port }) => browser_proxy::ticket(host, port),
            Ok(Operation::MacDesktop(request)) => request.issue("macos"),
            Ok(Operation::LinuxDesktop(request)) => request.issue("linux"),
            Ok(Operation::Terminal) => open_terminal(&app),
            Ok(Operation::Thumbnail { path }) => thumbnail::get(app.clone(), path, false).await,
            Ok(Operation::HomePreview { path, offset, thumbnail }) => {
                if !app.home_preview {
                    Err(io::Error::other("未开启主目录预览"))
                } else if thumbnail {
                    thumbnail::get(app.clone(), path, true).await
                } else {
                    let worker = app.clone();
                    tokio::task::spawn_blocking(move || {
                        thumbnail::preview(&worker.home, Path::new(&path), offset)
                    }).await.unwrap_or_else(|_| Err(io::Error::other("读取预览失败")))
                }
            }
            Ok(Operation::Complete { line, cwd }) => run_complete(&app, &line, cwd.as_deref()),
            Ok(op) if op.is_mcp_key() => mcp::operate(&app, op).await,
            Ok(op) if op.is_playground() => playground::operate(&app, op).await,
            Ok(op) => {
                let worker = app.clone();
                match tokio::task::spawn_blocking(move || {
                    if let Operation::Transfer { file } = op {
                        if let Transfer::HomeStream { path } = &file {
                            validate_home_stream(&worker, Path::new(path))?;
                        }
                        let mut tokens = worker.transfers.lock().unwrap();
                        tokens
                            .retain(|_, (issued, _)| issued.elapsed() < Duration::from_secs(3600));
                        if tokens.len() >= 4096 {
                            return Err(io::Error::other("传输任务过多"));
                        }
                        let token = random_id();
                        tokens.insert(token.clone(), (Instant::now(), file));
                        return Ok(json!({"token":token}));
                    }
                    if let Operation::Home {
                        path,
                        after,
                        hide_hidden,
                    } = op
                    {
                        let mut page = execute(
                            &worker,
                            &worker.home,
                            Operation::Page {
                                path,
                                after,
                                hide_hidden,
                                folder_preview: false,
                            },
                        )?;
                        page["home_label"] = json!(worker.home_label);
                        page["workspace"] = json!(worker.workspace);
                        page["home_preview"] = json!(worker.home_preview);
                        Ok(page)
                    } else {
                        execute(&worker, &worker.root, op)
                    }
                })
                .await
                {
                    Ok(inner) => inner,
                    Err(_) => return Err(StatusCode::INTERNAL_SERVER_ERROR),
                }
            }
            Err(_) => Err(io::Error::other("请求格式无效")),
        }
    };
    let body = match result {
        Ok(value) => json!({"ok":value}),
        Err(e) => json!({"error": e.to_string()}),
    };
    let mut iv = [0; 12];
    OsRng.fill_bytes(&mut iv);
    let data = cipher(&app.secret, &msg.challenge, b"api-ssh/v1/response")
        .encrypt((&iv).into(), body.to_string().as_bytes())
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    Ok(Json(Envelope {
        challenge: msg.challenge,
        iv: STANDARD.encode(iv),
        data: STANDARD.encode(data),
    }))
}

#[cfg(unix)]
#[derive(Deserialize, Serialize)]
struct JournalRecord {
    rid: String,
    direction: String,
    path: String,
    name: String,
    total: u64,
    offset: u64,
    state: String,
    id: String,
}

#[cfg(unix)]
async fn journal(db: &sqlx::SqlitePool, plain: &[u8]) -> io::Result<Value> {
    #[derive(Deserialize)]
    #[serde(tag = "op", rename_all = "lowercase")]
    enum Request {
        List,
        Save { record: JournalRecord },
    }
    match serde_json::from_slice(plain)? {
        Request::List => {
            let rows: Vec<String> = sqlx::query_scalar(
                "SELECT record FROM transfer_history ORDER BY updated DESC, rowid DESC",
            )
            .fetch_all(db)
            .await
            .map_err(io::Error::other)?;
            let records = rows
                .iter()
                .map(|row| serde_json::from_str(row))
                .collect::<Result<_, _>>()?;
            Ok(Value::Array(records))
        }
        Request::Save { record } => {
            let limit = match record.direction.as_str() {
                "上传" => MAX_UPLOAD,
                "下载" => MAX_TOTAL,
                _ => return Err(io::Error::other("无效传输记录")),
            };
            if record.rid.is_empty()
                || record.offset > record.total
                || record.total > limit
                || !matches!(record.state.as_str(), "传输中" | "已完成" | "待续传")
            {
                return Err(io::Error::other("无效传输记录"));
            }
            sqlx::query("INSERT INTO transfer_history(rid,record,updated) VALUES(?,?,?) ON CONFLICT(rid) DO UPDATE SET record=excluded.record,updated=excluded.updated")
                .bind(&record.rid).bind(serde_json::to_string(&record)?)
                .bind(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_err(io::Error::other)?.as_millis() as i64)
                .execute(db).await.map_err(io::Error::other)?;
            Ok(json!(true))
        }
    }
}

#[cfg(unix)]
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum Operation {
    Admin { request: authorization::Request },
    Cinema { request: cinema::Request },
    External { request: external::Request },
    Browse { url: String },
    BrowserProxyTickets { count: u8 },
    BrowserProxy { host: String, port: u16 },
    MacDesktop(native_desktop::Request),
    LinuxDesktop(native_desktop::Request),
    ServerStatus,
    NginxCheck { #[serde(default)] reload: bool },
    Docker { action: dashboard::Action, #[serde(default)] id: String, #[serde(default)] path: String },
    Transfer {
        file: Transfer,
    },
    Shell {
        command: String,
        #[serde(default)]
        cwd: Option<String>,
    },
    Complete {
        line: String,
        #[serde(default)]
        cwd: Option<String>,
    },
    Terminal,
    Home {
        #[serde(default)]
        hide_hidden: bool,
        path: String,
        after: Option<String>,
    },
    Page {
        #[serde(default)]
        hide_hidden: bool,
        #[serde(default)]
        folder_preview: bool,
        path: String,
        after: Option<String>,
    },
    Mkdir {
        path: String,
    },
    Edit {
        path: String,
        original: String,
        text: String,
        #[serde(default)]
        append: bool,
    },
    /// 用 base64 编码的二进制内容覆盖已有文件（例如编辑后的 xlsx）。
    Save {
        path: String,
        original: String,
        data: String,
        #[serde(default)]
        create: bool,
    },
    Delete {
        path: String,
        recursive: bool,
    },
    Rename {
        path: String,
        name: String,
    },
    /// 把 path 移动到同一工作目录树内的 target 目录下，文件名保持不变。
    Move {
        path: String,
        target: String,
    },
    Range {
        path: String,
        offset: u64,
    },
    Part {
        path: String,
        id: String,
        total: u64,
        offset: u64,
        data: Option<String>,
    },
    List {
        path: String,
    },
    Read {
        path: String,
    },
    HomePreview { path: String, #[serde(default)] offset: u64, #[serde(default)] thumbnail: bool },
    Thumbnail {
        path: String,
    },
    Upload {
        path: String,
        data: String,
    },
    #[serde(rename = "playground_config")]
    PlaygroundConfig,
    #[serde(rename = "playground_save_config")]
    PlaygroundSaveConfig {
        endpoint: String,
        model: String,
        #[serde(default)]
        key: Option<String>,
        #[serde(default)]
        models: Option<Vec<String>>,
    },
    #[serde(rename = "playground_models")]
    PlaygroundModels {
        endpoint: String,
        #[serde(default)]
        key: Option<String>,
    },
    #[serde(rename = "playground_sessions")]
    PlaygroundSessions,
    #[serde(rename = "playground_session")]
    PlaygroundSession {
        id: String,
    },
    #[serde(rename = "playground_save_session")]
    PlaygroundSaveSession {
        id: String,
        title: String,
        messages: Vec<playground::Turn>,
    },
    #[serde(rename = "playground_delete_session")]
    PlaygroundDeleteSession {
        id: String,
    },
    /// MCP 访问密钥管理：状态、设置、有效期、重置、删除。
    McpKeyStatus,
    McpKeySet {
        #[serde(default)]
        key: Option<String>,
        #[serde(default)]
        expires_in: Option<u64>,
        #[serde(default)]
        expires_at: Option<u64>,
    },
    McpKeyReset {
        #[serde(default)]
        expires_in: Option<u64>,
        #[serde(default)]
        expires_at: Option<u64>,
    },
    McpKeyExpiry {
        #[serde(default)]
        expires_in: Option<u64>,
        #[serde(default)]
        expires_at: Option<u64>,
    },
    McpKeyDelete,
}

#[cfg(unix)]
impl Operation {
    /// MCP key administration runs asynchronously against SQLite.
    fn is_mcp_key(&self) -> bool {
        matches!(
            self,
            Operation::McpKeyStatus
                | Operation::McpKeySet { .. }
                | Operation::McpKeyReset { .. }
                | Operation::McpKeyExpiry { .. }
                | Operation::McpKeyDelete
        )
    }

    /// Async operations are routed before the blocking file/command executor.
    fn is_playground(&self) -> bool {
        matches!(
            self,
            Operation::PlaygroundConfig
                | Operation::PlaygroundSaveConfig { .. }
                | Operation::PlaygroundModels { .. }
                | Operation::PlaygroundSessions
                | Operation::PlaygroundSession { .. }
                | Operation::PlaygroundSaveSession { .. }
                | Operation::PlaygroundDeleteSession { .. }
        )
    }
}

#[cfg(unix)]
pub(crate) fn validate_path(path: &Path) -> io::Result<()> {
    if path
        .components()
        .any(|c| c.as_os_str().to_string_lossy().starts_with(".api-part-"))
        || path
            .components()
            .any(|c| c.as_os_str().to_string_lossy().starts_with(".api-ssh"))
        || path
            .components()
            .any(|c| !matches!(c, Component::Normal(_) | Component::CurDir))
    {
        return Err(io::Error::other("需要工作目录内的相对路径"));
    }
    Ok(())
}
#[cfg(unix)]
fn write_part(
    root: &Dir,
    path: &Path,
    id: &str,
    total: &u64,
    offset: &u64,
    data: Option<&[u8]>,
) -> io::Result<u64> {
    use sha2::Digest;
    use std::io::{Seek, SeekFrom};
    if *total > MAX_UPLOAD || id.len() != 64 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(io::Error::other("文件超限或任务标识无效"));
    }
    static LOCK: Mutex<()> = Mutex::new(());
    let _guard = LOCK.lock().unwrap();
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let dir = root.open_dir(parent)?;
    let name = path
        .file_name()
        .ok_or_else(|| io::Error::other("缺少文件名"))?;
    let tmp = format!(
        ".api-part-{}",
        hex::encode(Sha256::digest(format!("{id}/{total}/{}", path.display())))
    );
    let mut f = dir.open_with(
        &tmp,
        OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false),
    )?;
    let pos = f.metadata()?.len();
    let Some(data) = data else {
        return Ok(pos);
    };
    let next = pos
        .checked_add(data.len() as u64)
        .filter(|&end| end <= *total && pos == *offset && data.len() <= FILE_LIMIT)
        .ok_or_else(|| io::Error::other("请重新查询续传位置"))?;
    f.seek(SeekFrom::Start(pos))?;
    f.write_all(data)?;
    f.sync_data()?;
    if next == *total {
        dir.hard_link(&tmp, &dir, name)?;
        dir.remove_file(&tmp)?;
    }
    Ok(next)
}
#[cfg(unix)]
#[derive(Clone, Deserialize)]
#[serde(tag = "direction", rename_all = "lowercase")]
enum Transfer {
    Upload {
        path: String,
        id: String,
        total: u64,
    },
    HomeStream { path: String },
    Download {
        path: String,
        // Fixed when the authenticated client requests its transfer token.
        #[serde(default)]
        stream: bool,
    },
}

#[cfg(unix)]
fn validate_home_stream(app: &App, path: &Path) -> io::Result<()> {
    if !app.home_preview || !video::is_media(path) {
        return Err(io::Error::other("需要启用主目录预览并选择支持的媒体文件"));
    }
    validate_path(path)?;
    thumbnail::check_preview_path(path)
}

#[cfg(unix)]
async fn binary(
    State(app): State<Shared>,
    headers: axum::http::HeaderMap,
    body: axum::body::Bytes,
) -> Response {
    let Some(token) = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
    else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let file = app
        .transfers
        .lock()
        .unwrap()
        .get(token)
        .filter(|(t, _)| t.elapsed() < Duration::from_secs(3600))
        .map(|(_, f)| f.clone());
    let Some(file) = file else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let Some(offset) = headers
        .get("x-offset")
        .and_then(|v| v.to_str().ok()?.parse::<u64>().ok())
    else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    // Scope is bound to the authenticated ticket and cannot be switched by HTTP headers.
    let home = matches!(file, Transfer::HomeStream { .. });
    let probe = headers.get("x-probe").is_some();
    if headers.contains_key("x-video-height") || headers.contains_key("x-video-segment") {
        let (path, stream) = match file {
            Transfer::HomeStream { path } => (path, true),
            Transfer::Download { path, stream } => (path, stream),
            _ => return StatusCode::BAD_REQUEST.into_response(),
        };
        if probe || offset != 0 || !body.is_empty() {
            return StatusCode::BAD_REQUEST.into_response();
        }
        return video::segment(app, path, stream, home, &headers).await;
    }
    let video_hls = match &file {
        Transfer::Download { path, .. } | Transfer::HomeStream { path } => video::available(path).await,
        _ => false,
    };
    let result = tokio::task::spawn_blocking(move || -> io::Result<(Response, Option<(cap_std::fs::File, bool)>)> {
        match file {
            Transfer::Upload { path, id, total } => {
                let path = Path::new(&path);
                validate_path(path)?;
                let next = write_part(
                    &app.root,
                    path,
                    &id,
                    &total,
                    &offset,
                    if probe { None } else { Some(&body) },
                )?;
                Ok((Json(json!({"offset":next})).into_response(), None))
            }
            media => {
                use std::io::{Seek, SeekFrom};
                let (path, stream) = match media {
                    Transfer::HomeStream { path } => (path, true),
                    Transfer::Download { path, stream } => (path, stream),
                    Transfer::Upload { .. } => unreachable!(),
                };
                let path = Path::new(&path);
                validate_path(path)?;
                if !home && !app.root.symlink_metadata(path)?.is_file() {
                    return Err(io::Error::other("需要普通文件"));
                }
                let mkv = stream && video::is_mkv(path);
                let mut f = if home {
                    video::open(&app.home, path, true)?
                } else if mkv {
                    video::open(&app.root, path, stream)?
                } else {
                    app.root.open(path)?
                };
                let meta = f.metadata()?;
                let total = meta.len();
                if offset > total || !video::size_allowed(path, total, stream) {
                    return Err(io::Error::other("偏移或大小超限"));
                }
                let mut data = vec![
                    0;
                    if probe {
                        0
                    } else {
                        (total - offset).min(FILE_LIMIT as u64) as usize
                    }
                ];
                f.seek(SeekFrom::Start(offset))?;
                f.read_exact(&mut data)?;
                let mut response = (
                    [
                        ("x-total", total.to_string()),
                        ("x-version", format!("{:?}", meta.modified()?)),
                        ("cache-control", "no-store".into()),
                    ],
                    data,
                )
                    .into_response();
                if video_hls {
                    response
                        .headers_mut()
                        .insert("x-video-hls", header::HeaderValue::from_static("1"));
                }
                // Probe any supported video file, not just MKV HLS sources: the
                // native player also needs codec/HDR/audio headers from ffprobe.
                let probe_file = if probe && offset == 0 && video::is_video(path) {
                    f.rewind()?;
                    Some((f, video::is_mkv(path)))
                } else {
                    None
                };
                Ok((response, probe_file))
            }
        }
    })
    .await;
    match result {
        Ok(Ok((mut response, probe_file))) => {
            if let Some((file, mkv)) = probe_file {
                if let Some(info) = video::video_metadata(file, mkv, video_hls).await {
                    response.headers_mut().extend(info);
                } else if mkv {
                    response.headers_mut().remove("x-video-hls");
                }
            }
            response
        }
        Ok(Err(e)) => (StatusCode::CONFLICT, e.to_string()).into_response(),
        Err(_) => StatusCode::INTERNAL_SERVER_ERROR.into_response(),
    }
}

#[cfg(unix)]
pub(crate) fn execute(app: &App, root: &Dir, op: Operation) -> io::Result<Value> {
    let path = match &op {
        Operation::Browse { url } => {
            if url.len() > 4096 { return Err(io::Error::other("网址过长")); }
            static SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(4);
            let _slot = SLOTS.try_acquire().map_err(|_| io::Error::other("浏览请求较多，请稍后重试"))?;
            let output = Command::new("timeout").args(["25", "python3", "-I", "-c", include_str!("web_reader.py"), url]).output()?;
            if !output.status.success() {
                let reason = String::from_utf8_lossy(&output.stderr);
                return Err(io::Error::other(if reason.trim().is_empty() { "网页请求超时" } else { reason.trim() }.to_owned()));
            }
            return Ok(serde_json::from_slice(&output.stdout)?);
        }
        Operation::NginxCheck { reload } => {
            let checked = Command::new("nginx").arg("-t").output()?;
            let message = String::from_utf8_lossy(&checked.stderr).trim().to_owned();
            if !checked.status.success() { return Err(io::Error::other(message)); }
            if *reload {
                let applied = Command::new("systemctl").args(["reload", "nginx"]).output()?;
                if !applied.status.success() {
                    return Err(io::Error::other(String::from_utf8_lossy(&applied.stderr).trim().to_owned()));
                }
            }
            return Ok(json!({"message":message}));
        }
        Operation::ServerStatus => return dashboard::status(),
        Operation::Docker { action, id, path } => return dashboard::docker(root, action, id, path),
        Operation::Shell { command, cwd } => {
            return run_shell(&app.terminal_home, command, cwd.as_deref());
        }
        Operation::Complete { line, cwd } => {
            return run_complete(app, line, cwd.as_deref());
        }
        Operation::BrowserProxyTickets { .. } | Operation::BrowserProxy { .. } | Operation::Terminal | Operation::Transfer { .. } | Operation::Home { .. } => {
            return Err(io::Error::other("需要 Home 上下文"));
        }
        Operation::MacDesktop(_) | Operation::LinuxDesktop(_) => {
            return Err(io::Error::other("需要异步上下文"));
        }
        Operation::Admin { .. }
        | Operation::Cinema { .. }
        | Operation::External { .. }
        | Operation::HomePreview { .. }
        | Operation::Thumbnail { .. }
        | Operation::PlaygroundConfig
        | Operation::PlaygroundSaveConfig { .. }
        | Operation::PlaygroundModels { .. }
        | Operation::PlaygroundSessions
        | Operation::PlaygroundSession { .. }
        | Operation::PlaygroundSaveSession { .. }
        | Operation::PlaygroundDeleteSession { .. }
        | Operation::McpKeyStatus
        | Operation::McpKeySet { .. }
        | Operation::McpKeyReset { .. }
        | Operation::McpKeyExpiry { .. }
        | Operation::McpKeyDelete => {
            return Err(io::Error::other("需要异步上下文"));
        }
        Operation::Page { path, .. }
        | Operation::Mkdir { path }
        | Operation::Edit { path, .. }
        | Operation::Save { path, .. }
        | Operation::Delete { path, .. }
        | Operation::Rename { path, .. }
        | Operation::Move { path, .. }
        | Operation::Range { path, .. }
        | Operation::Part { path, .. }
        | Operation::List { path }
        | Operation::Read { path }
        | Operation::Upload { path, .. } => Path::new(path),
    };
    validate_path(path)?;
    match &op {
        Operation::Browse { .. } | Operation::NginxCheck { .. } | Operation::ServerStatus | Operation::Docker { .. } | Operation::Shell { .. }
        | Operation::Complete { .. }
        | Operation::BrowserProxyTickets { .. } | Operation::BrowserProxy { .. } | Operation::Terminal
        | Operation::Transfer { .. }
        | Operation::Home { .. }
        | Operation::Admin { .. }
        | Operation::Cinema { .. }
        | Operation::External { .. }
        | Operation::HomePreview { .. }
        | Operation::Thumbnail { .. }
        | Operation::PlaygroundConfig
        | Operation::PlaygroundSaveConfig { .. }
        | Operation::PlaygroundModels { .. }
        | Operation::PlaygroundSessions
        | Operation::PlaygroundSession { .. }
        | Operation::PlaygroundSaveSession { .. }
        | Operation::PlaygroundDeleteSession { .. }
        | Operation::McpKeyStatus
        | Operation::McpKeySet { .. }
        | Operation::McpKeyReset { .. }
        | Operation::McpKeyExpiry { .. }
        | Operation::McpKeyDelete
        | Operation::MacDesktop(_) | Operation::LinuxDesktop(_) => {
            unreachable!()
        }
        Operation::Range { offset, .. } => {
            use std::io::{Seek, SeekFrom};
            if !root.symlink_metadata(path)?.is_file() {
                return Err(io::Error::other("需要普通文件"));
            }
            let mut f = root.open(path)?;
            let meta = f.metadata()?;
            let total = meta.len();
            if total > MAX_TOTAL || *offset > total {
                return Err(io::Error::other("文件大小或偏移超限"));
            }
            f.seek(SeekFrom::Start(*offset))?;
            let mut bytes = vec![0; (total - offset).min(FILE_LIMIT as u64) as usize];
            f.read_exact(&mut bytes)?;
            Ok(
                json!({"data":STANDARD.encode(bytes),"total":total,"version":format!("{:?}",meta.modified()?)}),
            )
        }
        Operation::Part {
            id,
            total,
            offset,
            data,
            ..
        } => {
            let bytes = data
                .as_ref()
                .map(|v| STANDARD.decode(v))
                .transpose()
                .map_err(io::Error::other)?;
            let next = write_part(root, path, id, total, offset, bytes.as_deref())?;
            Ok(json!({"offset":next}))
        }
        Operation::Page { .. } | Operation::List { .. } => {
            const PAGE_SIZE: usize = 100;
            let mut names = std::collections::BTreeSet::new();
            let mut folders = std::collections::BTreeSet::new();
            let (paging, after, hide_hidden, preview) = match &op {
                Operation::Page {
                    after,
                    hide_hidden,
                    folder_preview,
                    ..
                } => (
                    true,
                    after.as_ref(),
                    *hide_hidden,
                    *folder_preview && after.is_none(),
                ),
                _ => (false, None, false, false),
            };
            // read_dir is unordered. Select a page plus one lookahead name
            // before stat and JSON encoding, so later pages pay those costs once.
            for item in root.read_dir(path)? {
                let item = item?;
                let name = item
                    .file_name()
                    .into_string()
                    .map_err(|_| io::Error::other("文件名不是 UTF-8"))?;
                if (hide_hidden && name.starts_with('.'))
                    || name.starts_with(".api-part-")
                    || name.starts_with(".api-ssh")
                    || after.is_some_and(|cursor| &name <= cursor)
                {
                    continue;
                }
                // Let the gallery navigate even when every folder sorts after
                // thousands of files. file_type does not follow symlinks.
                if preview && item.file_type().is_ok_and(|kind| kind.is_dir()) {
                    folders.insert(name.clone());
                    if folders.len() > PAGE_SIZE {
                        folders.pop_last();
                    }
                }
                if paging
                    && names.len() > PAGE_SIZE
                    && names.last().is_some_and(|last| last <= &name)
                {
                    continue;
                }
                names.insert(name);
                if paging && names.len() > PAGE_SIZE + 1 {
                    names.pop_last();
                }
                if !paging && names.len() > 4096 {
                    return Err(io::Error::other("请使用分页接口"));
                }
            }
            let more = paging && names.len() > PAGE_SIZE;
            if more {
                names.pop_last();
            }
            let next = more.then(|| names.last().unwrap().clone());
            let mut rows = Vec::with_capacity(names.len());
            for name in names {
                let m = root.symlink_metadata(path.join(&name))?;
                let modified = m
                    .modified()?
                    .into_std()
                    .duration_since(std::time::UNIX_EPOCH)
                    .ok();
                use cap_std::fs::PermissionsExt;
                let mode = m.permissions().mode();
                let permissions: String = "rwxrwxrwx"
                    .chars()
                    .enumerate()
                    .map(|(i, c)| if mode & (1 << (8 - i)) != 0 { c } else { '-' })
                    .collect();
                let mut entry = json!({
                    "name": name,
                    "kind": if m.is_dir() { "dir" } else if m.is_file() { "file" } else { "other" },
                    "bytes": m.is_file().then(|| m.len()),
                    "modified": modified.map(|d| d.as_secs()),
                    "permissions": permissions,
                });
                if m.is_file()
                    && let Some(ns) = modified.and_then(|d| u64::try_from(d.as_nanos()).ok())
                {
                    entry["modified_ns"] = json!(ns);
                }
                rows.push(entry);
            }
            if paging {
                let mut result = json!({"next": next});
                result["entries"] = Value::Array(rows);
                if preview {
                    result["folder_preview"] = json!(folders);
                }
                Ok(result)
            } else {
                Ok(Value::Array(rows))
            }
        }
        Operation::Mkdir { .. } => {
            root.create_dir(path)?;
            Ok(json!(true))
        }
        Operation::Delete { recursive, .. } => {
            if path.file_name().is_none() {
                return Err(io::Error::other("不能删除工作目录"));
            }
            if root.symlink_metadata(path)?.is_dir() {
                if *recursive {
                    root.remove_dir_all(path)?;
                } else {
                    root.remove_dir(path)?;
                }
            } else {
                root.remove_file(path)?;
            }
            Ok(json!(true))
        }
        Operation::Rename { name, .. } => {
            use std::ffi::OsStr;
            if name.is_empty()
                || name.trim() != name
                || name == "."
                || name == ".."
                || name.contains('/')
                || name.contains('\\')
                || name.starts_with(".api-part-")
                || name.starts_with(".api-ssh")
                || Path::new(name)
                    .components()
                    .any(|c| !matches!(c, Component::Normal(_)))
            {
                return Err(io::Error::other("新文件名无效"));
            }
            let source = path
                .file_name()
                .ok_or_else(|| io::Error::other("不能重命名工作目录"))?;
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let dir = root.open_dir(parent)?;
            if source == OsStr::new(name) {
                return Ok(json!(true));
            }
            if root.symlink_metadata(path)?.is_dir() {
                // 目录不能建硬链接：先确认没有同名项，再用重命名。
                if dir.symlink_metadata(OsStr::new(name)).is_ok() {
                    return Err(io::Error::other("同名项已存在"));
                }
                dir.rename(source, &dir, OsStr::new(name))?;
                return Ok(json!(true));
            }
            // hard_link is no-clobber, unlike rename which could replace an existing entry.
            dir.hard_link(source, &dir, OsStr::new(name))?;
            if let Err(error) = dir.remove_file(source) {
                let _ = dir.remove_file(OsStr::new(name));
                return Err(error);
            }
            Ok(json!(true))
        }
        Operation::Move { target, .. } => {
            validate_path(Path::new(target))?;
            let name = path
                .file_name()
                .ok_or_else(|| io::Error::other("不能移动工作目录"))?;
            if name.to_string_lossy().starts_with(".api-part-") {
                return Err(io::Error::other("不能移动临时文件"));
            }
            let destination = Path::new(target);
            if destination.starts_with(path) {
                return Err(io::Error::other("不能移动到自身或子目录"));
            }
            if !root.symlink_metadata(destination)?.is_dir() {
                return Err(io::Error::other("目标不是目录"));
            }
            let moved = destination.join(name);
            if moved == path {
                return Ok(json!(true));
            }
            let to = root.open_dir(destination)?;
            if root.symlink_metadata(&moved).is_ok() {
                return Err(io::Error::other("目标目录已有同名项"));
            }
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let from = root.open_dir(parent)?;
            if root.symlink_metadata(path)?.is_dir() {
                // 目录不能建硬链接：同名项已确认不存在，用重命名完成移动。
                root.rename(path, &root, &moved)?;
            } else {
                from.hard_link(name, &to, name)?;
                if let Err(error) = from.remove_file(name) {
                    let _ = to.remove_file(name);
                    return Err(error);
                }
            }
            Ok(json!(true))
        }
        Operation::Edit {
            original,
            text,
            append,
            ..
        } => {
            use sha2::Digest;
            static EDIT_LOCK: Mutex<()> = Mutex::new(());
            let _guard = EDIT_LOCK.lock().unwrap();
            let meta = root.symlink_metadata(path)?;
            if !meta.is_file() {
                return Err(io::Error::other("仅支持普通文件"));
            }
            let mut old = Vec::new();
            root.open(path)?
                .take(FILE_LIMIT as u64 + 1)
                .read_to_end(&mut old)?;
            if old.len() > FILE_LIMIT || hex::encode(Sha256::digest(&old)) != *original {
                return Err(io::Error::other("文件过大或已更改，请重新打开"));
            }
            if !append {
                old.clear();
            }
            old.extend_from_slice(text.as_bytes());
            if old.len() > FILE_LIMIT {
                return Err(io::Error::other("文本上限 4 MiB"));
            }
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let dir = root.open_dir(parent)?;
            let tmp = format!(".api-part-edit-{}", random_id());
            let mut f = dir.open_with(&tmp, OpenOptions::new().write(true).create_new(true))?;
            let result = (|| {
                f.set_permissions(meta.permissions())?;
                f.write_all(&old)?;
                f.sync_all()?;
                dir.rename(
                    &tmp,
                    &dir,
                    path.file_name()
                        .ok_or_else(|| io::Error::other("缺少文件名"))?,
                )
            })();
            if result.is_err() {
                let _ = dir.remove_file(&tmp);
            }
            result?;
            Ok(json!(true))
        }
        Operation::Save {
            original,
            data,
            create,
            ..
        } => {
            use sha2::Digest;
            use std::io::Write;
            static SAVE_LOCK: Mutex<()> = Mutex::new(());
            let _guard = SAVE_LOCK.lock().unwrap();
            let bytes = STANDARD.decode(data).map_err(io::Error::other)?;
            if bytes.len() > FILE_LIMIT {
                return Err(io::Error::other("文件超过 4 MiB"));
            }
            let existing = root.symlink_metadata(path).ok();
            match &existing {
                Some(meta) if !meta.is_file() => {
                    return Err(io::Error::other("仅支持普通文件"));
                }
                Some(_) => {
                    let mut old = Vec::new();
                    root.open(path)?
                        .take(FILE_LIMIT as u64 + 1)
                        .read_to_end(&mut old)?;
                    if old.len() > FILE_LIMIT || hex::encode(Sha256::digest(&old)) != *original {
                        return Err(io::Error::other("文件已更改，请重新打开"));
                    }
                }
                None if *create => {}
                None => return Err(io::Error::other("文件不存在")),
            }
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let dir = root.open_dir(parent)?;
            let tmp = format!(".api-part-save-{}", random_id());
            let mut f = dir.open_with(&tmp, OpenOptions::new().write(true).create_new(true))?;
            let result = (|| {
                if let Some(meta) = &existing {
                    f.set_permissions(meta.permissions())?;
                }
                f.write_all(&bytes)?;
                f.sync_all()?;
                dir.rename(
                    &tmp,
                    &dir,
                    path.file_name()
                        .ok_or_else(|| io::Error::other("缺少文件名"))?,
                )
            })();
            if result.is_err() {
                let _ = dir.remove_file(&tmp);
            }
            result?;
            Ok(json!({"bytes": bytes.len()}))
        }
        Operation::Read { .. } => {
            if !root.symlink_metadata(path)?.is_file() {
                return Err(io::Error::other("仅支持普通文件"));
            }
            let f = root.open(path)?;
            let mut bytes = Vec::new();
            f.take(FILE_LIMIT as u64 + 1).read_to_end(&mut bytes)?;
            if bytes.len() > FILE_LIMIT {
                return Err(io::Error::other("文件超过 4 MiB"));
            }
            Ok(json!({"data":STANDARD.encode(bytes)}))
        }
        Operation::Upload { data, .. } => {
            let bytes = STANDARD.decode(data).map_err(io::Error::other)?;
            if bytes.len() > FILE_LIMIT {
                return Err(io::Error::other("文件超过 4 MiB"));
            }
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let name = path
                .file_name()
                .ok_or_else(|| io::Error::other("缺少文件名"))?;
            let dir = root.open_dir(parent)?;
            let tmp = format!(".upload-{}", random_id());
            let mut file = dir.open_with(&tmp, OpenOptions::new().write(true).create_new(true))?;
            let result = file
                .write_all(&bytes)
                .and_then(|_| file.sync_all())
                .and_then(|_| dir.hard_link(&tmp, &dir, name));
            dir.remove_file(&tmp)?;
            result?;
            Ok(json!({"bytes":bytes.len()}))
        }
    }
}

#[cfg(unix)]
enum TermEvent {
    Data(Vec<u8>),
    Exit(Option<i32>),
}

#[cfg(unix)]
struct LiveGuard(Shared);

#[cfg(unix)]
impl Drop for LiveGuard {
    fn drop(&mut self) {
        let mut live = self.0.live_terminals.lock().unwrap();
        *live = live.saturating_sub(1);
    }
}

#[cfg(unix)]
fn open_terminal(app: &App) -> io::Result<Value> {
    let mut tickets = app.tickets.lock().unwrap();
    tickets.retain(|_, (_, created)| created.elapsed() < TERMINAL_GRACE);
    if tickets.len() >= TERMINAL_MAX_PENDING {
        return Err(io::Error::other("终端连接过多，请稍后重试"));
    }
    let mut salt = [0u8; 32];
    OsRng.fill_bytes(&mut salt);
    let id = random_id();
    tickets.insert(id.clone(), (salt, Instant::now()));
    Ok(json!({"session": id, "salt": hex::encode(salt)}))
}

#[cfg(unix)]
async fn terminal_handler(
    State(app): State<Shared>,
    Query(params): Query<HashMap<String, String>>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    if let Some(origin) = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok()) {
        let host = headers
            .get(header::HOST)
            .and_then(|v| v.to_str().ok())
            .unwrap_or_default();
        if origin != format!("http://{host}") && origin != format!("https://{host}") {
            return StatusCode::FORBIDDEN.into_response();
        }
    }
    let Some(id) = params.get("s") else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    let entry = app.tickets.lock().unwrap().remove(id);
    let Some((salt, created)) = entry else {
        return StatusCode::GONE.into_response();
    };
    if created.elapsed() >= TERMINAL_GRACE {
        return StatusCode::GONE.into_response();
    }
    {
        let mut live = app.live_terminals.lock().unwrap();
        if *live >= TERMINAL_MAX_LIVE {
            return StatusCode::TOO_MANY_REQUESTS.into_response();
        }
        *live += 1;
    }
    let live = LiveGuard(app.clone());
    ws.max_message_size(64 * 1024)
        .on_upgrade(move |socket| async move {
            let _live = live;
            run_terminal(app, socket, salt).await;
        })
}

#[cfg(unix)]
fn terminal_shell(configured: Option<&str>, bash_available: bool) -> String {
    configured
        .filter(|path| path.starts_with('/'))
        .map(str::to_owned)
        .unwrap_or_else(|| {
            // The default container shell is sh, which lacks readline completion.
            if bash_available {
                "/bin/bash".into()
            } else {
                "/bin/sh".into()
            }
        })
}

#[cfg(unix)]
async fn run_terminal(app: Shared, mut socket: WebSocket, salt: [u8; 32]) {
    let mut c2s = channel::Channel::new(&app.secret, &salt, b"api-ssh/v1/term/c2s");
    let mut s2c = channel::Channel::new(&app.secret, &salt, b"api-ssh/v1/term/s2c");

    // The first frame must be the encrypted hello; nothing happens before it.
    let hello = match tokio::time::timeout(Duration::from_secs(15), socket.recv()).await {
        Ok(Some(Ok(Message::Binary(frame)))) => c2s.open(&frame).ok(),
        _ => None,
    };
    let Some(hello) = hello.filter(|plain| plain.first() == Some(&0)) else {
        return;
    };
    let (cols, rows) = if hello.len() >= 5 {
        (
            u16::from_be_bytes([hello[1], hello[2]]),
            u16::from_be_bytes([hello[3], hello[4]]),
        )
    } else {
        (80, 24)
    };

    let shell = terminal_shell(
        env::var("SHELL").ok().as_deref(),
        Path::new("/bin/bash").is_file(),
    );
    let home = &app.terminal_home;
    let pty = match terminal::spawn(cols, rows, home, home, &shell) {
        Ok(pty) => pty,
        Err(error) => {
            let mut plain = vec![3u8];
            plain.extend_from_slice(format!("无法启动终端：{error}").as_bytes());
            let _ = socket.send(Message::Binary(s2c.seal(&plain).into())).await;
            return;
        }
    };

    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<TermEvent>();
    let master = pty.master;
    let reader_tx = tx.clone();
    thread::spawn(move || {
        // Owns and closes the master fd; the reader exits once the slave side closes.
        let mut buffer = [0u8; 16384];
        loop {
            let read = unsafe { nix::libc::read(master, buffer.as_mut_ptr().cast(), buffer.len()) };
            if read > 0 {
                if reader_tx
                    .send(TermEvent::Data(buffer[..read as usize].to_vec()))
                    .is_err()
                {
                    break;
                }
            } else if read == 0 {
                break;
            } else if io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                break;
            }
        }
        let _ = reader_tx.send(TermEvent::Exit(None));
        unsafe { nix::libc::close(master) };
    });
    let waiter_tx = tx.clone();
    let child = pty.pid;
    thread::spawn(move || {
        let code = match nix::sys::wait::waitpid(child, None) {
            Ok(nix::sys::wait::WaitStatus::Exited(_, code)) => Some(code),
            Ok(nix::sys::wait::WaitStatus::Signaled(_, signal, _)) => Some(128 + signal as i32),
            _ => None,
        };
        let _ = waiter_tx.send(TermEvent::Exit(code));
    });
    drop(tx);

    let mut exit_code = None;
    loop {
        tokio::select! {
            message = socket.recv() => {
                match message {
                    Some(Ok(Message::Binary(frame))) => match c2s.open(&frame) {
                        Ok(plain) => match plain.first().copied() {
                            Some(1) => {
                                let data = plain[1..].to_vec();
                                let fd = master;
                                let _ = tokio::time::timeout(
                                    Duration::from_secs(5),
                                    tokio::task::spawn_blocking(move || write_all(fd, &data)),
                                ).await;
                            }
                            Some(2) if plain.len() >= 5 => {
                                let cols = u16::from_be_bytes([plain[1], plain[2]]);
                                let rows = u16::from_be_bytes([plain[3], plain[4]]);
                                let _ = terminal::resize(master, cols, rows);
                            }
                            Some(3) => break,
                            _ => {}
                        },
                        Err(_) => break,
                    },
                    Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break,
                    Some(Ok(_)) => {}
                }
            }
            event = rx.recv() => {
                match event {
                    Some(TermEvent::Data(bytes)) => {
                        let mut plain = Vec::with_capacity(bytes.len() + 1);
                        plain.push(1);
                        plain.extend_from_slice(&bytes);
                        if socket.send(Message::Binary(s2c.seal(&plain).into())).await.is_err() {
                            break;
                        }
                    }
                    Some(TermEvent::Exit(code)) => {
                        exit_code = code;
                        let mut plain = vec![2u8];
                        plain.extend_from_slice(&code.unwrap_or(-1).to_be_bytes());
                        let _ = socket.send(Message::Binary(s2c.seal(&plain).into())).await;
                        break;
                    }
                    None => break,
                }
            }
        }
    }
    terminal::kill(pty.pid);
    if exit_code.is_none() {
        let _ = tokio::time::timeout(Duration::from_secs(2), async {
            while let Some(event) = rx.recv().await {
                if let TermEvent::Exit(_) = event {
                    break;
                }
            }
        })
        .await;
    }
    if let Some(path) = &pty.rcfile {
        let _ = std::fs::remove_file(path);
    }
    let _ = socket.send(Message::Close(None)).await;
}

#[cfg(unix)]
fn write_all(fd: i32, data: &[u8]) {
    let mut offset = 0;
    while offset < data.len() {
        let written =
            unsafe { nix::libc::write(fd, data[offset..].as_ptr().cast(), data.len() - offset) };
        if written <= 0 {
            if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                continue;
            }
            break;
        }
        offset += written as usize;
    }
}

#[cfg(unix)]
fn drain<R: Read + Send + 'static>(
    mut reader: R,
    limit: usize,
) -> std::sync::mpsc::Receiver<Vec<u8>> {
    let (sender, receiver) = std::sync::mpsc::channel();
    thread::spawn(move || {
        let mut sent = 0usize;
        let mut buffer = [0u8; 8192];
        loop {
            match reader.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if sent < limit {
                        let take = n.min(limit - sent);
                        sent += take;
                        if sender.send(buffer[..take].to_vec()).is_err() {
                            break;
                        }
                    }
                }
            }
        }
    });
    receiver
}

/// Collect streamed chunks, stopping once the reader thread ends or it goes idle.
#[cfg(unix)]
fn collect(receiver: std::sync::mpsc::Receiver<Vec<u8>>) -> Vec<u8> {
    let grace = Duration::from_millis(400);
    let mut kept = Vec::new();
    let mut deadline = Instant::now() + grace;
    loop {
        let wait = deadline.saturating_duration_since(Instant::now());
        match receiver.recv_timeout(wait.max(Duration::from_millis(1))) {
            Ok(chunk) => {
                kept.extend_from_slice(&chunk);
                deadline = Instant::now() + grace;
            }
            Err(_) => break,
        }
    }
    kept
}

/// Programs that need a real terminal; the single-command runner has none.
#[cfg(unix)]
fn interactive_program(command: &str) -> Option<String> {
    let first = command.split_whitespace().next()?;
    let name = Path::new(first).file_name()?.to_str()?;
    const BLOCK: &[&str] = &[
        "vim", "vi", "view", "vimdiff", "nvim", "nano", "pico", "emacs", "less", "more", "man",
        "htop", "watch", "tmux", "screen", "ssh", "sftp", "telnet", "ftp", "su", "sudo", "passwd",
    ];
    if BLOCK.contains(&name) {
        return Some(name.to_string());
    }
    if name == "top" && !command.split_whitespace().any(|part| part == "-b") {
        return Some(name.to_string());
    }
    None
}

/// Resolve the working directory a request asked for.
#[cfg(unix)]
fn resolve_dir(home: &Path, requested: Option<&str>) -> io::Result<PathBuf> {
    match requested {
        Some(raw) if !raw.trim().is_empty() => {
            let candidate = Path::new(raw);
            if !candidate.is_absolute() {
                return Err(io::Error::other("工作目录需要绝对路径"));
            }
            let canonical =
                fs::canonicalize(candidate).map_err(|_| io::Error::other("工作目录不存在"))?;
            if !canonical.is_dir() {
                return Err(io::Error::other("工作目录不是目录"));
            }
            Ok(canonical)
        }
        _ => Ok(home.to_path_buf()),
    }
}

/// Split a completion token into (directory to scan, display prefix, name prefix).
#[cfg(unix)]
fn path_parts(home: &Path, dir: &Path, token: &str) -> (PathBuf, String, String) {
    if let Some(rest) = token.strip_prefix("~/") {
        let cut = rest.rfind('/').map(|index| index + 1).unwrap_or(0);
        let (dir_rel, prefix) = rest.split_at(cut);
        (
            home.join(dir_rel),
            format!("~/{dir_rel}"),
            prefix.to_string(),
        )
    } else if token == "~" {
        (home.to_path_buf(), "~/".to_string(), String::new())
    } else if token.starts_with('/') {
        let cut = token.rfind('/').map(|index| index + 1).unwrap_or(1);
        (
            PathBuf::from(&token[..cut]),
            token[..cut].to_string(),
            token[cut..].to_string(),
        )
    } else if let Some(slash) = token.rfind('/') {
        let (dir_rel, prefix) = token.split_at(slash + 1);
        (dir.join(dir_rel), dir_rel.to_string(), prefix.to_string())
    } else {
        (dir.to_path_buf(), String::new(), token.to_string())
    }
}

/// Tab completion for the stateless command box: commands from PATH or file paths.
#[cfg(unix)]
fn run_complete(app: &App, line: &str, requested: Option<&str>) -> io::Result<Value> {
    let dir = resolve_dir(&app.terminal_home, requested)?;
    let token = line
        .rsplit(|c: char| c.is_whitespace())
        .next()
        .unwrap_or("")
        .to_string();
    let first = line.split_whitespace().next().unwrap_or("");
    let command_name = Path::new(first)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("");
    let directories_only = matches!(command_name, "cd" | "pushd" | "popd");
    // A word after the command is an argument, not a command name: complete paths.
    let token_start = line.len() - token.len();
    let is_argument = line[..token_start].chars().any(|c| c.is_whitespace());
    let mut matches: Vec<String> = Vec::new();
    if is_argument
        || token.is_empty()
        || token.contains('/')
        || token.starts_with('.')
        || token.starts_with('~')
    {
        let (base, shown, prefix) = path_parts(&app.terminal_home, &dir, &token);
        if let Ok(entries) = fs::read_dir(&base) {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().into_owned();
                if !name.starts_with(&prefix) {
                    continue;
                }
                if prefix.is_empty() && name.starts_with('.') {
                    continue;
                }
                let is_dir = entry
                    .path()
                    .metadata()
                    .map(|meta| meta.is_dir())
                    .unwrap_or(false);
                if directories_only && !is_dir {
                    continue;
                }
                let mut full = format!("{shown}{name}");
                if is_dir {
                    full.push('/');
                }
                matches.push(full);
            }
        }
    } else {
        let mut seen = std::collections::BTreeSet::new();
        const BUILTINS: &[&str] = &[
            "cd", "echo", "pwd", "export", "unset", "exit", "source", "type", "which", "history",
        ];
        for name in BUILTINS {
            if name.starts_with(&token) {
                seen.insert((*name).to_string());
            }
        }
        if let Ok(path) = env::var("PATH") {
            for directory in path.split(':').filter(|part| !part.is_empty()) {
                if let Ok(entries) = fs::read_dir(directory) {
                    for entry in entries.flatten() {
                        let name = entry.file_name().to_string_lossy().into_owned();
                        if name.starts_with(&token)
                            && entry
                                .file_type()
                                .map(|kind| kind.is_file() || kind.is_symlink())
                                .unwrap_or(false)
                        {
                            seen.insert(name);
                        }
                    }
                }
            }
        }
        matches.extend(seen);
    }
    matches.sort();
    matches.dedup();
    matches.truncate(200);
    Ok(json!({"token": token, "matches": matches}))
}

/// Run one non-interactive command through `sh -c`, capped in time and output.
///
/// The final `$PWD` is reported back over an extra pipe, so the web client can
/// pass it as `cwd` on the next command and `cd` behaves like a shell session.
#[cfg(unix)]
fn run_shell(home: &Path, command: &str, requested: Option<&str>) -> io::Result<Value> {
    run_shell_timeout(home, command, requested, SHELL_TIMEOUT)
}

/// Like [`run_shell`], but with an explicit timeout for other callers.
#[cfg(unix)]
pub(crate) fn run_shell_timeout(
    home: &Path,
    command: &str,
    requested: Option<&str>,
    limit: Duration,
) -> io::Result<Value> {
    use std::os::unix::process::CommandExt;
    if command.trim().is_empty() {
        return Err(io::Error::other("命令为空"));
    }
    if let Some(name) = interactive_program(command) {
        return Err(io::Error::other(format!(
            "{name} 是交互式程序，单次命令没有终端；请点「连接终端」在 PTY 中运行"
        )));
    }
    let dir = resolve_dir(home, requested)?;
    let mut fds = [0i32; 2];
    if unsafe { nix::libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let (read_fd, write_fd) = (fds[0], fds[1]);
    let script = format!(
        "{command}\n__api_ssh_status=$?; printf '%s' \"$PWD\" >&3 2>/dev/null; exit $__api_ssh_status"
    );
    let mut command = Command::new("/bin/sh");
    command
        .arg("-c")
        .arg(script)
        .current_dir(&dir)
        .env_clear()
        .env("PATH", "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        .env("HOME", home)
        .env("TERM", "dumb")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    unsafe {
        command.pre_exec(move || {
            if nix::libc::setsid() == -1 {
                return Err(io::Error::last_os_error());
            }
            if nix::libc::dup2(write_fd, 3) == -1 {
                return Err(io::Error::last_os_error());
            }
            if write_fd != 3 {
                nix::libc::close(write_fd);
            }
            Ok(())
        });
    }
    let mut child = command.spawn()?;
    unsafe { nix::libc::close(write_fd) };
    let stdout = drain(child.stdout.take().unwrap(), SHELL_OUTPUT_LIMIT);
    let stderr = drain(child.stderr.take().unwrap(), SHELL_OUTPUT_LIMIT);
    let start = Instant::now();
    let mut timed_out = false;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break Some(status);
        }
        if start.elapsed() >= limit {
            timed_out = true;
            terminal::kill(nix::unistd::Pid::from_raw(child.id() as i32));
            break child.wait().ok();
        }
        thread::sleep(Duration::from_millis(20));
    };
    let flags = unsafe { nix::libc::fcntl(read_fd, nix::libc::F_GETFL) };
    if flags != -1 {
        unsafe { nix::libc::fcntl(read_fd, nix::libc::F_SETFL, flags | nix::libc::O_NONBLOCK) };
    }
    let mut buffer = [0u8; 4096];
    let read = unsafe { nix::libc::read(read_fd, buffer.as_mut_ptr().cast(), buffer.len()) };
    unsafe { nix::libc::close(read_fd) };
    let reported = if read > 0 {
        String::from_utf8_lossy(&buffer[..read as usize]).to_string()
    } else {
        String::new()
    };
    // Background children may keep the pipes open; never wait on them forever.
    let out = collect(stdout);
    let err = collect(stderr);
    Ok(json!({
        "stdout": String::from_utf8_lossy(&out),
        "stderr": String::from_utf8_lossy(&err),
        "code": status.and_then(|status| status.code()),
        "timed_out": timed_out,
        "cwd": if reported.is_empty() { dir.display().to_string() } else { reported }
    }))
}

async fn security_headers(
    request: axum::extract::Request,
    next: axum::middleware::Next,
) -> Response {
    let mut response = next.run(request).await;
    let headers = response.headers_mut();
    headers.insert(
        header::HeaderName::from_static("x-content-type-options"),
        "nosniff".parse().unwrap(),
    );
    headers.insert(header::CACHE_CONTROL, "no-store".parse().unwrap());
    headers.insert(
        header::HeaderName::from_static("content-security-policy"),
        "default-src 'self'; img-src 'self' data:; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self' ws: wss:; object-src 'none'; frame-ancestors 'none'; base-uri 'none'"
            .parse()
            .unwrap(),
    );
    response
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    #[cfg(unix)]
    let secret = fs::read_to_string(env::var("KEY_FILE")?)?;
    #[cfg(windows)]
    let secret = windows_desktop::read_key()?;
    let secret: [u8; 32] = hex::decode(secret.trim())?
        .try_into()
        .map_err(|_| "需要 64 个十六进制字符")?;
    #[cfg(unix)]
    let app = unix_app(secret).await?;
    #[cfg(windows)]
    let app = Arc::new(App {
        secret,
        challenges: Mutex::default(),
    });
    let api = Router::new()
        .route("/health", get(async || "ok"))
        .route("/v1/challenge", post(challenge))
        .route("/v1/call", post(call))
        .route("/v1/browser-proxy", get(browser_proxy::connect));
    #[cfg(windows)]
    let api = api.route("/v1/windows-desktop", get(native_desktop::connect));
    #[cfg(target_os = "macos")]
    let api = api.route("/v1/mac-desktop", get(native_desktop::connect));
    #[cfg(target_os = "linux")]
    let api = api.route("/v1/linux-desktop", get(native_desktop::connect));
    #[cfg(unix)]
    let api = api
        .route("/v1/data", post(binary))
        .route("/history/v1/challenge", post(challenge))
        .route("/history/v1/call", post(call))
        .route("/v1/playground", post(playground::chat))
        .route("/v1/term", get(terminal_handler))
        .route("/mcp", post(mcp::endpoint).get(mcp::get_endpoint))
        .route(
            "/mcp/{key}",
            post(mcp::endpoint_with_key).get(mcp::get_endpoint),
        );
    let api = api
        .layer(DefaultBodyLimit::max(8 * 1024 * 1024))
        .layer(axum::middleware::from_fn(security_headers))
        .with_state(app);
    let address = env::var("LISTEN").unwrap_or_else(|_| "127.0.0.1:8010".into());
    let listener = tokio::net::TcpListener::bind(&address).await?;
    eprintln!("Client API listening on {}", listener.local_addr()?);
    axum::serve(listener, api).await?;
    Ok(())
}

#[cfg(unix)]
async fn unix_app(secret: [u8; 32]) -> Result<Shared, Box<dyn std::error::Error>> {
    let home_path = fs::canonicalize(
        env::var("BROWSE_HOME")
            .or_else(|_| env::var("HOME"))
            .or_else(|_| env::var("FILE_ROOT"))?,
    )?;
    // A container may expose the host filesystem in the browser while
    // interactive shells need the signed-in user's own home directory.
    let terminal_home = match env::var_os("TERMINAL_HOME") {
        Some(path) => {
            let path = PathBuf::from(path);
            if !path.is_absolute() || !path.is_dir() {
                return Err("TERMINAL_HOME 必须是存在的绝对目录路径".into());
            }
            fs::canonicalize(path)?
        }
        None => home_path.clone(),
    };
    let root_path = fs::canonicalize(env::var("FILE_ROOT")?)?;
    // Keep state next to the managed files so a read-only root filesystem and a
    // writable data mount work without extra configuration. An explicitly
    // configured database path keeps whatever permissions its directory has.
    let (db_path, private_state) = match env::var_os("PLAYGROUND_DB") {
        Some(path) => (PathBuf::from(path), false),
        None => (root_path.join(".api-ssh/playground.sqlite3"), true),
    };
    if let Some(parent) = db_path.parent() {
        fs::create_dir_all(parent)?;
        if private_state {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
        }
    }
    let db = sqlx::sqlite::SqlitePoolOptions::new()
        .max_connections(4)
        .connect_with(
            sqlx::sqlite::SqliteConnectOptions::new()
                .filename(&db_path)
                .create_if_missing(true)
                .journal_mode(sqlx::sqlite::SqliteJournalMode::Wal)
                .busy_timeout(Duration::from_secs(5)),
        )
        .await?;
    sqlx::query("CREATE TABLE IF NOT EXISTS transfer_history(rid TEXT PRIMARY KEY, record TEXT NOT NULL, updated INTEGER NOT NULL)").execute(&db).await?;
    authorization::initialize(&db).await?;
    cinema::initialize(&db).await?;
    external::initialize(&db).await?;
    playground::initialize(&db).await?;
    mcp::init(&db).await?;
    let app = Arc::new(App {
        db,
        transfers: Mutex::default(),
        home_label: home_path.display().to_string(),
        home_preview: env::var("HOME_PREVIEW").as_deref() == Ok("1"),
        home_path: home_path.clone(),
        terminal_home,
        workspace: root_path
            .strip_prefix(&home_path)
            .ok()
            .and_then(Path::to_str)
            .map(str::to_owned),
        home: Dir::open_ambient_dir(&home_path, cap_std::ambient_authority())?,
        secret,
        root: Dir::open_ambient_dir(env::var("FILE_ROOT")?, cap_std::ambient_authority())?,
        challenges: Mutex::default(),
        tickets: Mutex::default(),
        live_terminals: Mutex::default(),
    });
    Ok(app)
}

#[cfg(all(unix, test))]
#[test]
fn terminal_uses_configured_shell_and_falls_back_to_bash() {
    assert_eq!(terminal_shell(Some("/bin/zsh"), true), "/bin/zsh");
    assert_eq!(terminal_shell(Some("relative-shell"), true), "/bin/bash");
    assert_eq!(terminal_shell(None, true), "/bin/bash");
    assert_eq!(terminal_shell(None, false), "/bin/sh");
}

#[cfg(all(unix, test))]
fn directory_test_app() -> App {
    let home_path = env::temp_dir().join(format!("directory-pages-{}", random_id()));
    fs::create_dir(&home_path).unwrap();
    let root = Dir::open_ambient_dir(&home_path, cap_std::ambient_authority()).unwrap();
    App {
        db: sqlx::SqlitePool::connect_lazy("sqlite::memory:").unwrap(),
        secret: [0; 32],
        transfers: Mutex::default(),
        home: root.try_clone().unwrap(),
        terminal_home: home_path.clone(),
        home_path,
        workspace: None,
        home_label: String::new(),
        home_preview: false,
        challenges: Mutex::default(),
        tickets: Mutex::default(),
        live_terminals: Mutex::default(),
        root,
    }
}

#[cfg(all(unix, test))]
#[tokio::test]
async fn directory_pages_are_ordered_exclusive_and_match_list_metadata() {
    let app = directory_test_app();
    let root = &app.root;
    for i in (0..198).rev() {
        root.write(format!("photo-{i:03}.jpg"), b"abc").unwrap();
    }
    root.create_dir("album").unwrap();
    root.symlink("photo-000.jpg", "z-link").unwrap();
    for name in [".hidden.jpg", ".api-part-1", ".api-ssh"] {
        root.create(name).unwrap();
    }
    let page = |after: Option<&str>, hide_hidden| {
        execute(
            &app,
            root,
            Operation::Page {
                path: ".".into(),
                after: after.map(str::to_owned),
                hide_hidden,
                folder_preview: false,
            },
        )
        .unwrap()
    };

    let first = page(None, true);
    assert_eq!(first["next"], "photo-098.jpg");
    let last = page(first["next"].as_str(), true);
    assert!(last["next"].is_null());
    let mut rows = Vec::new();
    for batch in [&first, &last] {
        let entries = batch["entries"].as_array().unwrap();
        assert_eq!(entries.len(), 100);
        rows.extend_from_slice(entries);
    }
    assert_eq!(rows[0]["kind"], "dir");
    for (i, row) in rows[1..199].iter().enumerate() {
        assert_eq!(row["name"], format!("photo-{i:03}.jpg"));
        assert_eq!(row["kind"], "file");
        assert_eq!(row["bytes"], 3);
        assert!(row["modified_ns"].is_u64());
        assert_eq!(row["permissions"].as_str().unwrap().len(), 9);
    }
    assert_eq!(rows[199]["kind"], "other");
    assert_eq!(
        page(Some("z-link"), true),
        json!({"entries": [], "next": null})
    );
    assert_eq!(page(None, false)["entries"][0]["name"], ".hidden.jpg");
    let all = execute(&app, root, Operation::List { path: ".".into() }).unwrap();
    assert_eq!(all[0]["name"], ".hidden.jpg");
    assert_eq!(all.as_array().unwrap()[1..], rows);
    app.root.remove_open_dir_all().unwrap();
}

#[cfg(all(unix, test))]
#[tokio::test]
async fn first_page_previews_later_folders_without_changing_the_file_cursor() {
    let app = directory_test_app();
    let root = &app.root;
    for i in 0..201 {
        root.create(format!("photo-{i:03}.jpg")).unwrap();
    }
    for i in (0..105).rev() {
        root.create_dir(format!("z-album-{i:03}")).unwrap();
    }
    root.symlink("z-album-000", "alias").unwrap();
    for name in [".hidden", ".api-part-1", ".api-ssh"] {
        root.create_dir(name).unwrap();
    }
    let page = |request| execute(&app, root, serde_json::from_value(request).unwrap()).unwrap();
    let mut request = json!({"op": "page", "path": ".", "hide_hidden": true});
    let normal = page(request.clone());
    assert!(normal.get("folder_preview").is_none());
    request["folder_preview"] = json!(true);
    let first = page(request.clone());
    assert_eq!(first["entries"], normal["entries"]);
    assert_eq!(first["next"], normal["next"]);
    let expected: Vec<_> = (0..100).map(|i| format!("z-album-{i:03}")).collect();
    assert_eq!(first["folder_preview"], json!(expected));
    request["after"] = first["next"].clone();
    assert!(page(request.clone()).get("folder_preview").is_none());
    request["after"] = Value::Null;
    request["hide_hidden"] = json!(false);
    assert_eq!(page(request)["folder_preview"][0], ".hidden");
    app.root.remove_open_dir_all().unwrap();
}
