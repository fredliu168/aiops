//! 手动关联、AI 识别和联网结果分别缓存在应用目录。AI 同步歌词另在歌曲旁新建 LRC。
mod lrc;
use crate::{analysis::Output, tempo::Tempo};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{self, Write},
    path::{Path, PathBuf},
    sync::Arc,
    time::SystemTime,
};
use xingxun_music::{
    asset_folder::AssetFolder,
    library::{Song, Source},
    lyrics::{self, Line},
    media::{Sidecar, Track},
    online,
    remote::Client,
};

pub struct Store {
    manual: PathBuf,
    online: PathBuf,
    analysis: PathBuf,
    local: Option<PathBuf>,
}

/// 按播放时的优先级寻找本机已有的歌词。保留原始编码、字词时间及标记，不联网。
pub fn for_upload(
    song: &Song,
    library: &Path,
    preferred: Option<&AssetFolder>,
) -> Result<Option<Sidecar>, String> {
    if song.source != Source::Local {
        return Err("只能上传本地歌曲的歌词".into());
    }
    let store = Store::new(library, song).ok_or("无法定位歌词缓存")?;
    let cached_file = |path: &Path| {
        lyrics::read_bytes(path)
            .filter(|data| !lyrics::decode(data).is_empty())
            .map(|data| ("lrc".to_owned(), data))
    };
    if let Some(linked) = cached_file(&store.manual) {
        return Ok(Some(linked));
    }
    let cached = store.cached();
    if cached.automatic || cached.lines.is_empty() {
        let track = &song.track;
        // 和播放一样，跳过逐行自动导出副本，优先保留缓存中的逐字时间。
        let exported = lrc::render(&cached.lines);
        if let Some(file) = preferred.and_then(|f| f.lyrics_file(track, exported.as_deref())) {
            return Ok(Some(file));
        }
        if let Some(file) = lyrics::sidecar_file(track, exported.as_deref())
            && !lyrics::decode(&file.1).is_empty()
        {
            return Ok(Some(file));
        }
        let online = cached_file(&store.online);
        if (online.is_none() && cached.lines.is_empty())
            || !lyrics::embedded(&track.path).is_empty()
        {
            // 音频本身已包含的歌词不需要再上传副本。
            return Ok(None);
        }
        if online.is_some() {
            return Ok(online);
        }
    }
    let enhanced = cached.lines.iter().any(|line| !line.words.is_empty());
    let ext = if enhanced { "elrc" } else { "lrc" };
    let data = lrc::render_for_upload(&cached.lines, enhanced).ok_or("无法导出识别歌词")?;
    Ok(Some((ext.into(), data)))
}

