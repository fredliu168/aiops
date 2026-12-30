//! 只读打开已保存的 SQLite 评论库。一次请求使用同一份快照，刷新时可看到 WAL 的新提交。
use crate::comments::Comment;
use rusqlite::{Connection, OpenFlags, Row};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    fs,
    io::{self, Read},
    path::Path,
    time::Duration,
};
use xingxun_music::media::Track;

const INVALID: &str = "评论库格式不兼容，请选择包含歌曲和评论的 SQLite 文件";
const FAILED: &str = "无法读取本地评论，请检查文件后重试";
const CANCELLED: &str = "已取消";
const MAX_VERSIONS: usize = 100;
const MAX_ITEMS: usize = 500;
const MAX_REPLIES: usize = 1000;
const MAX_BYTES: usize = 2 * 1024 * 1024;
const ARCHIVE_LIMIT: usize = 4 * 1024 * 1024;
const FORMAT: &str = "xingxun-comments-v1";
const INVALID_ARCHIVE: &str = "歌曲评论文件格式无效";
const TOO_LARGE: &str = "这首歌的评论超过 4 MiB，未上传评论";

#[derive(Serialize, Debug)]
pub struct Version {
    pub id: String,
    pub count: u64,
}

#[derive(Serialize, Deserialize, Debug)]
pub struct Item {
    #[serde(flatten)]
    pub comment: Comment,
    pub hot: bool,
    pub latest: bool,
    pub replies: Vec<Comment>,
}

#[derive(Serialize, Default, Debug)]
pub struct Page {
    pub items: Vec<Item>,
    pub versions: Vec<Version>,
    pub selected: String,
    pub truncated: bool,
}

impl Page {
    fn choose(versions: Vec<Version>, version: Option<&str>) -> Result<Self, String> {
        let selected = match version.filter(|v| !v.is_empty()) {
            Some(id) if versions.iter().any(|v| v.id == id) => id.to_owned(),
            Some(_) => return Err("未找到所选歌曲版本，请重新选择".into()),
            None if versions.len() == 1 => versions[0].id.clone(),
            None => String::new(),
        };
        Ok(Self {
            versions,
            selected,
            ..Self::default()
        })
    }
}

fn open(path: &Path) -> Result<Connection, String> {
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map_err(|_| "无法打开本地评论库，请检查文件位置和读取权限")?;
    db.busy_timeout(Duration::from_secs(1))
        .map_err(|_| FAILED)?;
    db.execute_batch("PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;")
        .map_err(|_| FAILED)?;
    db.prepare("SELECT song_id, title, artist FROM songs LIMIT 0")
        .map_err(|_| INVALID)?;
    db.prepare(
        "SELECT cmid, song_id, author, content, liked_count, published_at,
                is_hot, is_new, rank_hot FROM comments LIMIT 0",
    )
    .map_err(|_| INVALID)?;
    Ok(db)
}

pub fn validate(path: &Path) -> Result<(), String> {
    open(path).map(drop)
}

fn normalize(value: &str) -> String {
    value
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
        .replace('（', "(")
        .replace('）', ")")
        .replace(" / ", " _ ")
}

