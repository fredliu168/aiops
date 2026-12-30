//! 仅在用户查看热评时查询平台。只发送歌手、歌名和平台歌曲 ID。
use reqwest::{
    StatusCode,
    blocking::{Client, RequestBuilder},
    header::RETRY_AFTER,
    redirect::Policy,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    io::Read,
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};
use xingxun_music::{media::Track, online};

const INVALID: &str = "评论服务返回的数据无效";
const BUSY: &str = "评论服务繁忙，请稍后重试";
const MISSING: &str = "没有找到匹配的歌曲版本";
const MAX_BYTES: u64 = 2 * 1024 * 1024;
static HTTP: LazyLock<reqwest::Result<Client>> = LazyLock::new(|| {
    Client::builder()
        .https_only(true)
        .redirect(Policy::none())
        .retry(reqwest::retry::never())
        .connect_timeout(Duration::from_secs(4))
        .timeout(Duration::from_secs(8))
        .build()
});

#[derive(Serialize, Deserialize, Debug)]
pub struct Comment {
    pub author: String,
    pub text: String,
    pub likes: u64,
    pub time: u64,
}

#[derive(Clone, Copy)]
enum Platform {
    Qq,
    Netease,
}

impl Platform {
    fn search(self, client: &Client, track: &Track) -> RequestBuilder {
        let artist = track.artist.trim();
        let title = track.title.trim();
        match self {
            Self::Qq => client
                .get("https://c.y.qq.com/soso/fcgi-bin/client_search_cp")
                .query(&[("w", format!("{artist} {title}"))])
                .query(&[("p", "1"), ("n", "10"), ("format", "json")]),
            Self::Netease => client
                .get("https://music.163.com/api/search/get/web")
                .query(&[("s", format!("{title} {artist}"))])
                .query(&[("type", "1"), ("offset", "0"), ("limit", "10")]),
        }
    }

    fn hot(self, client: &Client, id: u64) -> RequestBuilder {
        match self {
            Self::Qq => client
                .get("https://c.y.qq.com/base/fcgi-bin/fcg_global_comment_h5.fcg")
                .query(&[("topid", id)])
                .query(&[
                    ("biztype", "1"),
                    ("cmd", "8"),
                    ("pagenum", "0"),
                    ("pagesize", "10"),
                    ("format", "json"),
                ]),
            Self::Netease => client
                .get(format!(
                    "https://music.163.com/api/v1/resource/comments/R_SO_4_{id}"
                ))
                .query(&[("offset", "0"), ("limit", "1")]),
        }
    }

    fn get(
        self,
        request: RequestBuilder,
        cancelled: &dyn Fn() -> bool,
        next: &mut Instant,
    ) -> Result<Value, String> {
        if cancelled() {
            return Err("已取消".into());
        }
        let response = request.send().map_err(|_| "无法连接评论服务")?;
        let status = response.status();
        if matches!(
            status,
            StatusCode::TOO_MANY_REQUESTS | StatusCode::SERVICE_UNAVAILABLE
        ) {
            let seconds = response
                .headers()
                .get(RETRY_AFTER)
                .and_then(|v| v.to_str().ok()?.parse::<u64>().ok())
                .unwrap_or(30);
            *next = Instant::now() + Duration::from_secs(seconds.clamp(1, 86400));
            return Err(BUSY.into());
        }
        if !status.is_success() {
            return Err(format!("评论查询失败（HTTP {}）", status.as_u16()));
        }
        if cancelled() {
            return Err("已取消".into());
        }
        let mut bytes = Vec::new();
        response
            .take(MAX_BYTES + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| "读取评论失败")?;
        if bytes.len() as u64 > MAX_BYTES {
            return Err("评论服务响应过大".into());
        }
        // QQ 搜索和网易分别以 JavaScript、纯文本标注响应，仅接受严格 JSON。
        let body: Value = serde_json::from_slice(&bytes).map_err(|_| INVALID)?;
        let success = match self {
            Self::Qq => 0,
            Self::Netease => 200,
        };
        match body["code"].as_i64() {
            Some(code) if code == success => Ok(body),
            Some(429 | 503) => {
                *next = Instant::now() + Duration::from_secs(30);
                Err(BUSY.into())
            }
            Some(_) => Err("平台暂时无法提供评论".into()),
            None => Err(INVALID.into()),
        }
    }

