use std::{fs, io::Read, path::Path};

const MAX_BYTES: usize = 1024 * 1024;
const MAX_LINES: usize = 10_000;

#[derive(serde::Serialize, Debug)]
pub struct Line {
    pub time: Option<f64>,
    pub text: String,
}

/// 只读取音频文件旁边的同名歌词。缺失或无法读取时由界面显示无歌词。
pub fn load(audio: &Path) -> Vec<Line> {
    let Some(path) = ["lrc", "LRC"]
        .map(|ext| audio.with_extension(ext))
        .into_iter()
        .find(|path| path.is_file())
    else {
        return vec![];
    };
    let mut bytes = Vec::new();
    let result = fs::File::open(path)
        .and_then(|file| file.take(MAX_BYTES as u64 + 1).read_to_end(&mut bytes));
    if result.is_err() || bytes.len() > MAX_BYTES {
        return vec![];
    }
    match std::str::from_utf8(&bytes) {
        Ok(text) => parse(text.trim_start_matches('\u{feff}')),
        Err(_) => parse(&encoding_rs::GBK.decode(&bytes).0),
    }
}

fn timestamp(tag: &str) -> Option<f64> {
    let (minutes, rest) = tag.split_once(':')?;
    let (seconds, fraction) = rest.split_once(['.', ':']).unwrap_or((rest, "0"));
    let minutes = minutes.parse::<u32>().ok()?;
    let seconds = seconds.parse::<u8>().ok()?;
    if seconds >= 60 || fraction.len() > 3 || !fraction.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let millis = fraction.parse::<u32>().ok()? * 10u32.pow(3 - fraction.len() as u32);
    Some(minutes as f64 * 60.0 + seconds as f64 + millis as f64 / 1000.0)
}

fn parse(input: &str) -> Vec<Line> {
    let mut lines = Vec::new();
    let mut offset = 0;
    let mut remaining = MAX_BYTES;
    let mut times = Vec::new();
    for mut text in input.lines().map(str::trim) {
        times.clear();
        while let Some((tag, rest)) = text.strip_prefix('[').and_then(|s| s.split_once(']')) {
            if let Some(time) = timestamp(tag) {
                if times.len() == MAX_LINES {
                    return vec![];
                }
                times.push(Some(time));
            } else if let Some((key, value)) = tag.split_once(':')
                && key.bytes().all(|b| b.is_ascii_alphabetic())
            {
                if key.eq_ignore_ascii_case("offset") {
                    offset = value.trim().parse::<i32>().unwrap_or(offset);
                }
            } else {
                break;
            }
            text = rest.trim_start();
        }
        if text.is_empty() {
            continue;
        }
        if times.is_empty() {
            times.push(None);
        }
        // 一行可以有多个时间标签，展开后也要限制文本总量。
        if lines.len() + times.len() > MAX_LINES || text.len() > remaining / times.len() {
            return vec![];
        }
        remaining -= text.len() * times.len();
        lines.extend(times.iter().map(|&time| Line {
            time,
            text: text.to_owned(),
        }));
    }
    if lines.iter().any(|line| line.time.is_some()) {
        lines.retain(|line| line.time.is_some());
        lines.sort_by(|a, b| a.time.partial_cmp(&b.time).unwrap());
        // LRC 的正偏移量表示提前显示，单位是毫秒。标签也可能在文件末尾。
        for line in &mut lines {
            line.time = line.time.map(|t| (t - offset as f64 / 1000.0).max(0.0));
        }
    }
    lines
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sorted_timestamps_and_global_offset() {
        let lines = parse(
            "[ar:测试]\n[01:00][00:02.50]甲\n备注\n[00:00.1]乙\n[00:02.500]丙\n[offset:+250]",
        );
        let actual: Vec<_> = lines.iter().map(|l| (l.time, l.text.as_str())).collect();
        assert_eq!(
            actual,
            [
                (Some(0.0), "乙"),
                (Some(2.25), "甲"),
                (Some(2.25), "丙"),
                (Some(59.75), "甲")
            ]
        );
        assert_eq!(parse("[offset:-500]\n[00:01:25]测试")[0].time, Some(1.75));
    }

    #[test]
    fn reads_bom_and_gbk_sidecars() {
        let dir = tempfile::tempdir().unwrap();
        let audio = dir.path().join("测试.01.flac");
        assert!(load(&audio).is_empty());
        let path = audio.with_extension("LRC");
        fs::write(&path, "\u{feff}[00:02]测试甲\r\n").unwrap();
        assert_eq!(load(&audio)[0].time, Some(2.0));
        fs::write(
            &path,
            encoding_rs::GBK.encode("[ti:标题]\n测试乙\n测试丙").0,
        )
        .unwrap();
        let lines = load(&audio);
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0].text, "测试乙");
        assert!(lines[0].time.is_none());
    }

    #[test]
    fn repeated_tags_cannot_expand_one_line_without_limit() {
        let text = "[00:01]".repeat(2000) + &"x".repeat(1024);
        assert!(parse(&text).is_empty());
    }
}
