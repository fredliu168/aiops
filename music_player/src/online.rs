//! 用户允许后只向 LRCLIB 查询歌名和歌手，专辑和时长留在本机核对。
use crate::{lyrics::MAX_BYTES, media::Track};
use rand::Rng;
use reqwest::{
    StatusCode,
    blocking::{Client, RequestBuilder},
    header::{CONTENT_TYPE, HeaderMap, RETRY_AFTER, USER_AGENT},
    redirect::Policy,
};
use serde::Deserialize;
use std::{
    io::Read,
    sync::{LazyLock, Mutex, TryLockError},
    thread,
    time::{Duration, Instant},
};

const BUSY: &str = "歌词服务繁忙，请稍后重试";
const INVALID: &str = "歌词服务返回的数据无效";
const MAX_RESPONSE: u64 = 4 * 1024 * 1024;
static HTTP: LazyLock<reqwest::Result<Client>> = LazyLock::new(|| {
    Client::builder()
        .https_only(true)
        .redirect(Policy::none())
        .retry(reqwest::retry::never())
        .timeout(Duration::from_secs(7))
        .build()
});

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Record {
    track_name: String,
    artist_name: String,
    album_name: String,
    duration: f64,
    instrumental: bool,
    plain_lyrics: Option<String>,
    synced_lyrics: Option<String>,
}

pub fn searchable(track: &Track) -> bool {
    track.duration.is_finite() && track.duration > 0.0 && searchable_names(track)
}

/// 联网匹配歌词或评论时，只允许歌名和歌手作为搜索条件。
pub fn searchable_names(track: &Track) -> bool {
    [&track.title, &track.artist].into_iter().all(|s| {
        let s = s.trim();
        s.len() <= 512
            && !s.contains(['/', '\\', '@'])
            && !s.chars().any(char::is_control)
            && !matches!(
                s.to_lowercase().as_str(),
                "" | "未知"
                    | "未知歌手"
                    | "未知艺术家"
                    | "未知歌曲"
                    | "未知曲目"
                    | "unknown"
                    | "unknown artist"
                    | "unknown title"
                    | "<unknown>"
            )
    })
}

fn select(track: &Track, records: Vec<Record>) -> Option<String> {
    let title = track.title.trim().to_lowercase();
    let artist = track.artist.trim().to_lowercase();
    let album = track.album.trim().to_lowercase();
    let unknown = matches!(
        album.as_str(),
        "" | "未知专辑" | "unknown" | "unknown album"
    );
    let mut matches = records.into_iter().filter(|r| {
        r.duration > 0.0
            && (r.duration - track.duration).abs() <= 2.0
            && r.track_name.trim().to_lowercase() == title
            && r.artist_name.trim().to_lowercase() == artist
            && (unknown || r.album_name.trim().to_lowercase() == album)
    });
    let song = matches.next()?;
    // 同名版本仍无法区分时不自动关联，也不拿另一个版本覆盖纯音乐。
    if song.instrumental || matches.next().is_some() {
        return None;
    }
    [song.synced_lyrics, song.plain_lyrics]
        .into_iter()
        .flatten()
        .find(|s| s.len() <= MAX_BYTES && !s.trim().is_empty() && !s.contains('\0'))
}

fn request(track: &Track) -> Result<RequestBuilder, String> {
    let client = HTTP.as_ref().map_err(|_| "无法初始化歌词服务")?;
    Ok(client
        .get("https://lrclib.net/api/search")
        .header(
            USER_AGENT,
            concat!(
                env!("CARGO_PKG_NAME"),
                " v",
                env!("CARGO_PKG_VERSION"),
                " (https://github.com/fredliu168/aiops)"
            ),
        )
        .query(&[
            ("track_name", track.title.trim()),
            ("artist_name", track.artist.trim()),
        ]))
}

