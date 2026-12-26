//! 单声道 16 kHz 音频在本机转写，时间点沿用 Whisper 的原始位置。
use std::{ffi::c_void, path::Path, sync::Weak};
use whisper_rs::{
    FullParams, SamplingStrategy, WhisperContext, WhisperSysContext, WhisperSysState,
};
use xingxun_music::lyrics::{Line, Word};

const PER_TICK: usize = 160; // Whisper 时间戳的单位是 10 ms
const CANCELLED: &str = "已取消歌词识别";

// 长前奏会干扰语种检测，也容易把首句提前到零点。只在分离后用能量判断起声，
// 忽略零星残留的伴奏，保留 150 ms 余量，原曲回退仍然只跳过连续的数字静音。
fn transcription_input(samples: &[f32], separated: bool) -> (&[f32], i64) {
    let start = if separated {
        let power: Vec<_> = samples
            .chunks_exact(PER_TICK)
            .map(|frame| frame.iter().map(|s| s * s).sum::<f32>() / PER_TICK as f32)
            .collect();
        // 连续 40 ms 达到门限才算起声。限制门限上界，避免响亮副歌截掉轻声开头。
        let threshold = (power.iter().copied().fold(0., f32::max) * 1e-4).clamp(1e-8, 1e-6);
        power
            .windows(4)
            .position(|group| group.iter().all(|&p| p >= threshold))
            .unwrap_or(0)
    } else {
        let silent = samples.iter().position(|&x| x != 0.).unwrap_or(0) / PER_TICK;
        if silent >= 300 { silent } else { 0 }
    };
    let skip = start.saturating_sub(15);
    (&samples[skip * PER_TICK..], skip as i64)
}

struct Callbacks {
    token: Weak<()>,
    progress: Box<dyn Fn(i32) + Send + Sync>,
}

unsafe extern "C" fn abort(data: *mut c_void) -> bool {
    // SAFETY: recognize 在整个推理期间持有不可变且 Sync 的 Callbacks。
    let callbacks = unsafe { &*data.cast::<Callbacks>() };
    callbacks.token.strong_count() == 0
}

unsafe extern "C" fn report(
    _: *mut WhisperSysContext,
    _: *mut WhisperSysState,
    percent: i32,
    data: *mut c_void,
) {
    // SAFETY: 与 abort 共用同一个只读指针。不允许 panic 跨过 C 边界。
    let callbacks = unsafe { &*data.cast::<Callbacks>() };
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        (callbacks.progress)(percent.clamp(0, 99));
    }));
}

pub fn recognize(
    model: &Path,
    samples: &[f32],
    separated: bool,
    token: Weak<()>,
    progress: impl Fn(i32) + Send + Sync + 'static,
) -> Result<Vec<Line>, String> {
    if token.strong_count() == 0 {
        return Err(CANCELLED.into());
    }
    progress(0);
    if samples.len() < 10 * PER_TICK || !samples.iter().any(|x| x.abs() > 0.001) {
        progress(100);
        return Ok(vec![]);
    }
    let callbacks = Callbacks {
        token,
        progress: Box::new(progress),
    };
    whisper_rs::install_logging_hooks();
    let ctx = WhisperContext::new_with_params(model, Default::default())
        .map_err(|_| "无法加载歌词识别模型")?;
    if callbacks.token.strong_count() == 0 {
        return Err(CANCELLED.into());
    }
    let mut state = ctx.create_state().map_err(|_| "无法初始化歌词识别")?;
    let mut params = FullParams::new(SamplingStrategy::Greedy { best_of: 1 });
    params.set_language(None); // 自动检测原语种，保留原文
    params.set_no_context(true);
    params.set_print_progress(false);
    params.set_print_timestamps(false);
    params.set_suppress_nst(true);
    params.set_temperature_inc(0.);
    params.set_max_initial_ts(30.); // 歌曲可能有较长前奏
    params.set_token_timestamps(true);
    // whisper-rs 0.16 的闭包接口会泄漏回调及其捕获的消息通道。
    // SAFETY: full 是同步调用，params 只传入一次，callbacks 比 state 和 ctx 更晚释放。
    let data = std::ptr::from_ref(&callbacks).cast_mut().cast();
    unsafe {
        params.set_abort_callback(Some(abort));
        params.set_abort_callback_user_data(data);
        params.set_progress_callback(Some(report));
        params.set_progress_callback_user_data(data);
    }
    let (input, offset) = transcription_input(samples, separated);
    let result = state.full(params, input);
    if callbacks.token.strong_count() == 0 {
        return Err(CANCELLED.into());
    }
    result.map_err(|_| "未能完成歌词识别")?;

    let mut lines = Vec::new();
    // 行和字词均还原为原曲的绝对时间，与播放和独立节拍分析共用时间轴。
    let mut last_end = offset;
    let mut words = 0;
    let mut bytes = 0;
    for segment in state.as_iter() {
        let start = (offset + segment.start_timestamp()).max(last_end);
        let end = (offset + segment.end_timestamp()).min((samples.len() / PER_TICK) as i64);
        let Ok(text) = segment.to_str() else { continue };
        if start >= end || segment.no_speech_probability() > 0.8 || !is_lyric(text) {
            continue;
        }
        let tokens = (0..segment.n_tokens()).filter_map(|index| {
            let token = segment.get_token(index)?;
            let data = token.token_data();
            if data.id >= ctx.token_eot() {
                return None;
            }
            Some((
                token.to_bytes().ok()?.len(),
                offset + data.t0,
                offset + data.t1,
            ))
        });
        let timing = timed_words(text, start, end, tokens);
        words += timing.len();
        bytes += text.len();
        append_phrases(&mut lines, text, start as f64 / 100., timing);
        if lines.len() > 10_000 || words > 50_000 || bytes > xingxun_music::lyrics::MAX_BYTES {
            return Err("识别出的歌词过长".into());
        }
        last_end = end;
    }
    (callbacks.progress)(100);
    Ok(lines)
}

