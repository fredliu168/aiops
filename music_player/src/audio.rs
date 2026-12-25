use std::fs::File;
use std::io::BufReader;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use rodio::{Decoder, OutputStream, OutputStreamBuilder, Sink, Source, mixer::Mixer};

mod waveform;
use waveform::Waveform;

pub struct Audio {
    current: Option<Playback>,
    volume: f32,
    // Keep the device alive across track changes, but wait for the first play.
    output: Option<OutputStream>,
}

struct Playback {
    path: PathBuf,
    mixer: Mixer,
    sink: Sink,
    waveform: Arc<Waveform>,
    offset: Duration,
    duration: Option<Duration>,
}

fn decode(path: &Path) -> Result<Decoder<BufReader<File>>, String> {
    let file = File::open(path).map_err(|err| format!("无法打开音频文件：{err}"))?;
    let mut source = Decoder::try_from(file).map_err(|_| "文件已损坏或不支持此音频格式")?;
    let channels = usize::from(source.channels());
    // A codec can have an empty first packet. Check for a complete frame before
    // queuing such a stream so an empty file cannot loop indefinitely.
    if channels == 0
        || source.sample_rate() == 0
        || (source.current_span_len() == Some(0)
            && source.by_ref().take(channels).count() < channels)
    {
        return Err("文件中没有可播放的音频".into());
    }
    Ok(source)
}

impl Playback {
    fn new(path: &Path, source: Decoder<BufReader<File>>, mixer: &Mixer, volume: f32) -> Self {
        let duration = source.total_duration();
        let sink = Sink::connect_new(mixer);
        sink.set_volume(volume);
        let waveform = Waveform::append(&sink, source);
        Self {
            path: path.to_owned(),
            mixer: mixer.clone(),
            sink,
            waveform,
            offset: Duration::ZERO,
            duration,
        }
    }
}

impl Default for Audio {
    fn default() -> Self {
        Self {
            current: None,
            volume: 0.7,
            output: None,
        }
    }
}

impl Audio {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn play(&mut self, path: &Path) -> Result<(), String> {
        self.current = None;
        let source = decode(path)?;
        let output = match &self.output {
            Some(output) => output,
            None => {
                let mut stream = OutputStreamBuilder::open_default_stream()
                    .map_err(|err| format!("无法打开音频输出设备：{err}"))?;
                stream.log_on_drop(false);
                self.output.insert(stream)
            }
        };
        self.current = Some(Playback::new(path, source, output.mixer(), self.volume));
        Ok(())
    }

    pub fn stop(&mut self) {
        self.current = None;
        self.output = None;
    }

    pub fn set_paused(&mut self, paused: bool) {
        if let Some(track) = &self.current {
            if paused {
                track.sink.pause();
            } else {
                track.sink.play();
            }
        }
    }

    pub fn set_volume(&mut self, volume: f32) {
        if volume.is_finite() {
            self.volume = volume.clamp(0.0, 1.0);
            if let Some(track) = &self.current {
                track.sink.set_volume(self.volume);
            }
        }
    }

    pub fn seek(&mut self, seconds: f64) -> Result<(), String> {
        let track = self.current.as_mut().ok_or("请先播放歌曲")?;
        if !seconds.is_finite() {
            return Err("播放位置无效".into());
        }
        let mut pos = Duration::try_from_secs_f64(seconds.max(0.0)).map_err(|_| "播放位置无效")?;
        if let Some(duration) = track.duration {
            // Some demuxers reject a seek to the exact end of the file.
            pos = pos.min(duration.saturating_sub(Duration::from_millis(1)));
        }

        // Sink::try_seek waits for the audio thread, which may already be
        // draining the last packet. Seek off the callback and swap on success.
        let mut source = decode(&track.path)?;
        if !pos.is_zero() {
            source
                .try_seek(pos)
                .map_err(|_| "此文件无法跳转到指定位置")?;
        }
        let sink = Sink::connect_new(&track.mixer);
        sink.set_volume(self.volume);
        if track.sink.is_paused() {
            sink.pause();
        }
        track.sink = sink;
        track.offset = pos;
        track.waveform = Waveform::append(&track.sink, source);
        Ok(())
    }

