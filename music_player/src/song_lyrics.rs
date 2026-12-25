//! 手动关联和联网结果保存在应用目录。曲库索引及原音乐目录都不写入歌词。
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{self, Write},
    path::{Path, PathBuf},
    sync::Arc,
};
use xingxun_music::{
    asset_folder::AssetFolder,
    library::{Song, Source},
    lyrics::{self, Line},
    media::Track,
    online,
    remote::Client,
};

pub struct Store {
    manual: PathBuf,
    online: PathBuf,
}

impl Store {
    pub fn new(library: &Path, song: &Song) -> Option<Self> {
        let dir = library.parent()?.join("lyrics");
        // 远程曲目的标签在首次播放后才补齐，手动关联只依赖来源和路径。
        let identity = (song.source, &song.server, &song.track.path);
        let key = |bytes: Vec<u8>| hex::encode(Sha256::digest(bytes));
        let manual = key(serde_json::to_vec(&identity).ok()?);
        let online = key(serde_json::to_vec(&(identity, &song.track)).ok()?);
        Some(Self {
            manual: dir.join(format!("{manual}.lrc")),
            online: dir.join(format!("{online}.lrc")),
        })
    }

    fn write(path: &Path, data: &[u8]) -> io::Result<()> {
        let dir = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
        fs::create_dir_all(dir)?;
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        tmp.write_all(data)?;
        tmp.persist(path)?;
        Ok(())
    }

    pub fn link(&self, bytes: &[u8]) -> Result<(), String> {
        if lyrics::decode(bytes).is_empty() {
            return Err("未找到有效歌词，原关联已保留".into());
        }
        Self::write(&self.manual, bytes).map_err(|_| "无法保存歌词关联".into())
    }

    pub fn unlink(&self) -> Result<(), String> {
        match fs::remove_file(&self.manual) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(_) => Err("无法解除歌词关联".into()),
        }
    }

    fn read(&self, manual: bool) -> Vec<Line> {
        lyrics::read_bytes(if manual { &self.manual } else { &self.online })
            .map_or_else(Vec::new, |bytes| lyrics::decode(&bytes))
    }
}

#[derive(Serialize)]
pub struct Found {
    source: &'static str,
    lines: Vec<Line>,
    message: String,
}

impl Found {
    fn new(source: &'static str, lines: Vec<Line>) -> Self {
        Self {
            source,
            lines,
            message: String::new(),
        }
    }

    pub fn empty(message: impl Into<String>) -> Self {
        Self {
            source: "none",
            lines: vec![],
            message: message.into(),
        }
    }
}

pub struct Request {
    pub song: Song,
    pub store: Option<Store>,
    pub preferred: Option<Arc<AssetFolder>>,
    pub remote_file: Option<PathBuf>,
    pub client: Option<Client>,
    pub online: bool,
}

impl Request {
    pub fn resolve(&self, cancelled: &dyn Fn() -> bool) -> Found {
        let mut result = self.find(cancelled, |track| online::lookup(track, cancelled));
        let audio = match self.song.source {
            Source::Local => Some(self.song.track.path.as_path()),
            Source::Remote => self.remote_file.as_deref(),
            Source::Demo => None,
        };
        // 只读本机已有的音频。带词级时间的行始终使用原始时间。
        if let Some(path) = audio {
            xingxun_music::lyric_rhythm::estimate(path, &mut result.lines, cancelled);
        }
        result
    }

