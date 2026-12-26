//! 自动识别或手动确认时按需下载缺失模型。请求只访问固定模型地址，不含音频或曲目信息。
use reqwest::blocking::Client;
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File},
    io::{Read, Seek, Write},
    path::{Path, PathBuf},
    time::Duration,
};

pub struct Model {
    name: &'static str,
    url: &'static str,
    bytes: u64,
    sha256: &'static str,
}

pub const MEL: Model = Model {
    name: "mel_spectrogram.onnx",
    url: "https://raw.githubusercontent.com/danigb/beat-this-rs/089b509247e6fdcec666511c0dcf0d5f39c21e73/models/mel_spectrogram.onnx",
    bytes: 270_742,
    sha256: "fdd59e65c515331308e4c8841edf99972deca646bdf6197744c2a5b7755e3de9",
};
pub const BEAT: Model = Model {
    name: "beat_this_small.onnx",
    url: "https://raw.githubusercontent.com/danigb/beat-this-rs/089b509247e6fdcec666511c0dcf0d5f39c21e73/models/beat_this_small.onnx",
    bytes: 10_555_592,
    sha256: "a5f8d39d989f31859454ba27afe61c5317ca95e4d9373e6853e5361b8937172f",
};
pub const WHISPER: Model = Model {
    name: "ggml-small-q5_1.bin",
    url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin",
    bytes: 190_085_487,
    sha256: "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb",
};

// Spleeter 的两组权重由 sherpa-onnx 以单个归档提供，成员不单独联网下载。
pub struct StemModels {
    dir: &'static str,
    archive: Model,
    files: [Model; 2],
}

pub const SPLEETER: StemModels = StemModels {
    dir: "sherpa-onnx-spleeter-2stems",
    archive: Model {
        name: "sherpa-onnx-spleeter-2stems.tar.bz2",
        url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/source-separation-models/sherpa-onnx-spleeter-2stems.tar.bz2",
        bytes: 74_682_545,
        sha256: "e26401d9c1801f43c0229731d78d32c2e80085e3aceedeb25f29d2de5fa68ca2",
    },
    files: [
        Model {
            name: "vocals.onnx",
            url: "",
            bytes: 39_318_336,
            sha256: "bdc16ab6bf6117ddd4842c19e80e40e2be188fc555295064d424616b0224ac97",
        },
        Model {
            name: "accompaniment.onnx",
            url: "",
            bytes: 39_318_343,
            sha256: "671ace17acd3720674a2bc14de32ac6292453dec20d9eb0ba4255d4ad8e3d8c0",
        },
    ],
};

impl Model {
    pub fn present(&self, dir: &Path) -> bool {
        dir.join(self.name)
            .symlink_metadata()
            .is_ok_and(|m| m.is_file() && m.len() == self.bytes)
    }

    pub fn prepare(
        &self,
        dir: &Path,
        download: bool,
        cancelled: &dyn Fn() -> bool,
        progress: impl Fn(i32),
    ) -> Result<PathBuf, String> {
        let path = dir.join(self.name);
        if self.present(dir) {
            let file = File::open(&path).map_err(|_| "无法读取本机模型")?;
            self.verify(file, std::io::sink(), cancelled, |_| {})?;
            return Ok(path);
        }
        let tmp = self.fetch(dir, download, cancelled, progress)?;
        tmp.persist(&path).map_err(|_| "无法保存识别模型")?;
        Ok(path)
    }

    fn fetch(
        &self,
        dir: &Path,
        download: bool,
        cancelled: &dyn Fn() -> bool,
        progress: impl Fn(i32),
    ) -> Result<tempfile::NamedTempFile, String> {
        if !download {
            return Err("请先确认下载识别模型".into());
        }
        if cancelled() {
            return Err("已取消识别".into());
        }
        progress(0);
        let response = Client::builder()
            .https_only(true)
            .connect_timeout(Duration::from_secs(12))
            .timeout(Duration::from_secs(300))
            .build()
            .and_then(|client| client.get(self.url).send())
            .and_then(|response| response.error_for_status())
            .map_err(|_| format!("下载 {} 失败，请检查网络后重试", self.name))?;
        fs::create_dir_all(dir).map_err(|_| "无法创建模型目录")?;
        let mut tmp = tempfile::NamedTempFile::new_in(dir).map_err(|_| "无法创建模型文件")?;
        self.verify(response, &mut tmp, cancelled, progress)?;
        if cancelled() {
            return Err("已取消识别".into());
        }
        Ok(tmp)
    }

