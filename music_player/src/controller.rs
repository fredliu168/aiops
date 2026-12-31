//! 音频和曲库只由控制线程修改。扫描、封面与网络请求在其他线程执行。
mod transfers;
use crate::{
    analysis, comments,
    folders::{Indexes, Kind, Scanned},
    local_comments,
    models::{BEAT, MEL, SPLEETER, WHISPER},
    song_cover::{self, Mode as CoverMode},
    song_lyrics::{Found, Request, Store},
};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    fs::File,
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, Weak, mpsc},
    thread,
    time::{Duration, Instant},
};
use tempfile::{NamedTempFile, TempDir};
use xingxun_music::{
    audio::Audio,
    library::{Library, Queue, Source},
    lyrics,
    media::{self, Scan, Track},
    remote::{Client, Listing},
};

pub enum Input {
    Cmd(Value),
    Import(Vec<PathBuf>),
    AssetFolder(Kind, PathBuf),
    CommentFile(PathBuf),
    LinkLyrics(u64, PathBuf),
    Shutdown,
}

// 每次浏览和下载分别持有一个独立令牌。替换或释放它会取消对应任务，
// 即使线程已经把结果发回，也不会让旧结果覆盖新的连接或曲目。
type Token = Weak<()>;
type Download = Result<(NamedTempFile, Option<Track>), String>;

enum Work {
    Transfer(Token, transfers::Update),
    LocalScan { scan: Scan, refresh: bool },
    Indexed(Scanned),
    Cover(song_cover::Response),
    Comments(Token, Value),
    CommentFile(Token, Result<PathBuf, String>),
    Lyrics(Token, Found),
    LrcFailed(u64, String),
    LinkLyrics(u64, Option<Vec<u8>>),
    Analyzing(Token, &'static str, Option<i32>),
    TempoReady(Token, analysis::Output),
    Analyzed(Token, Result<analysis::Output, String>),
    Listing(Token, String, bool, Result<(Client, Listing), String>),
    Progress(Token, f64),
    Downloaded(Token, u64, Download),
}

struct LyricJob {
    id: u64,
    guard: Arc<()>,
    response: Option<Found>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct AnalysisPlan {
    automatic: bool,
    tempo: bool,
    lyrics: bool,
}

impl AnalysisPlan {
    fn missing(source: Source, response: &Found) -> Option<Self> {
        let tempo = response.tempo.is_none() && !response.no_tempo;
        let lyrics = source != Source::Demo && response.lines.is_empty() && !response.no_lyrics;
        (tempo || lyrics).then_some(Self {
            automatic: true,
            tempo,
            lyrics,
        })
    }
}

struct AnalysisJob {
    id: u64,
    plan: AnalysisPlan,
    _guard: Arc<()>,
}

#[derive(PartialEq)]
enum State {
    Stopped,
    Playing,
    Paused,
}

struct Controller {
    emit: Box<dyn Fn(Value)>,
    library: Library,
    refreshing_local: bool,
    indexes: Indexes,
    path: Option<PathBuf>,
    save_at: Option<Instant>,
    audio: Audio,
    state: State,
    waveform_visible: bool,
    client: Option<Client>,
    remote_exports: Arc<()>,
    browsing: Option<Arc<()>>,
    transfer: Option<transfers::Job>,
    downloading: Option<Arc<()>>,
    progress: f64,
    cache: Option<(u64, NamedTempFile)>,
    cache_dir: Option<TempDir>,
    covers: mpsc::Sender<song_cover::Request>,
    cover_jobs: HashMap<u64, (CoverMode, Arc<()>)>,
    cover_revision: u64,
    comment_job: Option<Arc<()>>,
    comment_picker: Option<Arc<()>>,
    comment_database: Option<PathBuf>,
    lyrics: Option<LyricJob>,
    analysis: Option<AnalysisJob>,
    auto_pending: bool,
    work: mpsc::Sender<Work>,
}

pub fn start(path: PathBuf, emit: impl Fn(Value) + Send + Sync + 'static) -> mpsc::Sender<Input> {
    let (tx, inputs) = mpsc::channel();
    thread::spawn(move || {
        let (work, done) = mpsc::channel();
        let results = work.clone();
        let covers = song_cover::start(move |response| {
            let _ = results.send(Work::Cover(response));
        });

        // 无法解析原曲库时，允许临时播放，但不覆盖原文件。
        let (library, path) = match Library::load(&path) {
            Ok(library) => (library, Some(path)),
            Err(_) => (Library::default(), None),
        };
        let mut audio = Audio::new();
        audio.set_volume(library.volume);
        let mut app = Controller {
            emit: Box::new(emit),
            library,
            refreshing_local: false,
            indexes: Indexes::default(),
            path,
            save_at: None,
            audio,
            state: State::Stopped,
            waveform_visible: false,
            client: None,
            remote_exports: Arc::new(()),
            browsing: None,
            transfer: None,
            downloading: None,
            progress: 0.0,
            cache: None,
            cache_dir: None,
            covers,
            cover_jobs: HashMap::new(),
            cover_revision: 0,
            comment_job: None,
            comment_picker: None,
            comment_database: None,
            lyrics: None,
            analysis: None,
            auto_pending: false,
            work,
        };
        app.sync_folders(false);
        let mut tick = Instant::now();
        let mut wave_tick = Instant::now();
        loop {
            match inputs.recv_timeout(Duration::from_millis(50)) {
                Ok(Input::Cmd(cmd)) => {
                    if let Err(text) = app.command(cmd) {
                        app.toast(text);
                    }
                }
                Ok(Input::Import(paths)) => app.import(paths),
                Ok(Input::CommentFile(path)) => {
                    let token = Arc::downgrade(app.comment_picker.insert(Arc::new(())));
                    let work = app.work.clone();
                    thread::spawn(move || {
                        let result = if path.is_absolute() && path.to_str().is_some() {
                            local_comments::validate(&path).map(|()| path)
                        } else {
                            Err("无法识别评论库路径".into())
                        };
                        let _ = work.send(Work::CommentFile(token, result));
                    });
                }
                Ok(Input::AssetFolder(kind, path)) => {
                    if path.is_absolute() && path.to_str().is_some() {
                        app.set_folder(kind, Some(path));
                    } else {
                        app.toast("无法识别这个文件夹的路径");
                    }
                }
                Ok(Input::LinkLyrics(id, path)) => {
                    let work = app.work.clone();
                    thread::spawn(move || {
                        let _ = work.send(Work::LinkLyrics(id, lyrics::read_bytes(&path)));
                    });
                }
                Ok(Input::Shutdown) | Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Err(mpsc::RecvTimeoutError::Timeout) => {}
            }
            for event in done.try_iter().take(32) {
                app.result(event);
            }
            if app.state == State::Playing && app.audio.finished() {
                app.advance(false, true);
            }
            if app.state == State::Playing && wave_tick.elapsed() >= Duration::from_millis(50) {
                app.waveform();
                wave_tick = Instant::now();
            }
            if tick.elapsed() >= Duration::from_millis(250) {
                if app.state == State::Playing {
                    app.status();
                }
                tick = Instant::now();
            }
            if app.save_at.is_some_and(|time| Instant::now() >= time) {
                app.save();
            }
        }
        app.browsing = None;
        app.transfer = None;
        app.stop();
        drop(done);
        app.cache_dir = None;
        if app.save_at.is_some() {
            app.save();
        }
        (app.emit)(json!({"event":"closed"}));
    });
    tx
}

impl Controller {
    fn toast(&self, text: impl AsRef<str>) {
        (self.emit)(json!({"event":"toast","text":text.as_ref()}));
    }

    fn status(&self) {
        let id = self.library.queue.current;
        let duration = self
            .audio
            .duration()
            .or_else(|| {
                id.and_then(|id| self.library.song(id))
                    .map(|song| song.track.duration)
            })
            .unwrap_or_default();
        (self.emit)(json!({
            "event":"status","id":id,"playing":self.state == State::Playing,
            "loading":self.downloading.is_some(),"progress":self.progress,
            "cached":self.cache.as_ref().is_some_and(|(other,_)| Some(*other)==id),
            "position":self.audio.position(),"duration":duration
        }));
        if self.state != State::Playing {
            self.waveform();
        }
    }

    fn waveform(&self) {
        if !self.waveform_visible {
            return;
        }
        let (end, levels) = self.audio.waveform().unwrap_or_default();
        (self.emit)(json!({
            "event":"waveform","id":self.library.queue.current,"end":end,"levels":levels
        }));
    }

    fn snapshot(&self) {
        (self.emit)(json!({
            "event":"library", "data":self.library, "connected":self.client.is_some(),
            "allowInvalidCertificate":self.client.as_ref().is_some_and(Client::allows_invalid_certificate),
            "folders":self.indexes.status(&self.library.asset_folders),
            "commentDatabase":self.comment_database,
            "coverRevision":self.cover_revision
        }));
    }

    fn changed(&mut self) {
        self.save_at = Some(Instant::now() + Duration::from_millis(300));
        self.snapshot();
    }

    fn save(&mut self) {
        self.save_at = None;
        if let Some(path) = &self.path
            && let Err(error) = self.library.save(path)
        {
            self.toast(format!("无法保存曲库：{error}"));
        }
    }

