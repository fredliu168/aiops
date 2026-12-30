//! 只在用户选定或刷新文件夹时建立索引。实际歌词与封面在命中后再读取。
use crate::{
    artwork,
    lyrics::{self, Line, normalize},
    media::{self, Track},
};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
};
use walkdir::WalkDir;

type Index = HashMap<String, Vec<PathBuf>>;
const GENERIC: [&str; 4] = ["cover", "folder", "front", "album"];

#[derive(Debug)]
pub struct AssetFolder {
    root: PathBuf,
    lyrics: Index,
    covers: Index,
    // 通用封面按直属专辑目录索引，避免为每首歌曲遍历所有 cover.jpg。
    albums: [Index; GENERIC.len()],
    lyric_count: usize,
    cover_count: usize,
}

impl AssetFolder {
    pub fn scan(root: &Path, cancelled: &dyn Fn() -> bool) -> Result<Self, String> {
        const UNAVAILABLE: &str = "无法读取歌词和封面文件夹";
        if cancelled() {
            return Err("已取消".into());
        }
        if !root.symlink_metadata().is_ok_and(|m| m.is_dir()) {
            return Err(UNAVAILABLE.into());
        }
        let mut folder = Self {
            root: root.canonicalize().map_err(|_| UNAVAILABLE)?,
            lyrics: Index::new(),
            covers: Index::new(),
            albums: GENERIC.map(|_| Index::new()),
            lyric_count: 0,
            cover_count: 0,
        };
        let entries = WalkDir::new(&folder.root)
            .follow_root_links(false)
            .into_iter()
            .filter_entry(|e| {
                e.depth() == 0 || !e.file_name().as_encoded_bytes().starts_with(b".")
            });
        for entry in entries {
            if cancelled() {
                return Err("已取消".into());
            }
            let entry = match entry {
                Ok(entry) if entry.file_type().is_file() => entry,
                Err(err) if err.depth() == 0 => return Err(UNAVAILABLE.into()),
                _ => continue,
            };
            let Some(name) = entry.file_name().to_str() else {
                continue;
            };
            let fits = |limit| {
                entry
                    .metadata()
                    .is_ok_and(|m| m.is_file() && (1..=limit).contains(&m.len()))
            };
            if let Some(stem) = lyrics::lrc_stem(name) {
                if fits(lyrics::MAX_BYTES as u64) {
                    folder
                        .lyrics
                        .entry(normalize(stem))
                        .or_default()
                        .push(entry.into_path());
                    folder.lyric_count += 1;
                }
            } else if media::is_cover_name(name) && fits(media::MAX_COVER_BYTES) {
                let Some((stem, _)) = name.rsplit_once('.') else {
                    continue;
                };
                let stem = normalize(stem);
                if let Some(i) = GENERIC.iter().position(|s| *s == stem) {
                    let Some(album) = entry
                        .path()
                        .parent()
                        .and_then(Path::file_name)
                        .and_then(|s| s.to_str())
                    else {
                        continue;
                    };
                    folder.albums[i]
                        .entry(normalize(album))
                        .or_default()
                        .push(entry.into_path());
                } else {
                    folder
                        .covers
                        .entry(stem)
                        .or_default()
                        .push(entry.into_path());
                }
                folder.cover_count += 1;
            }
        }
        Ok(folder)
    }

    pub fn lyric_count(&self) -> usize {
        self.lyric_count
    }

    pub fn cover_count(&self) -> usize {
        self.cover_count
    }

    pub fn lyrics(&self, track: &Track) -> Vec<Line> {
        self.lyrics_except(track, None)
    }

    pub fn lyrics_except(&self, track: &Track, exported: Option<&[u8]>) -> Vec<Line> {
        self.match_lyrics(track, exported, |_, _, lines| lines)
            .unwrap_or_default()
    }

    pub fn lyrics_file(&self, track: &Track, exported: Option<&[u8]>) -> Option<media::Sidecar> {
        self.match_lyrics(track, exported, |ext, bytes, _| {
            (ext.to_ascii_lowercase(), bytes)
        })
    }

    fn match_lyrics<T>(
        &self,
        track: &Track,
        exported: Option<&[u8]>,
        select: impl Fn(&str, Vec<u8>, Vec<Line>) -> T,
    ) -> Option<T> {
        self.find(track, false, |path| {
            let bytes = lyrics::read_bytes(path)?;
            if exported == Some(&bytes) {
                return None;
            }
            let ext = path.extension()?.to_str()?;
            let lines = lyrics::decode(&bytes);
            (!lines.is_empty()).then(|| select(ext, bytes, lines))
        })
    }