    /// 自开始播放或最近一次跳转以来的 10 ms 采样段数，以及最近 4 秒的音量波形。
    pub fn waveform(&self) -> Option<(u64, Vec<u8>)> {
        Some(self.current.as_ref()?.waveform.snapshot(self.volume))
    }

    pub fn position(&self) -> f64 {
        self.current.as_ref().map_or(0.0, |track| {
            let elapsed = track.offset.saturating_add(track.sink.get_pos());
            elapsed
                .min(track.duration.unwrap_or(Duration::MAX))
                .as_secs_f64()
        })
    }

    pub fn duration(&self) -> Option<f64> {
        self.current.as_ref()?.duration.map(|d| d.as_secs_f64())
    }

    pub fn finished(&self) -> bool {
        self.current
            .as_ref()
            .is_some_and(|track| track.sink.empty())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rodio::mixer::mixer;
    use std::io::Write;
    use tempfile::NamedTempFile;

    const RATE: u32 = 44_100;

    fn silent_wav() -> NamedTempFile {
        // One second of mono PCM, 16 bits per sample.
        let bytes = RATE * 2;
        let mut file = NamedTempFile::new().unwrap();
        file.write_all(b"RIFF").unwrap();
        file.write_all(&(36 + bytes).to_le_bytes()).unwrap();
        file.write_all(b"WAVEfmt \x10\0\0\0\x01\0\x01\0").unwrap();
        file.write_all(&RATE.to_le_bytes()).unwrap();
        file.write_all(&bytes.to_le_bytes()).unwrap();
        file.write_all(b"\x02\0\x10\0data").unwrap();
        file.write_all(&bytes.to_le_bytes()).unwrap();
        file.write_all(&vec![0; bytes as usize]).unwrap();
        file
    }

    #[test]
    fn invalid_input_does_not_open_device_or_advance_queue() {
        let file = NamedTempFile::new().unwrap();
        let mut audio = Audio::new();
        assert!(!audio.finished());
        assert!(audio.play(file.path()).is_err());
        assert!(audio.output.is_none());
        assert!(audio.duration().is_none());
        assert!(!audio.finished());
        assert!(audio.seek(1.0).is_err());
    }

    #[test]
    fn pause_seek_and_completion_without_a_device() {
        let file = silent_wav();
        let mut audio = Audio::new();
        let (mixer, mut samples) = mixer(1, RATE);
        audio.current = Some(Playback::new(
            file.path(),
            decode(file.path()).unwrap(),
            &mixer,
            audio.volume,
        ));
        assert_eq!(audio.duration(), Some(1.0));
        assert!(!audio.finished());
        samples.by_ref().take(RATE as usize / 4).for_each(drop);
        assert!((audio.position() - 0.25).abs() < 0.02);
        let (count, levels) = audio.waveform().unwrap();
        assert!((count as f64 * 0.01 - audio.position()).abs() < 0.02);
        assert_eq!(levels, vec![0; count as usize]);

        audio.set_paused(true);
        audio.set_volume(1.2);
        assert!(audio.seek(f64::NAN).is_err());
        audio.seek(-1.0).unwrap();
        assert_eq!(audio.position(), 0.0);
        audio.seek(0.5).unwrap();
        samples.by_ref().take(RATE as usize).for_each(drop);
        assert_eq!(audio.position(), 0.5);
        assert_eq!(audio.waveform(), Some((0, vec![])));
        assert_eq!(audio.current.as_ref().unwrap().sink.volume(), 1.0);
        assert!(!audio.finished());

        audio.seek(20.0).unwrap();
        assert!((0.99..=1.0).contains(&audio.position()));
        audio.set_paused(false);
        samples.by_ref().take(1_000).for_each(drop);
        assert!(audio.finished());
        audio.stop();
        assert_eq!(audio.waveform(), None);
        assert!(!audio.finished());
        assert_eq!(audio.position(), 0.0);
        assert!(audio.duration().is_none());
    }
}