    fn command(&mut self, cmd: Value) -> Result<(), String> {
        let action = cmd["cmd"].as_str().unwrap_or_default();
        let id = || cmd["id"].as_u64().ok_or("请选择歌曲");
        let list = || {
            cmd["index"]
                .as_u64()
                .and_then(|n| usize::try_from(n).ok())
                .filter(|&i| i < self.library.lists.len())
                .ok_or("歌单不存在")
        };
        match action {
            "watchWaveform" => {
                self.waveform_visible = cmd["enabled"] == true;
                self.waveform();
            }
            "ready" => {
                self.snapshot();
                self.status();
                self.model_status();
                if self.path.is_none() {
                    self.toast("无法读取曲库，本次操作不会覆盖原文件");
                }
            }
            "play" => {
                let id = id()?;
                let mut queue = self.library.queue.clone();
                if let Some(ids) = cmd["ids"].as_array() {
                    let mut valid: HashSet<_> = self.library.songs.iter().map(|s| s.id).collect();
                    let mut ids: Vec<_> = ids
                        .iter()
                        .filter_map(Value::as_u64)
                        .filter(|i| valid.remove(i))
                        .collect();
                    if !ids.contains(&id) {
                        ids.push(id);
                    }
                    queue.replace(ids, id);
                } else {
                    if !queue.ids.contains(&id) {
                        queue.ids.push(id);
                    }
                    queue.current = Some(id);
                }
                self.play(queue);
            }
            "toggle" => {
                if self.downloading.is_some() {
                    self.stop();
                } else if self.state == State::Stopped {
                    if self.library.queue.current.is_none() {
                        return Err("播放队列为空，请先选择歌曲".into());
                    }
                    self.play(self.library.queue.clone());
                    return Ok(());
                } else {
                    let pause = self.state == State::Playing;
                    self.audio.set_paused(pause);
                    self.state = if pause { State::Paused } else { State::Playing };
                }
                self.status();
            }
            "next" | "prev" => self.advance(action == "prev", false),
            "seek" => {
                let seconds = cmd["seconds"].as_f64().ok_or("播放位置无效")?;
                self.audio.seek(seconds)?;
                self.status();
            }
            "volume" => {
                let value = cmd["value"].as_f64().ok_or("音量无效")?.clamp(0., 1.) as f32;
                self.library.volume = value;
                self.audio.set_volume(value);
                if self.state == State::Paused {
                    self.waveform();
                }
                self.save_at = Some(Instant::now() + Duration::from_millis(300));
            }
            "shuffle" | "repeat" | "dark" | "portable" => {
                match action {
                    "portable" => self.library.portable = !self.library.portable,
                    "shuffle" => self.library.queue.shuffle = !self.library.queue.shuffle,
                    "repeat" => self.library.queue.repeat = (self.library.queue.repeat % 3 + 1) % 3,
                    _ => self.library.dark = !self.library.dark,
                }
                self.changed();
            }
            "newList" => {
                self.library
                    .new_list(cmd["name"].as_str().unwrap_or(""), cmd["id"].as_u64())?;
                self.changed();
            }
            "deleteList" => {
                let index = list()?;
                self.library.lists.remove(index);
                self.changed();
            }
            "favorite" | "inList" | "enqueue" | "remove" | "dequeue" => {
                let id = id()?;
                self.library.song(id).ok_or("曲库中没有这首歌")?;
                let previous = self.library.queue.current;
                match action {
                    "favorite" => toggle_id(&mut self.library.favorites, id),
                    "inList" => {
                        let index = list()?;
                        toggle_id(&mut self.library.lists[index].ids, id);
                    }
                    "enqueue" => {
                        let queue = &mut self.library.queue;
                        if !queue.ids.contains(&id) {
                            queue.ids.push(id);
                        }
                        queue.current.get_or_insert(id);
                    }
                    "dequeue" => self.library.queue.remove(id),
                    _ => {
                        self.cover_jobs.remove(&id);
                        self.library.remove(id);
                    }
                }
                if self.library.queue.current != previous {
                    self.stop();
                }
                self.changed();
                if self.library.queue.current != previous {
                    self.status();
                }
            }
            "refreshLocal" => self.refresh_local(),
            "clearAssetFolder" => {
                self.set_folder(Kind::parse(&cmd).ok_or("请选择文件夹类型")?, None);
            }
            "rescanAssetFolders" => {
                self.sync_folders(true);
                let paths = &self.library.asset_folders;
                match (paths.lyrics.is_some(), paths.covers.is_some()) {
                    (true, true) => self.refresh_assets(Kind::Both),
                    (true, false) => self.refresh_assets(Kind::Lyrics),
                    (false, true) => self.refresh_assets(Kind::Covers),
                    _ => {}
                }
                self.snapshot();
            }
            "lyricMode" => {
                self.library.lyrics_by_line = !self.library.lyrics_by_line;
                self.changed();
            }
            "simplifiedLyrics" => {
                let enabled = cmd["enabled"].as_bool().ok_or("简体歌词设置无效")?;
                if self.library.simplified_lyrics != enabled {
                    self.library.simplified_lyrics = enabled;
                    self.changed();
                    if let Some(job) = &self.lyrics
                        && Some(job.id) == self.library.queue.current
                        && let Some(response) = &job.response
                        && response.source == "ai"
                    {
                        (self.emit)(response.event(job.id, enabled));
                    }
                }
            }
            "autoAnalysis" => {
                let enabled = cmd["enabled"].as_bool().ok_or("自动识别设置无效")?;
                if self.library.auto_analysis != enabled {
                    self.library.auto_analysis = enabled;
                    if !enabled && self.analysis.as_ref().is_some_and(|job| job.plan.automatic) {
                        self.end_analysis();
                    }
                    self.auto_pending =
                        enabled && self.state != State::Stopped && self.analysis.is_none();
                    self.changed();
                    if self.auto_pending
                        && let Some(id) = self.library.queue.current
                    {
                        self.find_lyrics(id);
                    }
                }
            }
            "analyze" | "cancelAnalysis" => {
                let id = id()?;
                if Some(id) != self.library.queue.current {
                    return Ok(());
                }
                if action == "cancelAnalysis" {
                    self.auto_pending = false;
                    self.end_analysis();
                } else if self.analysis.is_none() {
                    let plan = AnalysisPlan {
                        automatic: false,
                        tempo: true,
                        lyrics: cmd["lyrics"] == true,
                    };
                    self.analyze(id, plan, cmd["download"] == true)?;
                    self.auto_pending = false;
                }
            }
            "onlineLyrics" => {
                self.library.online_lyrics = cmd["enabled"].as_bool().ok_or("歌词设置无效")?;
                self.lyrics = None;
                self.changed();
                if self.state != State::Stopped
                    && let Some(id) = self.library.queue.current
                {
                    self.find_lyrics(id);
                }
            }
            "lyrics" | "refreshLyrics" | "unlinkLyrics" => {
                let id = id()?;
                if Some(id) != self.library.queue.current {
                    return Ok(());
                }
                if action == "unlinkLyrics" {
                    self.auto_pending = false;
                    self.end_analysis();
                    self.lyric_store(id)?.unlink()?;
                }
                if action != "lyrics" {
                    self.lyrics = None;
                }
                self.find_lyrics(id);
            }
            "onlineCovers" => {
                self.library.online_covers = cmd["enabled"].as_bool().ok_or("封面设置无效")?;
                self.cover_jobs.clear();
                self.changed();
                if self.state != State::Stopped
                    && let Some(id) = self.library.queue.current
                {
                    self.find_cover(id, CoverMode::Playing);
                }
            }
            "clearCommentFile" => {
                self.comment_picker = None;
                self.library.comment_file = None;
                self.detect_comment_database();
                self.changed();
            }
            "comments" => {
                let platform = match cmd["platform"].as_str() {
                    Some("local") => "local",
                    Some("aiops") => "aiops",
                    Some("qq") => "qq",
                    Some("netease") => "netease",
                    _ => return Err("请选择评论平台".into()),
                };
                self.comments(
                    id()?,
                    platform,
                    cmd["request"].as_u64().ok_or("缺少请求编号")?,
                    cmd["version"].as_str().map(str::to_owned),
                );
            }
            "cancelComments" => self.comment_job = None,
            "cover" | "refreshCover" => {
                let id = id()?;
                self.find_cover(
                    id,
                    if action == "cover" {
                        CoverMode::Visible
                    } else {
                        CoverMode::Refresh
                    },
                );
            }
            "cancelCover" => {
                let id = id()?;
                if let Some((CoverMode::Visible, _)) = self.cover_jobs.get(&id) {
                    self.cover_jobs.remove(&id);
                }
            }
            "connect" | "browse" | "createFolder" => self.browse(cmd),
            "uploadMusic" | "trashUploaded" => {
                if let Err(text) = self.start_transfer(&cmd) {
                    (self.emit)(json!({"event":"transferError","text":text}));
                }
            }
            "cancelTransfer" => self.cancel_transfer(),
            "cancelBrowse" => self.browsing = None,
            "disconnect" => {
                self.cancel_transfer();
                self.comment_job = None;
                self.client = None;
                self.remote_exports = Arc::new(());
                self.browsing = None;
                self.cover_jobs.clear();
                if self
                    .library
                    .queue
                    .current
                    .and_then(|id| self.library.song(id))
                    .is_some_and(|s| s.source == Source::Remote)
                {
                    self.end_analysis();
                    self.stop();
                    self.status();
                }
                self.snapshot();
            }
            "mountFolder" => {
                let server = self.client.as_ref().ok_or("请先连接 AIOps")?.url();
                if cmd["server"] != server {
                    return Err("服务器已切换，请重新选择目录".into());
                }
                let dir = cmd["dir"].as_str().ok_or("请选择目录")?;
                let mounted = self
                    .library
                    .mounted_folders
                    .get(server)
                    .is_some_and(|d| d == dir);
                if mounted {
                    self.library.mounted_folders.remove(server);
                } else {
                    self.library
                        .mounted_folders
                        .insert(server.into(), dir.into());
                }
                self.changed();
                self.toast(if mounted {
                    "已取消挂载，保留歌曲和服务器文件"
                } else {
                    "已挂载，本地上传时默认打开此目录"
                });
            }
            "addRemote" => {
                let server = self.client.as_ref().ok_or("请先连接星巡服务端")?.url();
                if let Some(dir) = cmd["folder"].as_str() {
                    self.library
                        .remote_folders
                        .insert(server.into(), dir.into());
                }
                let paths = cmd["paths"]
                    .as_array()
                    .ok_or("请选择服务器上的音乐")?
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::to_owned)
                    .collect();
                let count = self.library.add_remote(server, paths);
                self.imported(Source::Remote, count, 0);
            }
            _ => return Err("无法识别此操作".into()),
        }
        Ok(())
    }