#[derive(Default, Serialize, Deserialize)]
struct Cached {
    file: Option<(u64, SystemTime)>,
    lines: Vec<Line>,
    // 旧版本只支持用户主动识别，缺少字段时保留原来的优先级。
    #[serde(default)]
    automatic: bool,
    tempo: Option<Tempo>,
    // 只记录模型已完成但无结果的情况。取消、未运行和加载失败都应允许下次重试。
    #[serde(default)]
    no_tempo: bool,
    #[serde(default)]
    no_lyrics: bool,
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
            analysis: dir.join(format!("{online}.ai.json")),
            local: (song.source == Source::Local).then(|| song.track.path.clone()),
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
        let mut cached = self.cached();
        if !cached.lines.is_empty() || cached.no_lyrics {
            cached.lines.clear();
            cached.automatic = false;
            cached.no_lyrics = false;
            self.save(&cached)?;
        }
        match fs::remove_file(&self.manual) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(_) => Err("无法解除歌词关联".into()),
        }
    }

    fn stamp(&self) -> Option<(u64, SystemTime)> {
        let meta = self.local.as_ref()?.metadata().ok()?;
        Some((meta.len(), meta.modified().ok()?))
    }

    fn cached(&self) -> Cached {
        lyrics::read_bytes(&self.analysis)
            .and_then(|data| serde_json::from_slice::<Cached>(&data).ok())
            .filter(|cache| cache.file == self.stamp())
            .unwrap_or_default()
    }

    fn save(&self, cached: &Cached) -> Result<(), String> {
        let data = serde_json::to_vec(cached).map_err(|_| "无法编码识别结果")?;
        if data.len() > lyrics::MAX_BYTES {
            return Err("识别结果过长，未能缓存".into());
        }
        Self::write(&self.analysis, &data).map_err(|_| "无法保存识别结果".into())
    }

    pub fn is_manual(&self) -> bool {
        !self.read(true).is_empty()
    }

    // 仅在控制线程确认任务仍有效后写入。单项重试失败时保留上一次成功的结果。
    pub fn save_analysis(&self, output: Output, automatic: bool) -> Result<bool, String> {
        if output.lines.is_empty()
            && output.tempo.is_none()
            && !output.no_tempo
            && !output.no_lyrics
        {
            return Ok(false);
        }
        let mut cached = self.cached();
        if self.local.is_some() {
            if output.file.is_none() || output.file != self.stamp() {
                return Err("歌曲文件已变更，请重新识别".into());
            }
            cached.file = output.file;
        }
        // 自动任务执行期间可能已有手动关联或主动识别的结果。仍可单独更新节拍。
        let accepted = !output.lines.is_empty()
            && (!automatic || ((cached.lines.is_empty() || cached.automatic) && !self.is_manual()));
        if accepted {
            cached.lines = output.lines;
            cached.automatic = automatic;
        }
        if output.tempo.is_some() {
            cached.tempo = output.tempo;
        }
        cached.no_tempo = cached.tempo.is_none() && (cached.no_tempo || output.no_tempo);
        cached.no_lyrics = cached.lines.is_empty() && (cached.no_lyrics || output.no_lyrics);
        self.save(&cached)?;
        Ok(accepted)
    }

    // 新结果和旧版缓存使用同一路径。写入失败不影响应用内的歌词或节奏。
    pub fn export_lrc(
        &self,
        song: &Song,
        client: Option<&Client>,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<bool, String> {
        let cache = self.cached();
        let Some(data) = lrc::render(&cache.lines) else {
            return Ok(false);
        };
        match song.source {
            Source::Local => lrc::create_local(self, &song.track, cache.file, &data)
                .map_err(|_| "无法在歌曲目录新建 LRC，请检查写入权限。AI 歌词已缓存".into()),
            Source::Remote => client
                .filter(|c| c.url() == song.server)
                .ok_or("未连接歌曲所在的 AIOps，AI 歌词已缓存")?
                .save_lrc(&song.track, &data, cancelled)
                .map_err(|_| "无法在 AIOps 歌曲目录新建 LRC，AI 歌词已缓存在本机".into()),
            Source::Demo => Ok(false),
        }
    }

    fn read(&self, manual: bool) -> Vec<Line> {
        lyrics::read_bytes(if manual { &self.manual } else { &self.online })
            .map_or_else(Vec::new, |bytes| lyrics::decode(&bytes))
    }
}

#[derive(Clone, Serialize)]
pub struct Found {
    pub source: &'static str,
    pub lines: Vec<Line>,
    pub message: String,
    pub tempo: Option<Tempo>,
    pub no_tempo: bool,
    pub no_lyrics: bool,
}

impl Found {
    fn new(source: &'static str, lines: Vec<Line>) -> Self {
        Self {
            source,
            lines,
            message: String::new(),
            tempo: None,
            no_tempo: false,
            no_lyrics: false,
        }
    }

