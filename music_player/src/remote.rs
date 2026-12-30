//! 星巡文件接口。通过 page、range 读取曲目和配套文件，上传只新建文件。
mod transfer;
use crate::{
    lyrics,
    media::{self, EXTENSIONS, Track},
};
use aes_gcm::{Aes256Gcm, KeyInit, aead::Aead};
use base64::{Engine, engine::general_purpose::STANDARD};
use hkdf::Hkdf;
use rand::{RngCore, rngs::OsRng};
use reqwest::{Url, blocking, redirect::Policy};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use sha2::Sha256;
use std::{
    io::{Read, Write},
    ops::ControlFlow::{self, Break, Continue},
    time::Duration,
};
use tempfile::NamedTempFile;

const CHUNK_SIZE: u64 = 4 * 1024 * 1024;
const MAX_TOTAL: u64 = 10 * 1024 * 1024 * 1024;
const INVALID: &str = "星巡服务端响应格式无效";
const CANCELLED: &str = "已取消";

#[derive(Clone)]
pub struct Client {
    url: String,
    secret: [u8; 32],
    http: blocking::Client,
    allow_invalid_certificate: bool,
}

#[derive(Default, Serialize)]
pub struct Listing {
    pub folders: Vec<String>,
    pub songs: Vec<String>,
}

#[derive(Serialize, Deserialize)]
struct Envelope {
    challenge: String,
    iv: String,
    data: String,
}

#[derive(Deserialize)]
struct Page {
    entries: Vec<Entry>,
    next: Option<String>,
}

#[derive(Deserialize)]
struct Entry {
    name: String,
    kind: String,
    bytes: Option<u64>,
}

impl Entry {
    fn is_file_within(&self, max: u64) -> bool {
        self.kind == "file" && self.bytes.is_some_and(|n| (1..=max).contains(&n))
    }

    fn is_audio(&self) -> bool {
        self.is_file_within(MAX_TOTAL) && extension(&self.name).is_some()
    }

    fn is_lyric(&self) -> bool {
        self.is_file_within(lyrics::MAX_BYTES as u64) && lyrics::lrc_stem(&self.name).is_some()
    }

    fn is_cover(&self) -> bool {
        self.is_file_within(media::MAX_COVER_BYTES) && media::is_cover_name(&self.name)
    }
}

#[derive(Deserialize)]
struct Chunk {
    data: String,
    total: u64,
    version: String,
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && !name.starts_with('.')
        && !name.contains(['/', '\\', '\0'])
        && !matches!(name.as_bytes(), [b'a'..=b'z' | b'A'..=b'Z', b':', ..])
}

fn extension(path: &str) -> Option<&str> {
    let (_, ext) = path.rsplit_once('.')?;
    EXTENSIONS
        .iter()
        .any(|allowed| ext.eq_ignore_ascii_case(allowed))
        .then_some(ext)
}

fn audio_extension(path: &str) -> Result<&str, String> {
    if !path.split('/').all(valid_name) {
        return Err("远程曲目路径无效".into());
    }
    extension(path).ok_or_else(|| "不支持该远程音频格式".into())
}

fn track_dir(track: &Track) -> Result<&str, String> {
    let path = track.path.to_str().ok_or("远程曲目路径无效")?;
    audio_extension(path)?;
    Ok(path.rsplit_once('/').map_or("", |(dir, _)| dir))
}

fn join(dir: &str, name: &str) -> String {
    if dir.is_empty() {
        name.to_owned()
    } else {
        format!("{dir}/{name}")
    }
}

fn post<T: DeserializeOwned>(request: blocking::RequestBuilder, limit: u64) -> Result<T, String> {
    let response = request.send().map_err(|e| {
        if e.is_timeout() {
            "连接星巡服务端超时"
        } else {
            "无法连接星巡服务端，请检查地址、网络和证书"
        }
    })?;
    let status = response.status();
    if !status.is_success() {
        return Err(match status.as_u16() {
            401 => "星巡认证失败，请检查连接密钥".into(),
            404 => "未找到星巡文件接口，请检查服务器地址".into(),
            _ => format!("星巡请求失败（HTTP {}）", status.as_u16()),
        });
    }
    let mut bytes = Vec::new();
    response
        .take(limit + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "读取星巡响应失败")?;
    if bytes.len() as u64 > limit {
        return Err("星巡响应过大".into());
    }
    serde_json::from_slice(&bytes).map_err(|_| INVALID.into())
}

impl Client {
    pub fn new(url: &str, key: &str) -> Result<Self, String> {
        Self::with_certificate_policy(url, key, false)
    }

