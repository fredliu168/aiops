//! 只对外查询曲目的公开元数据，音频、路径和服务器信息保留在本机。
mod kugou;
use crate::media::{self, Track};
use rand::Rng;
use reqwest::{
    StatusCode, Url,
    blocking::{Client, RequestBuilder},
    header::RETRY_AFTER,
    redirect::Policy,
};
use serde_json::Value;
use std::{
    collections::HashSet,
    io::Read,
    sync::{LazyLock, Mutex, TryLockError},
    thread,
    time::{Duration, Instant},
};

const BUSY: &str = "封面服务繁忙，请稍后重试";
const INVALID: &str = "封面服务返回的数据无效";
type Cooldown = Option<(Instant, Duration)>;

fn archive(url: &Url) -> bool {
    url.scheme() == "https"
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && url.host_str().is_some_and(|h| {
            matches!(h, "coverartarchive.org" | "archive.org") || h.ends_with(".archive.org")
        })
}

static HTTP: LazyLock<reqwest::Result<Client>> = LazyLock::new(|| {
    Client::builder()
        .user_agent(concat!(
            env!("CARGO_PKG_NAME"),
            "/",
            env!("CARGO_PKG_VERSION"),
            " (https://github.com/fredliu168/aiops)"
        ))
        .timeout(Duration::from_secs(7))
        .https_only(true)
        .referer(false)
        .retry(reqwest::retry::never())
        .redirect(Policy::custom(|attempt| {
            // MusicBrainz 的搜索不跟随跳转，封面只在归档站内部跳转。
            if attempt.previous().len() <= 4
                && attempt.previous().first().is_some_and(archive)
                && archive(attempt.url())
            {
                attempt.follow()
            } else {
                attempt.stop()
            }
        }))
        .build()
});

fn mbid(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, b)| match i {
            8 | 13 | 18 | 23 => b == b'-',
            _ => b.is_ascii_hexdigit(),
        })
}

fn safe_field(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 512
        && !s.contains(['/', '\\', '@'])
        && !s.chars().any(char::is_control)
        && !matches!(
            s.to_lowercase().as_str(),
            "未知"
                | "未知歌手"
                | "未知艺术家"
                | "未知歌曲"
                | "未知曲目"
                | "unknown"
                | "unknown artist"
                | "unknown title"
                | "<unknown>"
        )
}

fn literal(s: &str) -> String {
    let mut escaped = String::new();
    for c in s.chars() {
        if r#"+-&|!(){}[]^"~*?:\/"#.contains(c) {
            escaped.push('\\');
        }
        escaped.push(c);
    }
    escaped
}

fn artist(item: &Value) -> Option<String> {
    let mut credit = String::new();
    for part in item["artist-credit"].as_array()? {
        credit.push_str(
            part["name"]
                .as_str()
                .or_else(|| part["artist"]["name"].as_str())?,
        );
        credit.push_str(part["joinphrase"].as_str().unwrap_or_default());
    }
    Some(credit.trim().to_lowercase())
}

struct Query<'a> {
    artist: &'a str,
    name: &'a str,
    recording_seconds: Option<f64>,
}

pub fn known_album(track: &Track) -> bool {
    !matches!(
        track.album.trim().to_lowercase().as_str(),
        "" | "未知专辑" | "未知" | "unknown" | "unknown album" | "<unknown>"
    )
}

impl<'a> Query<'a> {
    fn new(track: &'a Track) -> Option<Self> {
        let artist = track.artist.trim();
        let (name, recording_seconds) = if known_album(track) {
            (track.album.trim(), None)
        } else {
            if !track.duration.is_finite() || track.duration <= 0.0 {
                return None;
            }
            (track.title.trim(), Some(track.duration))
        };
        (safe_field(artist) && safe_field(name)).then_some(Self {
            artist,
            name,
            recording_seconds,
        })
    }

    fn request(&self, client: &Client) -> RequestBuilder {
        let (entity, field) = if self.recording_seconds.is_some() {
            ("recording", "recording")
        } else {
            ("release-group", "releasegroup")
        };
        let query = format!(
            r#"{field}:"{}" AND artist:"{}""#,
            literal(self.name),
            literal(self.artist)
        );
        client
            .get(format!("https://musicbrainz.org/ws/2/{entity}"))
            .query(&[("query", query.as_str()), ("fmt", "json"), ("limit", "20")])
    }