    pub fn empty(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            ..Self::new("none", vec![])
        }
    }

    pub fn event(&self, id: u64, simplified: bool) -> Value {
        // 保留识别原文，切换显示方式时不重新匹配，也不改动用于导出 LRC 的缓存。
        let mut event = if simplified && self.source == "ai" {
            let mut display = self.clone();
            for line in &mut display.lines {
                simplify_line(line);
            }
            json!(display)
        } else {
            json!(self)
        };
        event["event"] = "lyrics".into();
        event["id"] = id.into();
        event
    }
}

fn simplify_line(line: &mut Line) {
    // 含假名、谚文的行保留原文，避免把日文、韩文中的汉字也转为简体。
    if line.text.is_ascii()
        || line
            .text
            .chars()
            .any(|c| matches!(c, '\u{3040}'..='\u{30ff}' | '\u{ac00}'..='\u{d7af}'))
    {
        return;
    }
    // 词组可能跨越多个识别时间段。先整行转换，再按原来的字符边界分配高亮文本。
    let text = hanconv::t2s(&line.text);
    if text == line.text {
        return;
    }
    if !line.words.is_empty() {
        let mut chars = text.chars();
        let aligned = line
            .words
            .iter()
            .flat_map(|w| w.text.chars())
            .eq(line.text.chars())
            && text.chars().count() == line.text.chars().count();
        for word in &mut line.words {
            word.text = if aligned {
                chars.by_ref().take(word.text.chars().count()).collect()
            } else {
                hanconv::t2s(&word.text)
            };
        }
    }
    line.text = text;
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
        let cached = self.store.as_ref().map(Store::cached).unwrap_or_default();
        let manual = self
            .store
            .as_ref()
            .map(|s| s.read(true))
            .unwrap_or_default();
        let mut result = if !manual.is_empty() {
            Found::new("manual", manual)
        } else if !cached.automatic && !cached.lines.is_empty() {
            Found::new("ai", cached.lines)
        } else {
            // 每次都先匹配已有歌词，包括用户允许的联网查询。自动转写只作兜底。
            let exported = lrc::render(&cached.lines);
            let matched = self.match_lyrics(cancelled, lookup, exported.as_deref());
            if matched.lines.is_empty() && !cached.lines.is_empty() {
                Found::new("ai", cached.lines)
            } else {
                matched
            }
        };
        result.tempo = cached.tempo;
        result.no_tempo = cached.no_tempo;
        result.no_lyrics = cached.no_lyrics && result.lines.is_empty();
        if result.no_lyrics {
            result.message = "未识别到清晰人声".into();
        }
        result
    }

    fn match_lyrics(
        &self,
        cancelled: &dyn Fn() -> bool,
        lookup: impl FnOnce(&Track) -> Result<Option<String>, String>,
        exported: Option<&[u8]>,
    ) -> Found {
        let song = &self.song;
        let track = &song.track;
        if let Some(folder) = &self.preferred {
            let lines = folder.lyrics_except(track, exported);
            if !lines.is_empty() {
                return Found::new("folder", lines);
            }
        }
        let mut warning = None;
        let file = match song.source {
            Source::Demo => return Found::empty("纯音乐，暂无歌词"),
            Source::Local => {
                let lines = lyrics::sidecar_except(track, exported);
                if !lines.is_empty() {
                    return Found::new("local", lines);
                }
                Some(track.path.as_path())
            }
            Source::Remote => {
                if let Some(client) = self.client.as_ref().filter(|c| c.url() == song.server) {
                    match client.lyrics_except(track, exported, cancelled) {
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

    fn output(file: Option<(u64, SystemTime)>, lines: Vec<Line>, tempo: Option<Tempo>) -> Output {
        Output {
            file,
            lines,
            tempo,
            ..Output::default()
        }
    }

    #[test]
    fn upload_preserves_the_matched_lyrics_and_does_not_fetch_missing_files() {
        let dir = tempfile::tempdir().unwrap();
        let library = dir.path().join("library.json");
        let mut req = request(dir.path());
        let store = req.store.as_ref().unwrap();
        let entry =
            |extension: &str, text: &str| Some((extension.into(), text.as_bytes().to_vec()));
        let upload = |folder| for_upload(&req.song, &library, folder).unwrap();
        fs::write(&req.song.track.path, [0; 8]).unwrap();
        fs::write(dir.path().join("无关.lrc"), "无关").unwrap();
        assert_eq!(upload(None), None);
        Store::write(&store.online, "缓存".as_bytes()).unwrap();
        assert_eq!(upload(None), entry("lrc", "缓存"));
        let local = "[1200,220](1200,220,0)词";
        fs::write(dir.path().join("录音.YRC"), local).unwrap();
        assert_eq!(upload(None), entry("yrc", local));
        let preferred = tempfile::tempdir().unwrap();
        let enhanced = "[00:02]<00:02>首<00:02.56>选<00:03>";
        fs::write(preferred.path().join("录音.ELRC"), enhanced).unwrap();
        let folder = scan(preferred.path());
        assert_eq!(upload(Some(&folder)), entry("elrc", enhanced));
        store.link("手动关联".as_bytes()).unwrap();
        assert_eq!(upload(Some(&folder)), entry("lrc", "手动关联"));
        req.song.source = Source::Remote;
        assert!(for_upload(&req.song, &library, None).is_err());
    }

    #[test]
    fn upload_preserves_ai_word_gaps_and_skips_the_generated_sidecar() {
        let dir = tempfile::tempdir().unwrap();
        let library = dir.path().join("library.json");
        let req = request(dir.path());
        let store = req.store.as_ref().unwrap();
        fs::write(&req.song.track.path, [0; 8]).unwrap();
        let lines =
            lyrics::parse("[00:01.123]<00:01.127>甲<00:01.65><00:02.01>乙<00:03>\n[00:04]尾行");
        let expected = json!(lines);
        assert!(
            store
                .save_analysis(output(store.stamp(), lines, None), true)
                .unwrap()
        );
        assert!(store.export_lrc(&req.song, None, &|| false).unwrap());
        let (ext, bytes) = for_upload(&req.song, &library, None).unwrap().unwrap();
        assert_eq!(ext, "elrc");
        assert_eq!(json!(lyrics::decode(&bytes)), expected);
        fs::write(req.song.track.path.with_extension("lrc"), "已校对").unwrap();
        assert_eq!(
            for_upload(&req.song, &library, None).unwrap().unwrap().1,
            "已校对".as_bytes()
        );
    }

    #[test]
    fn simplified_display_preserves_other_sources_and_non_chinese_lines() {
        let lines = lyrics::parse("[00:00]風聲\n[00:02]風の音\n[00:04]한글 風\n[00:05]Music");
        for source in ["manual", "folder", "local", "remote", "embedded", "online"] {
            let found = Found::new(source, lines.clone());
            assert_eq!(found.event(1, true)["lines"], json!(lines));
        }
        let event = Found::new("ai", lines).event(1, true);
        assert_eq!(event["lines"][0]["text"], "风声");
        assert_eq!(event["lines"][1]["text"], "風の音");
        assert_eq!(event["lines"][2]["text"], "한글 風");
        assert_eq!(event["lines"][3]["text"], "Music");
    }

    #[test]
    fn export_uses_audio_stem_and_keeps_word_times_until_corrected() {
        let dir = tempfile::tempdir().unwrap();
        let mut req = request(dir.path());
        req.song.track.path = dir.path().join("录音.现场版.FLAC");
        req.store = Store::new(&dir.path().join("library.json"), &req.song);
        let store = req.store.as_ref().unwrap();
        let path = dir.path().join("录音.现场版.lrc");
        fs::write(&req.song.track.path, [0; 10]).unwrap();
        let lines = lyrics::parse("[00:01.12]<00:01.12>風<00:01.23>聲<00:02>\n[00:59.999]下一行");
        assert!(
            store
                .save_analysis(output(store.stamp(), lines, None), true)
                .unwrap()
        );
        assert!(store.export_lrc(&req.song, None, &|| false).unwrap());
        let text = fs::read_to_string(&path).unwrap();
        assert_eq!(text, "[by:星巡音乐 AI]\n[00:01.12]風聲\n[01:00.00]下一行\n");
        assert_eq!(lyrics::parse(&text)[1].time, Some(60.0));
        req.preferred = Some(scan(dir.path()));
        let found = offline(&req);
        assert_eq!(found.source, "ai");
        assert_eq!(found.lines[0].words[1].start, 1.23);
        assert_eq!(found.event(req.song.id, true)["lines"][0]["text"], "风声");
        assert_eq!(fs::read_to_string(&path).unwrap(), text);
        req.preferred = None;
        // 导出的逐行副本不能挡住后来补入的逐字歌词。
        let enhanced = path.with_extension("elrc");
        fs::write(&enhanced, "[00:02]<00:02>逐<00:03>字").unwrap();
        assert_eq!(offline(&req).lines[0].text, "逐字");
        fs::remove_file(enhanced).unwrap();
        let corrected = text.replace("風聲", "校订");
        fs::write(&path, &corrected).unwrap();
        assert!(!store.export_lrc(&req.song, None, &|| false).unwrap());
        let found = offline(&req);
        assert_eq!(found.source, "local");
        assert_eq!(found.lines[0].text, "校订");
        store.unlink().unwrap();
        assert_eq!(fs::read_to_string(path).unwrap(), corrected);
    }

    #[cfg(unix)]
    #[test]
    fn failed_export_keeps_the_cache_and_can_be_retried() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let req = request(dir.path());
        let store = req.store.as_ref().unwrap();
        fs::write(&req.song.track.path, [0; 10]).unwrap();
        let lines = lyrics::parse("[00:00]缓存");
        store
            .save_analysis(output(store.stamp(), lines, None), true)
            .unwrap();
        let original = dir.path().metadata().unwrap().permissions();
        fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o555)).unwrap();
        // 特权用户可能仍能写入，只在确实只读时断言失败路径。
        let denied = tempfile::NamedTempFile::new_in(dir.path()).is_err();
        let result = store.export_lrc(&req.song, None, &|| false);
        fs::set_permissions(dir.path(), original).unwrap();
        if denied {
            assert!(result.is_err());
            assert!(!req.song.track.path.with_extension("lrc").exists());
            assert_eq!(offline(&req).lines[0].text, "缓存");
            assert!(store.export_lrc(&req.song, None, &|| false).unwrap());
        }
        assert_eq!(offline(&req).source, "ai");
    }

    #[test]
    fn no_export_for_missing_untimed_replaced_or_nonlocal_audio() {
        let dir = tempfile::tempdir().unwrap();
        let mut req = request(dir.path());
        let store = req.store.as_ref().unwrap();
        let timed = || lyrics::parse("[00:00]占位");
        let audio = &req.song.track.path;
        let path = audio.with_extension("lrc");
        assert!(
            store
                .save_analysis(output(None, timed(), None), true)
                .is_err()
        );
        fs::write(audio, [0; 10]).unwrap();
        assert!(
            !store
                .save_analysis(output(store.stamp(), vec![], None), true)
                .unwrap()
        );
        assert!(!store.export_lrc(&req.song, None, &|| false).unwrap());
        store
            .save_analysis(output(store.stamp(), lyrics::parse("无时间"), None), true)
            .unwrap();
        assert!(!store.export_lrc(&req.song, None, &|| false).unwrap());
        store
            .save_analysis(output(store.stamp(), timed(), None), true)
            .unwrap();
        fs::write(audio, [0; 11]).unwrap();
        assert!(!store.export_lrc(&req.song, None, &|| false).unwrap());
        req.song.source = Source::Remote;
        let remote = Store::new(&dir.path().join("library.json"), &req.song).unwrap();
        remote
            .save_analysis(output(None, timed(), None), true)
            .unwrap();
        assert!(remote.export_lrc(&req.song, None, &|| false).is_err());
        assert!(!path.exists());
    }

    #[test]
    fn export_never_replaces_lyrics_even_if_empty_ambiguous_or_racing() {
        let dir = tempfile::tempdir().unwrap();
        let req = request(dir.path());
        let store = req.store.as_ref().unwrap();
        fs::write(&req.song.track.path, [0; 10]).unwrap();
        let path = req.song.track.path.with_extension("lrc");
        let lines = lyrics::parse("[00:00]测试行");
        store
            .save_analysis(output(store.stamp(), lines, None), false)
            .unwrap();
        let write = || store.export_lrc(&req.song, None, &|| false).unwrap();
        for name in [
            "录音.lrc",
            "录音.LRC",
            "录音.eLrC",
            "录音.yrc",
            "测试歌手 - 占位标题.lrc",
        ] {
            let existing = dir.path().join(name);
            fs::write(&existing, []).unwrap();
            assert!(!write());
            assert_eq!(fs::metadata(&existing).unwrap().len(), 0);
            fs::remove_file(existing).unwrap();
            assert!(!path.exists());
        }
        let a = dir.path().join("测试歌手 - 占位标题.lrc");
        let b = dir.path().join("占位标题 - 测试歌手.lrc");
        fs::write(&a, "第一版").unwrap();
        fs::write(&b, "第二版").unwrap();
        assert!(!write() && !path.exists());
        fs::remove_file(a).unwrap();
        fs::remove_file(b).unwrap();
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink("不存在", &path).unwrap();
            assert!(!write());
            assert!(path.is_symlink());
            fs::remove_file(&path).unwrap();
        }
        let created = std::thread::scope(|s| {
            let a = s.spawn(write);
            let b = write();
            (a.join().unwrap(), b)
        });
        assert_ne!(created.0, created.1);
        assert!(!write());
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            "[by:星巡音乐 AI]\n[00:00.00]测试行\n"
        );
    }

    #[test]
    fn completed_empty_results_survive_restart_but_not_file_replacement() {
        let dir = tempfile::tempdir().unwrap();
        let req = request(dir.path());
        fs::write(&req.song.track.path, [0; 10]).unwrap();
        let store = req.store.as_ref().unwrap();
        let file = store.stamp();
        let attempt = |no_tempo, no_lyrics| Output {
            file,
            no_tempo,
            no_lyrics,
            notice: "临时提示".into(),
            ..Output::default()
        };
        store.save_analysis(attempt(false, false), true).unwrap();
        assert!(!store.analysis.exists());
        store.save_analysis(attempt(true, false), true).unwrap();
        let partial = offline(&request(dir.path()));
        assert!(partial.no_tempo && !partial.no_lyrics);
        store.save_analysis(attempt(false, true), true).unwrap();
        let value = serde_json::to_value(offline(&request(dir.path()))).unwrap();
        assert_eq!(value["no_tempo"], true);
        assert_eq!(value["no_lyrics"], true);
        assert_eq!(value["message"], "未识别到清晰人声");
        assert!(
            !fs::read_to_string(&store.analysis)
                .unwrap()
                .contains("临时提示")
        );

        store.link("手动关联".as_bytes()).unwrap();
        let manual = offline(&req);
        assert!(!manual.no_lyrics && manual.message.is_empty());
        store.unlink().unwrap();
        let reset = offline(&req);
        assert!(reset.no_tempo && !reset.no_lyrics);
        store.save_analysis(attempt(false, true), true).unwrap();
        fs::write(&req.song.track.path, [0; 11]).unwrap();
        assert!(store.save_analysis(attempt(true, true), true).is_err());
        let replaced = offline(&req);
        assert!(!replaced.no_tempo && !replaced.no_lyrics);
    }

    #[test]
    fn successful_retries_clear_only_their_own_flags_and_survive_empty_retries() {
        let dir = tempfile::tempdir().unwrap();
        let req = request(dir.path());
        fs::write(&req.song.track.path, [0; 10]).unwrap();
        let store = req.store.as_ref().unwrap();
        let file = store.stamp();
        let empty = || Output {
            file,
            no_lyrics: true,
            no_tempo: true,
            ..Output::default()
        };
        store.save_analysis(empty(), true).unwrap();
        store
            .save_analysis(output(file, lyrics::parse("识别成功"), None), false)
            .unwrap();
        let partial = offline(&req);
        assert!(partial.no_tempo && !partial.no_lyrics);
        let tempo = Tempo {
            bpm: 100.,
            beats: vec![0., 0.6],
        };
        store
            .save_analysis(output(file, vec![], Some(tempo)), false)
            .unwrap();
        store.save_analysis(empty(), false).unwrap();
        let found = offline(&request(dir.path()));
        assert!(!found.no_tempo && !found.no_lyrics);
        assert_eq!(found.tempo.unwrap().bpm, 100.);
        assert_eq!(found.lines[0].text, "识别成功");
    }

    #[test]
    fn analysis_is_reversible_and_keeps_beat_times_separate_from_words() {
        let dir = tempfile::tempdir().unwrap();
        let req = request(dir.path());
        let store = req.store.as_ref().unwrap();
        fs::write(&req.song.track.path, [0; 10]).unwrap();
        let sidecar = req.song.track.path.with_extension("lrc");
        fs::write(&sidecar, "原歌词").unwrap();
        let words = lyrics::parse("[00:01]<00:01>甲<00:01.23>乙<00:02>");
        let stamp = store.stamp();
        store
            .save_analysis(output(stamp, words, None), false)
            .unwrap();
        let tempo = Tempo {
            bpm: 120.,
            beats: vec![0.1, 0.6, 1.1, 1.6],
        };
        store
            .save_analysis(output(stamp, vec![], Some(tempo)), true)
            .unwrap();
        let ai = offline(&request(dir.path()));
        assert_eq!(ai.source, "ai");
        assert_eq!(ai.lines[0].words[1].start, 1.23);
        assert!(ai.lines[0].beats.is_empty());
        assert_eq!(ai.tempo.unwrap().beats[2], 1.1);
        store.link("手动关联".as_bytes()).unwrap();
        assert_eq!(offline(&req).source, "manual");
        store.unlink().unwrap();
        let reset = offline(&req);
        assert_eq!(reset.source, "local");
        assert_eq!(reset.tempo.unwrap().bpm, 120.);
        assert_eq!(fs::read_to_string(sidecar).unwrap(), "原歌词");
        fs::write(&req.song.track.path, [0; 11]).unwrap();
        assert!(offline(&req).tempo.is_none());
        assert!(
            store
                .save_analysis(output(stamp, ai.lines, None), false)
                .is_err()
        );
        assert_eq!(offline(&req).source, "local");
        fs::write(&store.analysis, b"corrupt").unwrap();
        assert_eq!(offline(&req).source, "local");
    }

    #[test]
    fn automatic_transcription_yields_to_all_local_sources() {
        use lofty::prelude::{ItemKey, TagExt};
        use lofty::tag::{Tag, TagType};

        let dir = tempfile::tempdir().unwrap();
        let mut req = request(dir.path());
        let audio = &req.song.track.path;
        fs::copy("../desktop_client/assets/music/daybreak.mp3", audio).unwrap();
        let mut tag = Tag::new(TagType::Id3v2);
        tag.insert_text(ItemKey::UnsyncLyrics, "内嵌歌词".into());
        tag.save_to_path(audio, Default::default()).unwrap();
        let store = req.store.as_ref().unwrap();
        let stamp = store.stamp();
        store
            .save_analysis(output(stamp, lyrics::parse("兜底"), None), true)
            .unwrap();
        // 手动仅分析节拍，不应把之前自动生成的歌词升为优先。
        let tempo = Tempo {
            bpm: 120.,
            beats: vec![0.1, 0.6],
        };
        store
            .save_analysis(output(stamp, vec![], Some(tempo)), false)
            .unwrap();
        let found = offline(&req);
        assert_eq!(found.source, "embedded");
        assert_eq!(found.tempo.unwrap().bpm, 120.);
        fs::write(audio.with_extension("lrc"), "同目录歌词").unwrap();
        assert_eq!(offline(&req).source, "local");
        let folder = tempfile::tempdir().unwrap();
        fs::write(folder.path().join("录音.lrc"), "指定目录歌词").unwrap();
        req.preferred = Some(scan(folder.path()));
        assert_eq!(offline(&req).source, "folder");
        store.link("手动关联".as_bytes()).unwrap();
        store
            .save_analysis(output(stamp, lyrics::parse("迟到的自动结果"), None), true)
            .unwrap();
        assert_eq!(offline(&req).source, "manual");
        assert_eq!(store.cached().lines[0].text, "兜底");
    }

    #[test]
    fn online_lookup_can_supersede_automatic_lyrics_without_erasing_them() {
        let dir = tempfile::tempdir().unwrap();
        let mut req = request(dir.path());
        fs::write(&req.song.track.path, [0; 10]).unwrap();
        let store = req.store.as_ref().unwrap();
        store
            .save_analysis(
                output(store.stamp(), lyrics::parse("[00:01]兜底"), None),
                true,
            )
            .unwrap();
        assert!(store.export_lrc(&req.song, None, &|| false).unwrap());
        assert_eq!(offline(&request(dir.path())).source, "ai");
        req.online = true;
        for response in [
            Err("网络错误".into()),
            Ok(None),
            Ok(Some("[ar:metadata]".into())),
        ] {
            assert_eq!(req.find(&|| false, |_| response).source, "ai");
        }
        let cancelled = Cell::new(false);
        let fallback = req.find(&|| cancelled.get(), |_| {
            cancelled.set(true);
            Ok(Some("过期结果".into()))
        });
        assert_eq!(fallback.lines[0].text, "兜底");
        assert!(!store.online.exists());
        let matched = req.find(&|| false, |_| Ok(Some("[00:01]匹配结果".into())));
        assert_eq!(matched.source, "online");
        assert_eq!(offline(&req).lines[0].text, "匹配结果");
        assert_eq!(store.cached().lines[0].text, "兜底");
    }

    #[test]
    fn explicit_and_legacy_transcriptions_keep_precedence_over_late_results() {
        let dir = tempfile::tempdir().unwrap();
        let req = request(dir.path());
        fs::write(&req.song.track.path, [0; 10]).unwrap();
        fs::write(req.song.track.path.with_extension("lrc"), "同目录歌词").unwrap();
        let store = req.store.as_ref().unwrap();
        let stamp = store.stamp();
        store
            .save_analysis(output(stamp, lyrics::parse("兜底"), None), true)
            .unwrap();
        store
            .save_analysis(output(stamp, lyrics::parse("主动识别"), None), false)
            .unwrap();
        assert_eq!(offline(&req).lines[0].text, "主动识别");
        let mut legacy = serde_json::to_value(store.cached()).unwrap();
        for field in ["automatic", "no_tempo", "no_lyrics"] {
            legacy.as_object_mut().unwrap().remove(field);
        }
        fs::write(&store.analysis, legacy.to_string()).unwrap();
        store
            .save_analysis(output(stamp, lyrics::parse("迟到的自动结果"), None), true)
            .unwrap();
        assert_eq!(offline(&req).lines[0].text, "主动识别");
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
