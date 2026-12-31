use crate::media::Track;
use rand::Rng;
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    fs,
    io::{self, Write},
    path::{Path, PathBuf},
};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Song {
    pub id: u64,
    #[serde(flatten)]
    pub track: Track,
    pub source: Source,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub server: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Source {
    Demo,
    Local,
    Remote,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Playlist {
    pub name: String,
    pub ids: Vec<u64>,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
pub struct FolderPaths {
    pub lyrics: Option<PathBuf>,
    pub covers: Option<PathBuf>,
}

/// 只在整首歌曲和所有配套文件回读校验成功后记录。键为本地曲目 ID。
#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Upload {
    pub remote_id: u64,
    pub audio_sha256: String,
    pub assets: Vec<(String, String)>,
}

#[derive(Serialize, Deserialize)]
#[serde(default)]
pub struct Library {
    pub songs: Vec<Song>,
    /// 仅全目录导入时记录。单独导入的歌曲只在刷新时查找同级文件。
    pub local_folders: Vec<PathBuf>,
    /// 手动移出的歌曲不随刷新回到曲库，显式添加可恢复。
    #[serde(skip_serializing_if = "HashSet::is_empty")]
    pub excluded_local: HashSet<PathBuf>,
    pub favorites: Vec<u64>,
    pub recent: Vec<u64>,
    pub lists: Vec<Playlist>,
    pub volume: f32,
    pub dark: bool,
    pub portable: bool,
    pub auto_analysis: bool,
    pub online_lyrics: bool,
    pub lyrics_by_line: bool,
    pub simplified_lyrics: bool,
    pub online_covers: bool,
    pub asset_folders: FolderPaths,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub comment_file: Option<PathBuf>,
    pub server: String,
    #[serde(skip_serializing_if = "HashMap::is_empty")]
    pub remote_folders: HashMap<String, String>,
    #[serde(skip_serializing_if = "HashMap::is_empty")]
    pub mounted_folders: HashMap<String, String>,
    #[serde(skip_serializing_if = "HashMap::is_empty")]
    pub uploads: HashMap<u64, Upload>,
    pub queue: Queue,
    next_id: u64,
}

impl Default for Library {
    fn default() -> Self {
        let mut library = Self {
            songs: Vec::new(),
            local_folders: Vec::new(),
            excluded_local: HashSet::new(),
            favorites: Vec::new(),
            recent: Vec::new(),
            lists: Vec::new(),
            volume: 0.7,
            dark: false,
            portable: true,
            auto_analysis: true,
            online_lyrics: false,
            lyrics_by_line: false,
            simplified_lyrics: true,
            online_covers: false,
            asset_folders: FolderPaths::default(),
            comment_file: None,
            server: String::new(),
            remote_folders: HashMap::new(),
            mounted_folders: HashMap::new(),
            uploads: HashMap::new(),
            queue: Queue::default(),
            next_id: 1,
        };
        for (name, title, duration) in [("daybreak", "晨光", 48.0), ("nightfall", "夜航", 50.0)]
        {
            library.add(
                Track {
                    path: format!("{name}.mp3").into(),
                    title: title.into(),
                    artist: "星巡".into(),
                    album: "星巡音乐".into(),
                    duration,
                },
                Source::Demo,
                "",
            );
        }
        library.queue.replace(vec![1, 2], 1);
        library
    }
}

impl Library {
    pub fn load(path: &Path) -> io::Result<Self> {
        match fs::File::open(path) {
            Ok(file) => Ok(serde_json::from_reader(io::BufReader::new(file))?),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Self::default()),
            Err(error) => Err(error),
        }
    }

    pub fn save(&self, path: &Path) -> io::Result<()> {
        let parent = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
        fs::create_dir_all(parent)?;
        let mut tmp = tempfile::NamedTempFile::new_in(parent)?;
        let mut writer = io::BufWriter::new(&mut tmp);
        serde_json::to_writer(&mut writer, self)?;
        writer.flush()?;
        drop(writer);
        tmp.persist(path)?;
        Ok(())
    }

    pub fn song(&self, id: u64) -> Option<&Song> {
        self.songs.iter().find(|s| s.id == id)
    }

    pub fn paths(&self, source: Source, server: &str) -> HashSet<PathBuf> {
        self.songs
            .iter()
            .filter(|s| s.source == source && s.server == server)
            .map(|s| s.track.path.clone())
            .collect()
    }

    pub fn add(&mut self, track: Track, source: Source, server: &str) -> u64 {
        if source == Source::Local {
            self.excluded_local.remove(&track.path);
        }
        let id = self.next_id;
        self.next_id += 1;
        self.songs.push(Song {
            id,
            track,
            source,
            server: server.into(),
        });
        id
    }

    pub fn add_remote(&mut self, server: &str, paths: Vec<String>) -> usize {
        let mut seen = self.paths(Source::Remote, server);
        let before = self.songs.len();
        for path in paths {
            let path = PathBuf::from(path);
            if seen.insert(path.clone()) {
                let mut track = Track {
                    title: String::new(),
                    artist: String::new(),
                    album: String::new(),
                    path,
                    duration: 0.0,
                };
                track.fill_from_path();
                self.add(track, Source::Remote, server);
            }
        }
        self.songs.len() - before
    }

    pub fn remove(&mut self, id: u64) {
        if let Some(song) = self.song(id)
            && song.source == Source::Local
        {
            self.excluded_local.insert(song.track.path.clone());
        }
        self.uploads
            .retain(|&local, copy| local != id && copy.remote_id != id);
        self.songs.retain(|s| s.id != id);
        self.recent.retain(|&i| i != id);
        self.favorites.retain(|&i| i != id);
        for list in &mut self.lists {
            list.ids.retain(|&i| i != id);
        }
        self.queue.remove(id);
    }

    /// 本地音频移到废纸篓后，保留歌单、喜欢、最近播放和队列里的位置。
    pub fn use_remote_copy(&mut self, local: u64, remote: u64) {
        let replace = |ids: &mut Vec<u64>| {
            if ids.contains(&local) {
                ids.retain(|&id| id != remote);
                for id in ids {
                    if *id == local {
                        *id = remote;
                    }
                }
            }
        };
        replace(&mut self.favorites);
        replace(&mut self.recent);
        replace(&mut self.queue.ids);
        if self.queue.current == Some(local) {
            self.queue.current = Some(remote);
        }
        for list in &mut self.lists {
            replace(&mut list.ids);
        }
        self.remove(local);
    }

    pub fn played(&mut self, id: u64) {
        self.recent.retain(|&i| i != id);
        self.recent.insert(0, id);
        self.recent.truncate(200);
    }

    pub fn new_list(&mut self, name: &str, id: Option<u64>) -> Result<(), String> {
        let name = name.trim();
        if name.is_empty() || name.chars().count() > 60 {
            return Err("请输入 1 至 60 个字符的歌单名".into());
        }
        if self.lists.iter().any(|l| l.name == name) {
            return Err("已存在同名歌单".into());
        }
        self.lists.push(Playlist {
            name: name.to_string(),
            ids: id
                .filter(|&id| self.song(id).is_some())
                .into_iter()
                .collect(),
        });
        Ok(())
    }
}

#[derive(Default, Serialize, Deserialize, Debug, Clone)]
pub struct Queue {
    pub ids: Vec<u64>,
    pub current: Option<u64>,
    pub repeat: u8, // 0 顺序  1 列表循环  2 单曲循环
    pub shuffle: bool,
    #[serde(skip)]
    past: Vec<u64>,
}

impl Queue {
    pub fn replace(&mut self, ids: Vec<u64>, id: u64) {
        self.ids = ids;
        self.current = Some(id);
        self.past.clear();
    }

    pub fn remove(&mut self, id: u64) {
        self.ids.retain(|&i| i != id);
        self.past.retain(|&i| i != id);
        if self.current == Some(id) {
            self.current = self.ids.first().copied();
        }
    }

    pub fn advance(&mut self, previous: bool, auto: bool) -> Option<u64> {
        let id = self.current?;
        if auto && self.repeat == 2 {
            return Some(id);
        }
        let index = self.ids.iter().position(|&i| i == id)?;
        let n = self.ids.len();
        let next = if self.shuffle && n > 1 {
            if previous && let Some(last) = self.past.pop() {
                last
            } else {
                if !previous {
                    self.past.push(id);
                    if self.past.len() > 200 {
                        self.past.remove(0);
                    }
                }
                self.ids[(index + rand::thread_rng().gen_range(1..n)) % n]
            }
        } else if previous {
            self.ids[(index + n - 1) % n]
        } else if auto && self.repeat == 0 && index + 1 == n {
            return None;
        } else {
            self.ids[(index + 1) % n]
        };
        self.current = Some(next);
        Some(next)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn playback_modes_and_history() {
        let mut q = Queue::default();
        q.replace(vec![7, 9], 7);
        assert_eq!(q.advance(false, true), Some(9));
        assert_eq!(q.advance(false, true), None);
        q.repeat = 1;
        assert_eq!(q.advance(false, true), Some(7));
        q.repeat = 2;
        assert_eq!(q.advance(false, true), Some(7));
        assert_eq!(q.advance(true, false), Some(9));
        q.shuffle = true;
        assert_eq!(q.advance(false, false), Some(7));
        assert_eq!(q.advance(true, false), Some(9));
        q.remove(9);
        q.remove(7);
        assert_eq!(q.advance(false, true), None);
    }

    #[test]
    fn mounts_survive_without_any_remote_songs() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("library.json");
        let mut lib = Library::default();
        lib.mounted_folders
            .insert("https://one".into(), "音乐/空目录".into());
        lib.mounted_folders
            .insert("https://two".into(), String::new());
        lib.save(&path).unwrap();
        let saved = Library::load(&path).unwrap();
        assert_eq!(saved.mounted_folders, lib.mounted_folders);
        assert!(saved.paths(Source::Remote, "https://one").is_empty());
    }

    #[test]
    fn verified_copy_keeps_playlist_positions_and_forgets_removed_files() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("library.json");
        let mut lib = Library::default();
        let local = lib.add(lib.song(1).unwrap().track.clone(), Source::Local, "");
        let remote = lib.add(
            lib.song(1).unwrap().track.clone(),
            Source::Remote,
            "https://music",
        );
        lib.uploads.insert(
            local,
            Upload {
                remote_id: remote,
                audio_sha256: "abc".into(),
                assets: vec![],
            },
        );
        lib.queue.replace(vec![1, local, remote], local);
        lib.favorites = vec![local, remote];
        lib.new_list("喜欢", Some(local)).unwrap();
        lib.played(local);
        lib.save(&path).unwrap();
        let mut lib = Library::load(&path).unwrap();
        assert_eq!(lib.uploads[&local].remote_id, remote);
        lib.use_remote_copy(local, remote);
        assert_eq!(lib.queue.current, Some(remote));
        assert_eq!(lib.queue.ids, [1, remote]);
        assert_eq!(lib.favorites, [remote]);
        assert_eq!(lib.lists[0].ids, [remote]);
        assert_eq!(lib.recent, [remote]);
        assert!(lib.uploads.is_empty());
        assert!(lib.song(local).is_none());
    }

    #[test]
    fn remote_identity_and_removal_survive_restart() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("library.json");
        let mut lib = Library::load(&file).unwrap();
        for url in ["https://one", "https://two"] {
            assert_eq!(lib.add_remote(url, vec!["一 - 二.mp3".into()]), 1);
            assert_eq!(lib.add_remote(url, vec!["一 - 二.mp3".into()]), 0);
        }
        lib.played(3);
        lib.favorites.push(3);
        lib.new_list("歌单", Some(3)).unwrap();
        lib.queue.replace(vec![3, 4], 3);
        lib.save(&file).unwrap();
        let mut lib = Library::load(&file).unwrap();
        assert_eq!(lib.song(3).unwrap().track.title, "二");
        lib.remove(3);
        assert_eq!(lib.queue.current, Some(4));
        assert!(lib.favorites.is_empty() && lib.recent.is_empty() && lib.lists[0].ids.is_empty());
        assert!(lib.song(4).is_some());
    }
}
