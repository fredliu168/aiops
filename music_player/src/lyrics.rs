use crate::media::{self, Track};
use encoding_rs::{Encoding, GBK};
use lofty::config::ParseOptions;
use lofty::prelude::{ItemKey, TaggedFileExt};
use lofty::probe::Probe;
use std::{fs, io::Read, path::Path};

pub const MAX_BYTES: usize = 1024 * 1024;
const MAX_LINES: usize = 10_000;
const MAX_WORDS: usize = 50_000;

#[derive(serde::Serialize, serde::Deserialize, Clone, Debug)]
pub struct Word {
    pub text: String,
    /// 相对于整首歌曲的秒数。增强 LRC 可能省略最后一个词的结束时间。
    pub start: f64,
    pub end: Option<f64>,
}

#[derive(serde::Serialize, serde::Deserialize, Clone, Debug)]
pub struct Line {
    pub time: Option<f64>,
    pub text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub words: Vec<Word>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub beats: Vec<f64>,
}

impl Line {
    fn shift(&mut self, delta: f64) {
        let adjust = |t: f64| (t + delta).max(0.0);
        self.time = self.time.map(adjust);
        for word in &mut self.words {
            word.start = adjust(word.start);
            word.end = word.end.map(adjust);
        }
    }
}

/// 只有音频路径时使用。已有曲目信息时可直接调用 sidecar，避免重复读取标签。
pub fn load(audio: &Path) -> Vec<Line> {
    let track = media::read_track(audio.to_owned()).unwrap_or_else(|| {
        let mut track = Track {
            path: audio.to_owned(),
            title: String::new(),
            artist: String::new(),
            album: String::new(),
            duration: 0.0,
        };
        track.fill_from_path();
        track
    });
    let lines = sidecar(&track);
    if lines.is_empty() {
        embedded(audio)
    } else {
        lines
    }
}

pub(crate) fn normalize(name: &str) -> String {
    name.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
        .replace(" -", "-")
        .replace("- ", "-")
}

pub(crate) fn lrc_stem(name: &str) -> Option<&str> {
    if name.contains(['/', '\\', '\0', ':']) || name.starts_with("._") {
        return None;
    }
    let (stem, ext) = name.rsplit_once('.')?;
    (!stem.trim().is_empty()
        && ["lrc", "elrc", "yrc"]
            .iter()
            .any(|allowed| ext.eq_ignore_ascii_case(allowed)))
    .then_some(stem)
}

/// 本地和远程均只匹配实际列出的文件名，不用标签拼接路径。
/// 同一优先级下出现两个不同候选时不做猜测。
pub fn best_sidecar<'a>(
    track: &Track,
    candidates: impl IntoIterator<Item = &'a str>,
) -> Option<&'a str> {
    let audio = track.path.file_stem()?.to_str()?;
    let stem = normalize(audio);
    let title = normalize(&track.title);
    let artist = normalize(&track.artist);
    let with_artist = !artist.is_empty() && artist != "未知歌手" && !title.is_empty();
    let artist_first = format!("{artist}-{title}");
    let title_first = format!("{title}-{artist}");
    let mut best = None;
    let mut priority = (0, false);
    for name in candidates {
        let Some(raw) = lrc_stem(name) else { continue };
        if raw == audio && name.ends_with(".lrc") {
            return Some(name);
        }
        let key = normalize(raw);
        let rank = if raw == audio {
            4
        } else if key == stem {
            3
        } else if with_artist && (key == artist_first || key == title_first) {
            2
        } else if key == title {
            1
        } else {
            continue;
        };
        let rank = (
            rank,
            Path::new(name)
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("lrc")),
        );
        if rank > priority {
            priority = rank;
            best = Some(name);
        } else if rank == priority && best != Some(name) {
            best = None;
        }
    }
    best
}

/// 写入前逐个检查，多个同等优先级的候选也要保护。
pub fn matches_sidecar(track: &Track, name: &str) -> bool {
    lrc_stem(name).is_some() && best_sidecar(track, [name]).is_some()
}

pub fn sidecar(track: &Track) -> Vec<Line> {
    sidecar_except(track, None)
}

