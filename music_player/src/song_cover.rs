//! 列表先从本机读取，网络查找单独排队，优先处理正在播放和手动刷新的歌曲。
use base64::{Engine, engine::general_purpose::STANDARD};
use sha2::{Digest, Sha256};
use std::{
    collections::VecDeque,
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::{Arc, Weak, mpsc},
    thread,
};
use xingxun_music::{
    artwork,
    asset_folder::AssetFolder,
    library::{Song, Source},
    media,
    remote::Client,
};

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Visible,
    Playing,
    Refresh,
}

pub struct Request {
    pub song: Song,
    pub preferred: Option<Arc<AssetFolder>>,
    pub mode: Mode,
    pub directory: Option<PathBuf>,
    pub audio: Option<PathBuf>,
    pub client: Option<Client>,
    pub online: bool,
    pub token: Weak<()>,
}

pub struct Response {
    pub id: u64,
    pub token: Weak<()>,
    pub data: Option<String>,
    pub notice: Option<String>,
}

enum Origin {
    Remote,
    Online,
}

/// 内嵌封面已包含在原音频里。这里只读取匹配的图片和现有缓存，不请求在线服务。
pub fn for_upload(
    song: &Song,
    library: &Path,
    preferred: Option<&AssetFolder>,
) -> Result<Option<media::Sidecar>, String> {
    if song.source != Source::Local {
        return Err("只能上传本地歌曲的封面".into());
    }
    let track = &song.track;
    if let Some(file) = preferred.and_then(|folder| folder.cover_file(track)) {
        return Ok(Some(file));
    }
    if media::embedded_cover(&track.path).is_some() {
        return Ok(None);
    }
    if let Some(file) = media::external_cover_file(track) {
        return Ok(Some(file));
    }
    let cached = library
        .parent()
        .and_then(|dir| cache_path(&dir.join("covers"), song, Origin::Online))
        .filter(|path| {
            path.symlink_metadata()
                .is_ok_and(|m| m.len() <= 1024 * 1024)
        })
        .and_then(|path| media::read_cover_file(&path));
    Ok(cached)
}

fn cache_path(dir: &Path, song: &Song, origin: Origin) -> Option<PathBuf> {
    let track = &song.track;
    // 服务器目录图和内嵌封面是曲目私有的，公开专辑封面可以在同张专辑内复用。
    let key = match origin {
        // 旧版本可能把混放目录中的通用图片存进缓存，不能继续沿用。
        Origin::Remote => serde_json::to_vec(&("remote-v2", &song.server, &track.path)),
        Origin::Online if artwork::known_album(track) => {
            serde_json::to_vec(&("album", &track.artist, &track.album))
        }
        Origin::Online => {
            serde_json::to_vec(&("track", &track.artist, &track.title, track.duration.round()))
        }
    }
    .ok()?;
    Some(dir.join(format!("{}.jpg", hex::encode(Sha256::digest(key)))))
}

impl Request {
    fn cancelled(&self) -> bool {
        self.token.strong_count() == 0
    }

    fn cache(&self, origin: Origin) -> Option<PathBuf> {
        cache_path(self.directory.as_deref()?, &self.song, origin)
    }

    fn save(&self, origin: Origin, url: &str) -> Option<()> {
        let path = self.cache(origin)?;
        let bytes = STANDARD
            .decode(url.strip_prefix("data:image/jpeg;base64,")?)
            .ok()?;
        let dir = path.parent()?;
        fs::create_dir_all(dir).ok()?;
        let mut file = tempfile::NamedTempFile::new_in(dir).ok()?;
        file.write_all(&bytes).ok()?;
        if self.cancelled() {
            return None;
        }
        file.persist(path).ok()?;
        Some(())
    }