fn retry_delay(status: StatusCode, headers: &HeaderMap) -> Option<Duration> {
    if !matches!(
        status,
        StatusCode::TOO_MANY_REQUESTS | StatusCode::SERVICE_UNAVAILABLE
    ) {
        return None;
    }
    // LRCLIB 的 Retry-After 以秒为单位，边缘节点未提供时保守等待。
    let seconds = headers
        .get(RETRY_AFTER)
        .and_then(|h| h.to_str().ok())
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or(30);
    let jitter = Duration::from_millis(rand::thread_rng().gen_range(300..=500));
    Some(Duration::from_secs(seconds).saturating_add(jitter))
}

fn search(
    track: &Track,
    request: RequestBuilder,
    delay: &mut Duration,
) -> Result<Option<String>, String> {
    let response = request.send().map_err(|_| "无法连接歌词服务")?;
    let status = response.status();
    if let Some(backoff) = retry_delay(status, response.headers()) {
        *delay = backoff;
        return Err(BUSY.into());
    }
    if status == StatusCode::NOT_FOUND {
        return Ok(None);
    }
    if !status.is_success() {
        return Err(format!("歌词查询失败（HTTP {}）", status.as_u16()));
    }
    if !response
        .headers()
        .get(CONTENT_TYPE)
        .and_then(|h| h.to_str().ok())
        .is_some_and(|h| {
            h.split(';')
                .next()
                .unwrap_or("")
                .trim()
                .eq_ignore_ascii_case("application/json")
        })
    {
        return Err(INVALID.into());
    }
    let mut body = Vec::new();
    response
        .take(MAX_RESPONSE + 1)
        .read_to_end(&mut body)
        .map_err(|_| "读取在线歌词失败")?;
    if body.len() as u64 > MAX_RESPONSE {
        return Err("歌词服务响应过大".into());
    }
    Ok(select(
        track,
        serde_json::from_slice(&body).map_err(|_| INVALID)?,
    ))
}