// 文件名通常保留了标签中缺失的合唱歌手或版本信息，但不能推翻明确的标签匹配。
fn candidates(
    db: &Connection,
    track: &Track,
    cancelled: &dyn Fn() -> bool,
) -> Result<Vec<Version>, String> {
    let title = normalize(&track.title);
    let artist = normalize(&track.artist);
    let stem = normalize(
        track
            .path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or_default(),
    );
    let mut tags = Vec::new();
    let mut filenames = Vec::new();
    let mut query = db
        .prepare(
            "SELECT CAST(song_id AS TEXT), title, artist FROM songs
             WHERE length(song_id) BETWEEN 1 AND 256
               AND length(title) BETWEEN 1 AND 1024
               AND length(artist) BETWEEN 1 AND 1024",
        )
        .map_err(|_| INVALID)?;
    let mut rows = query.query([]).map_err(|_| FAILED)?;
    while let Some(row) = rows.next().map_err(|_| FAILED)? {
        if cancelled() {
            return Err(CANCELLED.into());
        }
        let name = normalize(&row.get::<_, String>(1).map_err(|_| INVALID)?);
        let singer = normalize(&row.get::<_, String>(2).map_err(|_| INVALID)?);
        if name.is_empty() || singer.is_empty() {
            continue;
        }
        let target = if title == name && artist == singer {
            &mut tags
        } else if stem == format!("{name} - {singer}") || stem == format!("{singer} - {name}") {
            &mut filenames
        } else {
            continue;
        };
        if target.len() <= MAX_VERSIONS {
            target.push(row.get::<_, String>(0).map_err(|_| INVALID)?);
        }
    }
    let ids = if tags.is_empty() { filenames } else { tags };
    if ids.len() > MAX_VERSIONS {
        return Err("匹配的歌曲版本过多，请检查评论库".into());
    }
    let mut count = db
        .prepare("SELECT count(*) FROM comments WHERE song_id=?1")
        .map_err(|_| FAILED)?;
    let mut versions = Vec::new();
    for id in ids {
        if cancelled() {
            return Err(CANCELLED.into());
        }
        let n = count.query_row([&id], |r| r.get(0)).map_err(|_| FAILED)?;
        versions.push(Version { id, count: n });
    }
    versions.sort_by(|a, b| b.count.cmp(&a.count).then_with(|| a.id.cmp(&b.id)));
    Ok(versions)
}

fn comment(row: &Row<'_>) -> rusqlite::Result<Comment> {
    let author: String = row.get(1)?;
    let time: u64 = row.get(4)?;
    Ok(Comment {
        author: if author.trim().is_empty() {
            "匿名用户".into()
        } else {
            author
        },
        text: row.get(2)?,
        likes: row.get(3)?,
        time: if time < 100_000_000_000 {
            time * 1000
        } else {
            time
        },
    })
}

pub fn read(
    path: &Path,
    track: &Track,
    version: Option<&str>,
    cancelled: &dyn Fn() -> bool,
) -> Result<Page, String> {
    if cancelled() {
        return Err(CANCELLED.into());
    }
    let mut db = open(path)?;
    let tx = db.transaction().map_err(|_| FAILED)?;
    let versions = candidates(&tx, track, cancelled)?;
    if versions.is_empty() {
        return Err("本地评论库里没有找到这首歌的匹配版本".into());
    }
    let mut page = Page::choose(versions, version)?;
    if !page.selected.is_empty() {
        read_items(&tx, &mut page, cancelled, false)?;
    }
    Ok(page)
}

fn read_items(
    tx: &Connection,
    page: &mut Page,
    cancelled: &dyn Fn() -> bool,
    exporting: bool,
) -> Result<(), String> {
    // 导出不按面板显示条数截断。单条评论或回复的 JSON 至少占 32 字节。
    let (item_limit, reply_limit, byte_limit) = if exporting {
        (ARCHIVE_LIMIT / 32, ARCHIVE_LIMIT / 32, ARCHIVE_LIMIT)
    } else {
        (MAX_ITEMS, MAX_REPLIES, MAX_BYTES)
    };
    let mut parents = HashMap::new();
    let mut bytes = 0;
    // 热门和最新可以是同一条评论。直接读取主表，避免按两类拼接时重复。
    let mut query = tx
        .prepare(
            "SELECT CAST(cmid AS TEXT), author, content, liked_count, published_at, is_hot, is_new
             FROM comments WHERE song_id=?1
             ORDER BY is_hot DESC, CASE WHEN is_hot=1 THEN rank_hot END, published_at DESC, cmid
             LIMIT ?2",
        )
        .map_err(|_| INVALID)?;
    let mut rows = query
        .query(rusqlite::params![page.selected, item_limit + 1])
        .map_err(|_| FAILED)?;
    while let Some(row) = rows.next().map_err(|_| FAILED)? {
        if cancelled() {
            return Err(CANCELLED.into());
        }
        let value = comment(row).map_err(|_| INVALID)?;
        bytes += value.author.len() + value.text.len();
        if page.items.len() == item_limit || bytes > byte_limit {
            page.truncated = true;
            break;
        }
        let cmid: String = row.get(0).map_err(|_| INVALID)?;
        parents.insert(cmid, page.items.len());
        page.items.push(Item {
            comment: value,
            hot: row.get(5).map_err(|_| INVALID)?,
            latest: row.get(6).map_err(|_| INVALID)?,
            replies: Vec::new(),
        });
    }
    let replies: bool = tx
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_schema
                           WHERE type='table' AND name='comment_replies')",
            [],
            |row| row.get(0),
        )
        .map_err(|_| FAILED)?;
    if replies && !parents.is_empty() {
        let mut query = tx
            .prepare(
                "SELECT CAST(parent_cmid AS TEXT), author, content, liked_count, published_at
                 FROM comment_replies WHERE song_id=?1
                 ORDER BY liked_count DESC, published_at DESC LIMIT ?2",
            )
            .map_err(|_| INVALID)?;
        let mut rows = query
            .query(rusqlite::params![page.selected, reply_limit + 1])
            .map_err(|_| FAILED)?;
        let mut scanned = 0;
        while let Some(row) = rows.next().map_err(|_| FAILED)? {
            if cancelled() {
                return Err(CANCELLED.into());
            }
            scanned += 1;
            if scanned > reply_limit {
                page.truncated = true;
                break;
            }
            let parent: String = row.get(0).map_err(|_| INVALID)?;
            if let Some(&index) = parents.get(&parent) {
                let value = comment(row).map_err(|_| INVALID)?;
                bytes += value.author.len() + value.text.len();
                if bytes > byte_limit {
                    page.truncated = true;
                    break;
                }
                page.items[index].replies.push(value);
            }
        }
    }
    Ok(())
}

