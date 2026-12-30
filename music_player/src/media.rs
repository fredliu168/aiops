use std::collections::{BTreeSet, HashSet};
use std::fs::File;
use std::io::{Cursor, Read};
use std::path::{Path, PathBuf};

use base64::{Engine, engine::general_purpose::STANDARD};
use image::{ImageReader, Limits, codecs::jpeg::JpegEncoder};
use lofty::config::ParseOptions;
use lofty::file::FileType;
use lofty::picture::PictureType;
use lofty::prelude::{AudioFile, ItemKey, TaggedFileExt};
use lofty::probe::Probe;
use serde::{Deserialize, Serialize};
use walkdir::WalkDir;

pub const EXTENSIONS: &[&str] = &[
    "mp3", "flac", "wav", "m4a", "m4b", "aac", "ogg", "oga", "aif", "aiff", "mp2", "mp1",
];

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Track {
    pub path: PathBuf,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub duration: f64,
}

#[derive(Default)]
pub struct Scan {
    pub tracks: Vec<Track>,
    pub folders: Vec<PathBuf>,
    pub skipped: usize,
    pub failed: usize,
}

fn is_audio_path(path: &Path) -> bool {
    path.extension().is_some_and(|ext| {
        EXTENSIONS
            .iter()
            .any(|allowed| ext.eq_ignore_ascii_case(allowed))
    }) && !path
        .file_name()
        .is_some_and(|s| s.as_encoded_bytes().starts_with(b"._"))
}

/// 保留所选文件的顺序，目录内按文件名遍历。已有曲目也使用规范化的绝对路径。
pub fn scan(paths: Vec<PathBuf>, mut existing: HashSet<PathBuf>) -> Scan {
    let mut result = Scan::default();
    for root in paths {
        if root.is_dir()
            && let Ok(path) = root.canonicalize()
            && path.to_str().is_some()
            && path.read_dir().is_ok()
        {
            // 即使暂时没有可播放的音乐，也记住用户明确选择的目录。
            result.folders.push(path);
        }
        result.visit(WalkDir::new(root).sort_by_file_name(), &mut existing);
    }
    result
}

/// 手动添加的目录递归查找，单曲及旧版曲库仅查同级文件。移出的歌曲不扩展扫描范围。
pub fn refresh(
    folders: Vec<PathBuf>,
    mut existing: HashSet<PathBuf>,
    excluded: HashSet<PathBuf>,
) -> Scan {
    let recursive: BTreeSet<_> = folders.into_iter().collect();
    let parents: BTreeSet<_> = existing
        .iter()
        .filter_map(|path| path.parent().map(Path::to_owned))
        .collect();
    existing.extend(excluded);
    let mut result = Scan::default();
    for root in recursive.union(&parents) {
        if root.ancestors().skip(1).any(|dir| recursive.contains(dir)) {
            continue;
        }
        // 已保存的根目录都是规范化绝对路径，不跟随之后替换的符号链接。
        if !root.is_dir() || root.canonicalize().as_ref().ok() != Some(root) {
            result.failed += 1;
            continue;
        }
        let mut walker = WalkDir::new(root);
        if !recursive.contains(root) {
            walker = walker.max_depth(1);
        }
        let entries = walker
            .follow_root_links(false)
            .sort_by_file_name()
            .into_iter()
            .filter_entry(|e| {
                e.depth() == 0 || !e.file_name().as_encoded_bytes().starts_with(b".")
            });
        result.visit(entries, &mut existing);
    }
    result
}

impl Scan {
    fn visit(
        &mut self,
        entries: impl IntoIterator<Item = walkdir::Result<walkdir::DirEntry>>,
        existing: &mut HashSet<PathBuf>,
    ) {
        for entry in entries {
            let Ok(entry) = entry else {
                self.failed += 1;
                continue;
            };
            if !entry.file_type().is_file() || !is_audio_path(entry.path()) {
                continue;
            }
            if existing.contains(entry.path()) {
                self.skipped += 1;
                continue;
            }
            let Ok(path) = entry.path().canonicalize() else {
                self.failed += 1;
                continue;
            };
            if !existing.insert(path.clone()) {
                self.skipped += 1;
            } else if let Some(track) = read_track(path) {
                self.tracks.push(track);
            } else {
                self.failed += 1;
            }
        }
    }
}

