use realfft::{RealFftPlanner, RealToComplex};
use rodio::{Sink, Source};
use std::f32::consts::TAU;
use std::sync::{
    Arc,
    atomic::{AtomicU32, AtomicU64, Ordering},
};
use std::time::Duration;

pub(super) const BANDS: usize = 56;

pub(super) struct Waveform {
    pcm: Vec<AtomicU32>,
    written: AtomicU64,
    channels: usize,
    rate: u32,
    fft: Arc<dyn RealToComplex<f32>>,
    window: Vec<f32>,
    edges: [usize; BANDS + 1],
}

impl Waveform {
    pub(super) fn append(sink: &Sink, source: impl Source + Send + 'static) -> Arc<Self> {
        let meter = Meter::new(source);
        let waveform = meter.waveform.clone();
        sink.append(meter);
        waveform
    }

    fn new(rate: u32, channels: usize) -> Self {
        // 常用采样率下约 90 ms，能分开低音区相邻的峰。
        let n = (rate as usize / 16).clamp(512, 16384).next_power_of_two();
        let window = (0..n)
            .map(|i| 0.5 - 0.5 * (TAU * i as f32 / n as f32).cos())
            .collect();
        // 低频约每 20 Hz 一格，高频逐渐放宽至 14 kHz。超出奈奎斯特频率的格子为空。
        let edges = std::array::from_fn(|i| {
            let hz =
                240.0 * ((1.0 + 14000.0_f32 / 240.0).powf((i as f32 + 0.5) / BANDS as f32) - 1.0);
            ((hz * n as f32 / rate as f32).ceil() as usize).clamp(1, n / 2 + 1)
        });
        Self {
            // 环形缓冲比分析窗口多留一倍，音频线程可以在读取期间继续写入。
            pcm: (0..2 * n * channels).map(|_| AtomicU32::new(0)).collect(),
            written: AtomicU64::new(0),
            channels,
            rate,
            fft: RealFftPlanner::new().plan_fft_forward(n),
            window,
            edges,
        }
    }

    // 仅在控制线程请求快照时做 FFT。各声道分别加 Hann 窗并累加频带能量，
    // 避免左右声道相位相反时混成静音。
    pub(super) fn snapshot(&self, volume: f32) -> (u64, Vec<u8>) {
        let frames = self.written.load(Ordering::Acquire) / self.channels as u64;
        let ticks = frames * 100 / u64::from(self.rate);
        if frames == 0 {
            return (0, vec![]);
        }
        if volume == 0.0 {
            return (ticks, vec![0; BANDS]);
        }
        let n = self.fft.len();
        let start = (frames as usize % (2 * n) + n) * self.channels;
        let mut input = self.fft.make_input_vec();
        let mut output = self.fft.make_output_vec();
        let mut power = [0.0; BANDS];
        for ch in 0..self.channels {
            for (i, sample) in input.iter_mut().enumerate() {
                let slot = (start + i * self.channels + ch) % self.pcm.len();
                *sample = f32::from_bits(self.pcm[slot].load(Ordering::Relaxed)) * self.window[i];
            }
            self.fft.process(&mut input, &mut output).unwrap();
            for (band, edge) in power.iter_mut().zip(self.edges.windows(2)) {
                *band += output[edge[0]..edge[1]]
                    .iter()
                    .map(|z| z.norm_sqr())
                    .sum::<f32>();
            }
        }
        // Hann 窗的均方值为 3/8。以满幅正弦为 0 dBFS，-72..0 dBFS 对应 0..255。
        let scale = volume * volume * 32.0 / (3.0 * n as f32 * n as f32 * self.channels as f32);
        let levels = power
            .into_iter()
            .map(|p| ((1.0 + 10.0 * (p * scale).log10() / 72.0) * 255.0).round() as u8)
            .collect();
        (ticks, levels)
    }
}

// 音频线程仅把已解码的交错样本写入预分配的环形缓冲区，原样转交给播放器。
struct Meter<S> {
    source: S,
    waveform: Arc<Waveform>,
    count: u64,
}

impl<S: Source> Meter<S> {
    fn new(source: S) -> Self {
        Self {
            waveform: Arc::new(Waveform::new(
                source.sample_rate(),
                source.channels().into(),
            )),
            source,
            count: 0,
        }
    }
}

impl<S: Source> Iterator for Meter<S> {
    type Item = f32;

    fn next(&mut self) -> Option<f32> {
        let sample = self.source.next()?;
        let pcm = &self.waveform.pcm;
        pcm[self.count as usize % pcm.len()].store(sample.to_bits(), Ordering::Relaxed);
        self.count += 1;
        self.waveform.written.store(self.count, Ordering::Release);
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

    fn sine(rate: u32, hz: f64) -> impl Iterator<Item = f32> {
        (0..rate).map(move |i| (std::f64::consts::TAU * hz * i as f64 / rate as f64).sin() as f32)
    }

    #[test]
    fn stereo_energy_survives_opposite_polarity_and_preserves_samples() {
        let pcm: Vec<_> = sine(22_050, 81.0).flat_map(|s| [s, -s]).collect();
        let mut meter = Meter::new(SamplesBuffer::new(2, 22_050, pcm.clone()));
        assert!(meter.by_ref().eq(pcm));
        let (ticks, levels) = meter.waveform.snapshot(1.0);
        assert_eq!(ticks, 100);
        assert_eq!(levels.len(), BANDS);
        assert!(levels[3] > 240);
        assert!(levels[10..].iter().all(|&v| v == 0));
        assert!((21..=22).contains(&(levels[3] - meter.waveform.snapshot(0.5).1[3])));
        assert_eq!(meter.waveform.snapshot(0.0), (ticks, vec![0; BANDS]));
    }

    #[test]
    fn spectrum_follows_new_audio_after_wrap_and_clears_on_silence() {
        let rate = 48_000;
        let pcm: Vec<_> = sine(rate, 60.0)
            .chain(sine(rate, 13000.0))
            .chain(std::iter::repeat_n(0.0, rate as usize / 10))
            .collect();
        let mut meter = Meter::new(SamplesBuffer::new(1, rate, pcm));
        meter.by_ref().take(rate as usize).for_each(drop);
        let (_, low) = meter.waveform.snapshot(1.0);
        assert!(low[2] > 240 && low[54] == 0);
        meter.by_ref().take(rate as usize).for_each(drop);
        let (_, high) = meter.waveform.snapshot(1.0);
        assert!(high[2] == 0 && high[54] > 250);
        meter.by_ref().for_each(drop);
        assert_eq!(meter.waveform.snapshot(1.0), (210, vec![0; BANDS]));
    }
}