// 同名 .comments.json 只包含单曲数据，不携带数据库路径、其他歌曲或查询结果缓存。
#[derive(Serialize, Deserialize)]
struct Archive {
    format: String,
    versions: Vec<Discussion>,
}

#[derive(Serialize, Deserialize)]
struct Discussion {
    id: String,
    items: Vec<Item>,
}

impl Archive {
    fn decode(data: &[u8]) -> Result<Self, String> {
        if data.len() > ARCHIVE_LIMIT {
            return Err("歌曲评论文件超过 4 MiB".into());
        }
        let archive: Self = serde_json::from_slice(data).map_err(|_| INVALID_ARCHIVE)?;
        archive.validate()?;
        Ok(archive)
    }

    fn validate(&self) -> Result<(), String> {
        let mut ids = HashSet::new();
        if self.format != FORMAT
            || !(1..=MAX_VERSIONS).contains(&self.versions.len())
            || self.versions.iter().any(|v| {
                v.id.trim().is_empty()
                    || v.id.chars().count() > 256
                    || v.id.contains(['/', '\\'])
                    || v.id.chars().any(char::is_control)
                    || !ids.insert(v.id.as_str())
            })
        {
            return Err(INVALID_ARCHIVE.into());
        }
        Ok(())
    }

    fn encode(&self) -> Result<Vec<u8>, String> {
        let bytes = serde_json::to_vec(self).map_err(|_| INVALID_ARCHIVE)?;
        if bytes.len() > ARCHIVE_LIMIT {
            return Err(TOO_LARGE.into());
        }
        Ok(bytes)
    }
}