// Whisper 自带的按词断行依赖空格，中文长句需要在已拼好的字词间断行。
fn append_phrases(lines: &mut Vec<Line>, text: &str, start: f64, words: Vec<Word>) {
    let empty = |at| Line {
        time: Some(at),
        text: String::new(),
        words: vec![],
        beats: vec![],
    };
    let mut line = empty(start);
    if words.is_empty() {
        line.text = text.trim().into();
    }
    for mut word in words {
        let paused = line
            .words
            .last()
            .and_then(|w| w.end)
            .is_some_and(|end| word.start - end > 0.6);
        let phrase = line
            .text
            .ends_with(['。', '，', '！', '？', '.', ',', '!', '?', ';', '；']);
        let wrap = line.text.len() >= 48 && (!word.text.is_ascii() || word.text.starts_with(' '));
        if (paused || phrase || wrap)
            && word.text.chars().any(char::is_alphanumeric)
            && line.text.chars().any(char::is_alphanumeric)
        {
            lines.push(line);
            line = empty(word.start);
            word.text = word.text.trim_start().into();
        }
        line.text.push_str(&word.text);
        line.words.push(word);
    }
    lines.push(line);
}

fn is_lyric(text: &str) -> bool {
    let text = text.trim();
    text.chars().any(char::is_alphanumeric)
        && !((text.starts_with('[') && text.ends_with(']'))
            || (text.starts_with('(') && text.ends_with(')'))
            || (text.starts_with('（') && text.ends_with('）')))
        && !matches!(
            text.to_ascii_lowercase().as_str(),
            "music" | "instrumental" | "音乐" | "音樂" | "纯音乐" | "純音樂" | "伴奏"
        )
}

