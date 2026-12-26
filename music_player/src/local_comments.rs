//! 只读打开已保存的 SQLite 评论库。一次请求使用同一份快照，刷新时可看到 WAL 的新提交。
use crate::comments::Comment;
use rusqlite::{Connection, OpenFlags, Row};
use serde::Serialize;
use std::{collections::HashMap, path::Path, time::Duration};
use xingxun_music::media::Track;

const INVALID: &str = "评论库格式不兼容，请选择包含歌曲和评论的 SQLite 文件";
const FAILED: &str = "无法读取本地评论，请检查文件后重试";
const CANCELLED: &str = "已取消";
const MAX_VERSIONS: usize = 100;
const MAX_ITEMS: usize = 500;
const MAX_REPLIES: usize = 1000;
const MAX_BYTES: usize = 2 * 1024 * 1024;

#[derive(Serialize, Debug)]
pub struct Version {
    pub id: String,
    pub count: u64,
}

#[derive(Serialize, Debug)]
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
    if ids.is_empty() {
        return Err("本地评论库里没有找到这首歌的匹配版本".into());
    }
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
    let mut page = Page {
        versions: candidates(&tx, track, cancelled)?,
        ..Page::default()
    };
    let selected = match version.filter(|v| !v.is_empty()) {
        Some(id) if page.versions.iter().any(|v| v.id == id) => id.to_owned(),
        Some(_) => return Err("未找到所选歌曲版本，请重新选择".into()),
        None if page.versions.len() == 1 => page.versions[0].id.clone(),
        None => return Ok(page),
    };
    page.selected = selected;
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
        .query(rusqlite::params![page.selected, MAX_ITEMS + 1])
        .map_err(|_| FAILED)?;
    while let Some(row) = rows.next().map_err(|_| FAILED)? {
        if cancelled() {
            return Err(CANCELLED.into());
        }
        let value = comment(row).map_err(|_| INVALID)?;
        bytes += value.author.len() + value.text.len();
        if page.items.len() == MAX_ITEMS || bytes > MAX_BYTES {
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
            .query(rusqlite::params![page.selected, MAX_REPLIES + 1])
            .map_err(|_| FAILED)?;
        let mut scanned = 0;
        while let Some(row) = rows.next().map_err(|_| FAILED)? {
            if cancelled() {
                return Err(CANCELLED.into());
            }
            scanned += 1;
            if scanned > MAX_REPLIES {
                page.truncated = true;
                break;
            }
            let parent: String = row.get(0).map_err(|_| INVALID)?;
            if let Some(&index) = parents.get(&parent) {
                let value = comment(row).map_err(|_| INVALID)?;
                bytes += value.author.len() + value.text.len();
                if bytes > MAX_BYTES {
                    page.truncated = true;
                    break;
                }
                page.items[index].replies.push(value);
            }
        }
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