pub fn export(
    database: Option<&Path>,
    track: &Track,
    cancelled: &dyn Fn() -> bool,
) -> Result<Option<Vec<u8>>, String> {
    if cancelled() {
        return Err(CANCELLED.into());
    }
    if let Some(path) = database.filter(|p| p.exists()) {
        // 选版本和提取各版本的正文使用同一份快照。
        let mut db = open(path)?;
        let tx = db.transaction().map_err(|_| FAILED)?;
        let mut archive = Archive {
            format: FORMAT.into(),
            versions: Vec::new(),
        };
        let mut bytes = 0;
        for version in candidates(&tx, track, cancelled)? {
            if version.count == 0 {
                continue;
            }
            let mut page = Page {
                selected: version.id,
                ..Page::default()
            };
            read_items(&tx, &mut page, cancelled, true)?;
            if page.truncated {
                return Err(TOO_LARGE.into());
            }
            let discussion = Discussion {
                id: page.selected,
                items: page.items,
            };
            bytes += serde_json::to_vec(&discussion)
                .map_err(|_| INVALID_ARCHIVE)?
                .len();
            if bytes > ARCHIVE_LIMIT {
                return Err(TOO_LARGE.into());
            }
            archive.versions.push(discussion);
        }
        if !archive.versions.is_empty() {
            archive.validate()?;
            return archive.encode().map(Some);
        }
    }
    let path = track.path.with_extension("comments.json");
    match path.symlink_metadata() {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Ok(meta) if !meta.is_file() => return Ok(None),
        Ok(meta) if meta.len() > ARCHIVE_LIMIT as u64 => return Err(TOO_LARGE.into()),
        Err(_) => return Err(FAILED.into()),
        Ok(_) => {}
    }
    let mut bytes = Vec::new();
    fs::File::open(path)
        .and_then(|f| f.take(ARCHIVE_LIMIT as u64 + 1).read_to_end(&mut bytes))
        .map_err(|_| FAILED)?;
    // 只重新编码已知字段，不能把同名的其他 JSON 文件原样上传。
    Archive::decode(&bytes)?.encode().map(Some)
}