pub fn read_track(path: PathBuf) -> Option<Track> {
    read_track_as(&path, &path)
}

/// 远程音乐的缓存文件名是随机的，曲库和缺失标签的回退值使用服务端路径。
pub fn read_track_as(file_path: &Path, path: &Path) -> Option<Track> {
    // 曲库和界面使用 JSON，单个非 UTF-8 路径不应导致整个曲库保存失败。
    path.to_str()?;
    let file = Probe::open(file_path)
        .ok()?
        .options(ParseOptions::new().read_cover_art(false))
        .guess_file_type()
        .ok()?
        .read()
        .ok()?;
    if !matches!(
        file.file_type(),
        FileType::Mpeg
            | FileType::Flac
            | FileType::Wav
            | FileType::Mp4
            | FileType::Aac
            | FileType::Vorbis
            | FileType::Aiff
    ) || file.properties().duration().is_zero()
    {
        return None;
    }

    let field = |key| {
        file.primary_tag()
            .into_iter()
            .chain(file.tags())
            .filter_map(|tag| tag.get_string(key))
            .map(str::trim)
            .find(|value| !value.is_empty())
    };
    let mut track = Track {
        title: field(ItemKey::TrackTitle).unwrap_or_default().into(),
        artist: field(ItemKey::TrackArtist).unwrap_or_default().into(),
        album: field(ItemKey::AlbumTitle).unwrap_or_default().into(),
        duration: file.properties().duration().as_secs_f64(),
        path: path.to_owned(),
    };
    track.fill_from_path();
    Some(track)
}

impl Track {
    pub fn fill_from_path(&mut self) {
        let stem = self
            .path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or_default()
            .trim();
        let (artist, title) = stem
            .split_once(" - ")
            .map(|(a, t)| (a.trim(), t.trim()))
            .filter(|(a, t)| !a.is_empty() && !t.is_empty())
            .unwrap_or(("未知歌手", stem));
        if self.title.is_empty() {
            self.title = title.into();
        }
        if self.artist.is_empty() {
            self.artist = artist.into();
        }
        if self.album.is_empty() {
            self.album = "未知专辑".into();
        }
    }
}

pub const MAX_COVER_BYTES: u64 = 16 * 1024 * 1024;

/// 配套文件使用音频的文件名，只需传递扩展名和原始内容。
pub type Sidecar = (String, Vec<u8>);

/// 远程音频缓存的文件名与原曲无关，只读取音频中的图片。
pub fn embedded_cover(path: &Path) -> Option<String> {
    if !path.symlink_metadata().ok()?.is_file() {
        return None;
    }
    let file = Probe::open(path)
        .ok()?
        .options(ParseOptions::new().read_properties(false))
        .guess_file_type()
        .ok()?
        .read()
        .ok()?;
    let pictures = file.tags().iter().flat_map(|tag| tag.pictures());
    let (front, others) =
        pictures.partition::<Vec<_>, _>(|p| p.pic_type() == PictureType::CoverFront);
    front
        .into_iter()
        .chain(others)
        .find_map(|p| thumbnail(p.data()))
}

fn cover_stem(name: &str) -> Option<&str> {
    if name.contains(['/', '\\', '\0', ':']) || name.starts_with("._") {
        return None;
    }
    let (stem, extension) = name.rsplit_once('.')?;
    let supported = ["jpg", "jpeg", "png", "webp"]
        .iter()
        .any(|ext| extension.eq_ignore_ascii_case(ext));
    (supported && !stem.trim().is_empty()).then_some(stem)
}

pub fn is_cover_name(name: &str) -> bool {
    cover_stem(name).is_some()
}