// Whisper 的分词可能截断汉字。按原句的字节数合并到完整的 UTF-8 边界，
// 不能对单个 token 做有损转换。时间无效时保留整行，供原有逐行估算使用。
fn timed_words(
    text: &str,
    start: i64,
    end: i64,
    tokens: impl Iterator<Item = (usize, i64, i64)>,
) -> Vec<Word> {
    let mut words = Vec::new();
    let (mut from, mut to) = (0, 0);
    let mut at = start;
    for (len, t0, t1) in tokens {
        if from == to {
            at = at.max(t0);
        }
        to += len;
        let Some(part) = text.get(from..to) else {
            continue;
        };
        let stop = t1.min(end);
        if stop <= at || part.trim().is_empty() {
            continue;
        }
        let part = if from == 0 { part.trim_start() } else { part };
        words.push(Word {
            text: part.to_owned(),
            start: at as f64 / 100.,
            end: Some(stop as f64 / 100.),
        });
        at = stop;
        from = to;
    }
    if to != text.len() {
        return vec![];
    }
    if let Some(last) = words.last_mut() {
        last.text.push_str(&text[from..]);
        last.text.truncate(last.text.trim_end().len());
    }
    words
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        env, fs,
        sync::{Arc, Mutex, mpsc},
    };

    #[test]
    fn skips_only_long_digital_silence_on_whole_tick_boundaries() {
        let mut samples = vec![0.; 3200 * PER_TICK + 31];
        samples[3200 * PER_TICK + 30] = 0.5;
        let (input, offset) = transcription_input(&samples, false);
        assert_eq!(offset, 3185);
        assert_eq!(input.len(), 15 * PER_TICK + 31);
        assert_eq!(input.last(), Some(&0.5));

        samples[299 * PER_TICK] = f32::MIN_POSITIVE;
        let (input, offset) = transcription_input(&samples, false);
        assert_eq!(offset, 0);
        assert_eq!(input.len(), samples.len());
    }

    #[test]
    fn trims_only_the_separated_intro_and_preserves_a_short_attack() {
        let mut samples = vec![0.00002; 250 * PER_TICK];
        samples[50 * PER_TICK..52 * PER_TICK].fill(0.03);
        assert_eq!(transcription_input(&samples, true).1, 0);
        samples[200 * PER_TICK..].fill(0.1);
        assert_eq!(transcription_input(&samples, false).1, 0);
        let (input, offset) = transcription_input(&samples, true);
        assert_eq!(offset, 185);
        assert_eq!(input[15 * PER_TICK], 0.1);
        samples[..10 * PER_TICK].fill(0.002);
        samples[220 * PER_TICK..].fill(0.9);
        assert_eq!(transcription_input(&samples, true).1, 0);
    }

    #[test]
    fn joins_split_utf8_and_preserves_word_gaps() {
        let tokens = [(3, 10, 16), (1, 16, 24), (4, 40, 62), (1, 62, 62)];
        let words = timed_words(" 测 abc!", 12, 60, tokens.into_iter());
        assert_eq!(words.len(), 2);
        assert_eq!(words[0].text, "测");
        assert_eq!((words[0].start, words[0].end), (0.12, Some(0.24)));
        assert_eq!(words[1].text, " abc!");
        assert_eq!((words[1].start, words[1].end), (0.40, Some(0.60)));
        assert!(timed_words("字", 0, 20, [(3, -1, -1)].into_iter()).is_empty());
        assert!(timed_words("字", 0, 20, [(2, 1, 3)].into_iter()).is_empty());
    }

    #[test]
    fn phrases_use_real_token_times_even_without_spaces() {
        let text = "甲乙，丙丁";
        let tokens = [
            (3, 0, 10),
            (3, 10, 20),
            (3, 20, 21),
            (3, 30, 45),
            (3, 120, 140),
        ];
        let words = timed_words(text, 0, 150, tokens.into_iter());
        let mut lines = vec![];
        append_phrases(&mut lines, text, 0., words);
        assert_eq!(lines.len(), 3);
        assert_eq!(lines[0].text, "甲乙，");
        assert_eq!(lines[1].time, Some(0.3));
        assert_eq!(lines[2].time, Some(1.2));
    }

    #[test]
    fn filters_music_cues_and_skips_silence_before_loading_model() {
        for cue in ["  ", "♪♫", " [Music]", "（伴奏）", "音樂"] {
            assert!(!is_lyric(cue));
        }
        assert!(is_lyric("测试词语"));
        let guard = Arc::new(());
        let token = Arc::downgrade(&guard);
        let model = Path::new("missing.bin");
        assert!(
            recognize(model, &[0.; 1600], false, token.clone(), |_| {})
                .unwrap()
                .is_empty()
        );
        drop(guard);
        assert_eq!(
            recognize(model, &[1.; 1600], false, token, |_| {}).unwrap_err(),
            CANCELLED
        );
    }

    #[test]
    #[ignore = "需指定本机 Whisper 模型和 16 kHz 单声道 s16le 语音样本"]
    fn local_speech() {
        let model = env::var_os("XINGXUN_WHISPER_MODEL").unwrap();
        let pcm = fs::read(env::var_os("XINGXUN_SPEECH_PCM").unwrap()).unwrap();
        let samples: Vec<_> = pcm
            .chunks_exact(2)
            .map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.)
            .collect();
        let guard = Arc::new(());
        let (tx, rx) = mpsc::channel();
        let lines = recognize(
            Path::new(&model),
            &samples,
            false,
            Arc::downgrade(&guard),
            move |p| {
                let _ = tx.send(p);
            },
        )
        .unwrap();
        let progress: Vec<_> = rx.try_iter().collect();
        assert_eq!(progress.first(), Some(&0));
        assert_eq!(progress.last(), Some(&100));
        assert!(progress.windows(2).all(|p| p[0] <= p[1]));
        assert!(!lines.is_empty());
        assert!(lines.windows(2).all(|pair| pair[0].time < pair[1].time));
        assert!(lines.iter().any(|line| !line.words.is_empty()));
        for line in lines {
            if !line.words.is_empty() {
                assert_eq!(
                    line.text,
                    line.words
                        .iter()
                        .map(|w| w.text.as_str())
                        .collect::<String>()
                );
            }
            eprintln!("{line:?}");
        }
        let mut delayed = vec![0.; 3200 * PER_TICK];
        delayed.extend_from_slice(&samples);
        let shifted = recognize(
            Path::new(&model),
            &delayed,
            false,
            Arc::downgrade(&guard),
            |_| {},
        )
        .unwrap();
        let bounds = 31.85..=delayed.len() as f64 / 16_000.;
        assert!(shifted.iter().any(|line| !line.words.is_empty()));
        for line in shifted {
            assert!(bounds.contains(&line.time.unwrap()));
            for word in line.words {
                assert!(bounds.contains(&word.start) && bounds.contains(&word.end.unwrap()));
            }
        }
        let token = Arc::downgrade(&guard);
        // 第一次 0 是启动通知，第二次是模型进入推理时的 C 回调。
        let keeper = Mutex::new(vec![guard.clone(), guard]);
        let cancelled = recognize(Path::new(&model), &samples, false, token, move |_| {
            keeper.lock().unwrap().pop();
        });
        assert_eq!(cancelled.unwrap_err(), CANCELLED);
    }
}
