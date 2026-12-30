use super::*;
use crate::song_lyrics;
use sha2::{Digest, Sha256};
use std::{
    io::{Cursor, Read},
    time::SystemTime,
};
use xingxun_music::library::{Song, Upload};

pub(super) struct Job {
    _guard: Arc<()>,
    song: Song,
}
pub(super) enum Update {
    Progress(Value),
    Done(Result<Outcome, String>),
}
pub(super) enum Outcome {
    Uploaded(String, String, Vec<(String, String)>),
    Verified(Upload, (u64, SystemTime)),
}

fn stamp(path: &Path) -> Result<(u64, SystemTime), String> {
    let meta = path.symlink_metadata().map_err(|_| "找不到本地音频")?;
    if !meta.is_file() || path.canonicalize().ok().as_deref() != Some(path) {
        return Err("本地路径已改变".into());
    }
    Ok((meta.len(), meta.modified().map_err(|_| "无法检查文件时间")?))
}

fn trash_audio(path: &Path) -> Result<(), String> {
    #[cfg(target_os = "macos")]
    {
        use trash::macos::{DeleteMethod, TrashContextExtMacos};
        let mut ctx = trash::TrashContext::new();
        ctx.set_delete_method(DeleteMethod::NsFileManager);
        ctx.delete(path)
            .map_err(|_| "无法将音频移入系统废纸篓".into())
    }
    #[cfg(not(target_os = "macos"))]
    { trash::delete(path) }.map_err(|_| "无法将音频移入系统废纸篓".into())
}

impl Controller {
    pub(super) fn start_transfer(&mut self, cmd: &Value) -> Result<(), String> {
        if self.transfer.is_some() {
            return Err("已有传输正在进行".into());
        }
        let client = self.client.clone().ok_or("请先连接 AIOps")?;
        if cmd["server"] != client.url() {
            return Err("服务器已切换，请重新选择".into());
        }
        let library = self.path.clone().ok_or("本次无法保存曲库")?;
        let id = cmd["id"].as_u64().ok_or("请选择歌曲")?;
        let song = self
            .library
            .song(id)
            .filter(|s| s.source == Source::Local)
            .cloned()
            .ok_or("请选择本地音乐")?;
        let dir = cmd["dir"].as_str().unwrap_or("").to_owned();
        let clean = cmd["cmd"] == "trashUploaded";
        let proof = if clean {
            let proof = self
                .library
                .uploads
                .get(&id)
                .ok_or("没有已校验的上传记录")?;
            let target = self
                .library
                .song(proof.remote_id)
                .filter(|s| {
                    s.source == Source::Remote
                        && s.server == client.url()
                        && cmd["remoteId"] == s.id
                })
                .ok_or("请连接上传时的服务器")?;
            self.library
                .save(&library)
                .map_err(|_| "曲库保存失败，保留本地文件")?;
            Some((
                proof.clone(),
                target.track.path.to_string_lossy().into_owned(),
            ))
        } else {
            None
        };
        let folders = &self.library.asset_folders;
        let lyrics = self
            .indexes
            .get(&folders.lyrics)
            .map_err(|_| "请等待歌词扫描完成")?;
        let covers = self
            .indexes
            .get(&folders.covers)
            .map_err(|_| "请等待封面扫描完成")?;
        if !clean
            && ((folders.lyrics.is_some() && lyrics.is_none())
                || (folders.covers.is_some() && covers.is_none()))
        {
            return Err("请先检查指定的歌词和封面文件夹".into());
        }
        let db = self.comment_database.clone();
        let guard = Arc::new(());
        let token = Arc::downgrade(&guard);
        self.transfer = Some(Job {
            _guard: guard,
            song: song.clone(),
        });
        let tx = self.work.clone();
        thread::spawn(move || {
            let cancelled = || token.strong_count() == 0;
            let send = |u| tx.send(Work::Transfer(token.clone(), u)).is_ok();
            let progress = |stage: &str, done: u64, total: u64| {
                !cancelled()
                    && send(Update::Progress(
                        json!({"event":"transferProgress","stage":stage,"done":done,"total":total}),
                    ))
            };
            let result = (|| {
                let path = &song.track.path;
                let before = stamp(path)?;
                let mut file = File::open(path).map_err(|_| "无法打开音频")?;
                if let Some((proof, target)) = proof {
                    for (asset, digest) in &proof.assets {
                        client.verify_remote(asset, digest, &progress)?;
                    }
                    client.verify_remote(&target, &proof.audio_sha256, &progress)?;
                    let mut hash = Sha256::new();
                    let mut buf = vec![0; 1024 * 1024];
                    let mut done = 0;
                    loop {
                        let n = file.read(&mut buf).map_err(|_| "读取本地音频失败")?;
                        if n == 0 {
                            break;
                        }
                        hash.update(&buf[..n]);
                        done += n as u64;
                        if !progress("核对本地音频", done, before.0) {
                            return Err("已取消".into());
                        }
                    }
                    if hex::encode(hash.finalize()) != proof.audio_sha256 {
                        return Err("本地音频已更改，已保留".into());
                    }
                    return Ok(Outcome::Verified(proof, before));
                }
                let name = path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .ok_or("无效的音乐文件名")?;
                let target = if dir.is_empty() {
                    name.to_owned()
                } else {
                    format!("{dir}/{name}")
                };
                let stem = target.rsplit_once('.').ok_or("无效的音乐扩展名")?.0;
                let extras = [
                    song_lyrics::for_upload(&song, &library, lyrics.as_deref())?,
                    song_cover::for_upload(&song, &library, covers.as_deref())?,
                    local_comments::export(db.as_deref(), &song.track, &cancelled)?
                        .map(|b| ("comments.json".into(), b)),
                ];
                let digest = client.upload_verified(&target, &mut file, &progress)?;
                let mut assets = Vec::new();
                for (ext, data) in extras.into_iter().flatten() {
                    let dest = format!("{stem}.{ext}");
                    let hash = client
                        .upload_verified(&dest, &mut Cursor::new(data), &progress)
                        .map_err(|e| format!("{dest} · {e}"))?;
                    assets.push((dest, hash));
                }
                if stamp(path)? != before {
                    return Err("上传期间音频发生变化".into());
                }
                Ok(Outcome::Uploaded(target, digest, assets))
            })();
            send(Update::Done(result));
        });
        Ok(())
    }