    fn find(
        &self,
        cancelled: &dyn Fn() -> bool,
        lookup: impl FnOnce(&Track) -> Result<Option<String>, String>,
    ) -> Found {
        let song = &self.song;
        let track = &song.track;
        if let Some(store) = &self.store {
            let lines = store.read(true);
            if !lines.is_empty() {
                return Found::new("manual", lines);
            }
        }
        if let Some(folder) = &self.preferred {
            let lines = folder.lyrics(track);
            if !lines.is_empty() {
                return Found::new("folder", lines);
            }
        }
        let mut warning = None;
        let file = match song.source {
            Source::Demo => return Found::empty("纯音乐，暂无歌词"),
            Source::Local => {
                let lines = lyrics::sidecar(track);
                if !lines.is_empty() {
                    return Found::new("local", lines);
                }
                Some(track.path.as_path())
            }
            Source::Remote => {
                if let Some(client) = self.client.as_ref().filter(|c| c.url() == song.server) {
                    match client.lyrics(track, cancelled) {
                        Ok(lines) if !lines.is_empty() => return Found::new("remote", lines),
                        Err(_) => warning = Some("未能读取 AIOps 歌词"),
                        _ => {}
                    }
                } else {
                    warning = Some("连接这首歌所在的 AIOps 服务器后自动匹配");
                }
                self.remote_file.as_deref()
            }
        };
        if !cancelled()
            && let Some(file) = file
        {
            let lines = lyrics::embedded(file);
            if !lines.is_empty() {
                return Found::new("embedded", lines);
            }
        }
        if let Some(store) = &self.store {
            let lines = store.read(false);
            if !lines.is_empty() {
                return Found::new("online", lines);
            }
        }
        if file.is_none() {
            return Found::empty(warning.unwrap_or("播放后自动匹配歌词"));
        }
        if cancelled() || !self.online {
            return Found::empty(warning.unwrap_or("没有找到同目录或内嵌歌词"));
        }
        if !online::searchable(track) {
            return Found::empty("无法联网匹配，请检查歌名、歌手和时长");
        }
        match lookup(track) {
            Ok(Some(text)) if !cancelled() => {
                let lines = lyrics::parse(&text);
                if lines.is_empty() {
                    return Found::empty("在线歌词格式无效");
                }
                let mut result = Found::new("online", lines);
                if self
                    .store
                    .as_ref()
                    .is_none_or(|s| Store::write(&s.online, text.as_bytes()).is_err())
                {
                    result.message = "歌词未能缓存".into();
                }
                result
            }
            Ok(_) => Found::empty(warning.unwrap_or("没有找到能确认版本的歌词")),
            Err(reason) => Found::empty(reason),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use xingxun_music::library::Library;

    fn request(dir: &Path) -> Request {
        let song = Song {
            id: 3,
            source: Source::Local,
            server: String::new(),
            track: Track {
                path: dir.join("录音.mp3"),
                title: "占位标题".into(),
                artist: "测试歌手".into(),
                album: "测试专辑".into(),
                duration: 75.25,
            },
        };
        Request {
            store: Store::new(&dir.join("library.json"), &song),
            song,
            preferred: None,
            remote_file: None,
            client: None,
            online: false,
        }
    }

    fn offline(req: &Request) -> Found {
        req.find(&|| false, |_| panic!("不应该发起联网查询"))
    }

    fn scan(dir: &Path) -> Arc<AssetFolder> {
        Arc::new(AssetFolder::scan(dir, &|| false).unwrap())
    }

    #[test]
    fn manual_then_preferred_folder_then_local_sidecar() {
        let dir = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        let mut req = request(dir.path());
        fs::write(dir.path().join("录音.lrc"), "同目录占位").unwrap();
        fs::write(folder.path().join("录音.lrc"), "[00:01]指定目录占位").unwrap();
        req.preferred = Some(scan(folder.path()));
        let store = req.store.as_ref().unwrap();
        store.link("手动占位".as_bytes()).unwrap();
        assert_eq!(offline(&req).source, "manual");
        store.unlink().unwrap();
        let found = offline(&req);
        assert_eq!(found.source, "folder");
        assert_eq!(found.lines[0].text, "指定目录占位");
        assert!(!store.manual.exists() && !store.online.exists());

        let other = tempfile::tempdir().unwrap();
        fs::write(other.path().join("无关.lrc"), "无关占位").unwrap();
        req.preferred = Some(scan(other.path()));
        assert_eq!(offline(&req).source, "local");
    }

    #[test]
    fn preferred_folder_beats_remote_song_cache_without_overwriting_it() {
        let dir = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        let mut req = request(dir.path());
        req.online = true;
        req.song.source = Source::Remote;
        req.song.track.path = "专辑/录音.mp3".into();
        req.song.server = "https://one.example".into();
        req.store = Store::new(&dir.path().join("library.json"), &req.song);
        let store = req.store.as_ref().unwrap();
        Store::write(&store.online, "历史缓存".as_bytes()).unwrap();
        req.preferred = Some(scan(folder.path()));
        assert_eq!(offline(&req).source, "online");
        fs::write(folder.path().join("录音.lrc"), "远程曲目占位").unwrap();
        req.preferred = Some(scan(folder.path()));
        let found = offline(&req);
        assert_eq!(found.source, "folder");
        assert_eq!(found.lines[0].text, "远程曲目占位");
        assert_eq!(fs::read_to_string(&store.online).unwrap(), "历史缓存");
        assert!(!store.manual.exists());
    }

    #[test]
    fn online_is_optional_and_cache_yields_to_local_and_manual_lyrics() {
        let dir = tempfile::tempdir().unwrap();
        let old: Library = serde_json::from_str(r#"{"dark":true}"#).unwrap();
        assert!(!old.online_lyrics);
        let mut req = request(dir.path());
        assert!(offline(&req).lines.is_empty());
        req.online = true;
        let first = req.find(&|| false, |_| Ok(Some("[00:02]缓存测试".into())));
        assert_eq!(first.source, "online");
        assert_eq!(first.lines[0].time, Some(2.));
        assert_eq!(offline(&req).source, "online");
        let req = request(dir.path());
        assert_eq!(offline(&req).lines[0].text, "缓存测试");
        let store = req.store.as_ref().unwrap();
        fs::write(dir.path().join("测试歌手 - 占位标题.LRC"), "本地文件").unwrap();
        assert_eq!(offline(&req).source, "local");
        store.link("手动指定".as_bytes()).unwrap();
        assert!(store.link(b"[ar:metadata only]").is_err());
        assert_eq!(offline(&req).lines[0].text, "手动指定");
        store.unlink().unwrap();
        assert_eq!(offline(&req).source, "local");
    }

    #[test]
    fn cancelled_queries_cannot_create_an_association() {
        let dir = tempfile::tempdir().unwrap();
        let mut req = request(dir.path());
        req.online = true;
        let cancelled = Cell::new(false);
        let result = req.find(&|| cancelled.get(), |_| {
            cancelled.set(true);
            Ok(Some("过期结果".into()))
        });
        assert!(result.lines.is_empty());
        assert!(!req.store.unwrap().online.exists());
    }

    #[test]
    fn remote_paths_are_namespaced_by_server_and_manual_links_survive_metadata_updates() {
        let dir = tempfile::tempdir().unwrap();
        let library = dir.path().join("library.json");
        let mut song = request(dir.path()).song;
        song.source = Source::Remote;
        song.track.path = "folder/test.flac".into();
        song.server = "https://one.example".into();
        let original = Store::new(&library, &song).unwrap();
        original.link("占位行".as_bytes()).unwrap();
        song.track.duration += 20.;
        let updated = Store::new(&library, &song).unwrap();
        assert_eq!(updated.read(true)[0].text, "占位行");
        assert_ne!(updated.online, original.online);
        song.server = "https://two.example".into();
        let other = Store::new(&library, &song).unwrap();
        assert!(other.read(true).is_empty());
        assert_ne!(other.online, updated.online);
    }
}
