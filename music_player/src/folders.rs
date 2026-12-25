//! 只保存用户选择的路径。歌词和封面指向同一个目录时共享一次扫描的结果。
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Weak},
    thread,
};
use xingxun_music::{asset_folder::AssetFolder, library::FolderPaths};

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Lyrics,
    Covers,
    Both,
}

impl Kind {
    pub fn parse(cmd: &Value) -> Option<Self> {
        match cmd["kind"].as_str()? {
            "lyrics" => Some(Self::Lyrics),
            "covers" => Some(Self::Covers),
            "both" => Some(Self::Both),
            _ => None,
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            Self::Lyrics => "选择歌词文件夹",
            Self::Covers => "选择封面文件夹",
            Self::Both => "选择歌词和封面共用的文件夹",
        }
    }

    pub fn set(self, paths: &mut FolderPaths, path: Option<PathBuf>) {
        if self != Self::Covers {
            paths.lyrics = path.clone();
        }
        if self != Self::Lyrics {
            paths.covers = path;
        }
    }
}

type ScanResult = Result<Arc<AssetFolder>, String>;

pub struct Scanned {
    path: PathBuf,
    token: Weak<()>,
    result: ScanResult,
}

enum State {
    Scanning(Arc<()>),
    Done(ScanResult),
}

#[derive(Default)]
pub struct Indexes(HashMap<PathBuf, State>);

impl Indexes {
    pub fn sync(
        &mut self,
        paths: &FolderPaths,
        rescan: bool,
        emit: impl Fn(Scanned) + Clone + Send + 'static,
    ) {
        let selected = [&paths.lyrics, &paths.covers];
        self.0
            .retain(|dir, _| !rescan && selected.iter().any(|p| p.as_ref() == Some(dir)));
        for dir in selected.into_iter().flatten() {
            self.0.entry(dir.clone()).or_insert_with(|| {
                let guard = Arc::new(());
                let token = Arc::downgrade(&guard);
                let path = dir.clone();
                let send = emit.clone();
                thread::spawn(move || {
                    let result =
                        AssetFolder::scan(&path, &|| token.strong_count() == 0).map(Arc::new);
                    send(Scanned {
                        path,
                        token,
                        result,
                    });
                });
                State::Scanning(guard)
            });
        }
    }

    // 重新扫描、清空或换目录后，旧线程即使晚到也不能覆盖新的结果。
    pub fn complete(&mut self, done: Scanned, paths: &FolderPaths) -> Option<Kind> {
        let state = self.0.get_mut(&done.path)?;
        if !matches!(state, State::Scanning(current) if done.token.ptr_eq(&Arc::downgrade(current)))
        {
            return None;
        }
        *state = State::Done(done.result);
        Some(if paths.covers == paths.lyrics {
            Kind::Both
        } else if paths.covers.as_ref() == Some(&done.path) {
            Kind::Covers
        } else {
            Kind::Lyrics
        })
    }

    /// 扫描中先等待，避免在确认指定目录里没有文件前发起联网查询。
    pub fn get(&self, path: &Option<PathBuf>) -> Result<Option<Arc<AssetFolder>>, ()> {
        match path.as_ref().and_then(|p| self.0.get(p)) {
            Some(State::Scanning(_)) => Err(()),
            Some(State::Done(Ok(index))) => Ok(Some(index.clone())),
            _ => Ok(None),
        }
    }

    pub fn status(&self, paths: &FolderPaths) -> Value {
        let describe = |path: &Option<PathBuf>, count: fn(&AssetFolder) -> usize| match path
            .as_ref()
            .and_then(|p| self.0.get(p))
        {
            Some(State::Scanning(_)) => json!({"busy":true}),
            Some(State::Done(Ok(index))) => json!({"count":count(index)}),
            Some(State::Done(Err(reason))) => json!({"error":reason}),
            None => Value::Null,
        };
        json!({
            "lyrics":describe(&paths.lyrics,AssetFolder::lyric_count),
            "covers":describe(&paths.covers,AssetFolder::cover_count),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::mpsc, time::Duration};

    #[test]
    fn sharing_reuses_index_and_replaced_scans_cannot_overwrite_it() {
        let tmp = tempfile::tempdir().unwrap();
        let mut paths = FolderPaths::default();
        Kind::Both.set(&mut paths, Some(tmp.path().into()));
        let (tx, rx) = mpsc::channel();
        let emit = move |result| {
            tx.send(result).unwrap();
        };
        let receive = || rx.recv_timeout(Duration::from_secs(3)).unwrap();
        let mut indexes = Indexes::default();
        indexes.sync(&paths, false, emit.clone());
        assert_eq!(indexes.0.len(), 1);
        assert!(indexes.get(&paths.covers).is_err());
        let previous = receive();
        indexes.sync(&paths, true, emit.clone());
        assert!(indexes.complete(previous, &paths).is_none());
        assert!(matches!(
            indexes.complete(receive(), &paths),
            Some(Kind::Both)
        ));
        let covers = indexes.get(&paths.covers).unwrap().unwrap();
        let lyrics = indexes.get(&paths.lyrics).unwrap().unwrap();
        assert!(Arc::ptr_eq(&covers, &lyrics));
        Kind::Covers.set(&mut paths, None);
        indexes.sync(&paths, false, emit);
        assert!(indexes.get(&paths.covers).unwrap().is_none());
        assert!(Arc::ptr_eq(
            &lyrics,
            &indexes.get(&paths.lyrics).unwrap().unwrap()
        ));
    }
}