    fn select(self, track: &Track, data: &Value) -> Result<u64, String> {
        let (list, title, artists, album, id, duration, scale) = match self {
            Self::Qq => (
                "/data/song/list",
                "songname",
                "singer",
                "/albumname",
                "songid",
                "interval",
                1.0,
            ),
            Self::Netease => (
                "/result/songs",
                "name",
                "artists",
                "/album/name",
                "id",
                "duration",
                1000.0,
            ),
        };
        if data["result"]["songCount"] == 0 || data["data"]["song"]["totalnum"] == 0 {
            return Err(MISSING.into());
        }
        let songs = data
            .pointer(list)
            .and_then(Value::as_array)
            .ok_or(INVALID)?;
        let mut best = None;
        for song in songs {
            // 歌名和歌手必须相符，保留 Live、翻唱等版本标记。专辑和时长只在本机比较。
            let Some(names) = song[artists].as_array() else {
                continue;
            };
            let names: Vec<_> = names
                .iter()
                .filter_map(|a| a["name"].as_str())
                .map(str::trim)
                .collect();
            if !same(&track.title, song[title].as_str())
                || !["、", "&", ",", "，", " & ", ";"]
                    .iter()
                    .any(|sep| same(&track.artist, Some(&names.join(sep))))
            {
                continue;
            }
            let Some(song_id) = song[id].as_u64().filter(|&n| n > 0) else {
                continue;
            };
            let seconds = song[duration].as_f64().unwrap_or_default() / scale;
            let delta = if track.duration > 0. && seconds > 0. {
                (seconds - track.duration).abs()
            } else {
                5.0
            };
            if delta > 5.0 {
                continue;
            }
            let album_match = same(&track.album, song.pointer(album).and_then(Value::as_str));
            // 完全相同的候选沿用平台排序。
            let rank = (album_match, -delta);
            if best.is_none_or(|(prev, _)| rank > prev) {
                best = Some((rank, song_id));
            }
        }
        best.map(|(_, id)| id).ok_or_else(|| MISSING.into())
    }

    fn parse(self, data: &Value) -> Result<Vec<Comment>, String> {
        let (items, author, body, likes, scale) = match self {
            Self::Qq => (
                "/hot_comment/commentlist",
                "/nick",
                "rootcommentcontent",
                "praisenum",
                1000,
            ),
            Self::Netease => ("/hotComments", "/user/nickname", "content", "likedCount", 1),
        };
        let Some(list) = data.pointer(items).filter(|v| !v.is_null()) else {
            // 只有最新评论时不将它们冒充热评。
            if data.get("comment").is_some()
                || data.get("comments").is_some()
                || data.get("hot_comment").is_some()
                || data.get("hotComments").is_some()
            {
                return Ok(vec![]);
            }
            return Err(INVALID.into());
        };
        Ok(list
            .as_array()
            .ok_or(INVALID)?
            .iter()
            .filter_map(|item| {
                let text = item[body].as_str()?.trim();
                if text.is_empty() {
                    return None;
                }
                Some(Comment {
                    author: item
                        .pointer(author)
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("匿名用户")
                        .into(),
                    text: text.to_owned(),
                    likes: item[likes].as_u64().unwrap_or(0),
                    time: item["time"].as_u64().unwrap_or(0).saturating_mul(scale),
                })
            })
            .take(20)
            .collect())
    }
}

fn same(a: &str, b: Option<&str>) -> bool {
    !a.trim().is_empty() && b.is_some_and(|b| a.trim().to_lowercase() == b.trim().to_lowercase())
}