    fn import(&self, paths: Vec<PathBuf>) {
        let known = self.library.paths(Source::Local, "");
        let work = self.work.clone();
        thread::spawn(move || {
            let _ = work.send(Work::LocalScan {
                scan: media::scan(paths, known),
                refresh: false,
            });
        });
    }

    fn refresh_local(&mut self) {
        if self.refreshing_local {
            return;
        }
        self.refreshing_local = true;
        (self.emit)(json!({"event":"localRefresh","busy":true}));
        let folders = self.library.local_folders.clone();
        let known = self.library.paths(Source::Local, "");
        let excluded = self.library.excluded_local.clone();
        let work = self.work.clone();
        thread::spawn(move || {
            let _ = work.send(Work::LocalScan {
                scan: media::refresh(folders, known, excluded),
                refresh: true,
            });
        });
    }

    fn finish_local_scan(&mut self, scan: Scan, refresh: bool) {
        // 扫描期间还可能拖入其他文件或手动移除歌曲，以当前曲库为准。
        let mut paths = self.library.paths(Source::Local, "");
        let mut count = 0;
        for track in scan.tracks {
            if refresh && self.library.excluded_local.contains(&track.path) {
                continue;
            }
            if paths.insert(track.path.clone()) {
                self.library.add(track, Source::Local, "");
                count += 1;
            }
        }
        if refresh {
            self.refreshing_local = false;
            if count > 0 {
                self.changed();
            }
            (self.emit)(json!({
                "event":"localRefresh","busy":false,"count":count,"failed":scan.failed
            }));
        } else {
            let folders = &mut self.library.local_folders;
            let before = folders.len();
            for folder in scan.folders {
                if !folders.contains(&folder) {
                    folders.push(folder);
                }
            }
            let added = folders.len() - before;
            self.imported(Source::Local, count, added);
            if scan.failed > 0 {
                self.toast(format!("有 {} 个文件无法读取或格式不受支持", scan.failed));
            }
        }
    }

    fn imported(&mut self, source: Source, count: usize, folders_added: usize) {
        self.changed();
        (self.emit)(json!({
            "event":"imported","source":source,"count":count,"foldersAdded":folders_added
        }));
    }

    fn stop(&mut self) {
        self.auto_pending = false;
        // 单曲自然播完时仍允许识别完成；切到其他曲目或移除时丢弃旧任务。
        if self
            .analysis
            .as_ref()
            .is_some_and(|job| Some(job.id) != self.library.queue.current)
        {
            self.end_analysis();
        }
        self.lyrics = None;
        self.downloading = None;
        self.progress = 0.0;
        self.audio.stop();
        self.state = State::Stopped;
        self.cache = None;
    }

    fn advance(&mut self, previous: bool, auto: bool) {
        let mut queue = self.library.queue.clone();
        if auto {
            self.state = State::Stopped;
        }
        if queue.advance(previous, auto).is_some() {
            self.play(queue);
        }
        if auto && self.state == State::Stopped && self.downloading.is_none() {
            self.stop();
            self.status();
        }
    }

    fn play(&mut self, queue: Queue) {
        let Some(song) = queue.current.and_then(|id| self.library.song(id)).cloned() else {
            self.toast("曲库中没有这首歌");
            return;
        };
        if song.source == Source::Remote
            && self.client.as_ref().is_none_or(|c| c.url() != song.server)
        {
            (self.emit)(
                json!({"event":"needConnect","url":song.server,"id":song.id,"ids":queue.ids}),
            );
            return;
        }

        self.library.queue = queue;
        self.downloading = None;
        self.progress = 0.0;
        if let Some((id, _)) = &self.cache
            && *id == song.id
        {
            self.start_audio(song.id, None);
            return;
        }
        self.stop();
        let result = match song.source {
            Source::Local => Ok(None),
            Source::Demo => demo(song.id).map(Some),
            Source::Remote => {
                if let Err(error) = self.download(song.id, song.track.path) {
                    self.toast(error);
                }
                self.changed();
                self.status();
                return;
            }
        };
        match result {
            Ok(file) => self.start_audio(song.id, file),
            Err(error) => {
                self.toast(error);
                self.changed();
                self.status();
            }
        }
    }

    fn start_audio(&mut self, id: u64, file: Option<NamedTempFile>) {
        if let Some(file) = file {
            self.cache = Some((id, file));
        }
        let Some(song) = self.library.song(id) else {
            return;
        };
        let path = self
            .cache
            .as_ref()
            .map_or(song.track.path.as_path(), |(_, f)| f.path());
        match self.audio.play(path) {
            Ok(()) => {
                self.state = State::Playing;
                self.library.played(id);
                self.find_cover(id, CoverMode::Playing);
                self.auto_pending = self.library.auto_analysis && self.analysis.is_none();
                self.find_lyrics(id);
            }
            Err(error) => {
                self.toast(format!("无法播放《{}》：{error}", song.track.title));
                self.stop();
            }
        }
        self.changed();
        self.status();
    }

    // 只在启动、切换目录和重新扫描时探测，不在每次播放状态更新时访问磁盘。
    fn detect_comment_database(&mut self) {
        let folders = &self.library.asset_folders;
        self.comment_database = self.library.comment_file.clone().or_else(|| {
            [
                folders.lyrics.as_deref(),
                folders.covers.as_deref(),
                self.path.as_deref().and_then(Path::parent),
            ]
            .into_iter()
            .flatten()
            .map(|dir| dir.join("comments.sqlite"))
            .find(|path| path.symlink_metadata().is_ok_and(|m| m.is_file()))
        });
    }

    fn sync_folders(&mut self, rescan: bool) {
        self.detect_comment_database();
        let work = self.work.clone();
        self.indexes
            .sync(&self.library.asset_folders, rescan, move |result| {
                let _ = work.send(Work::Indexed(result));
            });
    }

    fn set_folder(&mut self, kind: Kind, path: Option<PathBuf>) {
        kind.set(&mut self.library.asset_folders, path);
        self.sync_folders(false);
        self.refresh_assets(kind);
        self.changed();
    }

    fn refresh_assets(&mut self, kind: Kind) {
        let current = self
            .library
            .queue
            .current
            .filter(|_| self.state != State::Stopped);
        if kind != Kind::Lyrics {
            self.cover_revision += 1;
            self.cover_jobs.clear();
            if let Some(id) = current {
                self.find_cover(id, CoverMode::Playing);
            }
        }
        if kind != Kind::Covers {
            self.lyrics = None;
            if let Some(id) = current {
                self.find_lyrics(id);
            }
        }
    }

    fn find_cover(&mut self, id: u64, mode: CoverMode) {
        let Ok(preferred) = self.indexes.get(&self.library.asset_folders.covers) else {
            if mode == CoverMode::Refresh {
                self.toast("正在扫描封面文件夹，完成后会自动更新");
            }
            return;
        };
        if mode == CoverMode::Visible && self.cover_jobs.contains_key(&id) {
            return;
        }
        let Some(song) = self.library.song(id).filter(|s| s.source != Source::Demo) else {
            return;
        };
        let remote = song.source == Source::Remote;
        let audio = self
            .cache
            .as_ref()
            .filter(|(current, _)| remote && *current == id)
            .map(|(_, file)| file.path().to_owned());
        // 列表不会为封面下载远端音频。播放和主动刷新时才访问 AIOps 目录。
        let client = self
            .client
            .as_ref()
            .filter(|c| remote && mode != CoverMode::Visible && c.url() == song.server)
            .cloned();
        let online = self.library.online_covers
            && (!remote || mode == CoverMode::Refresh || audio.is_some());
        let guard = Arc::new(());
        let job = song_cover::Request {
            song: song.clone(),
            preferred,
            mode,
            directory: self
                .path
                .as_deref()
                .and_then(Path::parent)
                .map(|dir| dir.join("covers")),
            audio,
            client,
            online,
            token: Arc::downgrade(&guard),
        };
        self.cover_jobs.insert(id, (mode, guard));
        let _ = self.covers.send(job);
    }