    fn cached(&self, origin: Origin) -> Option<String> {
        let path = self.cache(origin)?;
        let meta = path.symlink_metadata().ok()?;
        if !meta.is_file() || meta.len() > 1024 * 1024 {
            return None;
        }
        let mut bytes = Vec::new();
        fs::File::open(path)
            .ok()?
            .take(1024 * 1024 + 1)
            .read_to_end(&mut bytes)
            .ok()?;
        media::thumbnail(&bytes)
    }

    fn local(&self) -> Option<String> {
        if let Some(folder) = &self.preferred
            && let Some(image) = folder.cover(&self.song.track)
        {
            return Some(image);
        }
        match self.song.source {
            Source::Local => {
                if let Some(image) = media::local_cover(&self.song.track) {
                    return Some(image);
                }
            }
            Source::Remote => {
                if let Some(image) = self.audio.as_deref().and_then(media::embedded_cover) {
                    self.save(Origin::Remote, &image);
                    return Some(image);
                }
                if (self.mode != Mode::Refresh || self.client.is_none())
                    && let Some(image) = self.cached(Origin::Remote)
                {
                    return Some(image);
                }
                if self.client.is_some() {
                    return None;
                }
            }
            Source::Demo => return None,
        }
        if self.mode == Mode::Refresh && self.online {
            return None;
        }
        self.cached(Origin::Online)
    }

    fn network(&self) -> Result<Option<String>, String> {
        let cancelled = || self.cancelled();
        let track = &self.song.track;
        let mut error = None;
        if let Some(client) = &self.client {
            match client.cover(track, &cancelled) {
                Ok(Some(image)) => {
                    self.save(Origin::Remote, &image);
                    return Ok(Some(image));
                }
                Ok(None) => {}
                Err(_) => error = Some("未能读取 AIOps 封面".to_string()),
            }
        }
        // 排队时同专辑的另一首歌可能已经完成查找。
        if self.mode != Mode::Refresh
            && let Some(image) = self.cached(Origin::Online)
        {
            return Ok(Some(image));
        }
        if self.online && !self.cancelled() {
            match artwork::lookup(track, &cancelled) {
                Ok(Some(image)) => {
                    self.save(Origin::Online, &image);
                    return Ok(Some(image));
                }
                Ok(None) => {}
                Err(message) => error = Some(message),
            }
        }
        if let Some(error) = error {
            Err(error)
        } else {
            Ok(None)
        }
    }

    fn finish(self, result: Result<Option<String>, String>) -> Response {
        let notice = (self.mode == Mode::Refresh).then(|| match &result {
            Ok(Some(_)) => "已更新封面".into(),
            Err(error) => error.clone(),
            Ok(None) if !self.online => "没有找到封面，可在设置中开启自动联网获取封面".into(),
            Ok(None) => "没有找到匹配的封面".into(),
        });
        let data = result.ok().flatten().or_else(|| {
            if self.mode != Mode::Refresh {
                return None;
            }
            if self.song.source == Source::Remote
                && let Some(image) = self.cached(Origin::Remote)
            {
                return Some(image);
            }
            self.cached(Origin::Online)
        });
        Response {
            id: self.song.id,
            token: self.token,
            data,
            notice,
        }
    }
}