pub fn lookup(
    track: &Track,
    platform: &str,
    cancelled: &dyn Fn() -> bool,
) -> Result<Vec<Comment>, String> {
    static QQ: Mutex<Option<Instant>> = Mutex::new(None);
    static NETEASE: Mutex<Option<Instant>> = Mutex::new(None);
    let (source, limit) = match platform {
        "qq" => (Platform::Qq, &QQ),
        "netease" => (Platform::Netease, &NETEASE),
        _ => return Err("未知评论平台".into()),
    };
    if cancelled() {
        return Err("已取消".into());
    }
    // 远程歌曲在首次播放前可能只有文件名提供的歌名和歌手。
    if !online::searchable_names(track) {
        return Err("请先补全歌名和歌手信息".into());
    }
    let mut guard = limit.try_lock().map_err(|_| BUSY)?;
    if guard.is_some_and(|t| t > Instant::now()) {
        return Err(BUSY.into());
    }
    let next = guard.insert(Instant::now() + Duration::from_millis(500));
    let client = HTTP.as_ref().map_err(|_| "无法初始化评论服务")?;
    let search = source.get(source.search(client, track), cancelled, next)?;
    let id = source.select(track, &search)?;
    let data = source.get(source.hot(client, id), cancelled, next)?;
    if cancelled() {
        return Err("已取消".into());
    }
    source.parse(&data)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn track(title: &str, artist: &str, album: &str, duration: f64) -> Track {
        Track {
            title: title.into(),
            artist: artist.into(),
            album: album.into(),
            duration,
            path: "/private/test.mp3".into(),
        }
    }

    #[test]
    fn matches_artist_and_version_and_prefers_same_album() {
        let song = track("测试", "歌手", "专辑甲", 155.);
        let qq = json!({"data":{"song":{"list":[
            {"songname":"测试","singer":[{"name":"其他歌手"}],"songid":1},
            {"songname":"测试 (Live)","singer":[{"name":"歌手"}],"songid":2},
            {"songname":"测试","singer":[{"name":"歌手"}],"songid":3,"interval":195}
        ]}}});
        assert_eq!(Platform::Qq.select(&song, &qq).unwrap_err(), MISSING);
        let data = json!({"result":{"songs":[
            {"name":"测试","artists":[{"name":"歌手"}],"id":2,"album":{"name":"选集"},"duration":155000},
            {"name":"测试","artists":[{"name":"歌手"}],"id":3,"album":{"name":"专辑甲"},"duration":155500}
        ]}});
        assert_eq!(Platform::Netease.select(&song, &data).unwrap(), 3);
        assert_eq!(
            Platform::Netease
                .select(
                    &Track {
                        duration: 0.,
                        ..song
                    },
                    &data
                )
                .unwrap(),
            3
        );
    }

    #[test]
    fn reads_only_hot_items_in_order_and_normalizes_timestamps() {
        let data = json!({"hot_comment":{"commentlist":[
            {"nick":"甲","rootcommentcontent":" 测试甲 ","praisenum":10,"time":12345},
            {"nick":"乙","rootcommentcontent":"测试乙","praisenum":20,"time":12346},
            {"nick":"丙","rootcommentcontent":" "}
        ]}});
        let items = Platform::Qq.parse(&data).unwrap();
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].author, "甲");
        assert_eq!(items[0].text, "测试甲");
        assert_eq!(items[0].likes, 10);
        assert_eq!(items[0].time, 12345000);
        let entry =
            json!({"user":{"nickname":"甲"},"content":"样例","likedCount":45,"time":12345000});
        let latest = json!({"comments":[entry]});
        assert!(Platform::Netease.parse(&latest).unwrap().is_empty());
        let items = Platform::Netease
            .parse(&json!({"hotComments":vec![entry;25]}))
            .unwrap();
        assert_eq!(items.len(), 20);
        assert_eq!(items[0].time, 12345000);
        assert_eq!(items[0].likes, 45);
        assert_eq!(items[0].author, "甲");
        assert!(
            Platform::Qq
                .parse(&json!({"hot_comment":null}))
                .unwrap()
                .is_empty()
        );
        assert!(
            Platform::Netease
                .parse(&json!({"hotComments":false}))
                .is_err()
        );
    }

    #[test]
    fn cancelled_unknown_or_unsafe_metadata_is_not_sent() {
        let song = track("测试", "歌手", "", 0.);
        assert!(lookup(&song, "qq", &|| true).is_err());
        assert!(lookup(&song, "other", &|| false).is_err());
        for artist in ["未知歌手", "/private/filename", "me@here", ""] {
            assert!(lookup(&track("测试", artist, "", 0.), "netease", &|| false).is_err());
        }
    }

    #[test]
    #[ignore = "联网验证公开热门评论，只检查字段和数量"]
    fn public_hot_comments() {
        for (site, song) in [
            ("qq", track("发如雪", "周杰伦", "十一月的萧邦", 299.)),
            ("netease", track("平凡之路", "朴树", "", 302.)),
        ] {
            let list = lookup(&song, site, &|| false).unwrap_or_else(|err| panic!("{site} {err}"));
            assert!((1..=20).contains(&list.len()), "{site}");
            assert!(
                list.iter().all(|c| !c.text.is_empty() && c.time > 0),
                "{site}"
            );
        }
    }
}