/// 自动导出的副本与缓存完全一致时继续寻找其他来源，用户修改过的 LRC 照常读取。
pub fn sidecar_except(track: &Track, exported: Option<&[u8]>) -> Vec<Line> {
    let exact = track.path.with_extension("lrc");
    if exact.symlink_metadata().is_ok_and(|m| m.is_file()) {
        let Some(bytes) = read_bytes(&exact) else {
            return vec![];
        };
        if exported != Some(&bytes) {
            return decode(&bytes);
        }
    }
    let Some(parent) = track.path.parent() else {
        return vec![];
    };
    let directory = if parent.as_os_str().is_empty() {
        Path::new(".")
    } else {
        parent
    };
    let Ok(entries) = directory.read_dir() else {
        return vec![];
    };
    let names: Vec<_> = entries
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            lrc_stem(&name)?;
            if exact.file_name()? == name.as_str() {
                return None;
            }
            entry.file_type().ok()?.is_file().then_some(name)
        })
        .collect();
    best_sidecar(track, names.iter().map(String::as_str))
        .map(|name| read_sidecar(&directory.join(name)))
        .unwrap_or_default()
}

fn read_sidecar(path: &Path) -> Vec<Line> {
    read_bytes(path).map_or_else(Vec::new, |bytes| decode(&bytes))
}

