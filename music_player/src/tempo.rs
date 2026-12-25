//! Beat This! 在本机从 16 kHz 单声道音频中提取全曲节拍，与歌词字词时间分开。
use beat_this::{BeatThis, Model, RtenRuntime, Runtime, Tensor};
use serde::{Deserialize, Serialize};
use std::{cell::Cell, collections::HashMap, path::Path};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Tempo {
    pub bpm: f64,
    /// 模型识别出的实际拍点（秒），保留前奏偏移、间奏与演奏速度变化。
    pub beats: Vec<f64>,
}

// Beat This! 在内部切分频谱窗口和 30 秒的预测块，在每块推理前检查切歌/取消，
// 不自行切割音频，以免分块边界丢失或重复节拍。
struct Cancellable<'a, M> {
    model: M,
    cancelled: &'a dyn Fn() -> bool,
    completed: &'a dyn Fn(),
}

impl<M: Model> Model for Cancellable<'_, M> {
    fn run(&mut self, inputs: &[(&str, &Tensor)]) -> anyhow::Result<HashMap<String, Tensor>> {
        anyhow::ensure!(!(self.cancelled)(), "已取消节奏识别");
        let result = self.model.run(inputs)?;
        (self.completed)();
        Ok(result)
    }
}

pub fn analyze(
    mel: &Path,
    model: &Path,
    samples: &[f32],
    cancelled: &dyn Fn() -> bool,
    progress: &dyn Fn(i32),
) -> Result<Option<Tempo>, String> {
    if cancelled() {
        return Err("已取消节奏识别".into());
    }
    progress(0);
    if samples.len() < 3 * 16_000 || samples.iter().all(|s| s.abs() < 0.0001) {
        progress(100);
        return Ok(None);
    }
    // 以两个模型各约 30 秒一个窗口来估算进度，最后的峰值提取完成再报 100%。
    let total = 2 * samples.len().div_ceil(30 * 16_000);
    let count = Cell::new(0);
    let completed = || {
        count.set(count.get() + 1);
        progress((count.get() * 100 / total).min(99) as i32);
    };
    let load = |path: &Path| {
        RtenRuntime
            .load_model(path)
            .map(|model| Cancellable {
                model,
                cancelled,
                completed: &completed,
            })
            .map_err(|_| "无法加载节奏识别模型")
    };
    let mut tracker = BeatThis::from_models(load(mel)?, load(model)?);
    let result = tracker.analyze_audio(samples, 16_000);
    if cancelled() {
        return Err("已取消节奏识别".into());
    }
    let analysis = result.map_err(|_| "节奏识别失败")?;
    progress(100);
    Ok(tempo(&analysis.beats, &analysis.beat_logits))
}