    // 评论只按用户打开的曲目查询。切歌不自动把下一首歌的信息发给平台。
    fn comments(&mut self, id: u64, platform: &'static str, request: u64, version: Option<String>) {
        self.comment_job = None;
        let mut reply = json!({
            "event":"comments", "id":id, "platform":platform, "request":request,
            "items":[], "error":""
        });
        let song = match self.library.song(id) {
            Some(song) if song.source != Source::Demo => song,
            song => {
                reply["error"] = if song.is_some() {
                    json!("试听曲没有对应的平台评论")
                } else {
                    json!("曲库中没有这首歌")
                };
                (self.emit)(reply);
                return;
            }
        };
        let client = self
            .client
            .clone()
            .filter(|c| song.source == Source::Remote && c.url() == song.server);
        let track = song.track.clone();
        let token = Arc::downgrade(self.comment_job.insert(Arc::new(())));
        let database = self.comment_database.clone();
        let work = self.work.clone();
        thread::spawn(move || {
            let cancelled = || token.strong_count() == 0;
            let result = if matches!(platform, "local" | "aiops") {
                let page = if platform == "aiops" {
                    client
                        .ok_or_else(|| "请先连接这首歌所在的 AIOps 服务器".to_owned())
                        .and_then(|c| c.song_comments(&track, &cancelled))
                        .and_then(|data| match data {
                            Some(bytes) => local_comments::from_archive(&bytes, version.as_deref()),
                            None => Ok(local_comments::Page::default()),
                        })
                } else {
                    database
                        .as_deref()
                        .ok_or_else(|| "未找到 comments.sqlite，请选择本地评论库".to_owned())
                        .and_then(|path| {
                            local_comments::read(path, &track, version.as_deref(), &cancelled)
                        })
                };
                page.map(|page| {
                    reply["versions"] = json!(page.versions);
                    reply["selected"] = json!(page.selected);
                    reply["truncated"] = json!(page.truncated);
                    json!(page.items)
                })
            } else {
                comments::lookup(&track, platform, &cancelled).map(|items| json!(items))
            };
            if cancelled() {
                return;
            }
            match result {
                Ok(items) => reply["items"] = items,
                Err(message) => reply["error"] = json!(message),
            }
            let _ = work.send(Work::Comments(token, reply));
        });
    }

    fn lyric_store(&self, id: u64) -> Result<Store, String> {
        let song = self.library.song(id).ok_or("曲库中没有这首歌")?;
        self.path
            .as_deref()
            .and_then(|path| Store::new(path, song))
            .ok_or_else(|| "无法使用歌词目录".into())
    }

    fn model_dir(&self) -> Option<PathBuf> {
        self.path.as_deref()?.parent().map(|p| p.join("models"))
    }

    fn model_status(&self) {
        if let Some(dir) = self.model_dir() {
            (self.emit)(json!({"event":"models", "lyrics":WHISPER.present(&dir),
                "vocals":SPLEETER.present(&dir),
                "tempo":MEL.present(&dir) && BEAT.present(&dir)}));
        }
    }

    fn end_analysis(&mut self) {
        if let Some(job) = self.analysis.take() {
            (self.emit)(json!({"event":"analysis","id":job.id,"busy":false}));
            self.model_status();
        }
    }

    fn report_analysis(&self, stage: &str, progress: Option<i32>) {
        if let Some(job) = &self.analysis {
            (self.emit)(json!({"event":"analysis","id":job.id,
                "busy":true,"stage":stage,"progress":progress,
                "automatic":job.plan.automatic,"lyrics":job.plan.lyrics}));
        }
    }

    // 只有播放成功才安排一次分析。单纯展开歌词、切换界面、取消或刷新不会重启任务。
    fn auto_analyze(&mut self) {
        if !self.auto_pending || self.analysis.is_some() {
            return;
        }
        let Some(job) = &self.lyrics else { return };
        let Some(response) = &job.response else {
            return;
        };
        let id = job.id;
        self.auto_pending = false;
        if Some(id) != self.library.queue.current || self.state == State::Stopped {
            return;
        }
        // 升级前的转写和曾因目录只读而未能导出的结果，在播放时从缓存补写。
        if response.source == "ai" {
            self.export_lrc(id);
        }
        if let Some(song) = self.library.song(id)
            && let Some(plan) = AnalysisPlan::missing(song.source, response)
            && let Err(err) = self.analyze(id, plan, true)
        {
            self.toast(err);
        }
    }

    fn export_lrc(&self, id: u64) {
        let Some(song) = self.library.song(id).cloned() else {
            return;
        };
        let Ok(store) = self.lyric_store(id) else {
            return;
        };
        let client = self
            .client
            .as_ref()
            .filter(|c| c.url() == song.server)
            .cloned();
        let connection = Arc::downgrade(&self.remote_exports);
        let work = self.work.clone();
        // 目录枚举和远程写入不占用播放线程。已完成的结果可以在切歌后继续保存。
        thread::spawn(move || {
            let cancelled = || song.source == Source::Remote && connection.strong_count() == 0;
            if let Err(error) = store.export_lrc(&song, client.as_ref(), &cancelled)
                && !cancelled()
            {
                let _ = work.send(Work::LrcFailed(id, error));
            }
        });
    }

    fn analyze(&mut self, id: u64, plan: AnalysisPlan, download: bool) -> Result<(), String> {
        let song = self.library.song(id).ok_or("请先选择歌曲")?;
        if plan.lyrics && (song.source == Source::Demo || self.lyric_store(id)?.is_manual()) {
            return Err("纯音乐或已手动关联歌词，请选择仅识别节奏".into());
        }
        let path = song.track.path.clone();
        let source = song.source;
        let audio = if source == Source::Remote || (source == Source::Demo && self.cache.is_some())
        {
            // 重新打开播放缓存，独立于播放游标，不重新下载远程歌曲。
            Some(
                self.cache
                    .as_ref()
                    .filter(|(other, _)| *other == id)
                    .ok_or("请先播放这首 AIOps 歌曲并等待缓存完成")?
                    .1
                    .reopen()
                    .map_err(|_| "无法读取播放缓存")?,
            )
        } else {
            None
        };
        let guard = Arc::new(());
        let token = Arc::downgrade(&guard);
        let request = analysis::Request {
            models: self.model_dir().ok_or("无法使用模型目录")?,
            tempo: plan.tempo,
            lyrics: plan.lyrics,
            download,
            token: token.clone(),
        };
        self.analysis = Some(AnalysisJob {
            id,
            plan,
            _guard: guard,
        });
        self.report_analysis("准备识别", None);
        let work = self.work.clone();
        thread::spawn(move || {
            let run = || {
                let audio = match audio {
                    Some(file) => file,
                    None if source == Source::Demo => {
                        demo(id)?.reopen().map_err(|_| "无法读取试听曲")?
                    }
                    None => File::open(path).map_err(|_| "无法打开要识别的歌曲")?,
                };
                let tx = work.clone();
                let progress = token.clone();
                request.run(
                    audio,
                    move |stage, percent| {
                        let _ = tx.send(Work::Analyzing(progress.clone(), stage, percent));
                    },
                    |output| {
                        let _ = work.send(Work::TempoReady(token.clone(), output));
                    },
                )
            };
            let _ = work.send(Work::Analyzed(token.clone(), run()));
        });
        Ok(())
    }

    fn apply_analysis(&mut self, mut output: analysis::Output) -> Result<(), String> {
        let Some(job) = &self.analysis else {
            return Ok(());
        };
        let id = job.id;
        let automatic = job.plan.automatic;
        let show_notice = !automatic || output.failed;
        let notice = std::mem::take(&mut output.notice);
        let tempo = output.tempo.clone();
        let lyrics = !output.lines.is_empty();
        let no_tempo = output.no_tempo;
        let no_lyrics = output.no_lyrics;
        if tempo.is_some() || lyrics || no_tempo || no_lyrics {
            let lines = output.lines.clone();
            let accepted = self.lyric_store(id)?.save_analysis(output, automatic)?;
            if accepted {
                self.export_lrc(id);
            }
            // 节拍单独发布，歌词仍可滚动，不再次扫描文件或联网。
            if let Some(response) = self
                .lyrics
                .as_mut()
                .filter(|job| job.id == id)
                .and_then(|job| job.response.as_mut())
            {
                if let Some(tempo) = tempo {
                    response.tempo = Some(tempo);
                    response.no_tempo = false;
                    (self.emit)(json!({"event":"tempo","id":id,"tempo":response.tempo}));
                } else if no_tempo && response.tempo.is_none() {
                    response.no_tempo = true;
                }
                if accepted && (!automatic || response.source == "none") {
                    response.source = "ai";
                    response.message.clear();
                    response.no_lyrics = false;
                    response.lines = lines;
                    (self.emit)(response.event(id, self.library.simplified_lyrics));
                } else if no_lyrics && response.source == "none" {
                    response.no_lyrics = true;
                    response.message = "未识别到清晰人声".into();
                    (self.emit)(response.event(id, self.library.simplified_lyrics));
                }
            } else if lyrics || no_lyrics || !job.plan.lyrics {
                self.lyrics = None;
                self.find_lyrics(id);
            }
        }
        if !notice.is_empty() && show_notice {
            self.toast(notice);
        }
        Ok(())
    }

    fn find_lyrics(&mut self, id: u64) {
        let Ok(preferred) = self.indexes.get(&self.library.asset_folders.lyrics) else {
            (self.emit)(json!({"event":"findingLyrics","id":id}));
            return;
        };
        if let Some(job) = &self.lyrics
            && job.id == id
        {
            if let Some(response) = &job.response {
                (self.emit)(response.event(id, self.library.simplified_lyrics));
                self.auto_analyze();
            }
            return;
        }
        if self.downloading.is_some() {
            // 下载完成后用实际标签、时长以及缓存中的内嵌歌词进行匹配。
            (self.emit)(json!({"event":"lyrics","id":id,"source":"none",
                "lines":[],"message":"音乐缓存完成后自动匹配歌词"}));
            return;
        }
        let Some(song) = self.library.song(id).cloned() else {
            return;
        };
        let request = Request {
            store: self.lyric_store(id).ok(),
            preferred,
            client: self.client.clone().filter(|c| c.url() == song.server),
            remote_file: self
                .cache
                .as_ref()
                .filter(|(other, _)| *other == id)
                .map(|(_, file)| file.path().to_owned()),
            song,
            online: self.library.online_lyrics,
        };
        let job = self.lyrics.insert(LyricJob {
            id,
            guard: Arc::new(()),
            response: None,
        });
        let token = Arc::downgrade(&job.guard);
        let work = self.work.clone();
        (self.emit)(json!({"event":"findingLyrics","id":id}));
        thread::spawn(move || {
            let result = request.resolve(&|| token.strong_count() == 0);
            let _ = work.send(Work::Lyrics(token, result));
        });
    }