pub fn read_bytes(path: &Path) -> Option<Vec<u8>> {
    if !path
        .symlink_metadata()
        .is_ok_and(|m| m.is_file() && m.len() <= MAX_BYTES as u64)
    {
        return None;
    }
    let mut bytes = Vec::new();
    fs::File::open(path)
        .ok()?
        .take(MAX_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    (bytes.len() <= MAX_BYTES).then_some(bytes)
}

/// 优先显示带时间标签的歌词。ID3v2 的 USLT 中也可能直接存放 LRC 文本。
pub fn embedded(audio: &Path) -> Vec<Line> {
    let options = ParseOptions::new()
        .read_cover_art(false)
        .read_properties(false);
    let file = Probe::open(audio)
        .ok()
        .and_then(|probe| probe.options(options).guess_file_type().ok())
        .and_then(|probe| probe.read().ok());
    let Some(file) = file else { return vec![] };
    let mut plain = Vec::new();
    for key in [ItemKey::Lyrics, ItemKey::UnsyncLyrics] {
        for text in file.tags().iter().flat_map(|tag| tag.get_strings(key)) {
            let lines = parse(text);
            if lines.first().is_some_and(|line| line.time.is_some()) {
                return lines;
            }
            if plain.is_empty() {
                plain = lines;
            }
        }
    }
    plain
}

pub fn decode(bytes: &[u8]) -> Vec<Line> {
    if bytes.len() > MAX_BYTES {
        return vec![];
    }
    let (encoding, skip) = if let Some(bom) = Encoding::for_bom(bytes) {
        bom
    } else if let Ok(text) = std::str::from_utf8(bytes) {
        return parse(text);
    } else {
        (GBK, 0)
    };
    encoding
        .decode_without_bom_handling_and_without_replacement(&bytes[skip..])
        .map(|text| parse(&text))
        .unwrap_or_default()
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

// 只在有限范围内查找闭合符，避免一长串未闭合的标签反复扫描整行。
fn tags(text: &str, left: char, right: u8) -> impl Iterator<Item = (usize, usize, &str)> {
    text.match_indices(left).filter_map(move |(at, _)| {
        let begin = at + left.len_utf8();
        let len = text.as_bytes()[begin..]
            .iter()
            .take(36)
            .position(|&b| b == right)?;
        Some((at, begin + len + 1, &text[begin..begin + len]))
    })
}

fn enhanced_words(text: &str, mut start: f64) -> Option<Vec<Word>> {
    let mut words = Vec::new();
    let mut from = 0;
    for (at, after, tag) in tags(text, '<', b'>') {
        let Some(time) = timestamp(tag) else { continue };
        // 首个词可以直接使用行时间，行尾的时间标记只用于结束最后一个词。
        if at > from {
            words.push(Word {
                text: text[from..at].into(),
                start,
                end: Some(time),
            });
        }
        start = time;
        from = after;
    }
    if from == 0 {
        return None;
    }
    if from < text.len() {
        words.push(Word {
            text: text[from..].into(),
            start,
            end: None,
        });
    }
    Some(words)
}

fn milliseconds(tag: &str) -> Option<(f64, f64)> {
    let (start, length) = tag.split_once(',')?;
    let start = start.parse::<u32>().ok()?;
    let end = start.checked_add(length.parse::<u32>().ok()?)?;
    Some((start as f64 / 1000., end as f64 / 1000.))
}

/// 仅处理明文。时间在词前时为 (起始毫秒,时长,标记)，在词后时为 (起始毫秒,时长)。
fn millisecond_words(text: &str) -> Option<Vec<Word>> {
    let prefix = text.starts_with('(');
    let mut marks = tags(text, '(', b')')
        .filter_map(|(at, after, tag)| {
            let pair = if prefix {
                let (pair, flag) = tag.rsplit_once(',')?;
                flag.parse::<u32>().ok()?;
                pair
            } else {
                tag
            };
            Some((at, after, milliseconds(pair)?))
        })
        .peekable();
    let mut words = Vec::new();
    let mut from = 0;
    while let Some((at, after, (start, end))) = marks.next() {
        let word = if prefix {
            if words.is_empty() && at != 0 {
                return None;
            }
            &text[after..marks.peek().map_or(text.len(), |m| m.0)]
        } else {
            &text[from..at]
        };
        if word.is_empty() {
            return None;
        }
        words.push(Word {
            text: word.into(),
            start,
            end: Some(end),
        });
        from = after;
    }
    if words.is_empty() || (!prefix && from != text.len()) {
        return None;
    }
    Some(words)
}

pub fn parse(input: &str) -> Vec<Line> {
    if input.len() > MAX_BYTES || input.contains('\0') {
        return vec![];
    }
    let input = input.trim_start_matches('\u{feff}');
    let mut lines = Vec::new();
    let mut offset = 0;
    let mut remaining = MAX_BYTES;
    let mut remaining_words = MAX_WORDS;
    let mut times = Vec::new();
    for mut text in input.lines().map(str::trim) {
        times.clear();
        let mut words = None;
        while let Some((tag, rest)) = text.strip_prefix('[').and_then(|s| s.split_once(']')) {
            if let Some(time) = timestamp(tag) {
                if times.len() == MAX_LINES {
                    return vec![];
                }
                times.push(Some(time));
            } else if times.is_empty()
                && let Some((start, _)) = milliseconds(tag)
                && let Some(parsed) = millisecond_words(rest.trim_start())
            {
                times.push(Some(start));
                words = Some(parsed);
                text = rest.trim_start();
                break;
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
            times.push(
                text.strip_prefix('<')
                    .and_then(|s| s.split_once('>'))
                    .and_then(|(tag, _)| timestamp(tag)),
            );
        }
        // 一行可以有多个时间标签，展开后也要限制文本总量。
        if lines.len() + times.len() > MAX_LINES || text.len() > remaining / times.len() {
            return vec![];
        }
        remaining -= text.len() * times.len();
        let base = times[0];
        let words = words.or_else(|| base.and_then(|t| enhanced_words(text, t)));
        let clean = match &words {
            Some(words) => words.iter().map(|w| w.text.as_str()).collect::<String>(),
            None => text.to_owned(),
        };
        if clean.trim().is_empty() {
            continue;
        }
        let mut words = words.unwrap_or_default();
        // 时间倒退时保留可读的行文本，让界面按普通逐行歌词处理。
        if words.iter().any(|w| w.end.is_some_and(|end| end < w.start))
            || words.windows(2).any(|pair| pair[0].start > pair[1].start)
            || words.first().is_some_and(|w| Some(w.start) < base)
        {
            words.clear();
        }
        if words.len() > remaining_words / times.len() {
            return vec![];
        }
        remaining_words -= words.len() * times.len();
        let first = lines.len();
        lines.push(Line {
            time: base,
            text: clean,
            words,
            beats: Vec::new(),
        });
        // 多个行标签共用一句歌词，逐词时间跟随行时间一起平移。
        if let Some(base) = base {
            for &time in times[1..].iter().flatten() {
                let mut line = lines[first].clone();
                line.shift(time - base);
                line.time = Some(time);
                lines.push(line);
            }
        }
    }
    if lines.iter().any(|line| line.time.is_some()) {
        lines.retain(|line| line.time.is_some());
        lines.sort_by(|a, b| a.time.partial_cmp(&b.time).unwrap());
        // LRC 的正偏移量表示提前显示，单位是毫秒。标签也可能在文件末尾。
        if offset != 0 {
            for line in &mut lines {
                line.shift(-(offset as f64) / 1000.0);
            }
        }
    }
    lines
}

#[cfg(test)]
mod tests {
    use super::*;

    fn track(path: &Path) -> Track {
        Track {
            path: path.into(),
            title: "测试 A".into(),
            artist: "歌手 B".into(),
            album: "专辑".into(),
            duration: 1.0,
        }
    }

    #[test]
    fn match_prefers_filename_then_artist_then_title() {
        let song = track(Path::new("专辑/01 Demo.flac"));
        let title = " 测试  a .lRc";
        let artist_first = "歌手 b -测试 A.Lrc";
        let title_first = "测试 A- 歌手 B.lrc";
        let normalized = "01   demo.LRC";
        assert_eq!(best_sidecar(&song, [title]), Some(title));
        for name in [artist_first, title_first] {
            assert_eq!(best_sidecar(&song, [title, name]), Some(name));
        }
        assert_eq!(
            best_sidecar(&song, [artist_first, title_first, title]),
            None
        );
        assert_eq!(
            best_sidecar(&song, [artist_first, title_first, normalized]),
            Some(normalized)
        );
        assert_eq!(
            best_sidecar(&song, [normalized, "01 Demo.LRC"]),
            Some("01 Demo.LRC")
        );
        assert_eq!(
            best_sidecar(&song, ["01 Demo.LRC", "01 Demo.lrc"]),
            Some("01 Demo.lrc")
        );
    }

    #[test]
    fn use_only_existing_sibling_files_and_reject_path_fragments() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("专辑");
        fs::create_dir(&folder).unwrap();
        let mut song = track(&folder.join("01.flac"));
        let outside = dir.path().join("01.lrc");
        fs::write(&outside, "其他目录").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(&outside, folder.join("01.lrc")).unwrap();
        for name in [
            "../01.lrc",
            "/01.lrc",
            r"..\01.lrc",
            "C:01.lrc",
            "01.txt",
            "01.lrc.bak",
        ] {
            assert_eq!(best_sidecar(&song, [name]), None);
        }
        song.title = "../01".into();
        assert_eq!(best_sidecar(&song, ["../01.lrc"]), None);
        assert!(sidecar(&song).is_empty());
        song.title = "测试 A".into();
        fs::write(folder.join("测试  a - 歌手 b.LRc"), "正确候选").unwrap();
        assert_eq!(sidecar(&song)[0].text, "正确候选");
    }

    #[test]
    fn read_embedded_id3_text_and_prefer_sibling() {
        use lofty::prelude::TagExt;
        use lofty::tag::{Tag, TagType};
        let dir = tempfile::tempdir().unwrap();
        let audio = dir.path().join("01.wav");
        // 8 kHz 单声道 PCM 静音。
        let mut wav = b"RIFF\xa4\x3e\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0\x40\x1f\0\0\x80\x3e\0\0\x02\0\x10\0data\x80\x3e\0\0".to_vec();
        wav.resize(44 + 16_000, 0);
        fs::write(&audio, wav).unwrap();
        assert!(embedded(&audio).is_empty());

        let mut tag = Tag::new(TagType::Id3v2);
        tag.insert_text(ItemKey::UnsyncLyrics, "测试甲\n测试乙".into());
        tag.save_to_path(&audio, Default::default()).unwrap();
        let lines = embedded(&audio);
        assert_eq!(lines[1].text, "测试乙");
        assert!(lines[1].time.is_none());
        tag.insert_text(ItemKey::UnsyncLyrics, "[00:03]测试".into());
        tag.save_to_path(&audio, Default::default()).unwrap();
        assert_eq!(load(&audio)[0].time, Some(3.0));
        fs::write(audio.with_extension("lrc"), "[00:01]同名").unwrap();
        assert_eq!(load(&audio)[0].time, Some(1.0));
    }

    #[test]
    fn decode_utf16_and_ignore_invalid_or_oversized_data() {
        let bytes: Vec<_> = "\u{feff}[00:01]测试"
            .encode_utf16()
            .flat_map(u16::to_le_bytes)
            .collect();
        assert_eq!(decode(&bytes)[0].text, "测试");
        assert!(decode(&[0xff, 0xfe, 0x61]).is_empty());
        assert!(decode(b"\0a").is_empty());
        assert!(decode(&vec![b'a'; MAX_BYTES + 1]).is_empty());
    }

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
    fn enhanced_lrc_preserves_spacing_and_shifts_repeated_words() {
        let lines = parse(
            "[00:01.00][00:08.00]<00:01.25>甲<00:01.50> hello <00:02>乙<00:02.75>\n[offset:+250]",
        );
        assert_eq!(lines.len(), 2);
        for (line, start) in lines.iter().zip([1., 8.]) {
            assert_eq!(line.time, Some(start - 0.25));
            assert_eq!(line.text, "甲 hello 乙");
            let parts: Vec<_> = line
                .words
                .iter()
                .map(|w| (w.text.as_str(), w.start, w.end))
                .collect();
            assert_eq!(
                parts,
                [
                    ("甲", start, Some(start + 0.25)),
                    (" hello ", start + 0.25, Some(start + 0.75)),
                    ("乙", start + 0.75, Some(start + 1.5)),
                ]
            );
        }
    }

    #[test]
    fn optional_first_and_final_markers_and_mixed_sources() {
        let lines = parse(
            "[00:00.1]甲<00:00.5>乙\n<00:02.115>丙<00:02.5>\n[00:03]普通行 <b>\n[offset:+200]",
        );
        assert_eq!(lines[0].words[0].start, 0.);
        assert_eq!(lines[0].words[0].end, Some(0.3));
        assert_eq!(lines[0].words[1].end, None);
        assert!((lines[1].words[0].start - 1.915).abs() < 1e-6);
        assert_eq!(lines[1].words[0].text, "丙");
        let plain = serde_json::to_value(&lines[2]).unwrap();
        assert_eq!(plain["text"], "普通行 <b>");
        assert!(plain.get("words").is_none() && plain.get("beats").is_none());
        assert_eq!(parse("纯文本")[0].text, "纯文本");
    }

    #[test]
    fn millisecond_tags_before_and_after_words_keep_silent_gaps() {
        for text in [
            "[1000,1000](1000,250,0)甲(1500,500,0)乙",
            "[1000,1000]甲(1000,250)乙(1500,500)",
        ] {
            let line = &parse(text)[0];
            assert_eq!(line.time, Some(1.));
            assert_eq!(line.text, "甲乙");
            assert_eq!(line.words.len(), 2);
            assert_eq!(line.words[0].end, Some(1.25));
            assert_eq!(line.words[1].start, 1.5);
            assert_eq!(line.words[1].end, Some(2.));
        }
    }

    #[test]
    fn invalid_timing_keeps_readable_text_and_caps_expansion() {
        let line = &parse("[00:01]甲<00:02>乙<00:01.5>")[0];
        assert_eq!(line.text, "甲乙");
        assert!(line.words.is_empty());
        assert!(parse("[00:00]<00:01><00:02>").is_empty());
        let raw = "[00:01]".repeat(MAX_LINES) + &"<00:01>甲".repeat(6);
        assert!(parse(&raw).is_empty());
        assert!(milliseconds("4294967295,1").is_none());
    }

    #[test]
    fn plain_text_lyric_extensions_keep_existing_lrc_priority() {
        let song = track(Path::new("01.flac"));
        let yrc = "01.yrc";
        let elrc = "01.ELRC";
        let lrc = "01.LRC";
        assert_eq!(best_sidecar(&song, [elrc]), Some(elrc));
        assert_eq!(best_sidecar(&song, [yrc]), Some(yrc));
        assert_eq!(best_sidecar(&song, [yrc, lrc, elrc]), Some(lrc));
        assert_eq!(best_sidecar(&song, ["01.bin", "01.yrc.mp3"]), None);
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