    pub fn with_certificate_policy(
        url: &str,
        key: &str,
        allow_invalid_certificate: bool,
    ) -> Result<Self, String> {
        let url = url.trim();
        let invalid = "请输入完整的 HTTP 或 HTTPS 服务器地址，不含凭据、查询参数或片段";
        let authority = url
            .split_once("://")
            .and_then(|(_, tail)| tail.split('/').next())
            .ok_or(invalid)?;
        let parsed = Url::parse(url).map_err(|_| invalid)?;
        if !matches!(parsed.scheme(), "http" | "https")
            || !parsed.has_host()
            || authority.is_empty()
            || authority.contains('@')
            || url.contains('\\')
            || url.chars().any(char::is_control)
            || !parsed.username().is_empty()
            || parsed.password().is_some()
            || parsed.query().is_some()
            || parsed.fragment().is_some()
        {
            return Err(invalid.into());
        }
        let mut secret = [0; 32];
        hex::decode_to_slice(key.trim(), &mut secret)
            .map_err(|_| "连接密钥必须是 64 位十六进制字符")?;
        // 例外仅限当前 AIOps 地址。请求始终使用固定根地址，不跟随重定向。
        let allow_invalid_certificate = allow_invalid_certificate && parsed.scheme() == "https";
        let http = blocking::Client::builder()
            .redirect(Policy::none())
            .danger_accept_invalid_certs(allow_invalid_certificate)
            .connect_timeout(Duration::from_secs(12))
            .timeout(Duration::from_secs(60))
            .build()
            .map_err(|_| "无法初始化星巡网络连接")?;
        Ok(Self {
            url: parsed.as_str().trim_end_matches('/').into(),
            secret,
            http,
            allow_invalid_certificate,
        })
    }

    pub fn url(&self) -> &str {
        &self.url
    }

    pub fn allows_invalid_certificate(&self) -> bool {
        self.allow_invalid_certificate
    }