    fn browse(&mut self, cmd: Value) {
        let token = Arc::downgrade(self.browsing.insert(Arc::new(())));
        let work = self.work.clone();
        let client = self.client.clone();
        thread::spawn(move || {
            let connect = cmd["cmd"] == "connect";
            let mut dir = if connect {
                ""
            } else {
                cmd["dir"].as_str().unwrap_or("")
            }
            .to_owned();
            let recursive = !connect && cmd["recursive"].as_bool().unwrap_or(false);
            let result = if connect {
                Client::with_certificate_policy(
                    cmd["url"].as_str().unwrap_or(""),
                    cmd["key"].as_str().unwrap_or(""),
                    cmd["allowInvalidCertificate"] == true,
                )
            } else {
                client.ok_or_else(|| "请先连接星巡服务端".to_owned())
            }
            .and_then(|client| {
                let cancelled = || token.strong_count() == 0;
                if cmd["cmd"] == "createFolder" {
                    dir = client.create_folder(
                        &dir,
                        cmd["name"].as_str().unwrap_or(""),
                        &cancelled,
                    )?;
                }
                let listing = client.list(&dir, recursive, &cancelled)?;
                Ok((client, listing))
            });
            let _ = work.send(Work::Listing(token, dir, recursive, result));
        });
    }

    fn download(&mut self, id: u64, path: PathBuf) -> Result<(), String> {
        let client = self.client.clone().ok_or("请先连接星巡服务端")?;
        let path = path
            .into_os_string()
            .into_string()
            .map_err(|_| "远程曲目路径无效")?;
        let dir = match &self.cache_dir {
            Some(dir) => dir.path(),
            None => self
                .cache_dir
                .insert(tempfile::tempdir().map_err(|_| "无法创建缓存目录")?)
                .path(),
        }
        .to_owned();
        let token = Arc::downgrade(self.downloading.insert(Arc::new(())));
        let work = self.work.clone();
        thread::spawn(move || {
            let result = client
                .download_in(&path, &dir, &|done, total| {
                    token.strong_count() != 0
                        && work
                            .send(Work::Progress(token.clone(), done as f64 / total as f64))
                            .is_ok()
                })
                .map(|file| {
                    let track = media::read_track_as(file.path(), Path::new(&path));
                    (file, track)
                });
            let _ = work.send(Work::Downloaded(token, id, result));
        });
        Ok(())
    }

