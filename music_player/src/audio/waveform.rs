use rodio::{Sink, Source};
use std::sync::{
    Arc,
    atomic::{AtomicU8, AtomicU64, Ordering},
};
use std::time::Duration;

const BUCKETS_PER_SECOND: u64 = 100;
const HISTORY: u64 = 4 * BUCKETS_PER_SECOND;
// 多留一个槽，写入下一段时不会覆盖当前快照的第一段。
const CAPACITY: u64 = HISTORY + 1;

pub(super) struct Waveform {
    levels: [AtomicU8; CAPACITY as usize],
    completed: AtomicU64,
}

impl Waveform {
    pub(super) fn append(sink: &Sink, source: impl Source + Send + 'static) -> Arc<Self> {
        let meter = Meter::new(source);
        let waveform = meter.waveform.clone();
        sink.append(meter);
        waveform
    }

    fn push(&self, level: f32) {
        // 每个音源都独占一个写端。音频线程只写预分配的环形缓冲区。
        let i = self.completed.load(Ordering::Relaxed);
        self.levels[(i % CAPACITY) as usize]
            .store((level * 255.0).round() as u8, Ordering::Relaxed);
        self.completed.store(i + 1, Ordering::Release);
    }

    pub(super) fn snapshot(&self, volume: f32) -> (u64, Vec<u8>) {
        let mut levels = Vec::with_capacity(HISTORY as usize);
        loop {
            let end = self.completed.load(Ordering::Acquire);
            levels.clear();
            for i in end.saturating_sub(HISTORY)..end {
                let level = self.levels[(i % CAPACITY) as usize].load(Ordering::Relaxed);
                levels.push((level as f32 * volume).round() as u8);
            }
            if end == self.completed.load(Ordering::Acquire) {
                return (end, levels);
            }
        }
    }
}

// 直接读取播放器已解码的 PCM。声道分别累积能量，左右反相也不会抵消。
struct Meter<S> {
    source: S,
    waveform: Arc<Waveform>,
    remainder: u64,
    samples: u64,
    remaining: u64,
    energy: f32,
    peak: f32,
}

impl<S: Source> Meter<S> {
    fn new(source: S) -> Self {
        Self {
            source,
            waveform: Arc::new(Waveform {
                levels: [const { AtomicU8::new(0) }; CAPACITY as usize],
                completed: AtomicU64::new(0),
            }),
            remainder: 0,
            samples: 0,
            remaining: 0,
            energy: 0.0,
            peak: 0.0,
        }
    }
}

impl<S: Source> Iterator for Meter<S> {
    type Item = f32;

    fn next(&mut self) -> Option<f32> {
        let sample = self.source.next()?;
        if self.remaining == 0 {
            // 例如 22050 Hz 时交替取 220、221 帧，保持每秒正好 100 段。
            let rate = self.remainder + u64::from(self.source.sample_rate());
            self.remainder = rate % BUCKETS_PER_SECOND;
            self.samples = (rate / BUCKETS_PER_SECOND).max(1) * u64::from(self.source.channels());
            self.remaining = self.samples;
            self.peak = 0.0;
            self.energy = 0.0;
        }
        self.energy += sample * sample;
        self.peak = self.peak.max(sample.abs());
        self.remaining -= 1;
        if self.remaining == 0 {
            let rms = (self.energy / self.samples as f32).sqrt();
            self.waveform.push(0.7 * rms + 0.3 * self.peak);
        }
        Some(sample)
    }

    fn size_hint(&self) -> (usize, Option<usize>) {
        self.source.size_hint()
    }
}

impl<S: Source> Source for Meter<S> {
    fn current_span_len(&self) -> Option<usize> {
        self.source.current_span_len()
    }

    fn channels(&self) -> u16 {
        self.source.channels()
    }

    fn sample_rate(&self) -> u32 {
        self.source.sample_rate()
    }

    fn total_duration(&self) -> Option<Duration> {
        self.source.total_duration()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rodio::buffer::SamplesBuffer;

    #[test]
    fn stereo_energy_survives_opposite_polarity_and_preserves_samples() {
        let pcm = [0.5, -0.5].repeat(22_050);
        let mut meter = Meter::new(SamplesBuffer::new(2, 22_050, pcm.clone()));
        assert!(meter.by_ref().eq(pcm));
        assert_eq!(meter.waveform.snapshot(1.0), (100, vec![128; 100]));
        assert_eq!(meter.waveform.snapshot(0.5), (100, vec![64; 100]));
        assert_eq!(meter.waveform.snapshot(0.0), (100, vec![0; 100]));
    }

    #[test]
    fn ring_keeps_the_latest_four_seconds_in_order() {
        let mut meter = Meter::new(SamplesBuffer::new(1, 8_000, vec![0.0; 80 * 405]));
        meter.by_ref().for_each(drop);
        meter.waveform.push(0.25);
        meter.waveform.push(1.0);
        let (count, levels) = meter.waveform.snapshot(1.0);
        assert_eq!(count, 407);
        assert_eq!(levels.len(), 400);
        assert_eq!(&levels[397..], &[0, 64, 255]);
    }
}
