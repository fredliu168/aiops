//! Spleeter 2stems 的双声道频谱掩码。只重建供 Whisper 使用的 16 kHz 单声道人声。
//! 模型约定见 https://github.com/k2-fsa/sherpa-onnx/blob/master/scripts/spleeter/separate_onnx.py
use beat_this::{Model, RtenRuntime, Runtime, Tensor};
use realfft::{RealFftPlanner, num_complex::Complex32};
use rodio::{Decoder, Source, conversions::SampleRateConverter};
use std::{f32::consts::TAU, fs::File, io::Seek, path::PathBuf};

const RATE: usize = 44_100;
const ASR_RATE: usize = 16_000;
const FFT: usize = 4096;
const HOP: usize = 1024;
const BINS: usize = 1024;
const FRAMES: usize = 512;
const MARGIN: usize = 32;
const STEP: usize = (FRAMES - 2 * MARGIN) * HOP;
const BLOCK: usize = (FRAMES - 1) * HOP + FFT;
const CANCELLED: &str = "已取消人声分离";
const INVALID: &str = "人声分离模型输出无效";

fn predict(model: &mut impl Model, input: &Tensor) -> Result<Vec<f32>, String> {
    let output = model
        .run(&[("x", input)])
        .map_err(|_| "人声分离推理失败")?
        .remove("y")
        .ok_or(INVALID)?;
    if output.shape != input.shape || output.data.len() != input.data.len() {
        return Err(INVALID.into());
    }
    Ok(output.data)
}

fn vocal_gain(voice: f32, backing: f32) -> f32 {
    let v = voice * voice;
    (v + 5e-11) / (v + backing * backing + 1e-10)
}

fn hann() -> Vec<f32> {
    (0..FFT)
        .map(|i| 0.5 - 0.5 * (TAU * i as f32 / FFT as f32).cos())
        .collect()
}

// 对每帧单独加窗后叠加到全曲 16 kHz 的采样点。所有位置均从绝对时间计算，
// 首尾补零和相邻块的上下文不会导致歌词漂移。四倍重叠的周期 Hann 窗平方和为 1.5。
fn add_frame(out: &mut [f32], frame: &mut [f32], window: &[f32], start: i64) {
    for (x, w) in frame.iter_mut().zip(window) {
        *x *= w / (FFT as f32 * 1.5);
    }
    let index = |t: i64| (t.max(0) as u64 * ASR_RATE as u64).div_ceil(RATE as u64) as usize;
    let from = index(start);
    let to = index(start + FFT as i64).min(out.len());
    if from >= to {
        return;
    }
    let mut pos = from as i64 * RATE as i64 - start * ASR_RATE as i64;
    for sample in &mut out[from..to] {
        let i = pos as usize / ASR_RATE;
        let frac = (pos as usize % ASR_RATE) as f32 / ASR_RATE as f32;
        let next = frame.get(i + 1).copied().unwrap_or(0.);
        *sample += frame[i] + frac * (next - frame[i]);
        pos += RATE as i64;
    }
}