pub fn from_archive(data: &[u8], version: Option<&str>) -> Result<Page, String> {
    let archive = Archive::decode(data)?;
    let versions = archive
        .versions
        .iter()
        .map(|v| Version {
            id: v.id.clone(),
            count: v.items.len() as u64,
        })
        .collect();
    let mut page = Page::choose(versions, version)?;
    let Some(discussion) = archive.versions.into_iter().find(|v| v.id == page.selected) else {
        return Ok(page);
    };
    let mut bytes = 0;
    let mut replies = 0;
    for mut item in discussion.items {
        bytes += item.comment.author.len() + item.comment.text.len();
        if page.items.len() == MAX_ITEMS || bytes > MAX_BYTES {
            page.truncated = true;
            break;
        }
        item.replies.retain(|reply| {
            let size = reply.author.len() + reply.text.len();
            if replies == MAX_REPLIES || bytes + size > MAX_BYTES {
                page.truncated = true;
                return false;
            }
            replies += 1;
            bytes += size;
            true
        });
        page.items.push(item);
    }
    Ok(page)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use xingxun_music::library::{Library, Source};

    pub(crate) fn track() -> Track {
        Track {
            title: "样例".into(),
            artist: "甲".into(),
            path: "样例 - 甲.flac".into(),
            album: String::new(),
            duration: 0.,
        }
    }

    pub(crate) fn fixture() -> (tempfile::TempDir, Connection) {
        let dir = tempfile::tempdir().unwrap();
        let db = Connection::open(dir.path().join("comments.sqlite")).unwrap();
        db.execute_batch(
            "PRAGMA journal_mode=WAL;
             CREATE TABLE songs(song_id TEXT PRIMARY KEY, title TEXT, artist TEXT);
             CREATE TABLE comments(cmid TEXT PRIMARY KEY, song_id TEXT, author TEXT, content TEXT,
                liked_count INTEGER, published_at INTEGER, is_hot INTEGER, is_new INTEGER, rank_hot INTEGER);
             INSERT INTO songs VALUES ('1','样例','甲'), ('2','样例 (Live)','甲 / 乙');
             INSERT INTO comments VALUES
                ('a','1','丙','甲',1,1700000000,1,1,2),
                ('b','1','丁','乙',2,1600000000,1,0,1),
                ('c','1','','丙',3,1800000000000,0,1,0),
                ('d','2','戊','丁',4,1600000000,1,0,1);",
        ).unwrap();
        (dir, db)
    }

    #[test]
    fn song_archive_keeps_versions_and_replies_without_other_songs_or_paths() {
        let (dir, db) = fixture();
        let path = dir.path().join("comments.sqlite");
        let mut song = track();
        song.path = dir.path().join("私有目录/歌曲.flac");
        db.execute_batch(
            "CREATE TABLE comment_replies(parent_cmid TEXT, song_id TEXT, author TEXT,
                 content TEXT, liked_count INTEGER, published_at INTEGER);
             INSERT INTO comment_replies VALUES ('b','1','匿名','当前回复',2,12),
                 ('b','2','匿名','无关回复',3,12);
             UPDATE comments SET content = '其他歌曲' WHERE song_id='2';
             INSERT INTO songs VALUES('3','样例','甲');
             INSERT INTO comments VALUES ('e','3','乙','另一个版本',1,12,1,0,2);",
        )
        .unwrap();
        let bytes = export(Some(&path), &song, &|| false).unwrap().unwrap();
        let text = std::str::from_utf8(&bytes).unwrap();
        for private in ["其他歌曲", "无关回复", "私有目录", "comments.sqlite"] {
            assert!(!text.contains(private));
        }
        let choices = from_archive(&bytes, None).unwrap();
        assert!(choices.items.is_empty());
        assert_eq!(choices.versions.len(), 2);
        for id in ["1", "3"] {
            let local = read(&path, &song, Some(id), &|| false).unwrap();
            let remote = from_archive(&bytes, Some(id)).unwrap();
            assert_eq!(
                serde_json::to_value(local).unwrap(),
                serde_json::to_value(remote).unwrap()
            );
        }
        assert!(from_archive(&bytes, Some("2")).is_err());
        song.title = "新歌".into();
        assert!(export(Some(&path), &song, &|| false).unwrap().is_none());
        assert_eq!(export(Some(&path), &song, &|| true).unwrap_err(), CANCELLED);
    }

    #[test]
    fn only_reencode_known_comment_fields_from_sidecars() {
        let (dir, _db) = fixture();
        let mut song = track();
        song.path = dir.path().join("样例.opus");
        assert!(export(None, &song, &|| false).unwrap().is_none());
        let bytes = export(Some(&dir.path().join("comments.sqlite")), &song, &|| false)
            .unwrap()
            .unwrap();
        let sidecar = song.path.with_extension("comments.json");
        let mut data: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        data["private"] = "其他内容".into();
        data["versions"][0]["items"][0]["location"] = "本地路径".into();
        fs::write(&sidecar, data.to_string()).unwrap();
        assert_eq!(export(None, &song, &|| false).unwrap().unwrap(), bytes);
        let version = data["versions"][0].clone();
        data["versions"].as_array_mut().unwrap().push(version);
        assert!(from_archive(data.to_string().as_bytes(), None).is_err());
        fs::write(&sidecar, r#"{"other":"irrelevant"}"#).unwrap();
        assert!(export(None, &song, &|| false).is_err());
        assert!(from_archive(&vec![0; ARCHIVE_LIMIT + 1], None).is_err());
        #[cfg(unix)]
        {
            fs::remove_file(&sidecar).unwrap();
            std::os::unix::fs::symlink(dir.path().join("comments.sqlite"), sidecar).unwrap();
            assert!(export(None, &song, &|| false).unwrap().is_none());
        }
    }

    #[test]
    fn read_wal_rank_and_optional_replies() {
        let (dir, db) = fixture();
        let path = dir.path().join("comments.sqlite");
        validate(&path).unwrap();
        let page = read(&path, &track(), None, &|| false).unwrap();
        assert_eq!(page.items.len(), 3);
        assert!(!page.truncated);
        assert_eq!(page.items[0].comment.likes, 2);
        let item = serde_json::to_value(&page.items[1]).unwrap();
        assert_eq!(item["time"], 1700000000000u64);
        assert_eq!(item["text"], "甲");
        assert!(page.items[1].hot && page.items[1].latest);
        assert_eq!(page.items[2].comment.time, 1800000000000);
        assert_eq!(page.items[2].comment.author, "匿名用户");
        db.execute_batch(
            "CREATE TABLE comment_replies(parent_cmid TEXT, song_id TEXT, author TEXT, content TEXT,
                    liked_count INTEGER, published_at INTEGER);
             INSERT INTO comment_replies VALUES ('a','2','甲','错曲',2,12), ('x','1','丙','无父',1,13),
                    ('a','1','乙','回复',7,14);"
        ).unwrap();
        let page = read(&path, &track(), None, &|| false).unwrap();
        assert_eq!(page.items.iter().map(|v| v.replies.len()).sum::<usize>(), 1);
        assert_eq!(page.items[1].replies[0].likes, 7);
        assert!(
            open(&path)
                .unwrap()
                .is_readonly(rusqlite::DatabaseName::Main)
                .unwrap()
        );
    }

    #[test]
    fn exact_tags_win_and_filename_needs_artist_and_version() {
        let (dir, db) = fixture();
        let path = dir.path().join("comments.sqlite");
        let mut song = track();
        song.path = "样例 （live） - 甲 _ 乙.ogg".into();
        assert_eq!(read(&path, &song, None, &|| false).unwrap().selected, "1");
        song.artist = "乙".into();
        assert_eq!(read(&path, &song, None, &|| false).unwrap().selected, "2");
        song.path = "样例.wav".into();
        assert!(read(&path, &song, None, &|| false).is_err());
        db.execute("INSERT INTO songs VALUES ('3','样例','甲')", [])
            .unwrap();
        let page = read(&path, &track(), None, &|| false).unwrap();
        assert!(page.selected.is_empty() && page.items.is_empty());
        assert_eq!(page.versions.len(), 2);
        assert_eq!(page.versions[0].count, 3);
        assert!(read(&path, &track(), Some("2"), &|| false).is_err());
        assert_eq!(
            read(&path, &track(), Some("1"), &|| false)
                .unwrap()
                .items
                .len(),
            3
        );
    }

    #[test]
    fn missing_invalid_cancelled_and_bounded() {
        let (dir, db) = fixture();
        let missing = dir.path().join("missing.sqlite");
        assert!(validate(&missing).is_err() && !missing.exists());
        let path = dir.path().join("comments.sqlite");
        assert_eq!(
            read(&path, &track(), None, &|| true).unwrap_err(),
            CANCELLED
        );
        db.execute_batch(
            "WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n < 500)
        INSERT INTO comments SELECT n, '1', '甲', '示例', 0, 0, 0, 1, 0 FROM seq;",
        )
        .unwrap();
        let page = read(&path, &track(), None, &|| false).unwrap();
        assert_eq!(page.items.len(), MAX_ITEMS);
        assert!(page.truncated);
        let data = export(Some(&path), &track(), &|| false).unwrap().unwrap();
        let remote = from_archive(&data, None).unwrap();
        assert_eq!(remote.versions[0].count, 503);
        assert_eq!(remote.items.len(), MAX_ITEMS);
        assert!(remote.truncated);
        db.execute(
            "UPDATE comments SET content=?1 WHERE cmid='b'",
            ["x".repeat(ARCHIVE_LIMIT)],
        )
        .unwrap();
        assert_eq!(
            export(Some(&path), &track(), &|| false).unwrap_err(),
            TOO_LARGE
        );
        db.execute("DROP TABLE comments", []).unwrap();
        assert!(validate(&path).is_err());
    }

    #[test]
    #[ignore = "指定只读评论库和曲库，检查匹配统计，不输出评论正文"]
    fn saved_library() {
        let path = std::env::var_os("XINGXUN_COMMENT_DB").unwrap();
        let file = std::env::var_os("XINGXUN_LIBRARY").unwrap();
        let library = Library::load(Path::new(&file)).unwrap();
        let path = Path::new(&path);
        validate(path).unwrap();
        let (mut matched, mut ambiguous, mut missing, mut items, mut replies) = (0, 0, 0, 0, 0);
        for song in library.songs.iter().filter(|s| s.source != Source::Demo) {
            match read(path, &song.track, None, &|| false) {
                Ok(page) if page.selected.is_empty() => ambiguous += 1,
                Ok(page) => {
                    matched += 1;
                    items += page.items.len();
                    replies += page.items.iter().map(|v| v.replies.len()).sum::<usize>();
                }
                Err(s) if s.contains("没有找到") => missing += 1,
                Err(s) => panic!("{s}"),
            }
        }
        eprintln!(
            "匹配 {matched}，多版本 {ambiguous}，未匹配 {missing}，读取 {items} 条评论和 {replies} 条回复"
        );
        assert!(matched > 0 && items > 0);
    }
}