pub fn start(emit: impl Fn(Response) + Send + Clone + 'static) -> mpsc::Sender<Request> {
    let (tx, local) = mpsc::channel::<Request>();
    let (fetch, remote) = mpsc::channel::<Request>();
    let send = emit.clone();
    thread::spawn(move || {
        for job in local {
            if job.cancelled() {
                continue;
            }
            let data = job.local();
            if data.is_none() && (job.online || job.client.is_some()) {
                let _ = fetch.send(job);
            } else {
                send(job.finish(Ok(data)));
            }
        }
    });
    thread::spawn(move || {
        let mut pending = VecDeque::new();
        loop {
            if pending.is_empty() {
                let Ok(job) = remote.recv() else { break };
                pending.push_back(job);
            }
            pending.extend(remote.try_iter());
            pending.retain(|job| !job.cancelled());
            let index = pending
                .iter()
                .position(|job| job.mode != Mode::Visible)
                .unwrap_or(0);
            if let Some(job) = pending.remove(index) {
                let result = job.network();
                emit(job.finish(result));
            }
        }
    });
    tx
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{path::Path, time::Duration};
    use xingxun_music::media::Track;

    fn request(root: &Path, guard: &Arc<()>) -> Request {
        Request {
            preferred: None,
            song: Song {
                id: 5,
                source: Source::Local,
                server: String::new(),
                track: Track {
                    title: "样本一".into(),
                    artist: "占位歌手".into(),
                    album: "同一张专辑".into(),
                    path: root.join("01.wav"),
                    duration: 120.0,
                },
            },
            mode: Mode::Visible,
            directory: Some(root.join("covers")),
            audio: None,
            client: None,
            online: false,
            token: Arc::downgrade(guard),
        }
    }

    fn image(root: &Path, size: u32) -> String {
        named_image(&root.join("样图.png"), size)
    }

    fn named_image(path: &Path, size: u32) -> String {
        image::RgbImage::new(size, size).save(path).unwrap();
        media::thumbnail(&fs::read(path).unwrap()).unwrap()
    }

    fn scan(dir: &Path) -> Arc<AssetFolder> {
        Arc::new(AssetFolder::scan(dir, &|| false).unwrap())
    }

    #[test]
    fn upload_preserves_original_images_and_uses_only_matching_files() {
        let dir = tempfile::tempdir().unwrap();
        let library = dir.path().join("library.json");
        let guard = Arc::new(());
        let mut req = request(dir.path(), &guard);
        fs::write(&req.song.track.path, [0; 8]).unwrap();
        let upload = |folder| for_upload(&req.song, &library, folder).unwrap();
        let image = image(dir.path(), 40);
        assert_eq!(upload(None), None);
        req.save(Origin::Online, &image).unwrap();
        let cached = fs::read(req.cache(Origin::Online).unwrap()).unwrap();
        assert_eq!(upload(None), Some(("jpg".into(), cached)));

        let picture = dir.path().join("01.png");
        named_image(&picture, 640);
        assert_eq!(
            upload(None),
            Some(("png".into(), fs::read(&picture).unwrap()))
        );
        let preferred = tempfile::tempdir().unwrap();
        let picture2 = preferred.path().join("01.png");
        named_image(&picture2, 60);
        let folder = scan(preferred.path());
        assert_eq!(
            upload(Some(&folder)),
            Some(("png".into(), fs::read(&picture2).unwrap()))
        );
        fs::write(&picture2, b"broken").unwrap();
        assert_eq!(
            upload(Some(&folder)),
            Some(("png".into(), fs::read(&picture).unwrap()))
        );
        req.song.source = Source::Remote;
        assert!(for_upload(&req.song, &library, None).is_err());
    }

    #[test]
    fn preferred_folder_beats_local_art_and_cache_even_on_refresh() {
        let dir = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        let guard = Arc::new(());
        let mut req = request(dir.path(), &guard);
        req.save(Origin::Online, &image(dir.path(), 40)).unwrap();
        let cached = req.cached(Origin::Online).unwrap();
        let local = named_image(&dir.path().join("01.png"), 20);
        assert_ne!(local, cached);
        named_image(&folder.path().join("无关.png"), 30);
        req.preferred = Some(scan(folder.path()));
        assert_eq!(req.local().unwrap(), local);

        let expected = named_image(&folder.path().join("01.png"), 60);
        req.preferred = Some(scan(folder.path()));
        assert_eq!(req.local().unwrap(), expected);
        req.mode = Mode::Refresh;
        req.online = true;
        assert_eq!(req.local().unwrap(), expected);
        assert_eq!(req.cached(Origin::Online).unwrap(), cached);
    }

    #[test]
    fn preferred_folder_beats_aiops_cache_without_overwriting_it() {
        let dir = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        let guard = Arc::new(());
        let mut req = request(dir.path(), &guard);
        req.song.source = Source::Remote;
        req.song.track.path = "专辑/01.wav".into();
        req.song.server = "https://one.example".into();
        req.save(Origin::Remote, &image(dir.path(), 40)).unwrap();
        let cached = req.cached(Origin::Remote).unwrap();
        req.preferred = Some(scan(folder.path()));
        assert_eq!(req.local().unwrap(), cached);
        let expected = named_image(&folder.path().join("01.png"), 60);
        req.preferred = Some(scan(folder.path()));
        for mode in [Mode::Visible, Mode::Playing, Mode::Refresh] {
            req.mode = mode;
            assert_eq!(req.local().unwrap(), expected);
        }
        assert_eq!(req.cached(Origin::Remote).unwrap(), cached);
        assert!(req.cached(Origin::Online).is_none());
    }

    #[test]
    fn local_image_beats_shared_album_cache_and_unknown_albums_are_separate() {
        let dir = tempfile::tempdir().unwrap();
        let guard = Arc::new(());
        let mut req = request(dir.path(), &guard);
        let data = image(dir.path(), 40);
        req.save(Origin::Online, &data).unwrap();
        let path = req.cache(Origin::Online);
        req.song.track.title = "样本二".into();
        req.song.track.path = dir.path().join("02.wav");
        assert_eq!(req.cache(Origin::Online), path);
        assert!(req.local().is_some());
        req.song.track.artist = "另一位歌手".into();
        assert!(req.local().is_none());
        req.song.track.artist = "占位歌手".into();
        image::RgbImage::new(20, 20)
            .save(dir.path().join("02.png"))
            .unwrap();
        assert_ne!(req.local().unwrap(), req.cached(Origin::Online).unwrap());
        req.song.track.album = "未知专辑".into();
        let first = req.cache(Origin::Online);
        req.song.track.title = "样本三".into();
        assert_ne!(req.cache(Origin::Online), first);
    }

    #[test]
    fn remote_cache_is_per_server_and_invalid_or_cancelled_writes_do_not_replace_it() {
        let dir = tempfile::tempdir().unwrap();
        let guard = Arc::new(());
        let mut req = request(dir.path(), &guard);
        req.song.source = Source::Remote;
        req.song.track.path = "专辑/01.wav".into();
        req.song.server = "https://one.example".into();
        let data = image(dir.path(), 50);
        req.save(Origin::Remote, &data).unwrap();
        let cached = req.local().unwrap();
        req.song.server = "https://two.example".into();
        assert!(req.local().is_none());
        req.song.server = "https://one.example".into();
        assert!(req.save(Origin::Remote, "bad").is_none());
        drop(guard);
        assert!(req.save(Origin::Remote, &image(dir.path(), 80)).is_none());
        assert_eq!(req.local(), Some(cached));
        fs::write(req.cache(Origin::Remote).unwrap(), b"invalid").unwrap();
        assert!(req.local().is_none());
    }

    #[test]
    fn worker_keeps_old_image_when_refresh_fails_and_skips_cancelled_preview() {
        let dir = tempfile::tempdir().unwrap();
        let guard = Arc::new(());
        let (tx, rx) = mpsc::channel();
        let worker = start(move |answer| {
            tx.send(answer).unwrap();
        });
        let mut stale = request(dir.path(), &Arc::new(()));
        stale.song.id = 6;
        worker.send(stale).unwrap();
        let mut req = request(dir.path(), &guard);
        req.song.track.artist = "未知歌手".into();
        req.mode = Mode::Refresh;
        req.online = true;
        req.save(Origin::Online, &image(dir.path(), 48)).unwrap();
        worker.send(req).unwrap();
        let response = rx.recv_timeout(Duration::from_secs(3)).unwrap();
        assert_eq!(response.id, 5);
        assert!(response.notice.unwrap().contains("没有找到"));
        assert!(
            response
                .data
                .unwrap()
                .starts_with("data:image/jpeg;base64,")
        );
    }
}