fn cover_key(name: &str) -> String {
    name.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

/// 通用文件名只能代表专用目录里的曲目。无法获得曲目数量时也要求目录名与专辑一致。
pub(crate) fn allow_generic_cover(track: &Track, audio_count: usize) -> bool {
    let Some(dirname) = track
        .path
        .parent()
        .and_then(Path::file_name)
        .and_then(|s| s.to_str())
    else {
        return false;
    };
    let folder = cover_key(dirname);
    if matches!(
        folder.as_str(),
        "downloads"
            | "download"
            | "desktop"
            | "documents"
            | "music"
            | "my music"
            | "下载"
            | "下載"
            | "下载项目"
            | "下載項目"
            | "桌面"
            | "文档"
            | "文檔"
            | "文件"
            | "音乐"
            | "音樂"
            | "我的音乐"
            | "我的音樂"
    ) {
        return false;
    }
    audio_count == 1 || (crate::artwork::known_album(track) && folder == cover_key(&track.album))
}

/// 传入同一目录中的普通文件名，按音频扩展名统计曲数，无需打开其他歌曲。
fn directory_covers<T: AsRef<str>>(
    track: &Track,
    names: impl IntoIterator<Item = T>,
) -> impl Iterator<Item = T> {
    let mut audio_count = 0;
    let mut images = Vec::new();
    for name in names {
        if is_audio_path(Path::new(name.as_ref())) {
            audio_count += 1;
        } else if is_cover_name(name.as_ref()) {
            images.push(name);
        }
    }
    ranked_covers(track, images, allow_generic_cover(track, audio_count))
}

pub fn best_cover<'a>(
    track: &Track,
    candidates: impl IntoIterator<Item = &'a str>,
) -> Option<&'a str> {
    directory_covers(track, candidates).next()
}

/// 同目录内只保留各优先级的唯一文件。多个同级候选有歧义时跳过该级。
pub(crate) fn ranked_covers<T: AsRef<str>>(
    track: &Track,
    candidates: impl IntoIterator<Item = T>,
    allow_generic: bool,
) -> impl Iterator<Item = T> {
    let audio = track
        .path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or_default();
    let album = if crate::artwork::known_album(track) {
        &track.album
    } else {
        ""
    };
    let mut levels =
        Vec::from([audio, &track.title, album].map(|key| (cover_key(key), None::<T>, false)));
    if allow_generic {
        levels.extend(["cover", "folder", "front", "album"].map(|key| (key.into(), None, false)));
    }
    for name in candidates {
        let Some(stem) = cover_stem(name.as_ref()) else {
            continue;
        };
        let key = cover_key(stem);
        if let Some((_, choice, ambiguous)) = levels.iter_mut().find(|(k, _, _)| *k == key) {
            if let Some(previous) = choice {
                *ambiguous |= previous.as_ref() != name.as_ref();
            } else {
                *choice = Some(name);
            }
        }
    }
    levels
        .into_iter()
        .filter_map(|(_, choice, ambiguous)| choice.filter(|_| !ambiguous))
}

pub fn local_cover(track: &Track) -> Option<String> {
    embedded_cover(&track.path).or_else(|| directory_cover(track, read_cover))
}

pub fn external_cover_file(track: &Track) -> Option<Sidecar> {
    directory_cover(track, read_cover_file)
}

fn directory_cover<T>(track: &Track, read: impl Fn(&Path) -> Option<T>) -> Option<T> {
    let parent = track.path.parent()?;
    let parent = if parent.as_os_str().is_empty() {
        Path::new(".")
    } else {
        parent
    };
    let names = parent.read_dir().ok()?.flatten().filter_map(|entry| {
        if !entry.file_type().ok()?.is_file() {
            return None;
        }
        entry.file_name().into_string().ok()
    });
    // 只打开目录中实际存在的普通文件，不用标签内容拼接路径。
    directory_covers(track, names).find_map(|name| read(&parent.join(name)))
}

pub fn read_cover(path: &Path) -> Option<String> {
    thumbnail(&read_cover_bytes(path)?)
}

/// 和播放器使用相同的解码限制，上传时保留原图尺寸和编码。
pub fn read_cover_file(path: &Path) -> Option<Sidecar> {
    cover_stem(path.file_name()?.to_str()?)?;
    let bytes = read_cover_bytes(path)?;
    decode_cover(&bytes)?;
    Some((path.extension()?.to_str()?.to_ascii_lowercase(), bytes))
}

