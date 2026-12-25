//! 星巡文件接口。仅通过 page、range 访问 FILE_ROOT 中的音乐。
use crate::media::EXTENSIONS;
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
    time::Duration,
};
use tempfile::NamedTempFile;

const CHUNK_SIZE: u64 = 4 * 1024 * 1024;
const MAX_TOTAL: u64 = 10 * 1024 * 1024 * 1024;
const INVALID: &str = "星巡服务端响应格式无效";

#[derive(Clone)]
pub struct Client {
    url: String,
    secret: [u8; 32],
    http: blocking::Client,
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
        let http = blocking::Client::builder()
            .redirect(Policy::none())
            .connect_timeout(Duration::from_secs(12))
            .timeout(Duration::from_secs(60))
            .build()
            .map_err(|_| "无法初始化星巡网络连接")?;
        Ok(Self {
            url: parsed.as_str().trim_end_matches('/').into(),
            secret,
            http,
        })
    }

    pub fn url(&self) -> &str {
        &self.url
    }

    fn call<T: DeserializeOwned>(&self, operation: Value) -> Result<T, String> {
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
            return Err(format!("星巡文件读取失败：{error}"));
        }
        reply.ok.ok_or_else(|| INVALID.into())
    }

    pub fn list(
        &self,
        dir: &str,
        recursive: bool,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Listing, String> {
        if !dir.is_empty() && !dir.split('/').all(valid_name) {
            return Err("请选择服务器工作目录内的文件夹".into());
        }
        let mut result = Listing::default();
        let mut pending = vec![dir.to_owned()];
        while let Some(dir) = pending.pop() {
            let mut after = None;
            loop {
                if cancelled() {
                    return Err("已取消".into());
                }
                let page: Page = self.call(json!({
                    "op": "page", "path": if dir.is_empty() { "." } else { &dir },
                    "hide_hidden": true, "after": after
                }))?;
                if cancelled() {
                    return Err("已取消".into());
                }
                if page.next.is_some()
                    && (page.next <= after
                        || page.entries.last().map(|e| &e.name) != page.next.as_ref())
                {
                    return Err("星巡目录分页游标无效".into());
                }
                for Entry { name, kind, bytes } in page.entries {
                    if !valid_name(&name) {
                        continue;
                    }
                    let path = if dir.is_empty() {
                        name
                    } else {
                        format!("{dir}/{name}")
                    };
                    match kind.as_str() {
                        "dir" => {
                            if recursive {
                                pending.push(path.clone());
                            }
                            result.folders.push(path);
                        }
                        "file" if bytes.is_some_and(|n| n > 0) && extension(&path).is_some() => {
                            result.songs.push(path)
                        }
                        _ => {}
                    }
                }
                after = page.next;
                if after.is_none() {
                    break;
                }
            }
        }
        result.folders.sort_unstable();
        result.songs.sort_unstable();
        Ok(result)
    }

    pub fn download_in(
        &self,
        path: &str,
        dir: &std::path::Path,
        progress: &dyn Fn(u64, u64) -> bool,
    ) -> Result<NamedTempFile, String> {
        if !path.split('/').all(valid_name) {
            return Err("远程曲目路径无效".into());
        }
        let ext = extension(path).ok_or("不支持该远程音频格式")?;
        let mut file = tempfile::Builder::new()
            .suffix(&format!(".{ext}"))
            .tempfile_in(dir)
            .map_err(|_| "无法创建音频临时文件")?;
        let mut offset = 0;
        let mut expected = None;
        loop {
            let chunk: Chunk = self.call(json!({"op": "range", "path": path, "offset": offset}))?;
            let total = chunk.total;
            let bytes = chunk.decode(offset, &mut expected)?;
            file.write_all(&bytes)
                .map_err(|_| "无法写入音频临时文件，请检查剩余空间")?;
            offset += bytes.len() as u64;
            if !progress(offset, total) {
                return Err("已取消".into());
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
            return Err("远程音频为空或文件大小无效".into());
        }
        let identity = (self.total, self.version);
        if expected.as_ref().is_some_and(|first| first != &identity) {
            return Err("下载期间远程音频已更改，请重新播放".into());
        }
        *expected = Some(identity);
        let bytes = STANDARD.decode(self.data).map_err(|_| INVALID)?;
        if bytes.len() as u64 != (self.total - offset).min(CHUNK_SIZE) {
            return Err("远程音频分块长度不匹配".into());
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
    fn only_relative_visible_audio_paths() {
        for name in ["", ".", "..", ".secret", "a/b", "a\\b", "c:", "a\0b"] {
            assert!(!valid_name(name));
        }
        assert!(valid_name("专辑 - 01.mp3"));
        assert_eq!(extension("目录/测试.FLAC"), Some("FLAC"));
        assert_eq!(extension("目录.mp3/测试"), None);
        assert_eq!(extension("测试.mp3.zip"), None);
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
