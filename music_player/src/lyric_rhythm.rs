//! 普通 LRC 的本机节奏估算。只在行内寻找能量上升沿，伴奏也会产生上升沿，
//! 因此结果单独存为 beats，不能替代歌词文件提供的逐字时间。
use crate::lyrics::Line;
use rodio::{Decoder, Source};
use std::{fs::File, path::Path, time::Duration};

const HZ: usize = 50; // 每帧 20 ms
const MAX_SECONDS: usize = 600;
const MAX_SAMPLES: usize = 60_000_000;

pub fn estimate(path: &Path, lines: &mut [Line], cancelled: &dyn Fn() -> bool) {
    let eligible =
        |line: &Line| line.time.is_some() && line.words.is_empty() && line.beats.is_empty();
    if cancelled() || !lines.iter().any(eligible) {
        return;
    }
    let Some(levels) = envelope(path, cancelled) else {
        return;
    };
    let mut end = levels.len() as f64 / HZ as f64;
    for line in lines.iter_mut().rev() {
        if cancelled() {
            return;
        }
        let Some(start) = line.time else { continue };
        if start < end {
            if eligible(line) {
                let n = units(&line.text);
                if let Some(beats) = align(&levels, start, end, n) {
                    line.beats = beats;
                }
            }
            end = start;
        }
    }
}

// 双声道取中置成分，用两个低通滤波器之差削弱鼓的低频和镲的高频。
// 顺序解码一次，十分钟的包络仅占约 120 KiB。
fn envelope(path: &Path, cancelled: &dyn Fn() -> bool) -> Option<Vec<f32>> {
    let info = path.metadata().ok()?;
    if !info.is_file() || info.len() > 256 * 1024 * 1024 {
        return None;
    }
    let mut audio = Decoder::try_from(File::open(path).ok()?).ok()?;
    let rate = audio.sample_rate() as usize;
    let channels = audio.channels() as usize;
    if !(8_000..=96_000).contains(&rate) || !(1..=2).contains(&channels) {
        return None;
    }
    let limit = MAX_SECONDS.min(MAX_SAMPLES / (rate * channels));
    // 部分 MP3 没有可读的时长，仍可在下方的采样上限内分析。
    if audio
        .total_duration()
        .is_some_and(|duration| duration > Duration::from_secs(limit as u64))
    {
        return None;
    }
    let gain = |freq| 1.0 - f32::exp(-std::f32::consts::TAU * freq / rate as f32);
    let (a, b) = (gain(3000.), gain(300.));
    let (mut high, mut low) = (0.0, 0.0);
    let mut levels = Vec::new();
    for i in 0..=limit * HZ {
        if cancelled() {
            return None;
        }
        let frames = (i + 1) * rate / HZ - i * rate / HZ;
        let mut total = 0.0;
        for _ in 0..frames {
            let Some(mut sample) = audio.next() else {
                return Some(levels);
            };
            if channels == 2 {
                sample = (sample + audio.next()?) * 0.5;
            }
            high += a * (sample - high);
            low += b * (sample - low);
            total += (high - low) * (high - low);
        }
        if !total.is_finite() {
            return None;
        }
        levels.push((total / frames as f32).sqrt());
    }
    None
}

fn units(text: &str) -> usize {
    let mut last = 0;
    let mut n = 0;
    for c in text.chars() {
        let kind = if c.is_numeric() {
            1
        } else if !c.is_alphabetic() {
            0
        } else if matches!(c as u32, 0x3040..=0x30ff | 0x3400..=0x9fff | 0xac00..=0xd7af |
                0xf900..=0xfaff | 0xff66..=0xff9d | 0x20000..=0x323af)
        {
            3
        } else {
            2
        };
        if kind == 3 || (kind != 0 && kind != last) {
            n += 1;
        }
        last = kind;
    }
    n
}

