//! 只查询中文曲目和专辑的公开元数据。合辑的专辑歌手可能与演唱者不同，
//! 先用曲目信息确认版本，再按同一个专辑 ID 取图，绝不使用搜索结果中的音频。
use super::{Client, Cooldown, INVALID, Value, fetch, known_album, safe_field};
use crate::media::{self, Track};
use std::collections::HashSet;

pub(super) fn eligible(track: &Track) -> bool {
    let fields = [&track.artist, &track.album, &track.title];
    known_album(track)
        && track.duration.is_finite()
        && track.duration > 0.0
        && fields.iter().all(|s| safe_field(s.trim()))
        && fields
            .iter()
            .any(|s| s.chars().any(|c| matches!(c, '\u{3400}'..='\u{9fff}')))
}

fn search(
    client: &Client,
    category: &str,
    keyword: &str,
    gate: &mut Cooldown,
    cancelled: &dyn Fn() -> bool,
) -> Result<Vec<Value>, String> {
    let request = client
        .get(format!(
            "https://mobiles.kugou.com/api/v3/search/{category}"
        ))
        .query(&[
            ("keyword", keyword),
            ("page", "1"),
            ("pagesize", "15"),
            ("format", "json"),
        ]);
    let Some(json) = fetch(request, 1024 * 1024, gate, cancelled)? else {
        return Ok(vec![]);
    };
    let mut data: Value = serde_json::from_slice(&json).map_err(|_| INVALID)?;
    let items = data["data"]["info"].take();
    match items {
        Value::Array(rows) => Ok(rows),
        _ => Err(INVALID.into()),
    }
}

fn same(value: &Value, expected: &str) -> bool {
    value
        .as_str()
        .is_some_and(|v| v.trim().to_lowercase() == expected.trim().to_lowercase())
}

fn id(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str()?.parse().ok())
        .filter(|n| *n > 0)
}

fn album_id(track: &Track, rows: &[Value]) -> Option<u64> {
    let matches: HashSet<_> = rows
        .iter()
        .filter(|row| {
            same(&row["singername"], &track.artist)
                && same(&row["songname"], &track.title)
                && same(&row["album_name"], &track.album)
                && row["duration"]
                    .as_f64()
                    .is_some_and(|d| d > 0.0 && (d - track.duration).abs() <= 2.0)
        })
        .filter_map(|row| id(&row["album_id"]))
        .collect();
    (matches.len() == 1)
        .then(|| matches.into_iter().next())
        .flatten()
}

fn cover_url(album: &str, expected_id: u64, rows: &[Value]) -> Option<String> {
    let item = rows
        .iter()
        .find(|row| id(&row["albumid"]) == Some(expected_id) && same(&row["albumname"], album))?;
    // 服务返回的是图片模板。只用其中的数字路径，固定 HTTPS 图床和缩略图尺寸。
    let template = item["imgurl"].as_str()?.split_once("://")?.1;
    let (date, file) = template
        .strip_prefix("imge.kugou.com/stdmusic/{size}/")?
        .strip_suffix(".jpg")?
        .split_once('/')?;
    if date.len() != 8
        || !(12..=32).contains(&file.len())
        || !date.bytes().chain(file.bytes()).all(|b| b.is_ascii_digit())
    {
        return None;
    }
    Some(format!(
        "https://imge.kugou.com/stdmusic/500/{date}/{file}.jpg"
    ))
}

pub(super) fn lookup(
    track: &Track,
    client: &Client,
    gate: &mut Cooldown,
    cancelled: &dyn Fn() -> bool,
) -> Result<Option<String>, String> {
    let keyword = format!(
        "{} {} {}",
        track.artist.trim(),
        track.title.trim(),
        track.album.trim()
    );
    let songs = search(client, "song", &keyword, gate, cancelled)?;
    let Some(id) = album_id(track, &songs) else {
        return Ok(None);
    };
    let albums = search(client, "album", track.album.trim(), gate, cancelled)?;
    let Some(url) = cover_url(&track.album, id, &albums) else {
        return Ok(None);
    };
    let bytes = fetch(client.get(url), 4 * 1024 * 1024, gate, cancelled)?;
    if cancelled() {
        return Ok(None);
    }
    Ok(bytes.as_deref().and_then(media::thumbnail))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn track() -> Track {
        Track {
            path: "示例.ogg".into(),
            title: "测试".into(),
            artist: "示例歌手".into(),
            album: "测试现场".into(),
            duration: 130.8,
        }
    }

    #[test]
    fn artist_title_album_duration_and_unique_id_must_all_match() {
        let mut track = track();
        let live = json!({"album_name":"测试现场","songname":"测试","singername":"示例歌手","duration":130,"album_id":"2"});
        assert!(eligible(&track));
        for (key, value) in [
            ("singername", json!("其他歌手")),
            ("songname", json!("测试 (翻唱)")),
            ("album_name", json!("录音室")),
            ("duration", json!(261)),
            ("album_id", json!("0")),
        ] {
            let mut other = live.clone();
            other[key] = value;
            assert_eq!(album_id(&track, &[other.clone()]), None);
            assert_eq!(album_id(&track, &[other, live.clone()]), Some(2));
        }
        let mut duplicate = live.clone();
        duplicate["album_id"] = json!(3);
        assert_eq!(album_id(&track, &[live, duplicate]), None);
        track.title = "/home/private".into();
        assert!(!eligible(&track));
    }

    #[test]
    fn compilation_uses_confirmed_album_id_only_and_fixed_https_image_host() {
        let entry = json!({"albumid":2,"albumname":"现场合辑","singername":"群星",
            "imgurl":"http://imge.kugou.com/stdmusic/{size}/20200102/20200102120001111111.jpg"});
        assert_eq!(
            cover_url("现场合辑", 2, std::slice::from_ref(&entry)).as_deref(),
            Some("https://imge.kugou.com/stdmusic/500/20200102/20200102120001111111.jpg")
        );
        assert!(cover_url("现场合辑", 1, std::slice::from_ref(&entry)).is_none());
        for url in [
            "http://example.org/stdmusic/{size}/20200102/20200102120001111111.jpg",
            "https://imge.kugou.com/stdmusic/{size}/20200102/../private.jpg",
        ] {
            let mut invalid = entry.clone();
            invalid["imgurl"] = json!(url);
            assert!(cover_url("现场合辑", 2, &[invalid]).is_none());
        }
    }
}
