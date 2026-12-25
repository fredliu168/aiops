//! 自动识别或手动确认时按需下载缺失模型。请求只访问固定模型地址，不含音频或曲目信息。
use reqwest::blocking::Client;
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File},
    io::{Read, Write},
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
        tmp.persist(&path).map_err(|_| "无法保存识别模型")?;
        Ok(path)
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

#[cfg(test)]
mod tests {
    use super::*;

    const TEST: Model = Model {
        name: "test.bin",
        url: "",
        bytes: 3,
        sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    };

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
}