pub fn separate(
    mut audio: File,
    paths: &[PathBuf; 2],
    length: usize,
    cancelled: &dyn Fn() -> bool,
    progress: &dyn Fn(i32),
) -> Result<Vec<f32>, String> {
    if cancelled() {
        return Err(CANCELLED.into());
    }
    audio.rewind().map_err(|_| "无法重新读取音频")?;
    let source = Decoder::try_from(audio).map_err(|_| "无法解码人声分离音频")?;
    let channels = source.channels();
    let rate = source.sample_rate();
    if !(1..=8).contains(&channels) || !(8_000..=192_000).contains(&rate) {
        return Err("不支持此音频的声道数或采样率".into());
    }
    let mut stream = SampleRateConverter::new(source, rate, RATE as u32, channels);
    let load = |path: &PathBuf| {
        RtenRuntime
            .load_model(path)
            .map_err(|_| "无法加载人声分离模型")
    };
    let mut voice = load(&paths[0])?;
    let mut backing = load(&paths[1])?;

    let mut planner = RealFftPlanner::<f32>::new();
    let forward = planner.plan_fft_forward(FFT);
    let inverse = planner.plan_fft_inverse(FFT);
    let window = hann();
    let mut frame = forward.make_input_vec();
    let mut spectrum = forward.make_output_vec();
    let mut scratch =
        vec![Complex32::default(); forward.get_scratch_len().max(inverse.get_scratch_len())];
    let mut input = Tensor {
        shape: vec![2, 1, FRAMES, BINS],
        data: vec![0.; 2 * FRAMES * BINS],
    };
    let mut complex = vec![Complex32::default(); input.data.len()];
    let mut block = vec![[0.; 2]; BLOCK];
    let mut out = vec![0.; length];
    let frames = (length as u64 * RATE as u64).div_ceil(ASR_RATE as u64) as usize;
    let mut filled = MARGIN * HOP;
    let mut read = 0;
    for offset in (0..frames).step_by(STEP) {
        // 保留前后约 0.74 秒上下文。每次只缓存一个双声道窗口。
        for (i, pair) in block[filled..].iter_mut().enumerate() {
            if i.is_multiple_of(4096) && cancelled() {
                return Err(CANCELLED.into());
            }
            let Some(first) = stream.next() else {
                *pair = [0.; 2];
                continue;
            };
            read += 1;
            *pair = match channels {
                1 => [first; 2],
                2 => [first, stream.next().unwrap_or(first)],
                // 多声道保留中置人声，避免仅读取左右前置声道。
                _ => {
                    [(first + stream.by_ref().take(channels as usize - 1).sum::<f32>())
                        / channels as f32; 2]
                }
            };
        }
        for channel in 0..2 {
            for t in 0..FRAMES {
                let samples = &block[t * HOP..][..FFT];
                for ((x, pair), w) in frame.iter_mut().zip(samples).zip(&window) {
                    *x = pair[channel] * w;
                }
                forward
                    .process_with_scratch(&mut frame, &mut spectrum, &mut scratch)
                    .map_err(|_| "无法计算音频频谱")?;
                let base = (channel * FRAMES + t) * BINS;
                complex[base..base + BINS].copy_from_slice(&spectrum[..BINS]);
                for (dst, z) in input.data[base..base + BINS].iter_mut().zip(&spectrum) {
                    *dst = z.norm();
                }
            }
        }
        if cancelled() {
            return Err(CANCELLED.into());
        }
        let v = predict(&mut voice, &input)?;
        if cancelled() {
            return Err(CANCELLED.into());
        }
        let a = predict(&mut backing, &input)?;
        // 只合成中心帧，每帧恰好处理一次。首块额外补齐覆盖零点的三帧。
        let first = if offset == 0 {
            MARGIN - (FFT / HOP - 1)
        } else {
            MARGIN
        };
        for t in first..FRAMES - MARGIN {
            let start = offset as i64 + (t as i64 - MARGIN as i64) * HOP as i64;
            if start >= frames as i64 {
                break;
            }
            spectrum.fill(Complex32::default());
            // 以原相位复原后再降混。滤去超过目标 Nyquist 频率的频段。
            for (k, z) in spectrum
                .iter_mut()
                .take(FFT * ASR_RATE / (2 * RATE))
                .enumerate()
            {
                let l = t * BINS + k;
                let r = l + FRAMES * BINS;
                *z = (complex[l] * vocal_gain(v[l], a[l]) + complex[r] * vocal_gain(v[r], a[r]))
                    * 0.5;
            }
            inverse
                .process_with_scratch(&mut spectrum, &mut frame, &mut scratch)
                .map_err(|_| "无法还原人声波形")?;
            add_frame(&mut out, &mut frame, &window, start);
        }
        block.copy_within(STEP.., 0);
        filled = BLOCK - STEP;
        progress(((offset + STEP).min(frames) * 100 / frames) as i32);
    }
    // 不同重采样率下尾部可能相差几个采样点。提前中断的解码不能拿来转写。
    if read + HOP < frames || out.iter().any(|s| !s.is_finite()) {
        return Err(INVALID.into());
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn soft_mask_is_finite_and_rejects_accompaniment() {
        assert_eq!(vocal_gain(0., 0.), 0.5);
        assert!(vocal_gain(0., 0.1) < 1e-5);
        assert!(vocal_gain(0.1, 0.) > 0.999);
        assert!((vocal_gain(2., 1.) - 0.8).abs() < 1e-6);
    }

    #[test]
    fn overlap_add_keeps_the_clock_at_the_start_block_boundary_and_tail() {
        let window = hann();
        let mut out = vec![0.; (STEP + 2 * HOP) * ASR_RATE / RATE];
        // 模拟掩码全通时，逆 FFT 的结果为原输入乘分析窗和 FFT 长度。
        let signal = |i: i64| (i as f32 / RATE as f32 - 5.) * 0.1;
        for start in (-(3 * HOP as i64)..(STEP + 2 * HOP) as i64).step_by(HOP) {
            let mut frame: Vec<_> = window
                .iter()
                .enumerate()
                .map(|(k, w)| signal(start + k as i64) * w * FFT as f32)
                .collect();
            add_frame(&mut out, &mut frame, &window, start);
        }
        for (i, &v) in out.iter().enumerate() {
            let expected = (i as f32 / ASR_RATE as f32 - 5.) * 0.1;
            assert!((v - expected).abs() < 1e-6, "sample {i}");
        }
    }

    #[test]
    fn cancellation_precedes_decoding_and_model_loading() {
        let audio = tempfile::tempfile().unwrap();
        let absent = [PathBuf::new(), PathBuf::new()];
        assert_eq!(
            separate(audio, &absent, ASR_RATE, &|| true, &|_| panic!()).unwrap_err(),
            CANCELLED
        );
    }
}