    pub(super) fn cancel_transfer(&mut self) {
        if self.transfer.take().is_some() {
            (self.emit)(json!({"event":"transferError","text":"已取消，已写入的文件保留"}));
        }
    }
    pub(super) fn transfer_update(&mut self, update: Update) {
        let result = match update {
            Update::Progress(value) => return (self.emit)(value),
            Update::Done(result) => result,
        };
        let Some(job) = self.transfer.take() else {
            return;
        };
        let id = job.song.id;
        let result = result.and_then(|outcome| {
            let song = self
                .library
                .song(id)
                .filter(|s| s.source == Source::Local && s.track.path == job.song.track.path)
                .ok_or("曲库中的本地歌曲已改变")?;
            match outcome {
                Outcome::Uploaded(target, audio_sha256, assets) => {
                    let server = self.library.server.clone();
                    let folder = target
                        .rsplit_once('/')
                        .map_or("", |(dir, _)| dir)
                        .to_owned();
                    let mut track = song.track.clone();
                    track.path = target.into();
                    let remote_id = self
                        .library
                        .songs
                        .iter()
                        .find(|s| {
                            s.source == Source::Remote
                                && s.server == server
                                && s.track.path == track.path
                        })
                        .map(|s| s.id)
                        .unwrap_or_else(|| self.library.add(track, Source::Remote, &server));
                    self.library.remote_folders.insert(server, folder);
                    self.library.uploads.insert(
                        id,
                        Upload {
                            remote_id,
                            audio_sha256,
                            assets,
                        },
                    );
                    self.cover_jobs.remove(&remote_id);
                    self.cover_revision += 1;
                }
                Outcome::Verified(proof, before) => {
                    if self.library.uploads.get(&id) != Some(&proof)
                        || stamp(&song.track.path)? != before
                    {
                        return Err("文件或上传记录已改变".to_string());
                    }
                    if self.library.queue.current == Some(id) && self.state != State::Stopped
                        || self.analysis.as_ref().is_some_and(|j| j.id == id)
                    {
                        return Err("歌曲正在播放或识别，已保留本地文件".into());
                    }
                    trash_audio(&song.track.path)?;
                    self.library.use_remote_copy(id, proof.remote_id);
                    self.status();
                }
            }
            self.changed();
            self.save();
            Ok(())
        });
        match result {
            Ok(()) => (self.emit)(json!({"event":"transferDone","id":id})),
            Err(text) => (self.emit)(json!({"event":"transferError","text":text})),
        }
    }
}