fn read_cover_bytes(path: &Path) -> Option<Vec<u8>> {
    let metadata = path.symlink_metadata().ok()?;
    if !metadata.is_file() || metadata.len() > MAX_COVER_BYTES {
        return None;
    }
    let file = File::open(path).ok()?;
    let mut bytes = Vec::new();
    file.take(MAX_COVER_BYTES + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    (bytes.len() as u64 <= MAX_COVER_BYTES).then_some(bytes)
}

fn decode_cover(bytes: &[u8]) -> Option<image::DynamicImage> {
    if bytes.len() as u64 > MAX_COVER_BYTES {
        return None;
    }
    let mut reader = ImageReader::new(Cursor::new(bytes))
        .with_guessed_format()
        .ok()?;
    let mut limits = Limits::default();
    limits.max_image_width = Some(4096);
    limits.max_image_height = Some(4096);
    limits.max_alloc = Some(96 * 1024 * 1024);
    reader.limits(limits);
    reader.decode().ok()
}

pub fn thumbnail(bytes: &[u8]) -> Option<String> {
    let mut image = decode_cover(bytes)?;
    if image.width().max(image.height()) > 512 {
        image = image.thumbnail(512, 512);
    }
    let mut jpeg = Vec::new();
    JpegEncoder::new_with_quality(&mut jpeg, 85)
        .encode_image(&image.to_rgb8())
        .ok()?;
    Some(format!("data:image/jpeg;base64,{}", STANDARD.encode(jpeg)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::RgbImage;
    use lofty::picture::Picture;
    use lofty::prelude::{Accessor, TagExt};
    use lofty::tag::{Tag, TagType};
    use std::fs;

    fn silence(path: &Path) {
        // 1 秒单声道、8 kHz、16 位 PCM 静音。
        let mut wav = b"RIFF\xa4\x3e\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0\x40\x1f\0\0\x80\x3e\0\0\x02\0\x10\0data\x80\x3e\0\0".to_vec();
        wav.resize(44 + 16000, 0);
        fs::write(path, wav).unwrap();
    }

    #[test]
    fn recursive_scan_counts_duplicates_and_bad_files() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        fs::create_dir(root.join("子目录")).unwrap();
        let song = root.join("子目录/歌手 - 歌名.WAV");
        let known = root.join("known.wav");
        silence(&song);
        silence(&known);
        fs::write(root.join("bad.mp3"), b"bad").unwrap();
        fs::write(root.join("notes.txt"), b"notes").unwrap();
        let result = scan(
            vec![root.into(), song],
            HashSet::from([known.canonicalize().unwrap()]),
        );
        assert_eq!(result.skipped, 2);
        assert_eq!(result.failed, 1);
        assert_eq!(result.tracks.len(), 1);
        let song = &result.tracks[0];
        assert_eq!(song.title, "歌名");
        assert_eq!(song.artist, "歌手");
        assert_eq!(song.album, "未知专辑");
        assert_eq!(song.duration, 1.0);
    }

    #[test]
    fn refresh_remembers_empty_folders_and_only_walks_overlapping_roots_once() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let album = root.join("专辑");
        fs::create_dir(&album).unwrap();
        let missing = root.join("已移除的音乐目录");
        let initial = scan(vec![album.clone(), root.clone(), missing], HashSet::new());
        assert_eq!(initial.folders, [album.clone(), root.clone()]);
        assert_eq!(initial.failed, 1);
        assert!(initial.tracks.is_empty());

        let song = album.join("新曲.WAV");
        silence(&song);
        fs::write(album.join("bad.mp3"), b"bad").unwrap();
        fs::create_dir(root.join(".cache")).unwrap();
        silence(&root.join(".cache/隐藏目录.wav"));
        silence(&root.join(".隐藏歌曲.wav"));
        let first = refresh(initial.folders.clone(), HashSet::new(), HashSet::new());
        assert_eq!(first.failed, 1);
        assert_eq!(first.skipped, 0);
        assert_eq!(first.tracks.len(), 1);
        assert_eq!(first.tracks[0].path, song);

        fs::write(&song, b"bad").unwrap();
        let again = refresh(initial.folders, HashSet::from([song]), HashSet::new());
        assert!(again.tracks.is_empty());
        assert_eq!(again.skipped, 1);
        assert_eq!(again.failed, 1);
    }

    #[test]
    fn refresh_individual_files_only_adds_siblings_and_respects_removals() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let first = root.join("旧曲.wav");
        let removed = root.join("已移出.wav");
        let sibling = root.join("新曲.wav");
        for path in [&first, &removed, &sibling] {
            silence(path);
        }
        let initial = scan(vec![first.clone()], HashSet::new());
        assert!(initial.folders.is_empty());
        let sub = root.join("其他目录");
        fs::create_dir(&sub).unwrap();
        silence(&sub.join("其他.wav"));
        let result = refresh(
            initial.folders,
            HashSet::from([first]),
            HashSet::from([removed, sub.join("已移出.wav")]),
        );
        assert_eq!(result.tracks.len(), 1);
        assert_eq!(result.tracks[0].path, sibling);
        assert_eq!(result.skipped, 2);
        assert_eq!(result.failed, 0);
    }

    #[cfg(unix)]
    #[test]
    fn refresh_skips_missing_directories_and_symlinks() {
        use std::os::unix::fs::symlink;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let music = root.join("音乐");
        fs::create_dir(&music).unwrap();
        let song = root.join("其他.wav");
        silence(&song);
        symlink(&song, music.join("链接.wav")).unwrap();
        symlink(&root, music.join("链接目录")).unwrap();
        let replaced = root.join("替换目录");
        symlink(&root, &replaced).unwrap();
        let result = refresh(
            vec![music, replaced, root.join("缺失目录")],
            HashSet::new(),
            HashSet::new(),
        );
        assert!(result.tracks.is_empty());
        assert_eq!(result.failed, 2);
    }

    #[test]
    fn tags_and_embedded_cover_override_file_name_and_external_cover() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("test.wav");
        silence(&path);
        let remote = read_track_as(&path, Path::new("专辑/歌手 - 远程曲名.wav")).unwrap();
        assert_eq!(remote.artist, "歌手");
        assert_eq!(remote.title, "远程曲名");
        assert_eq!(remote.path, Path::new("专辑/歌手 - 远程曲名.wav"));
        let local = read_track(path.clone()).unwrap();
        assert!(local_cover(&local).is_none());
        let external = dir.path().join("Cover.PnG");
        RgbImage::new(800, 400).save(&external).unwrap();
        assert!(embedded_cover(&path).is_none());
        assert_eq!(cover_size(local_cover(&local)), (512, 256));

        let mut tag = Tag::new(TagType::Id3v2);
        tag.set_artist("歌手".into());
        tag.set_title("曲名".into());
        tag.set_album("专辑".into());
        let mut png = Cursor::new(Vec::new());
        RgbImage::new(32, 32)
            .write_to(&mut png, image::ImageFormat::Png)
            .unwrap();
        png.set_position(0);
        tag.push_picture(Picture::from_reader(&mut png).unwrap());
        tag.save_to_path(&path, Default::default()).unwrap();
        let song = read_track(path.clone()).unwrap();
        assert_eq!(song.title, "曲名");
        assert_eq!(song.artist, "歌手");
        assert_eq!(song.album, "专辑");
        assert_eq!(cover_size(embedded_cover(&path)), (32, 32));
        assert_eq!(cover_size(local_cover(&song)), (32, 32));
    }

    #[test]
    fn cover_match_uses_unique_sibling_names_in_priority_order() {
        let mut track = Track {
            path: "专辑/01 Demo.flac".into(),
            title: "曲名".into(),
            artist: "歌手".into(),
            album: "专辑".into(),
            duration: 1.0,
        };
        let names = [
            "01   demo.PNG",
            "曲名.jPg",
            "专辑.webp",
            "COVER.jpeg",
            "Folder.PNG",
            "FRONT.webp",
            "album.jpg",
        ];
        for i in 0..names.len() {
            assert_eq!(
                best_cover(&track, names[i..].iter().rev().copied()),
                Some(names[i])
            );
        }
        assert_eq!(
            best_cover(&track, ["01 demo.jpg", "01 Demo.png", "专辑.jpg"]),
            Some("专辑.jpg")
        );
        assert_eq!(best_cover(&track, ["cover.png", "Cover.JPG"]), None);
        assert_eq!(
            best_cover(&track, ["cover.png", "cover.png"]),
            Some("cover.png")
        );
        track.album = "未知专辑".into();
        assert_eq!(best_cover(&track, ["未知专辑.jpg", "歌曲.jpg"]), None);
        for name in [
            "../cover.jpg",
            r"..\front.jpg",
            "/folder.png",
            "C:album.jpg",
            "._cover.jpg",
            ".jpg",
            "cover.png.bak",
            "cover.gif",
        ] {
            assert!(!is_cover_name(name));
        }
    }

    fn album_track(dir: &Path, stem: &str, album: &str) -> Track {
        let path = dir.join(format!("{stem}.WAV"));
        silence(&path);
        let mut tag = Tag::new(TagType::Id3v2);
        tag.set_album(album.to_owned());
        tag.set_title(format!("曲目 {stem}"));
        tag.save_to_path(&path, Default::default()).unwrap();
        read_track(path).unwrap()
    }

    #[test]
    fn downloads_ignore_unrelated_front_but_keep_specific_artwork() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("Downloads");
        fs::create_dir(&dir).unwrap();
        RgbImage::new(10, 10).save(dir.join("front.png")).unwrap();
        let a = album_track(&dir, "01", "专辑甲");
        assert!(local_cover(&a).is_none());
        let b = album_track(&dir, "02", "专辑乙");
        assert!(local_cover(&a).is_none());
        assert!(local_cover(&b).is_none());

        RgbImage::new(12, 12).save(dir.join("01.jpg")).unwrap();
        RgbImage::new(14, 14).save(dir.join("专辑乙.png")).unwrap();
        assert_eq!(cover_size(local_cover(&a)), (12, 12));
        assert_eq!(cover_size(local_cover(&b)), (14, 14));
        assert_eq!(
            best_cover(&b, ["front.png", "曲目 02.png"]),
            Some("曲目 02.png")
        );

        for name in ["dEsKtOp", "Documents", "Music", "下载", "桌面", "音乐"] {
            let mut song = a.clone();
            song.path = Path::new(name).join("01.wav");
            assert!(!allow_generic_cover(&song, 1));
        }
    }

    #[test]
    fn multiple_songs_only_share_artwork_in_their_album_directory() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("Album   A");
        fs::create_dir(&dir).unwrap();
        RgbImage::new(16, 16).save(dir.join("folder.jpg")).unwrap();
        let b = album_track(&dir, "01", "Album B");
        assert!(local_cover(&b).is_some()); // 单曲专用目录
        let c = album_track(&dir, "02", "Album C");
        assert!(local_cover(&b).is_none());
        assert!(local_cover(&c).is_none());

        let a1 = album_track(&dir, "03", "album A");
        let a2 = album_track(&dir, "04", "Album A");
        assert!(local_cover(&a1).is_some());
        assert!(local_cover(&a2).is_some());
        assert!(local_cover(&b).is_none());
        assert_eq!(best_cover(&c, ["01.wav", "02.wav", "cover.jpg"]), None);
        assert_eq!(best_cover(&c, ["02.wav", "cover.jpg"]), Some("cover.jpg"));
    }

    #[test]
    fn ignore_corrupt_or_oversized_covers() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("test.wav");
        silence(&path);
        let track = read_track(path.clone()).unwrap();
        fs::write(dir.path().join("test.jpg"), b"bad").unwrap();
        RgbImage::new(4097, 1)
            .save(dir.path().join("cover.png"))
            .unwrap();
        File::create(dir.path().join("folder.jpg"))
            .unwrap()
            .set_len(MAX_COVER_BYTES + 1)
            .unwrap();
        assert!(local_cover(&track).is_none());
        RgbImage::new(30, 30)
            .save(dir.path().join("front.jpg"))
            .unwrap();
        assert_eq!(cover_size(local_cover(&track)), (30, 30));
    }

    #[cfg(unix)]
    #[test]
    fn cover_lookup_ignores_symlinks_and_subdirectories() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("专辑");
        fs::create_dir(&folder).unwrap();
        let song = folder.join("01.wav");
        silence(&song);
        let track = read_track(song).unwrap();
        let cover = dir.path().join("cover.png");
        RgbImage::new(20, 20).save(&cover).unwrap();
        std::os::unix::fs::symlink(&cover, folder.join("01.png")).unwrap();
        fs::create_dir(folder.join("其他")).unwrap();
        fs::copy(cover, folder.join("其他/cover.png")).unwrap();
        assert!(local_cover(&track).is_none());
    }

    fn cover_size(data: Option<String>) -> (u32, u32) {
        let data = data.unwrap();
        let jpeg = STANDARD
            .decode(data.strip_prefix("data:image/jpeg;base64,").unwrap())
            .unwrap();
        image::load_from_memory(&jpeg)
            .unwrap()
            .to_rgb8()
            .dimensions()
    }
}