    fn select<'b>(&self, data: &'b Value) -> Option<&'b str> {
        let field = if self.recording_seconds.is_some() {
            "recordings"
        } else {
            "release-groups"
        };
        let items = data[field].as_array()?;
        if data["count"]
            .as_u64()
            .is_some_and(|total| total > items.len() as u64)
        {
            // 搜索结果未完整返回时，无法确认匹配项唯一。
            return None;
        }
        let expected = self.artist.to_lowercase();
        let name = self.name.to_lowercase();
        let mut groups = HashSet::new();
        let mut singles = HashSet::new();
        for entry in items {
            if !entry["title"]
                .as_str()
                .is_some_and(|s| s.trim().to_lowercase() == name)
                || artist(entry).as_ref() != Some(&expected)
            {
                continue;
            }
            let Some(seconds) = self.recording_seconds else {
                if let Some(id) = entry["id"].as_str().filter(|id| mbid(id)) {
                    groups.insert(id);
                }
                continue;
            };
            if !entry["length"]
                .as_f64()
                .is_some_and(|ms| ms > 0.0 && (ms / 1000.0 - seconds).abs() <= 2.0)
            {
                continue;
            }
            for release in entry["releases"].as_array().into_iter().flatten() {
                let group = &release["release-group"];
                let Some(id) = group["id"].as_str().filter(|id| mbid(id)) else {
                    continue;
                };
                if release["status"] != "Official"
                    || (release.get("artist-credit").is_some()
                        && artist(release).as_ref() != Some(&expected))
                    || group["secondary-types"]
                        .as_array()
                        .is_some_and(|types| !types.is_empty())
                {
                    continue;
                }
                match group["primary-type"].as_str() {
                    Some("Album" | "EP") => {
                        groups.insert(id);
                    }
                    Some("Single")
                        if release["title"]
                            .as_str()
                            .is_some_and(|s| s.trim().to_lowercase() == name) =>
                    {
                        singles.insert(id);
                    }
                    _ => {}
                }
            }
        }
        // 同一发行组的不同地区版本可共用封面。优先专辑，其次同名单曲。
        let choices = if groups.is_empty() { singles } else { groups };
        if choices.len() == 1 {
            choices.into_iter().next()
        } else {
            None
        }
    }
}