    fn verify(
        &self,
        mut src: impl Read,
        mut dest: impl Write,
        cancelled: &dyn Fn() -> bool,
        progress: impl Fn(i32),
    ) -> Result<(), String> {
        let mut hash = Sha256::new();
        let mut buf = vec![0; 128 * 1024];
        let mut done = 0;
        let mut last = 0;
        loop {
            if cancelled() {
                return Err("已取消识别".into());
            }
            let n = src.read(&mut buf).map_err(|_| "读取模型中断，请重试")?;
            if n == 0 {
                break;
            }
            done += n as u64;
            if done > self.bytes {
                return Err("模型文件过大".into());
            }
            hash.update(&buf[..n]);
            dest.write_all(&buf[..n]).map_err(|_| "无法写入模型文件")?;
            let percent = (done * 100 / self.bytes) as i32;
            if percent != last {
                last = percent;
                progress(percent);
            }
        }
        if done != self.bytes || hex::encode(hash.finalize()) != self.sha256 {
            return Err(format!("{} 校验失败，请移除损坏的模型后重试", self.name));
        }
        Ok(())
    }
}

impl StemModels {
    pub fn present(&self, root: &Path) -> bool {
        let dir = root.join(self.dir);
        dir.symlink_metadata().is_ok_and(|m| m.is_dir())
            && self.files.iter().all(|model| model.present(&dir))
    }

    pub fn prepare(
        &self,
        root: &Path,
        download: bool,
        cancelled: &dyn Fn() -> bool,
        progress: impl Fn(i32),
    ) -> Result<[PathBuf; 2], String> {
        let dir = root.join(self.dir);
        let paths = self.files.each_ref().map(|m| dir.join(m.name));
        if self.present(root) {
            for model in &self.files {
                model.prepare(&dir, false, cancelled, |_| {})?;
            }
            return Ok(paths);
        }
        if dir.symlink_metadata().is_ok_and(|m| !m.is_dir()) {
            return Err("人声分离模型目录无效".into());
        }
        // 支持预置离线归档。自动下载时仅保留解出的模型，避免长期占用双份空间。
        let mut archive = if self.archive.present(root) {
            let mut file =
                File::open(root.join(self.archive.name)).map_err(|_| "无法读取人声分离模型包")?;
            self.archive
                .verify(&mut file, std::io::sink(), cancelled, |_| {})?;
            file
        } else {
            self.archive
                .fetch(root, download, cancelled, |p| progress(p * 8 / 10))?
                .into_file()
        };
        archive.rewind().map_err(|_| "无法读取人声分离模型包")?;
        fs::create_dir_all(&dir).map_err(|_| "无法创建人声分离模型目录")?;
        self.extract(archive, &dir, cancelled, progress)?;
        Ok(paths)
    }