    pub fn cover(&self, track: &Track) -> Option<String> {
        self.find(track, true, media::read_cover)
    }

    pub fn cover_file(&self, track: &Track) -> Option<media::Sidecar> {
        self.find(track, true, media::read_cover_file)
    }

    fn find<T>(&self, track: &Track, cover: bool, read: impl Fn(&Path) -> Option<T>) -> Option<T> {
        let stem = normalize(track.path.file_stem()?.to_str()?);
        let title = normalize(&track.title);
        let artist = normalize(&track.artist);
        let artist = match artist.as_str() {
            "未知歌手" | "未知艺术家" | "未知" | "unknown" | "unknown artist" | "<unknown>" => {
                ""
            }
            name => name,
        };
        let album = if artwork::known_album(track) {
            normalize(&track.album)
        } else {
            String::new()
        };
        let pair = |a: &str, b: &str| {
            if a.is_empty() || b.is_empty() {
                String::new()
            } else {
                format!("{a}-{b}")
            }
        };
        let artist_album = pair(artist, &album);
        let lookup = |index: &Index, keys: &[&str]| {
            let mut best = None;
            let mut score = (0, false);
            let mut ambiguous = false;
            for path in keys
                .iter()
                .filter(|key| !key.is_empty())
                .filter_map(|key| index.get(*key))
                .flatten()
            {
                // 目录名仅作重名消歧，不允许由标签构造任何待读取路径。
                let dirs = path.strip_prefix(&self.root).ok()?.parent()?;
                let (mut by_artist, mut by_album) = (false, false);
                for dir in dirs.iter().filter_map(|s| s.to_str()).map(normalize) {
                    by_artist |= dir == artist || dir == artist_album;
                    by_album |= dir == album || dir == artist_album;
                }
                let rank = (
                    u8::from(by_artist) + u8::from(by_album),
                    !cover
                        && path
                            .extension()
                            .is_some_and(|ext| ext.eq_ignore_ascii_case("lrc")),
                );
                if best.is_none() || rank > score {
                    best = Some(path);
                    score = rank;
                    ambiguous = false;
                } else if rank == score && best != Some(path) {
                    ambiguous = true;
                }
            }
            let path = best?;
            // 索引建立后文件甚至整层目录都可能被换成符号链接。
            if ambiguous || path.canonicalize().ok()? != *path {
                return None;
            }
            read(path)
        };
        let index = if cover { &self.covers } else { &self.lyrics };
        // 裸歌名不能区分翻唱版本，先尝试包含歌手的文件名。
        let exact = if stem != title {
            lookup(index, &[&stem])
        } else {
            None
        };
        let matched = exact
            .or_else(|| lookup(index, &[&pair(artist, &title), &pair(&title, artist)]))
            .or_else(|| lookup(index, &[&title]));
        if matched.is_some() || !cover || album.is_empty() {
            return matched;
        }
        lookup(index, &[&artist_album])
            .or_else(|| lookup(index, &[&album]))
            .or_else(|| {
                self.albums
                    .iter()
                    .find_map(|group| lookup(group, &[&artist_album, &album]))
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::RgbImage;
    use std::fs;

    fn song() -> Track {
        Track {
            path: "音乐/01.mp3".into(),
            title: "曲目 A".into(),
            artist: "歌手 B".into(),
            album: "专辑 C".into(),
            duration: 20.0,
        }
    }

    #[test]
    fn scan_filters_unusable_files_and_can_be_cancelled() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path();
        fs::create_dir(dir.join(".hidden")).unwrap();
        fs::write(dir.join(".hidden/01.lrc"), "隐藏").unwrap();
        fs::write(dir.join(".01.jpg"), "隐藏").unwrap();
        fs::write(dir.join("01.lrc"), []).unwrap();
        fs::write(dir.join("01.txt"), "忽略").unwrap();
        fs::File::create(dir.join("large.lrc"))
            .unwrap()
            .set_len(lyrics::MAX_BYTES as u64 + 1)
            .unwrap();
        fs::File::create(dir.join("large.png"))
            .unwrap()
            .set_len(media::MAX_COVER_BYTES + 1)
            .unwrap();
        let index = AssetFolder::scan(dir, &|| false).unwrap();
        assert_eq!((index.lyric_count(), index.cover_count()), (0, 0));
        assert_eq!(AssetFolder::scan(dir, &|| true).unwrap_err(), "已取消");
        assert!(AssetFolder::scan(&dir.join("01.txt"), &|| false).is_err());
    }

    #[test]
    fn lyric_variants_prefer_existing_lrc_and_support_inline_times() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path();
        fs::write(dir.join("01.elrc"), "[00:01]甲<00:01.20>乙").unwrap();
        let index = AssetFolder::scan(dir, &|| false).unwrap();
        assert_eq!(index.lyrics(&song())[0].words[1].start, 1.2);
        fs::write(dir.join("01.lrc"), "[00:02]原始").unwrap();
        let index = AssetFolder::scan(dir, &|| false).unwrap();
        assert_eq!(index.lyrics(&song())[0].text, "原始");
    }

    #[test]
    fn lyrics_prefer_specific_stems_and_skip_invalid_data() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("多级/歌词");
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("01.LRC"), "[00:02]文件名").unwrap();
        fs::write(
            dir.join("曲目  a -歌手 b.LrC"),
            encoding_rs::GBK.encode("反向组合").0,
        )
        .unwrap();
        fs::write(dir.join("曲目 A.lrc"), "仅标题").unwrap();
        let index = AssetFolder::scan(root.path(), &|| false).unwrap();
        assert_eq!(index.lyric_count(), 3);
        let mut track = song();
        assert_eq!(index.lyrics(&track)[0].time, Some(2.0));
        track.path = "曲目 A.flac".into();
        assert_eq!(index.lyrics(&track)[0].text, "反向组合");
        fs::write(dir.join("曲目  a -歌手 b.LrC"), b"\0").unwrap();
        assert_eq!(index.lyrics(&track)[0].text, "仅标题");
    }

    #[test]
    fn duplicates_require_unique_artist_or_album_directory_evidence() {
        let root = tempfile::tempdir().unwrap();
        for folder in ["歌手 B/专辑 c", "歌手 B/其他", "不同歌手/专辑 C"] {
            let dir = root.path().join(folder);
            fs::create_dir_all(&dir).unwrap();
            fs::write(dir.join("曲目 a.LRC"), folder).unwrap();
        }
        let index = AssetFolder::scan(root.path(), &|| false).unwrap();
        let mut track = song();
        assert_eq!(index.lyrics(&track)[0].text, "歌手 B/专辑 c");
        track.album = "未知专辑".into();
        assert!(index.lyrics(&track).is_empty());
        track.artist = "未知歌手".into();
        assert!(index.lyrics(&track).is_empty());
    }

    #[test]
    fn covers_match_tracks_then_albums_and_never_share_unrelated_front() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path();
        fs::create_dir(dir.join("专辑 c")).unwrap();
        let names = [
            "01.png",
            "歌手 b-曲目 a.JPG",
            "歌手 B - 专辑 C.jpeg",
            "专辑 C.webp",
            "专辑 c/cover.png",
        ];
        for (i, name) in names.iter().enumerate() {
            RgbImage::new(10 + i as u32, 10)
                .save(dir.join(name))
                .unwrap();
        }
        RgbImage::new(15, 10).save(dir.join("front.png")).unwrap();
        let index = AssetFolder::scan(dir, &|| false).unwrap();
        assert_eq!(index.cover_count(), 6);
        for name in names {
            let path = dir.join(name);
            let actual = index.cover(&song()).unwrap();
            assert_eq!(actual, media::read_cover(&path).unwrap());
            fs::write(path, "bad").unwrap();
        }
        assert!(index.cover(&song()).is_none());
    }

    #[cfg(unix)]
    #[test]
    fn never_follow_file_or_folder_symlinks_even_after_scan() {
        use std::os::unix::fs::symlink;
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("assets");
        let outside = root.path().join("outside");
        fs::create_dir_all(dir.join("专辑 C")).unwrap();
        fs::create_dir(&outside).unwrap();
        fs::write(outside.join("01.lrc"), "外部").unwrap();
        RgbImage::new(10, 10).save(outside.join("01.png")).unwrap();
        symlink(&outside, dir.join("link")).unwrap();
        symlink(outside.join("01.lrc"), dir.join("linked.lrc")).unwrap();
        fs::write(dir.join("专辑 C/01.lrc"), "内部").unwrap();
        fs::write(dir.join("01.png"), "占位").unwrap();
        let index = AssetFolder::scan(&dir, &|| false).unwrap();
        assert_eq!((index.lyric_count(), index.cover_count()), (1, 1));
        fs::rename(dir.join("专辑 C"), dir.join("old")).unwrap();
        symlink(&outside, dir.join("专辑 C")).unwrap();
        fs::remove_file(dir.join("01.png")).unwrap();
        symlink(outside.join("01.png"), dir.join("01.png")).unwrap();
        assert!(index.lyrics(&song()).is_empty());
        assert!(index.cover(&song()).is_none());
    }
}