fn fetch(
    mut req: RequestBuilder,
    max: u64,
    cooldown: &mut Cooldown,
    cancelled: &dyn Fn() -> bool,
) -> Result<Option<Vec<u8>>, String> {
    let mut retry = req.try_clone();
    let response = loop {
        if cancelled() {
            return Ok(None);
        }
        *cooldown = Some((Instant::now(), Duration::from_secs(1)));
        let response = req.send().map_err(|_| "无法连接封面服务")?;
        if !matches!(
            response.status(),
            StatusCode::TOO_MANY_REQUESTS | StatusCode::SERVICE_UNAVAILABLE
        ) {
            break response;
        }
        let seconds = response
            .headers()
            .get(RETRY_AFTER)
            .and_then(|h| h.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(30);
        drop(response);
        let start = Instant::now();
        let delay = Duration::from_secs(seconds.max(1)).saturating_add(Duration::from_millis(
            rand::thread_rng().gen_range(200..=450),
        ));
        // 即使当前曲目不重试或被取消，后续曲目也要遵守服务端冷却窗口。
        *cooldown = Some((start, delay));
        req = retry.take().filter(|_| seconds <= 3).ok_or(BUSY)?;
        while let Some(left) = delay.checked_sub(start.elapsed()) {
            if cancelled() {
                return Ok(None);
            }
            thread::sleep(left.min(Duration::from_millis(50)));
        }
    };
    match response.status() {
        StatusCode::NOT_FOUND => return Ok(None),
        StatusCode::OK => {}
        status => return Err(format!("封面查询失败（HTTP {}）", status.as_u16())),
    }
    let mut bytes = Vec::new();
    response
        .take(max + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "读取封面失败")?;
    if bytes.len() as u64 > max {
        return Err("封面服务响应过大".into());
    }
    Ok(Some(bytes))
}

fn limited(
    gate: &Mutex<Cooldown>,
    cancelled: &dyn Fn() -> bool,
    query: impl FnOnce(&mut Cooldown) -> Result<Option<String>, String>,
) -> Result<Option<String>, String> {
    let mut gate = loop {
        if cancelled() {
            return Ok(None);
        }
        match gate.try_lock() {
            Ok(lock) => {
                let left =
                    lock.map_or(Duration::ZERO, |(at, gap)| gap.saturating_sub(at.elapsed()));
                if left.is_zero() {
                    break lock;
                }
                // 短暂限流时保留队列中的下一张专辑，长冷却则让出线程给 AIOps。
                if left > Duration::from_secs(4) {
                    return Err(BUSY.into());
                }
            }
            Err(TryLockError::Poisoned(_)) => return Err(BUSY.into()),
            Err(TryLockError::WouldBlock) => {}
        }
        thread::sleep(Duration::from_millis(50));
    };
    query(&mut gate)
}

fn musicbrainz(
    query: &Query,
    client: &Client,
    gate: &mut Cooldown,
    cancelled: &dyn Fn() -> bool,
) -> Result<Option<String>, String> {
    let Some(json) = fetch(query.request(client), 2 * 1024 * 1024, gate, cancelled)? else {
        return Ok(None);
    };
    let data = serde_json::from_slice(&json).map_err(|_| INVALID)?;
    let Some(id) = query.select(&data) else {
        return Ok(None);
    };
    let url = format!("https://coverartarchive.org/release-group/{id}/front-500");
    let bytes = fetch(client.get(url), 4 * 1024 * 1024, gate, cancelled)?;
    if cancelled() {
        return Ok(None);
    }
    Ok(bytes.as_deref().and_then(media::thumbnail))
}

pub fn lookup(track: &Track, cancelled: &dyn Fn() -> bool) -> Result<Option<String>, String> {
    static ARCHIVE: Mutex<Cooldown> = Mutex::new(None);
    static KUGOU: Mutex<Cooldown> = Mutex::new(None);
    if cancelled() {
        return Ok(None);
    }
    let Some(query) = Query::new(track) else {
        return Ok(None);
    };
    let client = HTTP.as_ref().map_err(|_| "无法初始化封面服务")?;
    if kugou::eligible(track)
        && let Ok(Some(image)) = limited(&KUGOU, cancelled, |gate| {
            kugou::lookup(track, client, gate, cancelled)
        })
    {
        return Ok(Some(image));
    }
    limited(&ARCHIVE, cancelled, |gate| {
        musicbrainz(&query, client, gate, cancelled)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const A: &str = "11111111-1111-4111-8111-111111111111";
    const B: &str = "22222222-2222-4222-8222-222222222222";

    fn track() -> Track {
        Track {
            path: "/private/files/example.mp3".into(),
            artist: "合成歌手".into(),
            album: "测试专辑".into(),
            title: "测试曲名".into(),
            duration: 123.5,
        }
    }

    #[test]
    fn builds_minimal_escaped_queries_without_sending() {
        let client = HTTP.as_ref().unwrap();
        let mut song = track();
        let query = |t: &Track| {
            let req = Query::new(t).unwrap().request(client).build().unwrap();
            assert!(req.body().is_none());
            req.url()
                .query_pairs()
                .find(|(k, _)| k == "query")
                .unwrap()
                .1
                .into_owned()
        };
        song.album = r#"A+B "C""#.into();
        assert_eq!(
            query(&song),
            r#"releasegroup:"A\+B \"C\"" AND artist:"合成歌手""#
        );
        song.album = "未知专辑".into();
        assert_eq!(
            query(&song),
            r#"recording:"测试曲名" AND artist:"合成歌手""#
        );
        assert!(lookup(&song, &|| true).unwrap().is_none());
        for bad in [
            "未知歌手",
            "https://example.org",
            "/private/file",
            "a@example.org",
        ] {
            song.artist = bad.into();
            assert!(Query::new(&song).is_none());
        }
    }

    #[test]
    fn matches_album_artist_and_rejects_ambiguous_or_truncated_results() {
        let song = track();
        let query = Query::new(&song).unwrap();
        let album = |id, artist| json!({"id":id,"title":"测试专辑","artist-credit":[{"artist":{"name":artist}}]});
        let mut data = json!({"release-groups":[album(A, "合成歌手"), album(B, "另一位歌手")]});
        assert_eq!(query.select(&data), Some(A));
        data["count"] = json!(50);
        assert_eq!(query.select(&data), None);
        data["count"] = json!(2);
        data["release-groups"][1] = album(B, "合成歌手");
        assert_eq!(query.select(&data), None);
    }

    #[test]
    fn recording_requires_close_duration_and_consistent_official_releases() {
        let mut song = track();
        song.album.clear();
        let query = Query::new(&song).unwrap();
        let release =
            |id| json!({"status":"Official","release-group":{"primary-type":"Album","id":id}});
        let mut data = json!({"recordings":[{
            "title":"测试曲名","artist-credit":[{"name":"合成歌手"}],"length":125500,
            "releases":[release(A),release(A)]
        }]});
        assert_eq!(query.select(&data), Some(A));
        let record = &mut data["recordings"][0];
        record["releases"][1] = release(B);
        assert_eq!(query.select(&data), None);
        data["recordings"][0]["releases"][1]["release-group"]["secondary-types"] =
            json!(["Compilation"]);
        assert_eq!(query.select(&data), Some(A));
        data["recordings"][0]["length"] = json!(125501);
        assert_eq!(query.select(&data), None);
    }

    #[test]
    fn validates_redirect_destinations_and_ids() {
        for url in [
            "https://coverartarchive.org",
            "https://archive.org",
            "https://cdn.us.archive.org/file.jpg",
        ] {
            assert!(archive(&Url::parse(url).unwrap()));
        }
        for url in [
            "http://archive.org",
            "https://notarchive.org",
            "https://archive.org.example.org",
            "https://name@archive.org",
            "https://archive.org:444",
        ] {
            assert!(!archive(&Url::parse(url).unwrap()));
        }
        assert!(mbid(A));
        for id in ["abc", "../file", "11111111-1111-4111-8111-11111111111/"] {
            assert!(!mbid(id));
        }
    }

    #[test]
    fn retries_short_backoff_once_and_keeps_cooldown_on_cancel() {
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;
        use std::sync::{
            Arc,
            atomic::{AtomicBool, Ordering},
        };

        let client = Client::builder()
            .no_proxy()
            .redirect(Policy::none())
            .timeout(Duration::from_secs(3))
            .build()
            .unwrap();
        for (seconds, cancel) in [(1, false), (1, true), (12, false)] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let req = client.get(format!("http://{}/test", listener.local_addr().unwrap()));
            let cancelled = Arc::new(AtomicBool::new(false));
            let flag = Arc::clone(&cancelled);
            let server = thread::spawn(move || {
                let accept = || {
                    let (socket, _) = listener.accept().unwrap();
                    socket
                        .set_read_timeout(Some(Duration::from_secs(3)))
                        .unwrap();
                    assert!(
                        BufReader::new(&socket)
                            .lines()
                            .any(|line| line.unwrap().is_empty())
                    );
                    socket
                };
                let mut socket = accept();
                let sent = Instant::now();
                flag.store(cancel, Ordering::Release);
                write!(socket, "HTTP/1.1 503 Busy\r\nRetry-After: {seconds}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
                drop(socket);
                if !cancel && seconds == 1 {
                    let mut socket = accept();
                    assert!(sent.elapsed() >= Duration::from_millis(1200));
                    write!(
                        socket,
                        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}"
                    )
                    .unwrap();
                }
            });
            let mut cooldown = None;
            let result = fetch(req, 1024, &mut cooldown, &|| {
                cancelled.load(Ordering::Acquire)
            });
            if cancel {
                assert_eq!(result, Ok(None));
                assert!(cooldown.unwrap().1 > Duration::from_secs(1));
            } else if seconds == 1 {
                assert_eq!(result, Ok(Some(b"{}".to_vec())));
            } else {
                assert_eq!(result, Err(BUSY.into()));
                assert!(cooldown.unwrap().1 > Duration::from_secs(12));
            }
            server.join().unwrap();
        }
    }
}