    fn result(&mut self, event: Work) {
        match event {
            Work::Transfer(token, update) if token.strong_count() != 0 => {
                self.transfer_update(update)
            }
            Work::Indexed(result) => {
                if let Some(kind) = self.indexes.complete(result, &self.library.asset_folders) {
                    self.refresh_assets(kind);
                    self.snapshot();
                }
            }
            Work::Cover(response) if response.token.strong_count() != 0 => {
                self.cover_jobs.remove(&response.id);
                (self.emit)(json!({"event":"cover","id":response.id,"data":response.data}));
                if let Some(notice) = response.notice {
                    self.toast(notice);
                }
            }
            Work::CommentFile(token, result) if token.strong_count() != 0 => {
                self.comment_picker = None;
                match result {
                    Ok(path) => {
                        self.library.comment_file = Some(path);
                        self.detect_comment_database();
                        self.changed();
                    }
                    Err(message) => self.toast(message),
                }
            }
            Work::Comments(token, reply) if token.strong_count() != 0 => {
                self.comment_job = None;
                (self.emit)(reply);
            }
            Work::Lyrics(token, result) if token.strong_count() != 0 => {
                if let Some(job) = &mut self.lyrics {
                    (self.emit)(result.event(job.id, self.library.simplified_lyrics));
                    job.response = Some(result);
                    self.auto_analyze();
                }
            }
            Work::LrcFailed(id, error) if self.library.queue.current == Some(id) => {
                self.toast(error);
            }
            Work::Analyzing(token, stage, progress) if token.strong_count() != 0 => {
                self.report_analysis(stage, progress);
            }
            Work::TempoReady(token, result) if token.strong_count() != 0 => {
                if let Err(error) = self.apply_analysis(result) {
                    self.toast(error);
                }
            }
            Work::Analyzed(token, result) if token.strong_count() != 0 => {
                if let Err(error) = result.and_then(|output| self.apply_analysis(output)) {
                    self.toast(error);
                }
                self.end_analysis();
            }
            Work::LinkLyrics(id, bytes) => {
                let result = self.lyric_store(id).and_then(|store| {
                    let data = bytes.ok_or("无法读取歌词，请选择不超过 1 MiB 的歌词文件")?;
                    store.link(&data)
                });
                if let Err(err) = result {
                    self.toast(err);
                } else if self.library.queue.current == Some(id) {
                    if let Some(task) = &self.analysis
                        && task.plan.lyrics
                    {
                        self.auto_pending = task.plan.automatic && task.plan.tempo;
                        self.end_analysis();
                    }
                    self.lyrics = None;
                    self.find_lyrics(id);
                }
            }
            Work::LocalScan { scan, refresh } => self.finish_local_scan(scan, refresh),
            Work::Listing(token, dir, recursive, result) if token.strong_count() != 0 => {
                self.browsing = None;
                match result {
                    Ok((client, listing)) => {
                        let same_connection = self.client.as_ref().is_some_and(|current| {
                            current.url() == client.url()
                                && current.allows_invalid_certificate()
                                    == client.allows_invalid_certificate()
                        });
                        if self.downloading.is_some() && !same_connection {
                            self.stop();
                            self.status();
                        }
                        self.library.server = client.url().to_owned();
                        self.client = Some(client);
                        if !same_connection {
                            self.cancel_transfer();
                            self.comment_job = None;
                            self.remote_exports = Arc::new(());
                            self.cover_jobs.clear();
                            if self
                                .library
                                .queue
                                .current
                                .and_then(|id| self.library.song(id))
                                .is_some_and(|song| song.source == Source::Remote)
                            {
                                self.lyrics = None;
                            }
                            self.changed();
                        }
                        (self.emit)(json!({
                            "event":"listing","dir":dir,"recursive":recursive,
                            "folders":listing.folders,"songs":listing.songs
                        }));
                    }
                    Err(text) => (self.emit)(json!({"event":"browseError","text":text})),
                }
            }
            Work::Progress(token, progress) if token.strong_count() != 0 => {
                self.progress = progress;
                self.status();
            }
            Work::Downloaded(token, id, result) if token.strong_count() != 0 => {
                self.downloading = None;
                self.progress = 0.0;
                match result {
                    Ok((file, track)) => {
                        if let Some(track) = track
                            && let Some(song) = self.library.songs.iter_mut().find(|s| s.id == id)
                        {
                            song.track = track;
                        }
                        self.start_audio(id, Some(file));
                    }
                    Err(text) => {
                        self.toast(text);
                        self.status();
                    }
                }
            }
            _ => {} // 已取消的任务；丢弃结果时对应临时文件也会自动删除。
        }
    }
}

fn toggle_id(ids: &mut Vec<u64>, id: u64) {
    if let Some(index) = ids.iter().position(|&other| other == id) {
        ids.remove(index);
    } else {
        ids.push(id);
    }
}

fn demo(id: u64) -> Result<NamedTempFile, String> {
    let bytes: &[u8] = match id {
        1 => include_bytes!("../../desktop_client/assets/music/daybreak.mp3"),
        2 => include_bytes!("../../desktop_client/assets/music/nightfall.mp3"),
        _ => return Err("未找到示例歌曲".into()),
    };
    let mut file = tempfile::Builder::new()
        .suffix(".mp3")
        .tempfile()
        .map_err(|_| "无法创建音频临时文件")?;
    file.write_all(bytes).map_err(|_| "无法缓存示例歌曲")?;
    Ok(file)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    struct Session {
        tx: mpsc::Sender<Input>,
        rx: mpsc::Receiver<Value>,
    }

    impl Session {
        fn new(path: &Path) -> Self {
            let (send, rx) = mpsc::channel();
            let tx = start(path.to_owned(), move |e| {
                let _ = send.send(e);
            });
            Self { tx, rx }
        }

        fn cmd(&self, cmd: Value) {
            self.tx.send(Input::Cmd(cmd)).unwrap();
        }

        fn event(&self, name: &str) -> Value {
            let deadline = Instant::now() + Duration::from_secs(5);
            loop {
                let e = self
                    .rx
                    .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                    .unwrap_or_else(|err| panic!("等待 {name} 超时：{err}"));
                if e["event"] == name {
                    return e;
                }
            }
        }

        fn indexed(&self) -> Value {
            loop {
                let snapshot = self.event("library");
                if snapshot["folders"]["lyrics"]["busy"] != true
                    && snapshot["folders"]["covers"]["busy"] != true
                {
                    return snapshot;
                }
            }
        }

        fn refresh(&self) -> Value {
            self.cmd(json!({"cmd":"refreshLocal"}));
            assert_eq!(self.event("localRefresh")["busy"], true);
            let result = self.event("localRefresh");
            assert_eq!(result["busy"], false);
            result
        }

        fn close(self) {
            self.tx.send(Input::Shutdown).unwrap();
            self.event("closed");
        }
    }

    #[test]
    fn comments_are_explicit_and_keep_song_and_request_identity() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("library.json");
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"comments","id":1,"platform":"other","request":1}));
        assert_eq!(session.event("toast")["text"], "请选择评论平台");
        for (id, platform, request) in [(2, "qq", 7), (99, "netease", 8)] {
            session.cmd(json!({"cmd":"comments","id":id,"platform":platform,"request":request}));
            let reply = session.event("comments");
            assert_eq!(reply["id"], id);
            assert_eq!(reply["platform"], platform);
            assert_eq!(reply["request"], request);
            assert_eq!(reply["items"], json!([]));
            assert!(!reply["error"].as_str().unwrap().is_empty());
        }
        session.cmd(json!({"cmd":"ready"}));
        assert_eq!(session.event("library")["data"]["queue"]["current"], 1);
        session.close();
        assert!(!path.exists());
    }

    #[test]
    fn local_comments_detect_reload_and_remember_only_valid_files() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("library.json");
        let (dir, db) = local_comments::tests::fixture();
        let auto = dir.path().join("comments.sqlite");
        let (other, _db) = local_comments::tests::fixture();
        let manual = other.path().join("comments.sqlite");
        let mut library = Library::default();
        let id = library.add(local_comments::tests::track(), Source::Local, "");
        library.asset_folders.lyrics = Some(dir.path().to_owned());
        library.save(&path).unwrap();

        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        assert_eq!(session.indexed()["commentDatabase"], json!(auto));
        for request in 1..=2 {
            session.cmd(json!({"cmd":"comments","id":id,"platform":"local","request":request}));
            let reply = session.event("comments");
            assert_eq!(reply["error"], "");
            assert_eq!(reply["selected"], "1");
            assert_eq!(reply["items"].as_array().unwrap().len(), 4 - request);
            db.execute("DELETE FROM comments WHERE cmid='b'", [])
                .unwrap();
        }
        session.tx.send(Input::CommentFile(manual.clone())).unwrap();
        assert_eq!(session.event("library")["commentDatabase"], json!(manual));
        session.tx.send(Input::CommentFile(path.clone())).unwrap();
        assert!(
            session.event("toast")["text"]
                .as_str()
                .unwrap()
                .contains("评论库")
        );
        session.close();

        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        let snapshot = session.indexed();
        assert_eq!(snapshot["data"]["comment_file"], json!(manual));
        assert_eq!(snapshot["commentDatabase"], json!(manual));
        session.cmd(json!({"cmd":"clearCommentFile"}));
        assert_eq!(session.event("library")["commentDatabase"], json!(auto));
        session.close();
        assert!(Library::load(&path).unwrap().comment_file.is_none());
    }

    #[test]
    fn waveform_subscription_works_in_both_views_and_stops_when_hidden() {
        let dir = tempfile::tempdir().unwrap();
        let session = Session::new(&dir.path().join("library.json"));
        session.cmd(json!({"cmd":"watchWaveform","enabled":true}));
        let wave = session.event("waveform");
        assert_eq!(wave["end"], 0);
        assert_eq!(wave["levels"], json!([]));

        session.cmd(json!({"cmd":"portable"}));
        assert_eq!(session.event("library")["data"]["portable"], false);
        session.cmd(json!({"cmd":"ready"}));
        assert_eq!(session.event("waveform")["id"], 1);

        session.cmd(json!({"cmd":"watchWaveform","enabled":false}));
        session.cmd(json!({"cmd":"ready"}));
        session.tx.send(Input::Shutdown).unwrap();
        loop {
            let event = session.rx.recv_timeout(Duration::from_secs(5)).unwrap();
            assert_ne!(event["event"], "waveform");
            if event["event"] == "closed" {
                break;
            }
        }
    }

    #[test]
    fn automatic_analysis_only_requests_unfinished_parts() {
        let missing = |source, response: &Found| {
            AnalysisPlan::missing(source, response).map(|p| (p.tempo, p.lyrics))
        };
        let mut response = Found::empty("");
        assert_eq!(missing(Source::Demo, &response), Some((true, false)));
        assert_eq!(missing(Source::Local, &response), Some((true, true)));
        response.lines = lyrics::parse("原词");
        assert_eq!(missing(Source::Remote, &response), Some((true, false)));
        response.tempo = Some(crate::tempo::Tempo {
            bpm: 98.,
            beats: vec![],
        });
        assert_eq!(missing(Source::Local, &response), None);
        response.lines.clear();
        assert_eq!(missing(Source::Local, &response), Some((false, true)));
        response.tempo = None;
        response.no_tempo = true;
        response.no_lyrics = true;
        assert_eq!(missing(Source::Remote, &response), None);
    }

    #[test]
    fn auto_analysis_defaults_on_for_legacy_libraries_and_can_be_disabled() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("library.json");
        fs::write(&path, "{}").unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        assert_eq!(session.event("library")["data"]["auto_analysis"], true);
        session.cmd(json!({"cmd":"autoAnalysis","enabled":false}));
        assert_eq!(session.event("library")["data"]["auto_analysis"], false);
        session.close();
        assert!(!Library::load(&path).unwrap().auto_analysis);
    }

    fn wait_for_lrc(path: &Path) -> Vec<u8> {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            if let Some(bytes) = lyrics::read_bytes(path) {
                return bytes;
            }
            assert!(Instant::now() < deadline, "未能新建同名 LRC");
            thread::sleep(Duration::from_millis(10));
        }
    }

    fn copy_analysis_models(dir: &Path) {
        for name in [
            "mel_spectrogram.onnx",
            "beat_this_small.onnx",
            "ggml-small-q5_1.bin",
            "sherpa-onnx-spleeter-2stems/vocals.onnx",
            "sherpa-onnx-spleeter-2stems/accompaniment.onnx",
        ] {
            let target = dir.join(name);
            fs::create_dir_all(target.parent().unwrap()).unwrap();
            fs::copy(Path::new("target/test-models").join(name), target).unwrap();
        }
    }

    #[test]
    #[ignore = "需要音频设备、target/test-models 和 XINGXUN_TEST_TRACK，播放器静音"]
    fn playback_fills_only_missing_results_and_reuses_them_after_restart() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        let path = dir.join("library.json");
        let source = PathBuf::from(std::env::var_os("XINGXUN_TEST_TRACK").unwrap());
        let file = dir
            .join("测试录音")
            .with_extension(source.extension().unwrap());
        fs::copy(source, &file).unwrap();
        copy_analysis_models(&dir.join("models"));
        let mut library = Library::default();
        library.volume = 0.;
        let id = library.add(media::read_track(file.clone()).unwrap(), Source::Local, "");
        library.queue.replace(vec![id], id);
        library.save(&path).unwrap();
        let play = || {
            let session = Session::new(&path);
            session.cmd(json!({"cmd":"play", "id":id}));
            assert_eq!(session.event("status")["playing"], true);
            session
        };
        let finish = |session: &Session, lyrics: bool| {
            let mut stages = HashSet::new();
            loop {
                let msg = session.rx.recv_timeout(Duration::from_secs(90)).unwrap();
                assert_ne!(msg["event"], "toast", "{msg}");
                if msg["event"] != "analysis" {
                    continue;
                }
                if msg["busy"] == false {
                    break;
                }
                assert_eq!(msg["automatic"], true);
                assert_eq!(msg["lyrics"], lyrics);
                stages.insert(msg["stage"].as_str().unwrap().to_owned());
            }
            stages
        };
        let sidecar = file.with_extension("lrc");
        fs::write(&sidecar, "已有歌词").unwrap();
        let session = play();
        assert_eq!(session.event("lyrics")["source"], "local");
        let stages = finish(&session, false);
        assert!(stages.contains("分析节奏") && !stages.contains("识别歌词"));
        assert!(!stages.iter().any(|s| s.contains("人声")));
        assert_eq!(fs::read_to_string(&sidecar).unwrap(), "已有歌词");
        session.close();
        fs::remove_file(&sidecar).unwrap();
        let session = play();
        let first = session.event("lyrics");
        assert_eq!(first["source"], "none");
        assert!(first["tempo"]["bpm"].is_number());
        let stages = finish(&session, true);
        assert!(!stages.contains("分析节奏") && stages.contains("识别歌词"));
        assert!(stages.contains("分离人声"));
        session.cmd(json!({"cmd":"lyrics","id":id}));
        let complete = session.event("lyrics");
        assert_eq!(complete["source"], "ai");
        assert_eq!(complete["tempo"], first["tempo"]);
        let saved = wait_for_lrc(&sidecar);
        assert_eq!(
            lyrics::decode(&saved).len(),
            complete["lines"].as_array().unwrap().len()
        );
        session.close();
        // 不依赖模型在内存中的状态。重新启动后播放，不应再调度任何识别任务。
        let session = play();
        assert_eq!(session.event("lyrics"), complete);
        session.cmd(json!({"cmd":"ready"}));
        loop {
            let msg = session.rx.recv_timeout(Duration::from_secs(5)).unwrap();
            assert_ne!(msg["event"], "analysis", "{msg}");
            if msg["event"] == "models" {
                assert_eq!(msg["vocals"], true);
                break;
            }
        }
        session.close();
        // 模拟升级前仅有 AI 缓存，删除测试目录中的模型以确认不会再次识别。
        fs::remove_file(&sidecar).unwrap();
        fs::remove_dir_all(dir.join("models")).unwrap();
        let session = play();
        assert_eq!(session.event("lyrics"), complete);
        assert_eq!(wait_for_lrc(&sidecar), saved);
        session.close();
    }

    #[test]
    fn analysis_cancels_on_track_change_and_rejects_unavailable_audio() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("library.json");
        let mut library = Library::default();
        library.add_remote("https://example.org", vec!["test.mp3".to_owned()]);
        library.queue.replace(vec![1, 3], 1);
        library.save(&path).unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        let models = session.event("models");
        assert_eq!(models["tempo"], false);
        assert_eq!(models["lyrics"], false);
        assert_eq!(models["vocals"], false);
        session.cmd(json!({"cmd":"analyze","id":1,"lyrics":true}));
        assert!(
            session.event("toast")["text"]
                .as_str()
                .unwrap()
                .contains("纯音乐")
        );
        for action in ["cancelAnalysis", "dequeue"] {
            session.cmd(json!({"cmd":"analyze","id":1,"lyrics":false}));
            assert_eq!(session.event("analysis")["busy"], true);
            session.cmd(json!({"cmd":action,"id":1}));
            loop {
                let state = session.event("analysis");
                assert_eq!(state["id"], 1);
                if state["busy"] == false {
                    break;
                }
            }
        }
        assert_eq!(session.event("status")["cached"], false);
        session.cmd(json!({"cmd":"analyze","id":3,"lyrics":true}));
        assert!(
            session.event("toast")["text"]
                .as_str()
                .unwrap()
                .contains("AIOps")
        );
        assert!(!temp.path().join("lyrics").exists());
        session.close();
    }

    #[test]
    #[ignore = "需要指定同时含人声和节拍的测试录音与模型目录"]
    fn analyze_and_reopen_song() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        let path = dir.join("library.json");
        let source = PathBuf::from(std::env::var_os("XINGXUN_TEST_TRACK").unwrap());
        let file = dir
            .join("测试录音")
            .with_extension(source.extension().unwrap());
        fs::copy(source, &file).unwrap();
        let sidecar = file.with_extension("lrc");
        let models = dir.join("models");
        let download = std::env::var("XINGXUN_TEST_DOWNLOAD").as_deref() == Ok("1");
        if !download {
            copy_analysis_models(&models);
        }
        let mut library = Library::default();
        let id = library.add(media::read_track(file).unwrap(), Source::Local, "");
        library.queue.replace(vec![id], id);
        library.save(&path).unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"analyze","id":id,"lyrics":true,"download":download}));
        let mut stages = HashSet::new();
        let result = loop {
            let msg = session.rx.recv_timeout(Duration::from_secs(330)).unwrap();
            if msg["event"] == "analysis" && msg["busy"] == true {
                let stage = msg["stage"].as_str().unwrap();
                if stages.insert(stage.to_owned()) {
                    eprintln!("{stage}");
                }
            } else if msg["event"] == "toast" {
                eprintln!("{}", msg["text"]);
                assert!(msg["text"].as_str().unwrap().contains("行歌词"));
                assert!(msg["text"].as_str().unwrap().contains("BPM"));
            } else if msg["event"] == "lyrics" {
                break msg;
            }
        };
        assert!(stages.contains("分析节奏") && stages.contains("识别歌词"));
        assert!(stages.contains("分离人声"));
        assert_eq!(result["source"], "ai");
        assert!(result["tempo"]["beats"].as_array().unwrap().len() >= 6);
        assert!(result["lines"][0]["words"].is_array());
        let saved = wait_for_lrc(&sidecar);
        session.close();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"lyrics","id":id}));
        assert_eq!(session.event("lyrics"), result);
        session.cmd(json!({"cmd":"unlinkLyrics","id":id}));
        let reset = session.event("lyrics");
        assert_eq!(reset["source"], "local");
        assert_eq!(fs::read(sidecar).unwrap(), saved);
        assert_eq!(reset["tempo"], result["tempo"]);
        session.close();
    }

    #[test]
    fn portable_view_defaults_on_and_remembers_the_users_choice() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("library.json");
        let mut old = json!(Library::default());
        old.as_object_mut().unwrap().remove("portable");
        fs::write(&path, old.to_string()).unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        assert_eq!(session.event("library")["data"]["portable"], true);
        session.cmd(json!({"cmd":"portable"}));
        assert_eq!(session.event("library")["data"]["portable"], false);
        session.close();
        let data = Library::load(&path).unwrap();
        assert!(!data.portable);
        assert_eq!(data.queue.current, Some(1));
        assert_eq!(data.queue.ids, [1, 2]);
    }

    #[test]
    fn legacy_library_refresh_preserves_playback_and_only_uses_local_sources() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap();
        let path = dir.join("library.json");
        let old = dir.join("已有.mp3");
        let remote = dir.join("服务器");
        fs::create_dir(&remote).unwrap();
        fs::copy(demo(1).unwrap().path(), &old).unwrap();
        fs::copy(&old, remote.join("远程目录的歌.mp3")).unwrap();
        let mut lib = Library::default();
        let id = lib.add(media::read_track(old.clone()).unwrap(), Source::Local, "");
        lib.add_remote(
            "https://example.org",
            vec![remote.join("远程.mp3").to_string_lossy().into_owned()],
        );
        lib.queue.replace(vec![id, 1], id);
        lib.favorites.push(id);
        lib.played(id);
        lib.new_list("我的歌单", Some(id)).unwrap();
        let mut legacy = json!(lib);
        legacy.as_object_mut().unwrap().remove("local_folders");
        fs::write(&path, legacy.to_string()).unwrap();

        let new = dir.join("新增.mp3");
        fs::rename(&old, &new).unwrap();
        let session = Session::new(&path);
        let result = session.refresh();
        assert_eq!(result["count"], 1);
        assert_eq!(result["failed"], 0);
        assert_eq!(session.refresh()["count"], 0);
        session.close();
        let lib = Library::load(&path).unwrap();
        assert_eq!(lib.paths(Source::Local, ""), HashSet::from([old, new]));
        assert_eq!(lib.queue.current, Some(id));
        assert_eq!(lib.queue.ids, [id, 1]);
        assert_eq!(lib.favorites, [id]);
        assert_eq!(lib.recent, [id]);
        assert_eq!(lib.lists[0].ids, [id]);
        assert!(lib.local_folders.is_empty());
    }

    #[test]
    fn empty_folder_refresh_survives_restart_and_respects_manual_removal() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("library.json");
        let root = temp.path().join("音乐");
        fs::create_dir(&root).unwrap();
        let session = Session::new(&path);
        for expected in [1, 0] {
            session.tx.send(Input::Import(vec![root.clone()])).unwrap();
            let imported = session.event("imported");
            assert_eq!(imported["count"], 0);
            assert_eq!(imported["foldersAdded"], expected);
        }
        session.close();
        let album = root.join("新专辑");
        fs::create_dir(&album).unwrap();
        let song = album.join("新歌.mp3");
        fs::copy(demo(1).unwrap().path(), &song).unwrap();
        fs::write(album.join("坏文件.mp3"), "invalid").unwrap();
        let session = Session::new(&path);
        let result = session.refresh();
        assert_eq!(result["count"], 1);
        assert_eq!(result["failed"], 1);
        session.cmd(json!({"cmd":"remove","id":3}));
        session.close();

        let session = Session::new(&path);
        assert_eq!(session.refresh()["count"], 0);
        session.tx.send(Input::Import(vec![song])).unwrap();
        assert_eq!(session.event("imported")["count"], 1);
        session.close();
        let lib = Library::load(&path).unwrap();
        assert!(lib.excluded_local.is_empty());
        assert_eq!(lib.local_folders, [root.canonicalize().unwrap()]);
        assert_eq!(lib.paths(Source::Local, "").len(), 1);
    }

    #[test]
    fn concurrent_imports_metadata_and_shutdown_flush() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("library.json");
        let file = dir.path().join("音乐.mp3");
        fs::copy(demo(1).unwrap().path(), &file).unwrap();
        fs::write(file.with_extension("lrc"), "[00:03.00]测试").unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        assert_eq!(
            session.event("library")["data"]["songs"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
        assert_eq!(session.event("status")["id"], 1);
        for _ in 0..2 {
            session.tx.send(Input::Import(vec![file.clone()])).unwrap();
        }
        assert_eq!(session.event("imported")["count"], 1);
        assert_eq!(session.event("imported")["count"], 0);
        session.cmd(json!({"cmd":"favorite","id":3}));
        session.cmd(json!({"cmd":"newList","name":" 我的歌单 ","id":3}));
        session.cmd(json!({"cmd":"enqueue","id":3}));
        session.cmd(json!({"cmd":"volume","value":0.4}));
        session.close();

        let mut library = Library::load(&path).unwrap();
        assert_eq!(library.songs.len(), 3);
        assert_eq!(library.favorites, [3]);
        assert_eq!(library.lists[0].name, "我的歌单");
        assert_eq!(library.lists[0].ids, [3]);
        assert_eq!(library.queue.ids, [1, 2, 3]);
        assert_eq!(library.volume, 0.4);
        library.queue.current = Some(3);
        library.save(&path).unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"lyrics","id":3}));
        let lyrics = session.event("lyrics");
        assert_eq!(lyrics["source"], "local");
        assert_eq!(lyrics["lines"][0]["time"], 3.0);
        session.close();
    }

    #[test]
    fn simplified_ai_lyrics_default_on_and_switch_without_rewriting_the_cache() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("library.json");
        fs::write(&path, "{}").unwrap();
        let library = Library::load(&path).unwrap();
        let store = Store::new(&path, library.song(1).unwrap()).unwrap();
        let lines = lyrics::parse("[00:01]<00:01>乾<00:02>坤與<00:03>樂聲<00:04>\n[00:05]Blue 藍");
        let original = json!(lines);
        let output = analysis::Output {
            lines,
            ..Default::default()
        };
        assert!(store.save_analysis(output, true).unwrap());

        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        assert_eq!(session.event("library")["data"]["simplified_lyrics"], true);
        session.cmd(json!({"cmd":"lyrics","id":1}));
        let shown = session.event("lyrics");
        assert_eq!(shown["source"], "ai");
        assert_eq!(shown["lines"][0]["text"], "乾坤与乐声");
        assert_eq!(shown["lines"][0]["words"][0]["text"], "乾");
        assert_eq!(
            shown["lines"][0]["words"][1],
            json!({"text":"坤与","start":2.0,"end":3.0})
        );
        assert_eq!(shown["lines"][1]["text"], "Blue 蓝");

        session.cmd(json!({"cmd":"simplifiedLyrics","enabled":false}));
        assert_eq!(session.event("library")["data"]["simplified_lyrics"], false);
        assert_eq!(session.event("lyrics")["lines"], original);
        session.close();

        let session = Session::new(&path);
        session.cmd(json!({"cmd":"lyrics","id":1}));
        assert_eq!(session.event("lyrics")["lines"], original);
        session.cmd(json!({"cmd":"simplifiedLyrics","enabled":true}));
        assert_eq!(session.event("lyrics"), shown);
        session.cmd(json!({"cmd":"lyrics","id":1}));
        assert_eq!(session.event("lyrics"), shown);
        session.close();
    }

    #[test]
    fn lyric_mode_and_inline_times_survive_restart() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("library.json");
        let file = dir.path().join("逐字.elrc");
        fs::write(&file, "[00:01]<00:01>甲<00:01.25>乙<00:02>").unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        assert_eq!(session.event("library")["data"]["lyrics_by_line"], false);
        session.cmd(json!({"cmd":"lyricMode"}));
        assert_eq!(session.event("library")["data"]["lyrics_by_line"], true);
        session.tx.send(Input::LinkLyrics(1, file)).unwrap();
        assert_eq!(session.event("lyrics")["lines"][0]["text"], "甲乙");
        session.close();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        assert_eq!(session.event("library")["data"]["lyrics_by_line"], true);
        session.cmd(json!({"cmd":"lyrics","id":1}));
        let words = session.event("lyrics")["lines"][0]["words"].clone();
        assert_eq!(words[1]["start"], 1.25);
        assert_eq!(words[1]["end"], 2.0);
        session.close();
    }

    #[test]
    fn lyric_association_survives_restart_and_is_scoped_to_the_song() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("library.json");
        let picked = dir.path().join("选择.lrc");
        fs::write(&picked, "[00:00.50]测试行").unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"onlineLyrics","enabled":true}));
        session
            .tx
            .send(Input::LinkLyrics(1, picked.clone()))
            .unwrap();
        let response = session.event("lyrics");
        assert_eq!(response["source"], "manual");
        assert_eq!(response["lines"][0]["time"], 0.5);
        session.close();
        fs::remove_file(picked).unwrap();
        let library = Library::load(&path).unwrap();
        assert!(library.online_lyrics);
        assert!(!fs::read_to_string(&path).unwrap().contains("测试行"));

        let session = Session::new(&path);
        session.cmd(json!({"cmd":"lyrics","id":1}));
        assert_eq!(session.event("lyrics")["lines"][0]["text"], "测试行");
        session.cmd(json!({"cmd":"unlinkLyrics","id":1}));
        assert_eq!(session.event("lyrics")["source"], "none");
        session.cmd(json!({"cmd":"dequeue","id":1}));
        session.cmd(json!({"cmd":"lyrics","id":1}));
        session.cmd(json!({"cmd":"lyrics","id":2}));
        let response = session.event("lyrics");
        assert_eq!(response["id"], 2);
        assert_eq!(response["lines"], json!([]));
        session.close();
    }

    #[test]
    fn disconnected_selection_leaves_current_queue_intact() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("library.json");
        let mut library = Library::default();
        library.add_remote("https://example.org", vec!["test.mp3".to_owned()]);
        library.queue.replace(vec![1, 3], 1);
        library.save(&path).unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"next"}));
        let request = session.event("needConnect");
        assert_eq!(request["url"], "https://example.org");
        assert_eq!(request["id"], 3);
        assert_eq!(request["ids"], json!([1, 3]));
        session.cmd(json!({"cmd":"play","id":3,"ids":[3]}));
        assert_eq!(session.event("needConnect")["url"], "https://example.org");
        session.cmd(json!({"cmd":"connect","url":"bad-url","key":"bad-key"}));
        assert!(session.event("browseError")["text"].is_string());
        session.cmd(json!({"cmd":"ready"}));
        let data = session.event("library");
        assert_eq!(data["connected"], false);
        assert_eq!(data["data"]["queue"]["ids"], json!([1, 3]));
        assert_eq!(session.event("status")["id"], 1);
        session.close();
    }

    #[test]
    fn old_library_gets_covers_without_contacting_third_parties() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("library.json");
        let mut library = Library::default();
        library.add(
            Track {
                path: dir.path().join("曲目.wav"),
                artist: "占位歌手".into(),
                album: "测试专辑".into(),
                title: "曲目".into(),
                duration: 60.0,
            },
            Source::Local,
            "",
        );
        fs::write(dir.path().join("曲目.wav"), b"test").unwrap();
        let mut legacy = json!(library);
        legacy.as_object_mut().unwrap().remove("online_covers");
        fs::write(&path, legacy.to_string()).unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        assert_eq!(session.event("library")["data"]["online_covers"], false);
        session.cmd(json!({"cmd":"cover","id":3}));
        assert!(session.event("cover")["data"].is_null());

        image::RgbImage::new(64, 64)
            .save(dir.path().join("Folder.PNG"))
            .unwrap();
        session.cmd(json!({"cmd":"refreshCover","id":3}));
        let image = session.event("cover");
        assert_eq!(image["id"], 3);
        assert!(
            image["data"]
                .as_str()
                .unwrap()
                .starts_with("data:image/jpeg;base64,")
        );
        assert_eq!(session.event("toast")["text"], "已更新封面");
        session.cmd(json!({"cmd":"onlineCovers","enabled":true}));
        session.close();
        let saved = Library::load(&path).unwrap();
        assert!(saved.online_covers);
        assert!(!saved.online_lyrics);
        assert!(!fs::read_to_string(&path).unwrap().contains("data:image"));
    }

    #[test]
    fn preferred_folder_selection_rescan_restart_and_independent_clear() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("library.json");
        let folder = tmp.path().join("歌词和图");
        let nested = folder.join("歌手");
        fs::create_dir_all(&nested).unwrap();
        let track = Track {
            path: tmp.path().join("文件.wav"),
            title: "歌名".into(),
            artist: "歌手".into(),
            album: "专辑".into(),
            duration: 20.,
        };
        let mut library = Library::default();
        library.add(track, Source::Local, "");
        library.queue.replace(vec![3], 3);
        library.save(&path).unwrap();
        let sidecar = tmp.path().join("文件.lrc");
        fs::write(&sidecar, "同目录").unwrap();
        let session = Session::new(&path);
        session
            .tx
            .send(Input::AssetFolder(Kind::Both, folder.clone()))
            .unwrap();
        let state = session.indexed();
        assert_eq!(state["folders"]["lyrics"]["count"], 0);
        session.cmd(json!({"cmd":"lyrics","id":3}));
        assert_eq!(session.event("lyrics")["source"], "local");

        fs::write(nested.join("歌手 - 歌名.LRC"), "[00:02]指定目录").unwrap();
        image::RgbImage::new(16, 16)
            .save(nested.join("专辑.png"))
            .unwrap();
        session.cmd(json!({"cmd":"rescanAssetFolders"}));
        let fresh = session.indexed();
        assert_eq!(fresh["folders"]["lyrics"]["count"], 1);
        assert_eq!(fresh["folders"]["covers"]["count"], 1);
        assert_ne!(fresh["coverRevision"], state["coverRevision"]);
        session.cmd(json!({"cmd":"lyrics","id":3}));
        let lines = session.event("lyrics");
        assert_eq!(lines["source"], "folder");
        assert_eq!(lines["lines"][0]["time"], 2.);
        session.cmd(json!({"cmd":"cover","id":3}));
        assert!(session.event("cover")["data"].is_string());
        session.close();

        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        let restored = session.indexed();
        assert_eq!(restored["data"]["asset_folders"]["lyrics"], json!(folder));
        assert_eq!(restored["folders"]["covers"]["count"], 1);
        session.cmd(json!({"cmd":"clearAssetFolder","kind":"lyrics"}));
        session.cmd(json!({"cmd":"lyrics","id":3}));
        assert_eq!(session.event("lyrics")["source"], "local");
        session.cmd(json!({"cmd":"cover","id":3}));
        assert!(session.event("cover")["data"].is_string());
        session.cmd(json!({"cmd":"clearAssetFolder","kind":"covers"}));
        session.cmd(json!({"cmd":"cover","id":3}));
        assert!(session.event("cover")["data"].is_null());
        session.close();
        let removed = Library::load(&path).unwrap();
        assert!(removed.asset_folders.covers.is_none() && removed.asset_folders.lyrics.is_none());
        assert!(nested.join("专辑.png").exists());
        assert!(nested.join("歌手 - 歌名.LRC").exists());
    }

    #[test]
    fn corrupted_library_is_not_overwritten() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("library.json");
        fs::write(&path, b"{").unwrap();
        let session = Session::new(&path);
        session.cmd(json!({"cmd":"ready"}));
        assert!(session.event("toast")["text"].is_string());
        session.cmd(json!({"cmd":"dark"}));
        session.close();
        assert_eq!(fs::read(path).unwrap(), b"{");
    }
}
