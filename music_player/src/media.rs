use std::collections::HashSet;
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
    pub skipped: usize,
    pub failed: usize,
}

/// 保留所选文件的顺序，目录内按文件名遍历。已有曲目也使用规范化的绝对路径。
pub fn scan(paths: Vec<PathBuf>, mut existing: HashSet<PathBuf>) -> Scan {
    let mut result = Scan::default();
    for root in paths {
        for entry in WalkDir::new(root).sort_by_file_name() {
            let Ok(entry) = entry else {
                result.failed += 1;
                continue;
            };
            if !entry.file_type().is_file()
                || entry.file_name().as_encoded_bytes().starts_with(b"._")
                || !entry.path().extension().is_some_and(|ext| {
                    EXTENSIONS
                        .iter()
                        .any(|allowed| ext.eq_ignore_ascii_case(allowed))
                })
            {
                continue;
            }
            let Ok(path) = entry.path().canonicalize() else {
                result.failed += 1;
                continue;
            };
            if !existing.insert(path.clone()) {
                result.skipped += 1;
            } else if let Some(track) = read_track(path) {
                result.tracks.push(track);
            } else {
                result.failed += 1;
            }
        }
    }
    result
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

const MAX_COVER_BYTES: u64 = 16 * 1024 * 1024;

/// 仅在界面请求封面时解析图片，优先使用内嵌正面封面。
pub fn cover(path: &Path) -> Option<String> {
    let file = Probe::open(path)
        .ok()?
        .options(ParseOptions::new().read_properties(false))
        .guess_file_type()
        .ok()?
        .read()
        .ok()?;
    let picture = file
        .tags()
        .iter()
        .find_map(|tag| tag.get_picture_type(PictureType::CoverFront))
        .or_else(|| file.tags().iter().find_map(|tag| tag.pictures().first()));
    if let Some(image) = picture.and_then(|p| thumbnail(p.data())) {
        return Some(image);
    }
    let parent = path.parent()?;
    [
        "cover.jpg",
        "cover.jpeg",
        "cover.png",
        "folder.jpg",
        "folder.png",
        "cover.webp",
    ]
    .iter()
    .find_map(|name| {
        let path = parent.join(name);
        let metadata = path.metadata().ok()?;
        if !metadata.is_file() || metadata.len() > MAX_COVER_BYTES {
            return None;
        }
        let file = File::open(path).ok()?;
        let mut bytes = Vec::new();
        file.take(MAX_COVER_BYTES + 1)
            .read_to_end(&mut bytes)
            .ok()?;
        thumbnail(&bytes)
    })
}

fn thumbnail(bytes: &[u8]) -> Option<String> {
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
    let mut image = reader.decode().ok()?;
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
    fn tags_and_embedded_cover_override_file_name_and_external_cover() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("test.wav");
        silence(&path);
        let remote = read_track_as(&path, Path::new("专辑/歌手 - 远程曲名.wav")).unwrap();
        assert_eq!(remote.artist, "歌手");
        assert_eq!(remote.title, "远程曲名");
        assert_eq!(remote.path, Path::new("专辑/歌手 - 远程曲名.wav"));
        assert!(cover(&path).is_none());
        let external = dir.path().join("cover.png");
        RgbImage::new(800, 400).save(&external).unwrap();
        assert_eq!(cover_size(&path), (512, 256));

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
        assert_eq!(cover_size(&path), (32, 32));
    }

    #[test]
    fn ignore_corrupt_or_oversized_covers() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("test.wav");
        silence(&path);
        fs::write(dir.path().join("cover.jpg"), b"bad").unwrap();
        RgbImage::new(4097, 1)
            .save(dir.path().join("cover.png"))
            .unwrap();
        assert!(cover(&path).is_none());
    }

    fn cover_size(path: &Path) -> (u32, u32) {
        let data = cover(path).unwrap();
        let jpeg = STANDARD
            .decode(data.strip_prefix("data:image/jpeg;base64,").unwrap())
            .unwrap();
        image::load_from_memory(&jpeg)
            .unwrap()
            .to_rgb8()
            .dimensions()
    }
}
