//! 对外写普通逐行 LRC。词级时间和节拍仍由独立的识别缓存保留。
use super::Store;
use std::{
    fmt::Write as _,
    fs,
    io::{self, Write},
    path::Path,
    time::SystemTime,
};
use xingxun_music::{
    lyrics::{self, Line},
    media::Track,
};

pub(super) fn render(lines: &[Line]) -> Option<Vec<u8>> {
    let mut text = String::from("[by:星巡音乐 AI]\n");
    let header = text.len();
    for line in lines {
        let Some(time) = line.time.filter(|t| t.is_finite() && *t >= 0.) else {
            continue;
        };
        let value = line.text.trim();
        if value.is_empty() {
            continue;
        }
        // 先对整段时间取整，再拆分，避免产生 00:60.00。
        let ticks = (time * 100.).round() as u64;
        writeln!(
            text,
            "[{:02}:{:02}.{:02}]{}",
            ticks / 6000,
            (ticks / 100) % 60,
            ticks % 100,
            value.replace(['\r', '\n', '\0'], " ")
        )
        .ok()?;
        if text.len() > lyrics::MAX_BYTES {
            return None;
        }
    }
    (text.len() > header).then(|| text.into_bytes())
}

pub(super) fn create_local(
    store: &Store,
    track: &Track,
    stamp: Option<(u64, SystemTime)>,
    data: &[u8],
) -> io::Result<bool> {
    if store.local.as_ref() != Some(&track.path) || stamp.is_none() || stamp != store.stamp() {
        return Ok(false);
    }
    let target = track.path.with_extension("lrc");
    // 符号链接、目录、空文件和读不出的歌词都占用文件名。
    match target.symlink_metadata() {
        Ok(_) => return Ok(false),
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    let parent = target
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    for entry in fs::read_dir(parent)? {
        let name = entry?.file_name();
        if let Some(name) = name.to_str()
            && lyrics::matches_sidecar(track, name)
        {
            return Ok(false);
        }
    }
    // 即使目录扫描后有人抢先保存，也绝不替换已有文件。
    let mut tmp = tempfile::NamedTempFile::new_in(parent)?;
    tmp.write_all(data)?;
    tmp.as_file().sync_all()?;
    if stamp != store.stamp() {
        return Ok(false);
    }
    match tmp.persist_noclobber(target) {
        Ok(_) => Ok(true),
        Err(e) if e.error.kind() == io::ErrorKind::AlreadyExists => Ok(false),
        Err(e) => Err(e.error),
    }
}