fn tempo(times: &[f32], logits: &[f32]) -> Option<Tempo> {
    if times.len() < 6 || times[0] < 0. {
        return None;
    }
    // 模型有时把两个主拍之间的细分音也标为拍点。只在快速交替、
    // 中间峰的置信度明显低于两侧时去掉它，避免将 BPM 算成两倍。
    let strength = |t: f32| {
        logits
            .get((t * 50.).round() as usize)
            .copied()
            .unwrap_or_default()
    };
    let mut beats = vec![f64::from(times[0])];
    for w in times.windows(3) {
        if w[2] - w[0] < 0.75 && strength(w[1]) + 1.5 < strength(w[0]).min(strength(w[2])) {
            continue;
        }
        beats.push(f64::from(w[1]));
    }
    beats.push(f64::from(*times.last()?));
    if beats.len() < 6 {
        return None;
    }
    let mut gaps: Vec<_> = beats.windows(2).map(|w| w[1] - w[0]).collect();
    if gaps.iter().any(|g| !g.is_finite() || *g <= 0.) {
        return None;
    }
    // 峰值以 20 毫秒为单位。对中位数附近的拍间距取平均，降低量化误差，
    // 排除偶尔的漏拍与休止符。没有稳定主速度时不显示 BPM。
    let n = gaps.len();
    let median = *gaps.select_nth_unstable_by(n / 2, f64::total_cmp).1;
    gaps.retain(|g| (g - median).abs() <= 0.15 * median);
    if gaps.len() * 2 <= n {
        return None;
    }
    let bpm = 60. * gaps.len() as f64 / gaps.iter().sum::<f64>();
    // 副歌和淡出段的细分峰可能与主拍等强。去掉过密的重复触发，
    // 同时保留实际拍点，不用全曲平均速度重新生成时间轴。
    let mut last = f64::NEG_INFINITY;
    beats.retain(|&beat| {
        if beat - last < median * 0.65 {
            return false;
        }
        last = beat;
        true
    });
    (beats.len() >= 6 && (30.0..=250.).contains(&bpm)).then_some(Tempo {
        bpm: (bpm * 10.).round() / 10.,
        beats,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_performed_timing_and_ignores_a_pause_for_bpm() {
        let times = [1.1, 1.7, 2.32, 2.94, 4.8, 5.42, 6.02];
        let tempo = tempo(&times, &[]).unwrap();
        assert_eq!(tempo.bpm, 98.);
        assert_eq!(tempo.beats, times.map(f64::from));
    }

    #[test]
    fn rejects_sparse_irregular_or_invalid_peaks() {
        assert!(tempo(&[], &[]).is_none());
        assert!(tempo(&[0., 1., 2.], &[]).is_none());
        assert!(tempo(&[0., 0.1, 0.3, 0.7, 1.5, 3.1], &[]).is_none());
        assert!(tempo(&[0., 0.1, 0.2, 1.2, 2.2, 3.2], &[]).is_none());
        assert!(tempo(&[0., 1., 2., 3., 4., 4.], &[]).is_none());
        assert!(tempo(&[0., 1., 2., 3., 4., f32::NAN], &[]).is_none());
    }

    #[test]
    fn ignores_weak_subdivisions_but_keeps_confident_fast_beats() {
        let times = (0..=12).map(|i| i as f32 * 0.3).collect::<Vec<_>>();
        let mut logits = vec![5.; 181];
        let fast = tempo(&times, &logits).unwrap();
        assert_eq!(fast.bpm, 200.);
        for index in (15..logits.len()).step_by(30) {
            logits[index] = 1.;
        }
        let main = tempo(&times, &logits).unwrap();
        assert_eq!(main.bpm, 100.);
        assert_eq!(main.beats.len(), 7);
    }

    #[test]
    fn skips_inference_for_silence_and_cancellation() {
        let path = Path::new("missing.onnx");
        let samples = vec![0.; 16_000 * 5];
        assert!(
            analyze(path, path, &samples, &|| false, &|_| {})
                .unwrap()
                .is_none()
        );
        assert_eq!(
            analyze(path, path, &samples, &|| true, &|_| {}).unwrap_err(),
            "已取消节奏识别"
        );
    }

    #[test]
    #[ignore = "需要 target/test-models 中的 Beat This! 模型，建议用 --release 运行"]
    fn recognizes_bundled_instrumentals() {
        use crate::analysis::Request;
        use std::sync::{
            Arc,
            atomic::{AtomicI32, Ordering},
        };
        let guard = Arc::new(());
        let request = Request {
            models: "target/test-models".into(),
            tempo: true,
            lyrics: false,
            download: false,
            token: Arc::downgrade(&guard),
        };
        for (name, bpm) in [("daybreak", 98.), ("nightfall", 82.)] {
            let file =
                std::fs::File::open(format!("../desktop_client/assets/music/{name}.mp3")).unwrap();
            let last = Arc::new(AtomicI32::new(0));
            let progress = Arc::clone(&last);
            let output = request
                .run(
                    file,
                    move |_, pct| {
                        if let Some(pct) = pct {
                            assert!(pct >= progress.swap(pct, Ordering::Relaxed));
                        }
                    },
                    |_| panic!("仅节奏时应直接返回结果"),
                )
                .unwrap();
            let result = output.tempo.expect(&output.notice);
            assert_eq!(last.load(Ordering::Relaxed), 100);
            eprintln!("{name}: {} BPM, {} beats", result.bpm, result.beats.len());
            assert!((result.bpm - bpm).abs() < 2., "{name} {result:?}");
            assert!(result.beats.windows(2).all(|w| w[1] - w[0] > 0.3));
        }
    }
}