/// 同一时刻只允许一个请求。限流窗口跨曲目生效，不自动重试旧曲目。
pub fn lookup(track: &Track, cancelled: &dyn Fn() -> bool) -> Result<Option<String>, String> {
    static GATE: Mutex<Option<(Instant, Duration)>> = Mutex::new(None);
    if cancelled() || !searchable(track) {
        return Ok(None);
    }
    let request = request(track)?;
    let mut gate = loop {
        if cancelled() {
            return Ok(None);
        }
        match GATE.try_lock() {
            Ok(guard) => {
                let wait = guard.map_or(Duration::ZERO, |(last, delay)| {
                    delay.saturating_sub(last.elapsed())
                });
                if wait.is_zero() {
                    break guard;
                }
                if wait > Duration::from_secs(1) {
                    return Err(BUSY.into());
                }
            }
            Err(TryLockError::Poisoned(_)) => return Err(BUSY.into()),
            Err(TryLockError::WouldBlock) => {}
        }
        thread::sleep(Duration::from_millis(50));
    };
    let mut delay = Duration::from_millis(400);
    let result = search(track, request, &mut delay);
    *gate = Some((Instant::now(), delay));
    if cancelled() { Ok(None) } else { result }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_track() -> Track {
        Track {
            path: "/private/example.wav".into(),
            title: "测试 & 占位".into(),
            artist: "Artist X".into(),
            album: "测试专辑".into(),
            duration: 120.0,
        }
    }

    fn sample_json() -> serde_json::Value {
        serde_json::json!({
            "trackName":"测试 & 占位", "artistName":"artist x", "albumName":"测试专辑",
            "duration":122, "instrumental":false,
            "syncedLyrics":"[00:01.00]占位甲", "plainLyrics":"占位乙"
        })
    }

    fn record() -> Record {
        serde_json::from_value(sample_json()).unwrap()
    }

    #[test]
    fn search_reads_json_and_honors_rate_limits_on_loopback() {
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/api/search", listener.local_addr().unwrap());
        let server = thread::spawn(move || {
            let json = serde_json::json!([sample_json()]).to_string();
            for (status, headers, body) in [
                (
                    "200 OK",
                    "Content-Type: application/json; charset=utf-8",
                    json.as_str(),
                ),
                ("429 Too Many Requests", "Retry-After: 3", "busy"),
            ] {
                let (mut socket, _) = listener.accept().unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(3)))
                    .unwrap();
                let mut lines = BufReader::new(&socket).lines();
                assert_eq!(lines.next().unwrap().unwrap(), "GET /api/search HTTP/1.1");
                assert!(lines.any(|line| line.unwrap().is_empty()));
                write!(
                    socket,
                    "HTTP/1.1 {status}\r\n{headers}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                ).unwrap();
            }
        });
        let client = Client::builder()
            .no_proxy()
            .redirect(Policy::none())
            .timeout(Duration::from_secs(3))
            .build()
            .unwrap();
        let mut delay = Duration::ZERO;
        let track = sample_track();
        let result = search(&track, client.get(&url), &mut delay).unwrap();
        assert_eq!(result.as_deref(), Some("[00:01.00]占位甲"));
        assert_eq!(delay, Duration::ZERO);
        assert_eq!(
            search(&track, client.get(&url), &mut delay),
            Err(BUSY.into())
        );
        assert!((3300..=3500).contains(&delay.as_millis()));
        server.join().unwrap();
    }

    #[test]
    fn only_exact_unambiguous_versions_and_valid_text() {
        let mut track = sample_track();
        let mut other = record();
        other.album_name = "其他专辑".into();
        assert_eq!(
            select(&track, vec![other, record()]).as_deref(),
            Some("[00:01.00]占位甲")
        );
        let mut plain = record();
        plain.synced_lyrics = Some("   ".into());
        assert_eq!(select(&track, vec![plain]).as_deref(), Some("占位乙"));

        let mut bad = record();
        bad.duration = 122.01;
        assert!(select(&track, vec![bad]).is_none());
        let mut bad = record();
        bad.artist_name.push('Y');
        assert!(select(&track, vec![bad]).is_none());
        let mut bad = record();
        bad.track_name.push_str(" (Live)");
        assert!(select(&track, vec![bad]).is_none());
        let mut bad = record();
        bad.instrumental = true;
        assert!(select(&track, vec![bad]).is_none());

        track.album = "未知专辑".into();
        let mut other = record();
        other.album_name = "其他专辑".into();
        assert!(select(&track, vec![other, record()]).is_none());
    }

    #[test]
    fn request_exposes_only_title_and_artist_without_sending() {
        let mut track = sample_track();
        let req = request(&track).unwrap().build().unwrap();
        assert_eq!(req.method(), reqwest::Method::GET);
        assert!(req.body().is_none());
        assert!(req.url().query_pairs().eq([
            ("track_name".into(), track.title.as_str().into()),
            ("artist_name".into(), track.artist.as_str().into()),
        ]));
        assert!(
            req.headers()[USER_AGENT]
                .to_str()
                .unwrap()
                .contains(env!("CARGO_PKG_VERSION"))
        );
        assert!(lookup(&track, &|| true).unwrap().is_none());
        for artist in [
            "",
            "未知歌手",
            "unknown artist",
            "/private/file",
            "https://example.org",
        ] {
            track.artist = artist.into();
            assert!(!searchable(&track));
        }
        let mut track = sample_track();
        track.duration = 0.0;
        assert!(!searchable(&track));
    }

    #[test]
    fn busy_responses_respect_retry_after_with_jitter() {
        let mut headers = HeaderMap::new();
        headers.insert(RETRY_AFTER, "7".parse().unwrap());
        for status in [
            StatusCode::TOO_MANY_REQUESTS,
            StatusCode::SERVICE_UNAVAILABLE,
        ] {
            let delay = retry_delay(status, &headers).unwrap();
            assert!(delay > Duration::from_secs(7) && delay <= Duration::from_millis(7500));
        }
        assert!(retry_delay(StatusCode::OK, &headers).is_none());
    }
}