    fn call<T: DeserializeOwned>(
        &self,
        operation: Value,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<T, String> {
        #[derive(Deserialize)]
        struct Challenge {
            challenge: String,
        }
        #[derive(Deserialize)]
        struct Reply<T> {
            ok: Option<T>,
            error: Option<String>,
        }

        let Challenge { challenge } =
            post(self.http.post(format!("{}/v1/challenge", self.url)), 4096)?;
        if challenge.is_empty() {
            return Err(INVALID.into());
        }
        let hkdf = Hkdf::<Sha256>::new(Some(challenge.as_bytes()), &self.secret);
        let cipher = |direction: &[u8]| {
            let mut key = [0; 32];
            hkdf.expand(direction, &mut key)
                .expect("32-byte HKDF output");
            Aes256Gcm::new((&key).into())
        };
        let mut iv = [0; 12];
        OsRng
            .try_fill_bytes(&mut iv)
            .map_err(|_| "无法生成请求随机数")?;
        let data = cipher(b"api-ssh/v1/request")
            .encrypt((&iv).into(), operation.to_string().as_bytes())
            .map_err(|_| "星巡请求加密失败")?;
        let request = Envelope {
            challenge,
            iv: STANDARD.encode(iv),
            data: STANDARD.encode(data),
        };
        // 获取挑战期间可能已切歌，在实际提交文件操作前再检查一次。
        if cancelled() {
            return Err(CANCELLED.into());
        }
        // range 的 4 MiB 文件块在业务层和信封层各经过一次 Base64 编码。
        let reply: Envelope = post(
            self.http
                .post(format!("{}/v1/call", self.url))
                .json(&request),
            CHUNK_SIZE * 2,
        )?;
        if reply.challenge != request.challenge {
            return Err("星巡响应的认证挑战不匹配".into());
        }
        let iv: [u8; 12] = STANDARD
            .decode(reply.iv)
            .map_err(|_| INVALID)?
            .try_into()
            .map_err(|_| INVALID)?;
        let data = STANDARD.decode(reply.data).map_err(|_| INVALID)?;
        let plain = cipher(b"api-ssh/v1/response")
            .decrypt((&iv).into(), data.as_slice())
            .map_err(|_| "星巡响应认证失败")?;
        let reply: Reply<T> = serde_json::from_slice(&plain).map_err(|_| INVALID)?;
        if let Some(error) = reply.error {
            return Err(format!("星巡文件请求失败：{error}"));
        }
        reply.ok.ok_or_else(|| INVALID.into())
    }

    fn visit_dir(
        &self,
        dir: &str,
        cancelled: &dyn Fn() -> bool,
        mut visit: impl FnMut(Entry) -> ControlFlow<()>,
    ) -> Result<(), String> {
        if !dir.is_empty() && !dir.split('/').all(valid_name) {
            return Err("请选择服务器工作目录内的文件夹".into());
        }
        let mut after = None;
        loop {
            if cancelled() {
                return Err(CANCELLED.into());
            }
            let page: Page = self.call(
                json!({
                    "op": "page", "path": if dir.is_empty() { "." } else { dir },
                    "hide_hidden": true, "after": after
                }),
                cancelled,
            )?;
            if cancelled() {
                return Err(CANCELLED.into());
            }
            if page.next.is_some()
                && (page.next <= after
                    || page.entries.last().map(|e| &e.name) != page.next.as_ref())
            {
                return Err("星巡目录分页游标无效".into());
            }
            for entry in page.entries {
                if valid_name(&entry.name) && visit(entry).is_break() {
                    return Ok(());
                }
            }
            after = page.next;
            if after.is_none() {
                return Ok(());
            }
        }
    }

    pub fn list(
        &self,
        dir: &str,
        recursive: bool,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Listing, String> {
        let mut result = Listing::default();
        let mut pending = vec![dir.to_owned()];
        while let Some(dir) = pending.pop() {
            self.visit_dir(&dir, cancelled, |entry| {
                if entry.kind == "dir" {
                    let path = join(&dir, &entry.name);
                    if recursive {
                        pending.push(path.clone());
                    }
                    result.folders.push(path);
                } else if entry.is_audio() {
                    result.songs.push(join(&dir, &entry.name));
                }
                Continue(())
            })?;
        }
        result.folders.sort_unstable();
        result.songs.sort_unstable();
        Ok(result)
    }

    /// 只在曲目所在目录中匹配，选定文件后再读取内容。
    pub fn lyrics(
        &self,
        track: &Track,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Vec<lyrics::Line>, String> {
        self.lyrics_except(track, None, cancelled)
    }

    pub fn lyrics_except(
        &self,
        track: &Track,
        exported: Option<&[u8]>,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Vec<lyrics::Line>, String> {
        let dir = track_dir(track)?;
        let exact = track.path.with_extension("lrc");
        let mut candidates = Vec::new();
        self.visit_dir(dir, cancelled, |entry| {
            if entry.is_lyric() {
                let matched = exact
                    .file_name()
                    .is_some_and(|name| name == entry.name.as_str());
                candidates.push(entry.name);
                if matched && exported.is_none() {
                    return Break(());
                }
            }
            Continue(())
        })?;
        while let Some(name) = lyrics::best_sidecar(track, candidates.iter().map(String::as_str)) {
            let bytes =
                self.sidecar_bytes(&join(dir, name), lyrics::MAX_BYTES as u64, cancelled)?;
            if exported != Some(&bytes) || exact.file_name().is_none_or(|f| f != name) {
                return Ok(lyrics::decode(&bytes));
            }
            candidates.retain(|n| exact.file_name().is_none_or(|f| f != n.as_str()));
        }
        Ok(vec![])
    }

    /// 只按音频文件名生成路径。已有任何可匹配的歌词条目时跳过，包括空文件和目录。
    pub fn save_lrc(
        &self,
        track: &Track,
        lrc: &[u8],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<bool, String> {
        let dir = track_dir(track)?;
        let audio = track.path.file_name().ok_or("远程曲目路径无效")?;
        let target = track.path.with_extension("lrc");
        let name = target
            .file_name()
            .and_then(|n| n.to_str())
            .filter(|n| lyrics::lrc_stem(n).is_some())
            .ok_or("远程歌词文件名无效")?;
        if lrc.is_empty()
            || lrc.len() > lyrics::MAX_BYTES
            || lrc.contains(&0)
            || std::str::from_utf8(lrc).is_err()
        {
            return Err("歌词内容无效或超过 1 MiB".into());
        }
        let available = || {
            let mut found_audio = false;
            let mut existing = false;
            self.visit_dir(dir, cancelled, |entry| {
                if audio == entry.name.as_str() {
                    found_audio = entry.is_audio();
                }
                // 逐个匹配，避免同优先级的多个候选被视为无匹配。
                if lyrics::matches_sidecar(track, &entry.name) {
                    existing = true;
                    return Break(());
                }
                Continue(())
            })?;
            if !existing && !found_audio {
                return Err("远程曲目已不存在或不可用".to_string());
            }
            Ok(!existing)
        };
        if !available()? {
            return Ok(false);
        }
        if cancelled() {
            return Err(CANCELLED.into());
        }
        // 服务端 upload 用硬链接原子发布，目录检查后若有人抢先创建也不会覆盖。
        let upload = json!({"op":"upload", "path": join(dir, name), "data": STANDARD.encode(lrc)});
        match self.call::<Value>(upload, cancelled) {
            Ok(reply) if reply["bytes"].as_u64() == Some(lrc.len() as u64) => Ok(true),
            Ok(_) => Err(INVALID.into()),
            // 老版本仅返回系统错误文本，复查目录区分同名冲突，绝不重试写入。
            Err(_) if available() == Ok(false) => Ok(false),
            Err(error) => Err(error),
        }
    }

    pub fn cover(
        &self,
        track: &Track,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Option<String>, String> {
        let dir = track_dir(track)?;
        let mut candidates = Vec::new();
        let mut audio_count = 0;
        self.visit_dir(dir, cancelled, |entry| {
            if entry.is_audio() {
                audio_count += 1;
            } else if entry.is_cover() {
                candidates.push(entry.name);
            }
            Continue(())
        })?;
        let allow_generic = media::allow_generic_cover(track, audio_count);
        // 先选再下载。首选封面损坏或已被移走时，继续尝试同目录的下一级候选。
        let mut last_error = None;
        for name in media::ranked_covers(track, candidates, allow_generic) {
            let path = join(dir, &name);
            match self.sidecar_bytes(&path, media::MAX_COVER_BYTES, cancelled) {
                Ok(bytes) => {
                    if let Some(image) = media::thumbnail(&bytes) {
                        return Ok(Some(image));
                    }
                }
                Err(error) if error == CANCELLED => return Err(error),
                Err(error) => last_error = Some(error),
            }
        }
        last_error.map_or(Ok(None), Err)
    }

    fn sidecar_bytes(
        &self,
        path: &str,
        limit: u64,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Vec<u8>, String> {
        let mut bytes = Vec::new();
        let mut expected = None;
        loop {
            if cancelled() {
                return Err(CANCELLED.into());
            }
            let offset = bytes.len() as u64;
            let chunk: Chunk = self.call(
                json!({"op": "range", "path": path, "offset": offset}),
                cancelled,
            )?;
            if cancelled() {
                return Err(CANCELLED.into());
            }
            // 目录读取后文件有可能变化，逐块复核大小、版本和分块长度。
            let total = chunk.total;
            if total == 0 || total > limit {
                return Ok(vec![]);
            }
            bytes.extend(chunk.decode(offset, &mut expected)?);
            if bytes.len() as u64 == total {
                return Ok(bytes);
            }
        }
    }

    pub fn download_in(
        &self,
        path: &str,
        dir: &std::path::Path,
        progress: &dyn Fn(u64, u64) -> bool,
    ) -> Result<NamedTempFile, String> {
        let ext = audio_extension(path)?;
        let mut file = tempfile::Builder::new()
            .suffix(&format!(".{ext}"))
            .tempfile_in(dir)
            .map_err(|_| "无法创建音频临时文件")?;
        let mut offset = 0;
        let mut expected = None;
        loop {
            let chunk: Chunk = self.call(
                json!({"op": "range", "path": path, "offset": offset}),
                &|| false,
            )?;
            let total = chunk.total;
            let bytes = chunk.decode(offset, &mut expected)?;
            file.write_all(&bytes)
                .map_err(|_| "无法写入音频临时文件，请检查剩余空间")?;
            offset += bytes.len() as u64;
            if !progress(offset, total) {
                return Err(CANCELLED.into());
            }
            if offset == total {
                return Ok(file);
            }
        }
    }
}

impl Chunk {
    fn decode(self, offset: u64, expected: &mut Option<(u64, String)>) -> Result<Vec<u8>, String> {
        if self.version.is_empty() || self.total > MAX_TOTAL || offset >= self.total {
            return Err("远程文件为空或大小无效".into());
        }
        let identity = (self.total, self.version);
        if expected.as_ref().is_some_and(|first| first != &identity) {
            return Err("下载期间远程文件已更改，请重试".into());
        }
        *expected = Some(identity);
        let bytes = STANDARD.decode(self.data).map_err(|_| INVALID)?;
        if bytes.len() as u64 != (self.total - offset).min(CHUNK_SIZE) {
            return Err("远程文件分块长度不匹配".into());
        }
        Ok(bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn server_address_and_key() {
        let key = "af".repeat(32);
        assert_eq!(
            Client::new(" HTTPS://Example.COM:443/api/// ", &key)
                .unwrap()
                .url(),
            "https://example.com/api"
        );
        for url in [
            "ftp://localhost",
            "http://u:p@host",
            "https://@host",
            "https://host?a",
            "https://host/#b",
        ] {
            assert!(Client::new(url, &key).is_err());
        }
        assert!(Client::new("http://localhost", "bad").is_err());
    }

    #[test]
    fn certificate_exception_is_explicit_and_scoped_to_one_https_client() {
        let key = "af".repeat(32);
        let url = "https://localhost:8443/api";
        let client = Client::with_certificate_policy(url, &key, true).unwrap();
        assert!(client.clone().allows_invalid_certificate());
        assert!(!Client::new(url, &key).unwrap().allows_invalid_certificate());
        assert!(
            !Client::with_certificate_policy("http://localhost", &key, true)
                .unwrap()
                .allows_invalid_certificate()
        );
        assert!(Client::with_certificate_policy(url, "bad", true).is_err());
        assert!(Client::with_certificate_policy("https://user@host", &key, true).is_err());
    }

    #[test]
    fn only_relative_visible_audio_paths() {
        for name in ["", ".", "..", ".secret", "a/b", "a\\b", "c:", "a\0b"] {
            assert!(!valid_name(name));
        }
        assert!(valid_name("专辑 - 01.mp3"));
        assert_eq!(extension("目录/测试.FLAC"), Some("FLAC"));
        assert_eq!(extension("目录.mp3/测试"), None);
        assert_eq!(extension("测试.mp3.zip"), None);
        for path in [
            "../测试.wav",
            "目录/../测试.wav",
            "/测试.wav",
            "a//b.wav",
            "其他.lrc",
        ] {
            assert!(audio_extension(path).is_err());
        }
    }

    #[test]
    fn count_only_playable_audio_entries_for_covers() {
        let mut entry = Entry {
            name: "曲目.WAV".into(),
            kind: "file".into(),
            bytes: Some(MAX_TOTAL),
        };
        assert!(entry.is_audio());
        for size in [None, Some(0), Some(MAX_TOTAL + 1)] {
            entry.bytes = size;
            assert!(!entry.is_audio());
        }
        entry.bytes = Some(1024);
        entry.kind = "dir".into();
        assert!(!entry.is_audio());
        entry.kind = "file".into();
        entry.name = "曲目.lrc".into();
        assert!(!entry.is_audio());
    }

    #[test]
    fn lyrics_only_consider_small_regular_lrc_files() {
        let mut entry = Entry {
            name: "测试.LrC".into(),
            kind: "file".into(),
            bytes: Some(lyrics::MAX_BYTES as u64),
        };
        assert!(entry.is_lyric());
        for size in [None, Some(0), Some(lyrics::MAX_BYTES as u64 + 1)] {
            entry.bytes = size;
            assert!(!entry.is_lyric());
        }
        entry.bytes = Some(8);
        entry.kind = "other".into();
        assert!(!entry.is_lyric());
        entry.kind = "file".into();
        entry.name = "测试.lrc.bak".into();
        assert!(!entry.is_lyric());
    }

    #[test]
    fn covers_only_consider_regular_images_within_the_limit() {
        let mut entry = Entry {
            name: "Cover.JPG".into(),
            kind: "file".into(),
            bytes: Some(media::MAX_COVER_BYTES),
        };
        assert!(entry.is_cover());
        for size in [None, Some(0), Some(media::MAX_COVER_BYTES + 1)] {
            entry.bytes = size;
            assert!(!entry.is_cover());
        }
        entry.bytes = Some(1);
        entry.kind = "other".into();
        assert!(!entry.is_cover());
        entry.kind = "file".into();
        entry.name = "Cover.jpg.bak".into();
        assert!(!entry.is_cover());
    }

    #[test]
    fn checks_chunk_identity_and_exact_length() {
        let chunk = |total, version: &str| Chunk {
            total,
            version: version.into(),
            data: STANDARD.encode([0; 3]),
        };
        let mut expected = None;
        assert_eq!(chunk(3, "a").decode(0, &mut expected).unwrap(), [0; 3]);
        assert!(chunk(3, "b").decode(0, &mut expected).is_err());
        assert!(chunk(4, "a").decode(1, &mut expected).is_err());
        assert!(chunk(3, "a").decode(1, &mut expected).is_err());
        assert!(chunk(0, "a").decode(0, &mut None).is_err());
    }
}