    // 仅从两个指定的普通文件流式读入临时文件。归档里的路径不用于写入磁盘。
    fn extract(
        &self,
        src: impl Read,
        dir: &Path,
        cancelled: &dyn Fn() -> bool,
        progress: impl Fn(i32),
    ) -> Result<(), String> {
        const BAD: &str = "人声分离模型包格式无效";
        let limit = self.files.iter().map(|m| m.bytes).sum::<u64>() + 16 * 1024;
        let mut archive = tar::Archive::new(bzip2::read::BzDecoder::new(src).take(limit));
        let mut pending = [None, None];
        let mut completed = 0;
        for item in archive.entries().map_err(|_| BAD)?.raw(true) {
            let entry = item.map_err(|_| BAD)?;
            let kind = entry.header().entry_type();
            let name = entry.path_bytes();
            if kind.is_dir() && name == format!("{}/", self.dir).as_bytes() && entry.size() == 0 {
                continue;
            }
            let index = self
                .files
                .iter()
                .position(|m| name == format!("{}/{}", self.dir, m.name).as_bytes())
                .ok_or(BAD)?;
            let model = &self.files[index];
            if !kind.is_file() || entry.size() != model.bytes || pending[index].is_some() {
                return Err(BAD.into());
            }
            let mut tmp = tempfile::NamedTempFile::new_in(dir).map_err(|_| "无法创建模型文件")?;
            model.verify(entry, &mut tmp, cancelled, |p| {
                progress(80 + completed * 10 + p * 9 / 100)
            })?;
            pending[index] = Some(tmp);
            completed += 1;
        }
        let [Some(voice), Some(backing)] = pending else {
            return Err(BAD.into());
        };
        if cancelled() {
            return Err("已取消识别".into());
        }
        for (tmp, model) in [voice, backing].into_iter().zip(&self.files) {
            tmp.persist(dir.join(model.name))
                .map_err(|_| "无法保存人声分离模型")?;
        }
        progress(100);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEST: Model = Model {
        name: "test.bin",
        url: "",
        bytes: 3,
        sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    };

    const PAIR: StemModels = StemModels {
        dir: "pair",
        archive: TEST,
        files: [
            Model {
                name: "v.onnx",
                ..TEST
            },
            Model {
                name: "a.onnx",
                ..TEST
            },
        ],
    };

    fn bundle(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let encoder = bzip2::write::BzEncoder::new(Vec::new(), bzip2::Compression::fast());
        let mut tar = tar::Builder::new(encoder);
        for &(name, bytes) in entries {
            let mut header = tar::Header::new_ustar();
            header.set_size(bytes.len() as u64);
            tar.append_data(&mut header, name, bytes).unwrap();
        }
        tar.into_inner().unwrap().finish().unwrap()
    }

    #[test]
    fn stem_models_reject_unknown_duplicate_incomplete_and_bad_files_before_publishing() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        assert!(
            PAIR.prepare(dir, false, &|| false, |_| panic!())
                .unwrap_err()
                .contains("确认")
        );
        let first = ("pair/v.onnx", b"abc".as_slice());
        for last in [
            ("wrong/a.onnx", b"abc".as_slice()),
            first,
            ("pair/a.onnx", b"ab"),
            ("pair/a.onnx", b"bad"),
        ] {
            let data = bundle(&[first, last]);
            assert!(
                PAIR.extract(data.as_slice(), dir, &|| false, |_| {})
                    .is_err()
            );
        }
        let incomplete = bundle(&[first]);
        assert!(
            PAIR.extract(incomplete.as_slice(), dir, &|| false, |_| {})
                .is_err()
        );
        assert_eq!(dir.read_dir().unwrap().count(), 0);
    }

    #[test]
    fn stem_models_cancel_cleanly_and_recheck_files_on_reuse() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let dir = root.join(PAIR.dir);
        fs::create_dir(&dir).unwrap();
        let data = bundle(&[("pair/a.onnx", b"abc"), ("pair/v.onnx", b"abc")]);
        let stop = std::cell::Cell::new(false);
        let aborted = PAIR.extract(data.as_slice(), &dir, &|| stop.get(), |_| stop.set(true));
        assert!(aborted.unwrap_err().contains("取消"));
        assert_eq!(dir.read_dir().unwrap().count(), 0);
        PAIR.extract(data.as_slice(), &dir, &|| false, |_| {})
            .unwrap();
        let load = || PAIR.prepare(root, false, &|| false, |_| panic!());
        assert_eq!(load().unwrap(), [dir.join("v.onnx"), dir.join("a.onnx")]);
        fs::write(dir.join("a.onnx"), b"bad").unwrap();
        assert!(load().unwrap_err().contains("校验"));
    }

    #[test]
    fn offline_checks_integrity_and_requires_consent_for_missing_models() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        let load = || TEST.prepare(dir, false, &|| false, |_| panic!());
        assert!(load().unwrap_err().contains("确认"));
        let path = dir.join(TEST.name);
        fs::write(&path, b"abc").unwrap();
        assert_eq!(load().unwrap(), path);
        fs::write(&path, b"bad").unwrap();
        assert!(load().unwrap_err().contains("校验"));
        for bytes in [b"ab".as_slice(), b"abcd"] {
            assert!(TEST.verify(bytes, Vec::new(), &|| false, |_| {}).is_err());
        }
        assert!(
            TEST.verify(&b"abc"[..], Vec::new(), &|| true, |_| {})
                .is_err()
        );
    }

    #[test]
    #[ignore = "需要 target/test-models 中的 Spleeter FP32 官方归档或已解出的模型"]
    fn prepare_official_spleeter_offline() {
        let root = Path::new("target/test-models");
        let paths = SPLEETER.prepare(root, false, &|| false, |_| {}).unwrap();
        assert_eq!(paths[0].file_name().unwrap(), "vocals.onnx");
        assert_eq!(paths[1].file_name().unwrap(), "accompaniment.onnx");
        assert!(SPLEETER.present(root));
        assert_eq!(
            SPLEETER
                .prepare(root, false, &|| false, |_| panic!("不应再次解包"))
                .unwrap(),
            paths
        );
    }
}