fn align(levels: &[f32], start: f64, end: f64, n: usize) -> Option<Vec<f64>> {
    if !(2..=64).contains(&n) || end - start > 15. || start < 0.0 {
        return None;
    }
    let base = (start * HZ as f64).ceil() as usize;
    let row = levels.get(base..(end * HZ as f64).floor() as usize)?;
    let peak = row.iter().copied().fold(0., f32::max);
    if peak < 0.001 {
        return None;
    }
    let voiced = |v: &f32| *v > peak * 0.10;
    let first = row.iter().position(voiced)?;
    let last = row.iter().rposition(voiced)? + 1;
    let step = (last - first) as f32 / n as f32;
    if step < 5. {
        return None;
    }

    // 比较前后 40 ms 的能量。相邻上升沿只保留较强的一个。
    let mut edges: Vec<(usize, f32)> = Vec::new();
    for i in first + 4..last - 3 {
        let prev = (row[i - 2] + row[i - 1]) * 0.5;
        let next = (row[i] + row[i + 1]) * 0.5;
        let rise = (next - prev) / (next + peak * 0.25);
        if rise < 0.22 {
            continue;
        }
        if let Some(old) = edges.last_mut()
            && i - old.0 < 4
        {
            if old.1 < rise {
                *old = (i, rise);
            }
        } else {
            edges.push((i, rise));
        }
    }
    // 上升沿过少时交给界面做常规逐行估算。过多时对每个字只考虑邻近的强上升沿。
    if edges.len() * 3 < n - 1 {
        return None;
    }
    let seconds = |i: usize| (base + i) as f64 / HZ as f64;
    let mut beats = vec![seconds(first)];
    // 每个字都有清晰的起音时保留快慢变化，允许句中出现较长停顿。
    if edges.len() == n - 1 && edges.iter().all(|&(_, rise)| rise > 0.55) {
        beats.extend(edges.iter().map(|&(i, _)| seconds(i)));
        beats.push(seconds(last));
        return Some(beats);
    }
    let mut matched = 0;
    for k in 1..n {
        let target = first as f32 + step * k as f32;
        let mut at = target.round() as usize;
        let mut best = 0.;
        for &(i, rise) in &edges {
            let distance = (i as f32 - target).abs() / step;
            let score = rise - distance * 0.35;
            if distance < 0.45 && score > best {
                at = i;
                best = score;
            }
        }
        matched += usize::from(best > 0.);
        beats.push(seconds(at));
    }
    beats.push(seconds(last));
    (matched * 3 >= n - 1).then_some(beats)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lyrics;
    use std::{cell::Cell, io::Write};

    // 两秒钟的静音或不等间隔的短脉冲，不需要系统音频设备。
    fn fixture(silent: bool) -> tempfile::NamedTempFile {
        let mut wav = tempfile::NamedTempFile::new().unwrap();
        wav.write_all(b"RIFF\x24\x7d\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0\x40\x1f\0\0\x80\x3e\0\0\x02\0\x10\0data\0\x7d\0\0").unwrap();
        let mut buf = Vec::new();
        for i in 0..16000 {
            let on = matches!(i, 1600..3200 | 4480..6200 | 9920..12200);
            let sample = if on && !silent {
                if i % 8 < 4 { 8000i16 } else { -8000 }
            } else {
                0
            };
            buf.extend_from_slice(&sample.to_le_bytes());
        }
        wav.write_all(&buf).unwrap();
        wav
    }

    #[test]
    fn matches_attack_times_and_keeps_authored_timestamps() {
        let wav = fixture(false);
        let mut lines =
            lyrics::parse("[00:00.10]甲，乙丙！\n[00:01.75]<00:01.75>测<00:01.84>试<00:01.95>");
        estimate(wav.path(), &mut lines, &|| false);
        assert_eq!(lines[0].beats.len(), 4);
        for (&t, expected) in lines[0].beats.iter().zip([0.20, 0.56, 1.24, 1.54]) {
            assert!((t - expected).abs() < 0.03, "{t} vs {expected}");
        }
        assert!(lines[1].beats.is_empty());
        assert_eq!(lines[1].words[0].start, 1.75);
        assert_eq!(units("甲乙，测试 AM 123あ한"), 8);
    }

    #[test]
    fn distinct_attacks_survive_a_long_pause_within_the_line() {
        let mut levels = [0.; 100];
        levels[..10].fill(1.);
        levels[20..30].fill(1.);
        levels[80..].fill(1.);
        assert_eq!(align(&levels, 0., 2., 3).unwrap(), [0., 0.4, 1.6, 2.]);
    }

    #[test]
    fn cancellation_silence_and_unreliable_timing_leave_no_beats() {
        let mut lines = lyrics::parse("[00:00]甲乙丙");
        let calls = Cell::new(0);
        estimate(fixture(false).path(), &mut lines, &|| {
            calls.set(calls.get() + 1);
            calls.get() >= 7
        });
        assert_eq!(calls.get(), 7);
        assert!(lines[0].beats.is_empty());
        estimate(fixture(true).path(), &mut lines, &|| false);
        assert!(lines[0].beats.is_empty());
        assert!(align(&[1.; 100], 0., 2., 3).is_none());
        assert!(align(&[1.; 1000], 0., 20., 4).is_none());
    }
}
