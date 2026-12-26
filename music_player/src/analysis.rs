//! 节拍始终使用原曲。仅在需要转写时，额外按双声道分块解码并分离人声。
use crate::{
    models::{BEAT, MEL, SPLEETER, WHISPER},
    tempo::{self, Tempo},
    transcribe, vocals,
};
use rodio::{Decoder, Source, conversions::SampleRateConverter};
use std::{
    fs::File,
    path::PathBuf,
    sync::Weak,
    time::{Duration, SystemTime},
};
use xingxun_music::lyrics::Line;

const RATE: u32 = 16_000;
const MAX_SECONDS: u32 = 600;
const TOO_LONG: &str = "AI 识别支持 10 分钟以内的歌曲";

pub struct Request {
    pub models: PathBuf,
    pub tempo: bool,
    pub lyrics: bool,
    pub download: bool,
    pub token: Weak<()>,
}

#[derive(Default)]
pub struct Output {
    pub file: Option<(u64, SystemTime)>,
    pub tempo: Option<Tempo>,
    pub lines: Vec<Line>,
    // 仅模型正常执行完毕却没有结果时记录，出错或取消可以继续重试。
    pub no_tempo: bool,
    pub no_lyrics: bool,
    pub failed: bool,
    pub notice: String,
}

impl Request {
    fn isolate_vocals(
        &self,
        audio: Option<File>,
        length: usize,
        report: impl Fn(&'static str, Option<i32>),
    ) -> Result<Vec<f32>, String> {
        let audio = audio.ok_or("无法重新读取歌曲")?;
        let cancelled = || self.token.strong_count() == 0;
        report("校验人声模型", None);
        let paths = SPLEETER.prepare(&self.models, self.download, &cancelled, |p| {
            report("下载人声模型", Some(p))
        })?;
        report("分离人声", Some(0));
        vocals::separate(audio, &paths, length, &cancelled, &|p| {
            report("分离人声", Some(p))
        })
    }

    pub fn run(
        &self,
        audio: File,
        report: impl Fn(&'static str, Option<i32>) + Send + Sync + 'static,
        publish_tempo: impl FnOnce(Output),
    ) -> Result<Output, String> {
        let cancelled = || self.token.strong_count() == 0;
        report("解码音频", None);
        // 用已打开文件的版本，避免下载和识别期间同一路径被替换。
        let file = audio
            .metadata()
            .ok()
            .and_then(|m| Some((m.len(), m.modified().ok()?)));
        // 副本与本次分析共用游标，等原曲解码结束后再回到开头，不影响播放游标。
        let vocal_audio = self.lyrics.then(|| audio.try_clone().ok()).flatten();
        let samples = decode(audio, &cancelled)?;
        // 某一模型失败或没有可靠结果时，仍然返回另一项的有效结果。
        let mut output = Output {
            file,
            ..Output::default()
        };
        if samples.iter().all(|x| x.abs() < 0.0001) {
            output.no_tempo = self.tempo;
            output.no_lyrics = self.lyrics;
            output.notice = "音频为静音，未识别到人声或节拍".into();
            return Ok(output);
        }
        let mut notes = vec![];
        let rhythm = || {
            report("校验节奏模型", None);
            let mel = MEL.prepare(&self.models, self.download, &cancelled, |p| {
                report("下载节奏模型", Some(p / 40))
            })?;
            let beat = BEAT.prepare(&self.models, self.download, &cancelled, |p| {
                report("下载节奏模型", Some(2 + 98 * p / 100))
            })?;
            tempo::analyze(&mel, &beat, &samples, &cancelled, &|p| {
                report("分析节奏", Some(p))
            })
        };
        if self.tempo {
            match rhythm() {
                Ok(tempo) => {
                    notes.push(
                        tempo.as_ref().map_or_else(
                            || "未识别到稳定节拍".into(),
                            |t| format!("{} BPM", t.bpm),
                        ),
                    );
                    output.no_tempo = tempo.is_none();
                    output.tempo = tempo;
                    // 转写耗时可能较长，节拍先交给播放器显示和缓存。
                    if self.lyrics {
                        publish_tempo(output);
                        output = Output {
                            file,
                            ..Output::default()
                        };
                    }
                }
                Err(err) => {
                    notes.push(err);
                    output.failed = true;
                }
            }
        }
        if self.lyrics && !cancelled() {
            report("校验歌词模型", None);
            let mut fallback = false;
            let words = WHISPER
                .prepare(&self.models, self.download, &cancelled, |p| {
                    report("下载歌词模型", Some(p))
                })
                .and_then(|model| {
                    let separated = self.isolate_vocals(vocal_audio, samples.len(), &report);
                    if cancelled() {
                        return Err("已取消识别".into());
                    }
                    fallback = separated.is_err();
                    if fallback {
                        output.failed = true;
                        notes.push("人声分离不可用，已使用原曲识别".into());
                    }
                    let input = separated.unwrap_or(samples);
                    report("识别歌词", Some(0));
                    transcribe::recognize(&model, &input, !fallback, self.token.clone(), move |p| {
                        report("识别歌词", Some(p));
                    })
                });
            match words {
                Ok(lines) if !lines.is_empty() => {
                    notes.push(format!("已识别 {} 行歌词", lines.len()));
                    output.lines = lines;
                }
                Ok(_) => {
                    // 分离失败且原曲也没认到歌词时，允许下次播放重新尝试分离。
                    output.no_lyrics = !fallback;
                    notes.push("未识别到清晰人声".into());
                }
                Err(err) => {
                    notes.push(err);
                    output.failed = true;
                }
            }
        }
        output.notice = notes.join(" · ");
        Ok(output)
    }
}

fn decode(file: File, cancelled: &dyn Fn() -> bool) -> Result<Vec<f32>, String> {
    let mut source = Decoder::try_from(file).map_err(|_| "无法解码这首歌")?;
    let rate = source.sample_rate();
    let channels = source.channels();
    if !(8_000..=192_000).contains(&rate) || !(1..=8).contains(&channels) {
        return Err("此音频的采样率或声道数不支持 AI 识别".into());
    }
    if source
        .total_duration()
        .is_some_and(|d| d > Duration::from_secs(MAX_SECONDS.into()))
    {
        return Err(TOO_LONG.into());
    }
    // 单独降混所有声道。跨包使用同一个重采样器，避免逐包取整累积时间误差。
    let mono = std::iter::from_fn(move || {
        let mut sum = 0.;
        for _ in 0..channels {
            sum += source.next()?;
        }
        Some(sum / f32::from(channels))
    });
    let mut samples = Vec::new();
    for sample in SampleRateConverter::new(mono, rate, RATE, 1) {
        if samples.len().is_multiple_of(4096) && cancelled() {
            return Err("已取消识别".into());
        }
        if samples.len() >= (MAX_SECONDS * RATE) as usize {
            return Err(TOO_LONG.into());
        }
        if !sample.is_finite() {
            return Err("音频采样无效".into());
        }
        samples.push(sample.clamp(-1., 1.));
    }
    if samples.len() < RATE as usize {
        return Err("音频过短，无法识别".into());
    }
    Ok(samples)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::{Seek, Write},
        sync::Arc,
    };

    fn audio() -> File {
        // 44.1 kHz 双声道，只有右声道有信号。
        let mut f = tempfile::tempfile().unwrap();
        let data = 2u32 * 44_100 * 4;
        f.write_all(b"RIFF").unwrap();
        f.write_all(&(36 + data).to_le_bytes()).unwrap();
        f.write_all(b"WAVEfmt \x10\0\0\0\x01\0\x02\0\x44\xac\0\0\x10\xb1\x02\0\x04\0\x10\0data")
            .unwrap();
        f.write_all(&data.to_le_bytes()).unwrap();
        f.write_all(&[0, 0, 0, 64].repeat(88_200)).unwrap();
        f.rewind().unwrap();
        f
    }

    #[test]
    fn downmix_keeps_the_clock_and_honors_cancellation() {
        let samples = decode(audio(), &|| false).unwrap();
        assert!(samples.len().abs_diff(32_000) < 2);
        assert!((samples[1] - 0.25).abs() < 0.001);
        assert!(decode(audio(), &|| true).unwrap_err().contains("取消"));
    }

    #[test]
    fn missing_models_do_not_trigger_network_or_invent_results() {
        let dir = tempfile::tempdir().unwrap();
        let guard = Arc::new(());
        let request = Request {
            models: dir.path().to_owned(),
            tempo: true,
            lyrics: true,
            download: false,
            token: Arc::downgrade(&guard),
        };
        let result = request.run(audio(), |_, _| {}, |_| panic!()).unwrap();
        assert!(result.tempo.is_none() && result.lines.is_empty());
        assert!(result.failed && !result.no_tempo && !result.no_lyrics);
        assert!(result.notice.contains("确认下载"));
        assert_eq!(dir.path().read_dir().unwrap().count(), 0);
    }

    #[test]
    #[ignore = "需提供 XINGXUN_TEST_TRACK 与本机 Whisper 模型"]
    fn offline_without_separator_still_transcribes_the_mix() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::copy(
            std::env::var_os("XINGXUN_WHISPER_MODEL").unwrap(),
            dir.path().join("ggml-small-q5_1.bin"),
        )
        .unwrap();
        let guard = Arc::new(());
        let request = Request {
            models: dir.path().to_owned(),
            tempo: false,
            lyrics: true,
            download: false,
            token: Arc::downgrade(&guard),
        };
        let track = File::open(std::env::var_os("XINGXUN_TEST_TRACK").unwrap()).unwrap();
        let result = request
            .run(
                track,
                |stage, _| {
                    assert!(!stage.contains("下载") && !stage.contains("节奏"));
                },
                |_| panic!(),
            )
            .unwrap();
        assert!(result.failed && result.notice.contains("原曲"));
        assert!(!result.lines.is_empty() && !result.no_lyrics);
    }

    #[test]
    #[ignore = "需在 target/test-models 放置人声分离和歌词模型"]
    fn cancelling_separation_does_not_fall_back_to_the_mix() {
        let guard = Arc::new(());
        let request = Request {
            models: "target/test-models".into(),
            tempo: false,
            lyrics: true,
            download: false,
            token: Arc::downgrade(&guard),
        };
        let keeper = std::sync::Mutex::new(Some(guard));
        let result = request
            .run(
                audio(),
                move |stage, p| {
                    assert_ne!(stage, "识别歌词");
                    if stage == "分离人声" && p.is_some_and(|percent| percent > 0) {
                        keeper.lock().unwrap().take();
                    }
                },
                |_| panic!(),
            )
            .unwrap();
        assert!(result.notice.contains("取消"));
        assert!(!result.no_lyrics && result.lines.is_empty());
    }
}
