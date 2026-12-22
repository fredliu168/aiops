//! Short, independently decodable video segments, scoped to a download token.
//! FFmpeg only sees a seekable file descriptor and never a client-provided URL.
use crate::{MAX_TOTAL, Shared, validate_path};
use axum::{
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
use cap_std::fs::{Dir, File};
use nix::{
    fcntl::{OFlag, openat},
    sys::stat::Mode,
};
use std::os::fd::{AsFd, OwnedFd};
use std::{
    collections::HashMap,
    env, io,
    path::Path,
    process::Stdio,
    time::{Duration, Instant},
};
use tokio::{
    io::AsyncReadExt,
    process::Command,
    sync::{Mutex, Semaphore},
    time::timeout,
};

const SEGMENT_SECS: u32 = 4;
const MAX_SEGMENTS: u32 = 7 * 24 * 3600 / SEGMENT_SECS;
const MAX_BYTES: usize = 12 * 1024 * 1024;
static SLOTS: Semaphore = Semaphore::const_new(2);
/// ffprobe runs are cheap but may block on a slow disk; keep them separate from
/// the transcode slots so a segment that is already encoding can still probe.
static PROBE_SLOTS: Semaphore = Semaphore::const_new(2);
/// path -> (file version, source audio channels, HDR kind)
type ProbeCache = HashMap<String, (String, Option<u32>, Hdr)>;
static PROBE_CACHE: Mutex<Option<ProbeCache>> = Mutex::const_new(None);

fn ffmpeg() -> Command {
    let mut cmd = Command::new("ffmpeg");
    cmd.env_clear()
        .env("PATH", env::var_os("PATH").unwrap_or_default())
        .kill_on_drop(true)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .args(["-hide_banner", "-nostdin", "-loglevel", "error"]);
    cmd
}

fn has_extension(path: &Path, extensions: &[&str]) -> bool {
    path.extension()
        .and_then(|s| s.to_str())
        .is_some_and(|ext| extensions.iter().any(|item| ext.eq_ignore_ascii_case(item)))
}

const VIDEO_TYPES: &[&str] = &["mp4", "mov", "m4v", "mkv"];
const AUDIO_TYPES: &[&str] = &["mp3", "wav", "flac", "aac", "m4a", "aiff", "ogg"];

pub(super) fn is_mkv(path: &Path) -> bool {
    has_extension(path, &["mkv"])
}

pub(super) fn is_video(path: &Path) -> bool {
    has_extension(path, VIDEO_TYPES)
}

pub(super) fn is_media(path: &Path) -> bool {
    is_video(path) || has_extension(path, AUDIO_TYPES)
}

// Streaming is bounded per chunk or segment, independent of source length.
// Keep this list in sync with mediaTypes in desktop_client/lib/media_stream.dart.
pub(super) fn size_allowed(path: &Path, total: u64, stream: bool) -> bool {
    total <= MAX_TOTAL || (stream && is_media(path))
}

pub(super) async fn available(path: &str) -> bool {
    if !has_extension(Path::new(path), VIDEO_TYPES) {
        return false;
    }
    // A slow probe during a cold start must not disable transcoding for the
    // rest of the process lifetime. Successful probes stay cached; failures
    // are retried after a short cooldown.
    static CHECK: Mutex<Option<(bool, Instant)>> = Mutex::const_new(None);
    let mut check = CHECK.lock().await;
    if let Some((enabled, checked)) = *check {
        if enabled || checked.elapsed() < Duration::from_secs(5) {
            return enabled;
        }
    }
    let enabled = match timeout(Duration::from_secs(5), ffmpeg().arg("-encoders").output()).await {
        Ok(Ok(out)) if out.status.success() => has_encoders(&String::from_utf8_lossy(&out.stdout)),
        _ => false,
    };
    *check = Some((enabled, Instant::now()));
    enabled
}

fn has_encoders(output: &str) -> bool {
    ["libx264", "aac"].iter().all(|name| {
        output
            .lines()
            .any(|line| line.split_whitespace().nth(1) == Some(name))
    })
}

/// True when FFmpeg was built with both filters needed for HDR -> SDR tone mapping.
fn has_filters(output: &str) -> bool {
    ["zscale", "tonemap"].iter().all(|name| {
        output
            .lines()
            .any(|line| line.split_whitespace().nth(1) == Some(*name))
    })
}

/// Check for zscale + tonemap once. A missing filter stays missing for the
/// process lifetime; a failed probe (e.g. a busy machine) is retried shortly.
async fn filters_available() -> bool {
    static CHECK: Mutex<Option<(bool, Instant)>> = Mutex::const_new(None);
    let mut check = CHECK.lock().await;
    if let Some((enabled, checked)) = *check {
        if enabled || checked.elapsed() < Duration::from_secs(5) {
            return enabled;
        }
    }
    let enabled = match timeout(Duration::from_secs(5), ffmpeg().arg("-filters").output()).await {
        Ok(Ok(out)) if out.status.success() => has_filters(&String::from_utf8_lossy(&out.stdout)),
        _ => false,
    };
    *check = Some((enabled, Instant::now()));
    enabled
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Hdr {
    Sdr,
    Hdr10,
    Hdr10Plus,
    Hlg,
    DolbyVision,
}

impl Hdr {
    fn label(self) -> &'static str {
        match self {
            Hdr::Sdr => "sdr",
            Hdr::Hdr10 => "hdr10",
            Hdr::Hdr10Plus => "hdr10+",
            Hdr::Hlg => "hlg",
            Hdr::DolbyVision => "dolby-vision",
        }
    }

    fn needs_tonemap(self) -> bool {
        !matches!(self, Hdr::Sdr)
    }
}

struct Segment {
    start: u32,
    height: u32,
    max_kbps: u32,
}

impl Segment {
    fn parse(headers: &HeaderMap) -> Option<Self> {
        let number = |name: &str| {
            let mut values = headers.get_all(name).iter();
            let text = values.next()?.to_str().ok()?;
            if values.next().is_some() || !text.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            text.parse::<u32>().ok()
        };
        let index = number("x-video-segment")?;
        if index >= MAX_SEGMENTS {
            return None;
        }
        let height = number("x-video-height")?;
        let max_kbps = match height {
            240 => 400,
            360 => 750,
            480 => 1200,
            720 => 2400,
            1080 => 4500,
            1440 => 8000,
            _ => return None,
        };
        Some(Self {
            start: index * SEGMENT_SECS,
            height,
            max_kbps,
        })
    }
}

pub(super) fn open(root: &Dir, path: &Path, stream: bool) -> io::Result<File> {
    validate_path(path)?;
    // As for thumbnails, walk component by component and never follow links.
    let mut opened: Option<OwnedFd> = None;
    let mut parts = path.components().peekable();
    while let Some(part) = parts.next() {
        let parent = opened.as_ref().map_or(root.as_fd(), AsFd::as_fd);
        let mut flags = OFlag::O_RDONLY | OFlag::O_NOFOLLOW | OFlag::O_CLOEXEC | OFlag::O_NONBLOCK;
        if parts.peek().is_some() {
            flags |= OFlag::O_DIRECTORY;
        }
        opened = Some(openat(parent, part.as_os_str(), flags, Mode::empty())?);
    }
    let fd = opened.ok_or_else(|| io::Error::other("需要普通文件"))?;
    let file = File::from_std(fd.into());
    let meta = file.metadata()?;
    if !meta.is_file() || !size_allowed(path, meta.len(), stream) {
        return Err(io::Error::other("视频文件无效或过大"));
    }
    Ok(file)
}

#[derive(Debug, Default, PartialEq, Eq)]
struct AudioInfo {
    codec: Option<String>,
    channels: Option<u32>,
    layout: Option<String>,
    bitrate: Option<u64>,
}

#[derive(Debug, PartialEq, Eq)]
struct MediaInfo {
    duration_ms: u64,
    width: u64,
    height: u64,
    video_codec: Option<String>,
    video_bitrate: Option<u64>,
    pix_fmt: Option<String>,
    bit_depth: Option<u32>,
    primaries: Option<String>,
    transfer: Option<String>,
    hdr: Hdr,
    dovi_profile: Option<u32>,
    audio_tracks: u32,
    audio: Option<AudioInfo>,
}

fn positive(value: &serde_json::Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str().and_then(|s| s.trim().parse::<u64>().ok()))
        .filter(|n| *n > 0)
}

/// Header values are limited to printable ASCII; anything else is dropped so an
/// unusual container tag can never make `HeaderValue::from_str` panic or fail.
fn header_text(value: Option<&str>, max: usize) -> Option<String> {
    let text: String = value?
        .chars()
        .filter(|c| c.is_ascii_graphic() || *c == ' ')
        .take(max)
        .collect();
    let text = text.trim();
    (!text.is_empty()).then(|| text.to_owned())
}

fn side_data(stream: &serde_json::Value) -> impl Iterator<Item = &serde_json::Value> {
    stream
        .get("side_data_list")
        .and_then(serde_json::Value::as_array)
        .into_iter()
        .flatten()
}

fn small_number(value: &serde_json::Value) -> Option<u32> {
    let n = value
        .as_u64()
        .or_else(|| value.as_str().and_then(|s| s.trim().parse::<u64>().ok()))?;
    u32::try_from(n).ok()
}

/// Returns `Some(profile)` when the video stream carries Dolby Vision metadata.
/// The profile itself is optional: some muxers only set the `dvh1` sample entry.
fn dolby_vision_profile(video: &serde_json::Value) -> Option<Option<u32>> {
    for item in side_data(video) {
        let kind = item["side_data_type"]
            .as_str()
            .unwrap_or("")
            .to_ascii_lowercase();
        let profile = item.get("dv_profile").and_then(small_number);
        if profile.is_some() || kind.contains("dovi") || kind.contains("dolby vision") {
            return Some(profile);
        }
    }
    let tag = video["codec_tag_string"]
        .as_str()
        .unwrap_or("")
        .to_ascii_lowercase();
    if matches!(tag.as_str(), "dvh1" | "dvhe" | "dav1") {
        return Some(None);
    }
    let tagged = video
        .get("tags")
        .and_then(serde_json::Value::as_object)
        .is_some_and(|tags| {
            tags.keys()
                .any(|key| key.to_ascii_lowercase().contains("dovi"))
        });
    tagged.then_some(None)
}

fn has_hdr10plus(video: &serde_json::Value) -> bool {
    side_data(video).any(|item| {
        let kind = item["side_data_type"]
            .as_str()
            .unwrap_or("")
            .to_ascii_lowercase();
        kind.contains("hdr10+") || kind.contains("2094-40") || kind.contains("hdr10plus")
    })
}

/// Classify the dynamic range from ffprobe stream metadata. Dolby Vision wins
/// over HDR10+, which wins over plain PQ/HDR10; HLG is recognised by transfer.
fn classify_hdr(video: &serde_json::Value) -> (Hdr, Option<u32>) {
    if let Some(profile) = dolby_vision_profile(video) {
        return (Hdr::DolbyVision, profile);
    }
    let transfer = video["color_transfer"]
        .as_str()
        .unwrap_or("")
        .to_ascii_lowercase();
    let primaries = video["color_primaries"]
        .as_str()
        .unwrap_or("")
        .to_ascii_lowercase();
    let hdr = if has_hdr10plus(video) {
        Hdr::Hdr10Plus
    } else if transfer == "smpte2084" && primaries == "bt2020" {
        Hdr::Hdr10
    } else if transfer == "arib-std-b67" {
        Hdr::Hlg
    } else {
        Hdr::Sdr
    };
    (hdr, None)
}

/// Best-effort bit depth from the pixel format when ffprobe doesn't report
/// `bits_per_raw_sample` explicitly (common for HEVC and AV1).
fn pix_fmt_depth(pix_fmt: &str) -> Option<u32> {
    let lower = pix_fmt.trim().to_ascii_lowercase();
    let core = lower
        .strip_suffix("le")
        .or_else(|| lower.strip_suffix("be"))
        .unwrap_or(&lower);
    let digits: String = core
        .chars()
        .rev()
        .take_while(|c| c.is_ascii_digit())
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect();
    let depth = if digits.is_empty() {
        None
    } else {
        digits.parse::<u32>().ok()
    };
    if core.starts_with("nv") {
        return Some(if depth == Some(20) { 10 } else { 8 });
    }
    if core.starts_with("rgb") || core.starts_with("bgr") {
        return match depth {
            Some(24) | None => Some(8),
            Some(30) => Some(10),
            Some(36) => Some(12),
            Some(48) | Some(64) => Some(16),
            _ => None,
        };
    }
    if core.starts_with("p0") || core.starts_with("p2") || core.starts_with("p4") {
        return match depth {
            Some(10) => Some(10),
            Some(16) => Some(16),
            _ => None,
        };
    }
    if [
        "yuv", "yuva", "yuvj", "gray", "gbr", "ya", "uyvy", "yuyv", "pal8",
    ]
    .iter()
    .any(|prefix| core.starts_with(prefix))
    {
        return match depth {
            Some(9..=16) => depth,
            None => Some(8),
            _ => None,
        };
    }
    None
}

/// Parse the ffprobe JSON into the media facts used by the probe headers.
/// Rejects the same out-of-range durations and resolutions as the old probe.
fn parse_media(info: &serde_json::Value) -> Option<MediaInfo> {
    let seconds: f64 = info["format"]["duration"].as_str()?.parse().ok()?;
    if !seconds.is_finite() {
        return None;
    }
    let duration = (seconds * 1000.0).round() as u64;
    let streams = info["streams"].as_array()?;
    let video = streams
        .iter()
        .find(|s| {
            s["codec_type"] == "video" && s["disposition"]["attached_pic"].as_u64() != Some(1)
        })
        .or_else(|| streams.iter().find(|s| s["codec_type"] == "video"))?;
    let width = video["width"].as_u64()?;
    let height = video["height"].as_u64()?;
    if duration == 0
        || duration > u64::from(MAX_SEGMENTS * SEGMENT_SECS) * 1000
        || width == 0
        || height == 0
        || width.checked_mul(height)? > 33_554_432
    {
        return None;
    }
    let (hdr, dovi_profile) = classify_hdr(video);
    let pix_fmt = header_text(video["pix_fmt"].as_str(), 64);
    let raw_depth = video["bits_per_raw_sample"]
        .as_u64()
        .or_else(|| {
            video["bits_per_raw_sample"]
                .as_str()
                .and_then(|v| v.trim().parse::<u64>().ok())
        })
        .and_then(|n| u32::try_from(n).ok())
        .filter(|n| (1..=16).contains(n));
    let sample_depth = video["bits_per_sample"]
        .as_u64()
        .or_else(|| {
            video["bits_per_sample"]
                .as_str()
                .and_then(|v| v.trim().parse::<u64>().ok())
        })
        .and_then(|n| u32::try_from(n).ok())
        .filter(|n| (1..=16).contains(n));
    let bit_depth = raw_depth
        .or_else(|| pix_fmt.as_deref().and_then(pix_fmt_depth))
        .or(sample_depth);
    let audio_streams: Vec<&serde_json::Value> = streams
        .iter()
        .filter(|s| s["codec_type"] == "audio")
        .collect();
    let audio = audio_streams.first().map(|stream| AudioInfo {
        codec: header_text(stream["codec_name"].as_str(), 64),
        channels: stream["channels"]
            .as_u64()
            .and_then(|v| u32::try_from(v).ok())
            .filter(|v| (1..=64).contains(v)),
        layout: header_text(stream["channel_layout"].as_str(), 64),
        bitrate: positive(&stream["bit_rate"]),
    });
    Some(MediaInfo {
        duration_ms: duration,
        width,
        height,
        video_codec: header_text(video["codec_name"].as_str(), 64),
        video_bitrate: positive(&video["bit_rate"])
            .or_else(|| positive(&info["format"]["bit_rate"])),
        pix_fmt,
        bit_depth,
        primaries: header_text(video["color_primaries"].as_str(), 32),
        transfer: header_text(video["color_transfer"].as_str(), 32),
        hdr,
        dovi_profile,
        audio_tracks: u32::try_from(audio_streams.len()).unwrap_or(u32::MAX),
        audio,
    })
}

fn metadata_headers(media: &MediaInfo, tonemap: bool) -> HeaderMap {
    let mut headers = HeaderMap::new();
    let mut put = |name: &'static str, value: String| {
        if let Ok(value) = axum::http::HeaderValue::from_str(&value) {
            headers.insert(name, value);
        }
    };
    put("x-video-duration-ms", media.duration_ms.to_string());
    put("x-video-width", media.width.to_string());
    put("x-video-height", media.height.to_string());
    if let Some(value) = &media.video_codec {
        put("x-video-codec", value.clone());
    }
    if let Some(value) = media.video_bitrate {
        put("x-video-bitrate", value.to_string());
    }
    if let Some(value) = &media.pix_fmt {
        put("x-video-pix-fmt", value.clone());
    }
    if let Some(value) = media.bit_depth {
        put("x-video-bit-depth", value.to_string());
    }
    if let Some(value) = &media.primaries {
        put("x-video-color-primaries", value.clone());
    }
    if let Some(value) = &media.transfer {
        put("x-video-color-transfer", value.clone());
    }
    put("x-video-hdr", media.hdr.label().to_string());
    if let Some(value) = media.dovi_profile {
        put("x-video-dovi-profile", value.to_string());
    }
    if let Some(audio) = &media.audio {
        if let Some(value) = &audio.codec {
            put("x-audio-codec", value.clone());
        }
        if let Some(value) = audio.channels {
            put("x-audio-channels", value.to_string());
        }
        if let Some(value) = &audio.layout {
            put("x-audio-layout", value.clone());
        }
        if let Some(value) = audio.bitrate {
            put("x-audio-bitrate", value.to_string());
        }
    }
    put("x-audio-track-count", media.audio_tracks.to_string());
    if tonemap {
        put("x-video-tonemap", "1".to_string());
    }
    headers
}

async fn probe_media(file: File, mkv: bool) -> Option<MediaInfo> {
    let _slot = timeout(Duration::from_secs(5), PROBE_SLOTS.acquire())
        .await
        .ok()?
        .ok()?;
    let mut cmd = Command::new("ffprobe");
    cmd.env_clear()
        .env("PATH", env::var_os("PATH").unwrap_or_default())
        .kill_on_drop(true)
        .stdin(file.into_std())
        .stderr(Stdio::null())
        .args([
            "-v",
            "error",
            "-max_alloc",
            "134217728",
            "-max_pixels",
            "33554432",
        ])
        .args([
            "-protocol_whitelist",
            "file",
            "-f",
            if mkv { "matroska" } else { "mov" },
        ])
        .args(["-show_streams", "-show_format", "-of", "json", "/dev/stdin"]);
    let output = timeout(Duration::from_secs(8), cmd.output())
        .await
        .ok()?
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let info: serde_json::Value = serde_json::from_slice(&output.stdout).ok()?;
    parse_media(&info)
}

// Supply the metadata needed for a local VOD playlist without exposing a path to ffprobe.
// `transcode` is true only when the caller will actually serve HLS segments, so
// `x-video-tonemap` is not advertised for native direct-play probes.
pub(super) async fn video_metadata(file: File, mkv: bool, transcode: bool) -> Option<HeaderMap> {
    let media = probe_media(file, mkv).await?;
    let tonemap = transcode && media.hdr.needs_tonemap() && filters_available().await;
    Some(metadata_headers(&media, tonemap))
}

/// AAC channels and bitrate for a source track. Mono stays mono, stereo stays
/// stereo, and anything above stereo is encoded as 5.1 AAC-LC at 32 kHz.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct AudioProfile {
    channels: u32,
    kbps: u32,
}

impl AudioProfile {
    fn for_source(channels: Option<u32>) -> Self {
        match channels.unwrap_or(2) {
            1 => Self {
                channels: 1,
                kbps: 64,
            },
            2 => Self {
                channels: 2,
                kbps: 96,
            },
            _ => Self {
                channels: 6,
                kbps: 320,
            },
        }
    }
}

/// Explicit BT.2020/PQ (or HLG) -> linear -> BT.709 tone mapping. The input
/// parameters are set explicitly because some MKV/MP4 streams carry no colour
/// metadata for zscale to infer from.
fn tonemap_chain(hdr: Hdr) -> Option<&'static str> {
    match hdr {
        Hdr::Sdr => None,
        Hdr::Hdr10 | Hdr::Hdr10Plus | Hdr::DolbyVision => Some(
            "zscale=tin=smpte2084:min=bt2020nc:pin=bt2020:rin=tv:t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p",
        ),
        Hdr::Hlg => Some(
            "zscale=tin=arib-std-b67:min=bt2020nc:pin=bt2020:rin=tv:t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p",
        ),
    }
}

/// Build the `-vf` argument. Without both zscale and tonemap filters, HDR
/// sources fall through to the existing SDR scale/format pipeline.
fn video_filters(scale: &str, hdr: Hdr, tonemap_available: bool) -> String {
    match tonemap_chain(hdr).filter(|_| tonemap_available) {
        Some(chain) => format!("{chain},{scale}"),
        None => scale.to_owned(),
    }
}

async fn encode(
    file: &File,
    spec: Segment,
    mkv: bool,
    audio: AudioProfile,
    hdr: Hdr,
    tonemap: bool,
) -> io::Result<Vec<u8>> {
    let start = spec.start.to_string();
    let short = spec.height;
    let scale = format!(
        "scale=w='min(iw,if(gte(iw,ih),4096,{short}))':h='min(ih,if(gte(iw,ih),{short},4096))':force_original_aspect_ratio=decrease:force_divisible_by=2,format=yuv420p"
    );
    let filters = video_filters(&scale, hdr, tonemap);
    // Restrict the demuxer and disable external QuickTime track references.
    // 32000 Hz gives exactly 125 AAC frames per segment. Drop the encoder's
    // negative-time priming packet to align adjacent segments at 4s boundaries.
    let mut cmd = ffmpeg();
    cmd.stdin(file.try_clone()?.into_std())
        .stdout(Stdio::piped())
        .args(["-max_alloc", "134217728", "-max_pixels", "33554432"])
        .args(["-filter_threads", "2", "-protocol_whitelist", "file"]);
    if mkv {
        cmd.args(["-f", "matroska"]);
    } else {
        cmd.args(["-f", "mov", "-enable_drefs", "0", "-use_absolute_path", "0"]);
    }
    let mut child = cmd
        .args(["-ss", &start, "-threads", "2", "-i", "/dev/stdin"])
        .args(["-t", &SEGMENT_SECS.to_string()])
        .args(["-map", "0:V:0", "-map", "0:a:0?"])
        .args(["-map_metadata", "-1", "-map_chapters", "-1"])
        .args(["-vf", &filters, "-r", "30", "-c:v", "libx264"])
        .args(["-preset", "veryfast", "-tune", "zerolatency"])
        .args(["-threads:v", "2", "-crf", "24", "-g", "60"])
        .args(["-maxrate", &format!("{}k", spec.max_kbps)])
        .args(["-bufsize", &format!("{}k", 2 * spec.max_kbps)])
        .args(["-c:a", "aac", "-ac", &audio.channels.to_string()])
        .args(["-ar", "32000", "-b:a", &format!("{}k", audio.kbps)])
        .args(["-af", "aresample=32000:async=1:first_pts=0"])
        .args(["-bsf:a", "noise=drop='lt(pts,0)'"])
        .args([
            "-muxdelay",
            "0",
            "-muxpreload",
            "0",
            "-output_ts_offset",
            &start,
        ])
        .args(["-mpegts_flags", "+initial_discontinuity"])
        .args(["-f", "mpegts", "pipe:1"])
        .spawn()?;
    let mut data = Vec::new();
    child
        .stdout
        .take()
        .unwrap()
        .take((MAX_BYTES + 1) as u64)
        .read_to_end(&mut data)
        .await?;
    if data.len() > MAX_BYTES || data.is_empty() || !child.wait().await?.success() {
        return Err(io::Error::other("视频转码失败"));
    }
    Ok(data)
}

pub(super) async fn segment(
    app: Shared,
    path: String,
    stream: bool,
    home: bool,
    headers: &HeaderMap,
) -> Response {
    let Some(spec) = Segment::parse(headers) else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    if !available(&path).await {
        return StatusCode::NOT_IMPLEMENTED.into_response();
    }
    let Ok(Ok(_slot)) = timeout(Duration::from_secs(5), SLOTS.acquire()).await else {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    };
    let mkv = is_mkv(Path::new(&path));
    let path_key = format!("{home}:{path}");
    let Ok(Ok(file)) = tokio::task::spawn_blocking(move || {
        open(
            if home { &app.home } else { &app.root },
            Path::new(&path),
            stream,
        )
    })
    .await
    else {
        return StatusCode::CONFLICT.into_response();
    };
    let metadata = || -> io::Result<_> {
        let meta = file.metadata()?;
        Ok((meta.len(), meta.modified()?))
    };
    let Ok((total, version)) = metadata() else {
        return StatusCode::CONFLICT.into_response();
    };
    // The source channel count and HDR kind only depend on the file contents,
    // so cache them per path+version instead of probing on every segment.
    let version_key = format!("{version:?}");
    let cached = {
        let guard = PROBE_CACHE.lock().await;
        guard
            .as_ref()
            .and_then(|map| map.get(&path_key))
            .filter(|(cached, _, _)| *cached == version_key)
            .map(|(_, channels, hdr)| (*channels, *hdr))
    };
    let (source_channels, hdr) = match cached {
        Some(found) => found,
        None => {
            let probed = match file.try_clone() {
                Ok(clone) => probe_media(clone, mkv).await,
                Err(_) => None,
            };
            let channels = probed
                .as_ref()
                .and_then(|media| media.audio.as_ref())
                .and_then(|audio| audio.channels);
            let hdr = probed.as_ref().map_or(Hdr::Sdr, |media| media.hdr);
            let mut guard = PROBE_CACHE.lock().await;
            let map = guard.get_or_insert_with(HashMap::new);
            if map.len() >= 512 {
                map.clear();
            }
            map.insert(path_key, (version_key, channels, hdr));
            (channels, hdr)
        }
    };
    let audio = AudioProfile::for_source(source_channels);
    let tonemap = hdr.needs_tonemap() && filters_available().await;
    let data = match timeout(
        Duration::from_secs(20),
        encode(&file, spec, mkv, audio, hdr, tonemap),
    )
    .await
    {
        Ok(Ok(data)) => data,
        Ok(Err(_)) => return StatusCode::UNPROCESSABLE_ENTITY.into_response(),
        Err(_) => return StatusCode::GATEWAY_TIMEOUT.into_response(),
    };
    if metadata().ok() != Some((total, version)) {
        return StatusCode::CONFLICT.into_response();
    }
    (
        [
            ("x-total", total.to_string()),
            ("x-version", format!("{version:?}")),
            ("cache-control", "no-store".into()),
            ("content-type", "video/mp2t".into()),
        ],
        data,
    )
        .into_response()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Transfer, binary, directory_test_app};
    use axum::{
        body::{Bytes, to_bytes},
        extract::State,
    };
    use std::{sync::Arc, time::Instant};

    fn request() -> HeaderMap {
        let mut headers = HeaderMap::new();
        headers.insert("authorization", "Bearer sample".parse().unwrap());
        headers.insert("x-offset", "0".parse().unwrap());
        headers
    }

    const LARGE_MEDIA: u64 = 13_170 * 1024 * 1024;

    #[tokio::test]
    async fn home_stream_uses_only_the_authorized_home_file() {
        let mut app = directory_test_app();
        assert!(crate::validate_home_stream(&app, Path::new("song.mp3")).is_err());
        app.home_preview = true;
        for path in ["../a.mov", ".private/a.mp4", "notes.txt", "/music.wav"] {
            assert!(crate::validate_home_stream(&app, Path::new(path)).is_err());
        }
        app.root.create_dir("work").unwrap();
        app.root = app.home.open_dir("work").unwrap();
        app.home.write("song.mp3", b"home audio").unwrap();
        app.root.write("song.mp3", b"workspace").unwrap();
        app.home.symlink("song.mp3", "alias.mp3").unwrap();
        let app = Arc::new(app);
        for path in ["song.mp3", "alias.mp3"] {
            crate::validate_home_stream(&app, Path::new(path)).unwrap();
            app.transfers.lock().unwrap().insert(
                "sample".into(),
                (Instant::now(), Transfer::HomeStream { path: path.into() }),
            );
            let mut headers = request();
            headers.insert("x-offset", "5".parse().unwrap());
            let res = binary(State(app.clone()), headers, Bytes::new()).await;
            if path == "song.mp3" {
                assert_eq!(to_bytes(res.into_body(), 10).await.unwrap(), &b"audio"[..]);
            } else {
                assert_eq!(res.status(), StatusCode::CONFLICT);
            }
        }
    }

    #[tokio::test]
    async fn large_media_uses_bounded_reads_only_with_a_stream_token() {
        use crate::FILE_LIMIT;
        use std::io::{Seek, SeekFrom, Write};

        let app = Arc::new(directory_test_app());
        let mut file = app.root.create("movie.MP4").unwrap();
        file.write_all(b"head").unwrap();
        file.seek(SeekFrom::Start(LARGE_MEDIA - 4)).unwrap();
        file.write_all(b"tail").unwrap();
        drop(file);

        let authorize = |data| {
            let transfer = serde_json::from_value(data).unwrap();
            app.transfers
                .lock()
                .unwrap()
                .insert("sample".into(), (Instant::now(), transfer));
        };
        let read = |offset: u64| {
            let mut headers = request();
            headers.insert("x-offset", offset.to_string().parse().unwrap());
            binary(State(app.clone()), headers, Bytes::new())
        };
        authorize(serde_json::json!({"direction":"download","path":"movie.MP4"}));
        assert_eq!(read(0).await.status(), StatusCode::CONFLICT);
        authorize(serde_json::json!({"direction":"download","path":"movie.MP4","stream":true}));
        let head = read(0).await;
        assert_eq!(head.status(), StatusCode::OK);
        assert_eq!(head.headers()["x-total"], LARGE_MEDIA.to_string());
        let version = head.headers()["x-version"].clone();
        let bytes = to_bytes(head.into_body(), FILE_LIMIT).await.unwrap();
        assert_eq!(bytes.len(), FILE_LIMIT);
        assert_eq!(&bytes[..4], b"head");
        let tail = read(LARGE_MEDIA - 4).await;
        assert_eq!(tail.status(), StatusCode::OK);
        assert_eq!(tail.headers()["x-version"], version);
        assert_eq!(to_bytes(tail.into_body(), 4).await.unwrap(), &b"tail"[..]);
        assert_eq!(read(LARGE_MEDIA + 1).await.status(), StatusCode::CONFLICT);
        assert!(!size_allowed(Path::new("other.bin"), LARGE_MEDIA, true));
        assert!(size_allowed(Path::new("audio.flac"), LARGE_MEDIA, true));
        assert!(size_allowed(Path::new("movie.MkV"), LARGE_MEDIA, true));
        assert!(!size_allowed(Path::new("movie.mkv"), LARGE_MEDIA, false));
        assert!(!size_allowed(Path::new("movie.mkv.bin"), LARGE_MEDIA, true));
        std::fs::remove_dir_all(&app.home_path).unwrap();
    }

    #[tokio::test]
    async fn large_matroska_probe_and_transcoded_seek_use_the_stream_token() {
        if !available("movie.MkV").await {
            return;
        }
        let app = Arc::new(directory_test_app());
        let path = "movie.MkV";
        let source = app.home_path.join(path);
        let encoders = ffmpeg().arg("-encoders").output().await.unwrap();
        let mut generate = ffmpeg();
        generate
            .args(["-f", "lavfi", "-i", "color=s=3840x2160:r=4"])
            .args(["-f", "lavfi", "-i", "sine=frequency=440"])
            .args(["-t", "12", "-preset", "ultrafast", "-c:a", "aac"]);
        if String::from_utf8_lossy(&encoders.stdout).contains("libx265 ") {
            generate.args([
                "-c:v",
                "libx265",
                "-pix_fmt",
                "yuv420p10le",
                "-x265-params",
                "pools=2:frame-threads=1:log-level=error",
            ]);
        } else {
            generate.args(["-c:v", "libx264", "-threads:v", "2"]);
        }
        assert!(
            generate
                .args(["-f", "matroska"])
                .arg(&source)
                .status()
                .await
                .unwrap()
                .success()
        );
        // Leave a full segment after the seek target so demuxer lookahead
        // doesn't need to read the artificial sparse padding.
        std::fs::OpenOptions::new()
            .write(true)
            .open(&source)
            .unwrap()
            .set_len(LARGE_MEDIA)
            .unwrap();
        let authorize = |stream| {
            app.transfers.lock().unwrap().insert(
                "sample".into(),
                (
                    Instant::now(),
                    Transfer::Download {
                        path: path.into(),
                        stream,
                    },
                ),
            );
        };
        let send = |headers| binary(State(app.clone()), headers, Bytes::new());
        let mut probe = request();
        probe.insert("x-probe", "1".parse().unwrap());
        let mut seek = request();
        seek.insert("x-video-height", "360".parse().unwrap());
        seek.insert("x-video-segment", "1".parse().unwrap());
        authorize(false);
        assert_eq!(send(probe.clone()).await.status(), StatusCode::CONFLICT);
        assert_eq!(send(seek.clone()).await.status(), StatusCode::CONFLICT);
        authorize(true);
        let meta = send(probe).await;
        assert_eq!(meta.status(), StatusCode::OK);
        assert_eq!(meta.headers()["x-video-hls"], "1");
        assert_eq!(meta.headers()["x-video-width"], "3840");
        assert_eq!(meta.headers()["x-video-height"], "2160");
        let ms: u64 = meta.headers()["x-video-duration-ms"]
            .to_str()
            .unwrap()
            .parse()
            .unwrap();
        assert!((11900..=12100).contains(&ms));
        assert_eq!(meta.headers()["x-total"], LARGE_MEDIA.to_string());
        let mut first = seek.clone();
        first.insert("x-video-segment", "0".parse().unwrap());
        let start = send(first).await;
        assert_eq!(start.status(), StatusCode::OK);
        assert_eq!(start.headers()["x-version"], meta.headers()["x-version"]);
        assert!(
            !to_bytes(start.into_body(), MAX_BYTES)
                .await
                .unwrap()
                .is_empty()
        );
        let segment = send(seek).await;
        assert_eq!(segment.status(), StatusCode::OK);
        assert_eq!(segment.headers()["x-version"], meta.headers()["x-version"]);
        assert_eq!(segment.headers()["content-type"], "video/mp2t");
        assert!(to_bytes(meta.into_body(), 0).await.unwrap().is_empty());
        let bytes = to_bytes(segment.into_body(), MAX_BYTES).await.unwrap();
        assert!(!bytes.is_empty() && bytes.chunks_exact(188).all(|packet| packet[0] == 0x47));
        let target = app.home_path.join("segment.ts");
        std::fs::write(&target, bytes).unwrap();
        let output = Command::new("ffprobe")
            .args([
                "-v",
                "error",
                "-of",
                "json",
                "-show_entries",
                "stream=codec_name,width,height,start_time",
            ])
            .arg(&target)
            .output()
            .await
            .unwrap();
        assert!(output.status.success());
        let info: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        let video = &info["streams"][0];
        assert_eq!(video["codec_name"], "h264");
        assert_eq!(video["width"], 640);
        assert_eq!(video["height"], 360);
        assert!(
            (video["start_time"]
                .as_str()
                .unwrap()
                .parse::<f64>()
                .unwrap()
                - 4.0)
                .abs()
                < 0.05
        );
        assert_eq!(info["streams"][1]["codec_name"], "aac");
        std::fs::remove_dir_all(&app.home_path).unwrap();
    }

    #[test]
    fn rejects_partial_duplicate_and_unbounded_parameters() {
        let mut headers = request();
        headers.insert("x-video-height", "720".parse().unwrap());
        assert!(Segment::parse(&headers).is_none());
        headers.insert("x-video-segment", "151199".parse().unwrap());
        assert_eq!(Segment::parse(&headers).unwrap().start, 604796);
        for value in ["151200", "-1", "+2", "3.5", "4294967296"] {
            headers.insert("x-video-segment", value.parse().unwrap());
            assert!(Segment::parse(&headers).is_none());
        }
        headers.insert("x-video-segment", "1".parse().unwrap());
        headers.insert("x-video-height", "9999".parse().unwrap());
        assert!(Segment::parse(&headers).is_none());
        headers.insert("x-video-height", "720".parse().unwrap());
        headers.append("x-video-height", "480".parse().unwrap());
        assert!(Segment::parse(&headers).is_none());
    }

    #[tokio::test]
    async fn segment_needs_a_download_token_and_regular_file() {
        let app = Arc::new(directory_test_app());
        let mut headers = request();
        headers.insert("x-video-height", "240".parse().unwrap());
        headers.insert("x-video-segment", "1".parse().unwrap());
        let response = binary(State(app.clone()), headers.clone(), Bytes::new()).await;
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        app.transfers.lock().unwrap().insert(
            "sample".into(),
            (
                Instant::now(),
                Transfer::Upload {
                    path: "file.mp4".into(),
                    id: "abc".into(),
                    total: 1,
                },
            ),
        );
        let response = binary(State(app.clone()), headers, Bytes::new()).await;
        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        app.root.write("file.mp4", b"sample").unwrap();
        app.root.symlink("file.mp4", "link.mp4").unwrap();
        assert!(open(&app.root, Path::new("link.mp4"), true).is_err());
        assert!(open(&app.root, Path::new("../file.mp4"), true).is_err());
        assert!(open(&app.root, Path::new("."), true).is_err());
        std::fs::remove_dir_all(&app.home_path).unwrap();
    }

    #[tokio::test]
    async fn hls_download_preserves_metadata_and_serves_decodable_segments() {
        use std::io::Write;

        if !available("sample.mp4").await {
            return;
        }
        let app = Arc::new(directory_test_app());
        let source = app.home_path.join("sample.mp4");
        let status = ffmpeg()
            .args([
                "-f",
                "lavfi",
                "-i",
                "color=s=640x480:r=24",
                "-f",
                "lavfi",
                "-i",
                "sine=frequency=220",
            ])
            .args(["-t", "5", "-c:v", "libx264", "-c:a", "aac"])
            .arg(&source)
            .status()
            .await
            .unwrap();
        assert!(status.success());
        // A 64-bit MP4 free box keeps the movie valid and the fixture sparse.
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&source)
            .unwrap();
        let padding = LARGE_MEDIA - file.metadata().unwrap().len();
        file.write_all(b"\0\0\0\x01free").unwrap();
        file.write_all(&padding.to_be_bytes()).unwrap();
        file.set_len(LARGE_MEDIA).unwrap();
        drop(file);
        assert!(open(&app.root, Path::new("sample.mp4"), false).is_err());
        app.transfers.lock().unwrap().insert(
            "sample".into(),
            (
                Instant::now(),
                Transfer::Download {
                    path: "sample.mp4".into(),
                    stream: true,
                },
            ),
        );
        let reply = binary(State(app.clone()), request(), Bytes::new()).await;
        assert_eq!(reply.headers()["x-total"], LARGE_MEDIA.to_string());
        assert_eq!(reply.headers()["x-video-hls"], "1");
        let mut probe_headers = request();
        probe_headers.insert("x-probe", "1".parse().unwrap());
        let probe = binary(State(app.clone()), probe_headers, Bytes::new()).await;
        assert_eq!(probe.status(), StatusCode::OK);
        assert_eq!(probe.headers()["x-video-hls"], "1");
        assert_eq!(probe.headers()["x-video-width"], "640");
        assert_eq!(probe.headers()["x-video-height"], "480");
        assert!(
            probe.headers()["x-video-duration-ms"]
                .to_str()
                .unwrap()
                .parse::<u64>()
                .unwrap()
                >= 4000
        );
        for n in 0..2 {
            let mut headers = request();
            headers.insert("x-video-height", "240".parse().unwrap());
            headers.insert("x-video-segment", n.to_string().parse().unwrap());
            let segment = binary(State(app.clone()), headers, Bytes::new()).await;
            assert_eq!(segment.status(), StatusCode::OK);
            for key in ["x-version", "x-total"] {
                assert_eq!(segment.headers()[key], reply.headers()[key]);
            }
            assert_eq!(segment.headers()["content-type"], "video/mp2t");
            let bytes = to_bytes(segment.into_body(), MAX_BYTES).await.unwrap();
            assert_eq!(bytes.len() % 188, 0);
            assert!(bytes.chunks(188).all(|packet| packet[0] == 0x47));
            let ts = app.home_path.join(format!("{n}.ts"));
            std::fs::write(&ts, bytes).unwrap();
            let output = Command::new("ffprobe")
                .args([
                    "-v",
                    "error",
                    "-of",
                    "json",
                    "-show_entries",
                    "stream=codec_name,width,height,start_time,duration",
                ])
                .arg(&ts)
                .output()
                .await
                .unwrap();
            assert!(output.status.success());
            let info: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            let streams = &info["streams"];
            assert_eq!(streams[0]["codec_name"], "h264");
            assert_eq!(streams[0]["width"], 320);
            assert_eq!(streams[0]["height"], 240);
            assert_eq!(streams[1]["codec_name"], "aac");
            for stream in streams.as_array().unwrap() {
                let time = |key: &str| stream[key].as_str().unwrap().parse::<f64>().unwrap();
                assert!((time("start_time") - f64::from(n * 4)).abs() < 0.04);
                assert!((time("duration") - if n == 0 { 4.0 } else { 1.0 }).abs() < 0.08);
            }
        }
        std::fs::remove_dir_all(&app.home_path).unwrap();
    }

    fn video_stream() -> serde_json::Value {
        serde_json::json!({
            "codec_type": "video",
            "codec_name": "hevc",
            "width": 3840,
            "height": 2160,
            "bit_rate": "11000000",
            "pix_fmt": "yuv420p10le",
            "color_primaries": "bt2020",
            "color_transfer": "smpte2084",
            "bits_per_raw_sample": "10",
            "disposition": {"attached_pic": 0}
        })
    }

    fn audio_stream(codec: &str, channels: u32, layout: &str, bitrate: &str) -> serde_json::Value {
        serde_json::json!({
            "codec_type": "audio",
            "codec_name": codec,
            "channels": channels,
            "channel_layout": layout,
            "bit_rate": bitrate
        })
    }

    fn probe_with(streams: Vec<serde_json::Value>) -> serde_json::Value {
        serde_json::json!({
            "format": {"duration": "120.500000", "bit_rate": "12000000"},
            "streams": streams
        })
    }

    #[test]
    fn probe_headers_cover_video_audio_and_tonemap() {
        let mut video = video_stream();
        video["side_data_list"] = serde_json::json!([
            {"side_data_type": "Mastering display metadata"},
            {"side_data_type": "HDR Dynamic Metadata SMPTE2094-40 (HDR10+)"}
        ]);
        let info = probe_with(vec![
            video,
            audio_stream("eac3", 6, "5.1(side)", "640000"),
            audio_stream("aac", 2, "stereo", "128000"),
            serde_json::json!({"codec_type": "subtitle", "codec_name": "subrip"}),
        ]);
        let media = parse_media(&info).expect("probe should parse");
        assert_eq!(media.hdr, Hdr::Hdr10Plus);
        assert_eq!(media.video_bitrate, Some(11_000_000));
        assert_eq!(media.bit_depth, Some(10));
        assert_eq!(media.audio_tracks, 2);
        let headers = metadata_headers(&media, true);
        assert_eq!(headers["x-video-duration-ms"], "120500");
        assert_eq!(headers["x-video-width"], "3840");
        assert_eq!(headers["x-video-height"], "2160");
        assert_eq!(headers["x-video-codec"], "hevc");
        assert_eq!(headers["x-video-bitrate"], "11000000");
        assert_eq!(headers["x-video-pix-fmt"], "yuv420p10le");
        assert_eq!(headers["x-video-bit-depth"], "10");
        assert_eq!(headers["x-video-color-primaries"], "bt2020");
        assert_eq!(headers["x-video-color-transfer"], "smpte2084");
        assert_eq!(headers["x-video-hdr"], "hdr10+");
        assert_eq!(headers["x-audio-codec"], "eac3");
        assert_eq!(headers["x-audio-channels"], "6");
        assert_eq!(headers["x-audio-layout"], "5.1(side)");
        assert_eq!(headers["x-audio-bitrate"], "640000");
        assert_eq!(headers["x-audio-track-count"], "2");
        assert_eq!(headers["x-video-tonemap"], "1");
        assert!(headers.get("x-video-dovi-profile").is_none());
        assert!(
            metadata_headers(&media, false)
                .get("x-video-tonemap")
                .is_none()
        );

        // Without the HDR10+ side data the same PQ/bt2020 stream is plain HDR10.
        let mut plain = video_stream();
        plain["side_data_list"] = serde_json::json!([]);
        assert_eq!(classify_hdr(&plain).0, Hdr::Hdr10);
    }

    #[test]
    fn classifies_dolby_vision_and_hlg() {
        let mut video = video_stream();
        video["side_data_list"] =
            serde_json::json!([{"side_data_type": "DOVI configuration record", "dv_profile": 5}]);
        assert_eq!(classify_hdr(&video), (Hdr::DolbyVision, Some(5)));
        let media = parse_media(&probe_with(vec![video.clone()])).unwrap();
        let headers = metadata_headers(&media, true);
        assert_eq!(headers["x-video-hdr"], "dolby-vision");
        assert_eq!(headers["x-video-dovi-profile"], "5");
        assert_eq!(headers["x-audio-track-count"], "0");
        assert!(headers.get("x-audio-codec").is_none());
        assert!(headers.get("x-audio-channels").is_none());

        // A string profile number (libavformat sometimes emits it quoted).
        video["side_data_list"] =
            serde_json::json!([{"side_data_type": "DOVI configuration record", "dv_profile": "8"}]);
        assert_eq!(classify_hdr(&video), (Hdr::DolbyVision, Some(8)));
        // DOVI side data without a profile number still counts as Dolby Vision.
        video["side_data_list"] = serde_json::json!([{"side_data_type": "Dolby Vision Metadata"}]);
        assert_eq!(classify_hdr(&video), (Hdr::DolbyVision, None));
        // Some muxers only tag the sample entry as dvh1/dvhe.
        let mut tagged = video_stream();
        tagged["codec_tag_string"] = serde_json::json!("dvh1");
        assert_eq!(classify_hdr(&tagged), (Hdr::DolbyVision, None));
        let headers = metadata_headers(&parse_media(&probe_with(vec![tagged])).unwrap(), false);
        assert_eq!(headers["x-video-hdr"], "dolby-vision");
        assert!(headers.get("x-video-dovi-profile").is_none());

        let mut hlg = video_stream();
        hlg["color_transfer"] = serde_json::json!("arib-std-b67");
        assert_eq!(classify_hdr(&hlg), (Hdr::Hlg, None));
        let mut no_dv = video_stream();
        no_dv["side_data_list"] =
            serde_json::json!([{"side_data_type": "HDR Dynamic Metadata SMPTE2094-40 (HDR10+)"}]);
        assert_eq!(classify_hdr(&no_dv), (Hdr::Hdr10Plus, None));
        // PQ without bt2020 is not treated as HDR10.
        let mut pq_bt709 = video_stream();
        pq_bt709["color_primaries"] = serde_json::json!("bt709");
        assert_eq!(classify_hdr(&pq_bt709), (Hdr::Sdr, None));
        let mut sdr = video_stream();
        sdr["color_transfer"] = serde_json::json!("bt709");
        sdr["color_primaries"] = serde_json::json!("bt709");
        assert_eq!(classify_hdr(&sdr), (Hdr::Sdr, None));
    }

    #[test]
    fn skips_attached_cover_art_and_sanitizes_header_text() {
        let cover = serde_json::json!({
            "codec_type": "video",
            "codec_name": "mjpeg",
            "width": 600,
            "height": 600,
            "pix_fmt": "yuvj420p",
            "disposition": {"attached_pic": 1}
        });
        let mut main = video_stream();
        main["width"] = serde_json::json!(1920);
        main["height"] = serde_json::json!(1080);
        main["pix_fmt"] = serde_json::json!("yuv420p");
        main["bits_per_raw_sample"] = serde_json::json!("8");
        main["color_transfer"] = serde_json::json!("bt709");
        main["color_primaries"] = serde_json::json!("bt709");
        let audio = audio_stream("aac", 2, "5.1(side)\u{0007}\u{4e2d}\u{6587}", "128000");
        let media = parse_media(&probe_with(vec![cover, main, audio])).unwrap();
        assert_eq!(media.width, 1920);
        assert_eq!(media.height, 1080);
        assert_eq!(media.bit_depth, Some(8));
        let headers = metadata_headers(&media, false);
        assert_eq!(headers["x-video-hdr"], "sdr");
        assert_eq!(headers["x-video-pix-fmt"], "yuv420p");
        assert_eq!(headers["x-audio-layout"], "5.1(side)");
        assert_eq!(headers["x-video-duration-ms"], "120500");
    }

    #[test]
    fn rejects_out_of_range_probe_values() {
        assert!(parse_media(&probe_with(vec![video_stream()])).is_some());
        let mut zero = probe_with(vec![video_stream()]);
        zero["format"]["duration"] = serde_json::json!("0");
        assert!(parse_media(&zero).is_none());
        let mut missing = probe_with(vec![video_stream()]);
        missing["format"]
            .as_object_mut()
            .unwrap()
            .remove("duration");
        assert!(parse_media(&missing).is_none());
        let mut huge = probe_with(vec![video_stream()]);
        huge["streams"][0]["width"] = serde_json::json!(100_000);
        huge["streams"][0]["height"] = serde_json::json!(100_000);
        assert!(parse_media(&huge).is_none());
        let mut no_video = probe_with(vec![audio_stream("aac", 2, "stereo", "128000")]);
        assert!(parse_media(&no_video.clone()).is_none());
        no_video["streams"][0]["width"] = serde_json::json!(640);
        assert!(parse_media(&no_video).is_none());
        let mut no_bitrate = probe_with(vec![video_stream()]);
        no_bitrate["format"]
            .as_object_mut()
            .unwrap()
            .remove("bit_rate");
        no_bitrate["streams"][0]
            .as_object_mut()
            .unwrap()
            .remove("bit_rate");
        let media = parse_media(&no_bitrate).unwrap();
        assert!(media.video_bitrate.is_none());
        assert!(
            metadata_headers(&media, false)
                .get("x-video-bitrate")
                .is_none()
        );
    }

    #[test]
    fn derives_bit_depth_and_audio_profile() {
        let mut video = video_stream();
        video.as_object_mut().unwrap().remove("bits_per_raw_sample");
        let media = parse_media(&probe_with(vec![video])).unwrap();
        assert_eq!(media.bit_depth, Some(10));
        // Container bitrate is used when the video stream doesn't report one.
        let mut only_container = probe_with(vec![video_stream()]);
        only_container["streams"][0]
            .as_object_mut()
            .unwrap()
            .remove("bit_rate");
        let media = parse_media(&only_container).unwrap();
        assert_eq!(media.video_bitrate, Some(12_000_000));
        assert_eq!(
            metadata_headers(&media, false)["x-video-bitrate"],
            "12000000"
        );

        for (pix_fmt, depth) in [
            ("yuv420p", 8),
            ("yuv420p10le", 10),
            ("yuv420p12le", 12),
            ("yuv444p16le", 16),
            ("nv12", 8),
            ("nv20le", 10),
            ("p010le", 10),
            ("p016le", 16),
            ("gbrp10le", 10),
            ("rgb48le", 16),
            ("gray10le", 10),
            ("gray", 8),
        ] {
            assert_eq!(pix_fmt_depth(pix_fmt), Some(depth), "{pix_fmt}");
        }
        assert_eq!(pix_fmt_depth("something-weird"), None);

        assert_eq!(
            AudioProfile::for_source(Some(1)),
            AudioProfile {
                channels: 1,
                kbps: 64
            }
        );
        assert_eq!(
            AudioProfile::for_source(Some(2)),
            AudioProfile {
                channels: 2,
                kbps: 96
            }
        );
        assert_eq!(
            AudioProfile::for_source(Some(6)),
            AudioProfile {
                channels: 6,
                kbps: 320
            }
        );
        assert_eq!(
            AudioProfile::for_source(Some(8)),
            AudioProfile {
                channels: 6,
                kbps: 320
            }
        );
        assert_eq!(
            AudioProfile::for_source(None),
            AudioProfile {
                channels: 2,
                kbps: 96
            }
        );
    }

    #[test]
    fn selects_tonemap_chain_only_for_hdr_with_filters() {
        let scale = "scale=w='min(iw,4096)':h='min(ih,4096)':force_original_aspect_ratio=decrease:force_divisible_by=2,format=yuv420p";
        assert_eq!(video_filters(scale, Hdr::Sdr, true), scale);
        for hdr in [Hdr::Hdr10, Hdr::Hdr10Plus, Hdr::Hlg, Hdr::DolbyVision] {
            assert_eq!(video_filters(scale, hdr, false), scale);
        }
        let hdr10 = video_filters(scale, Hdr::Hdr10, true);
        assert!(
            hdr10.starts_with(
                "zscale=tin=smpte2084:min=bt2020nc:pin=bt2020:rin=tv:t=linear:npl=100,"
            )
        );
        assert!(hdr10.contains("format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0"));
        assert!(hdr10.contains("zscale=t=bt709:m=bt709:r=tv,format=yuv420p,"));
        assert!(hdr10.ends_with(&format!(",{scale}")));
        assert_eq!(
            video_filters(scale, Hdr::Hdr10Plus, true),
            video_filters(scale, Hdr::Hdr10, true)
        );
        assert_eq!(
            video_filters(scale, Hdr::DolbyVision, true),
            video_filters(scale, Hdr::Hdr10, true)
        );
        let hlg = video_filters(scale, Hdr::Hlg, true);
        assert!(hlg.starts_with("zscale=tin=arib-std-b67:min=bt2020nc:pin=bt2020:rin=tv:"));
        assert!(hlg.contains("tonemap=tonemap=hable"));
        assert!(!hlg.contains("smpte2084"));
    }

    #[test]
    fn detects_required_filters() {
        let list = "Filters:\n  T.. = Timeline support\n  .S. = Slice threading\n ... zscale            V->V       Apply zscale filter.\n .S tonemap           V->V       Conversion to/from different dynamic ranges.\n";
        assert!(has_filters(list));
        assert!(!has_filters(" .S tonemap V->V x\n"));
        assert!(!has_filters(" ... zscale V->V x\n"));
        assert!(!has_filters(" ... zscale_x V->V x\n .S tonemap_x V->V x\n"));
        assert!(!has_filters(""));
    }

    #[tokio::test]
    async fn probe_reports_hdr10_metadata_and_tonemap_only_with_filters() {
        if !available("sample.mp4").await {
            return;
        }
        let encoders = ffmpeg().arg("-encoders").output().await.unwrap();
        if !String::from_utf8_lossy(&encoders.stdout).contains("libx265 ") {
            return;
        }
        let app = Arc::new(directory_test_app());
        let source = app.home_path.join("hdr10.mp4");
        let status = ffmpeg()
            .args(["-f", "lavfi", "-i", "color=s=640x360:r=24", "-t", "2"])
            .args(["-c:v", "libx265", "-preset", "ultrafast", "-threads", "2"])
            .args(["-pix_fmt", "yuv420p10le"])
            .args([
                "-x265-params",
                "pools=1:frame-threads=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:hdr10=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400:log-level=error",
            ])
            .args([
                "-color_primaries",
                "bt2020",
                "-color_trc",
                "smpte2084",
                "-colorspace",
                "bt2020nc",
                "-an",
            ])
            .arg(&source)
            .status()
            .await
            .unwrap();
        assert!(status.success());
        app.transfers.lock().unwrap().insert(
            "sample".into(),
            (
                Instant::now(),
                Transfer::Download {
                    path: "hdr10.mp4".into(),
                    stream: false,
                },
            ),
        );
        let mut probe = request();
        probe.insert("x-probe", "1".parse().unwrap());
        let response = binary(State(app.clone()), probe, Bytes::new()).await;
        assert_eq!(response.status(), StatusCode::OK);
        let headers = response.headers();
        assert_eq!(headers["x-video-hdr"], "hdr10");
        assert_eq!(headers["x-video-codec"], "hevc");
        assert_eq!(headers["x-video-pix-fmt"], "yuv420p10le");
        assert_eq!(headers["x-video-bit-depth"], "10");
        assert_eq!(headers["x-video-color-primaries"], "bt2020");
        assert_eq!(headers["x-video-color-transfer"], "smpte2084");
        assert_eq!(headers["x-audio-track-count"], "0");
        assert!(headers.get("x-audio-codec").is_none());
        if filters_available().await {
            assert_eq!(headers["x-video-tonemap"], "1");
        } else {
            assert!(headers.get("x-video-tonemap").is_none());
        }
        std::fs::remove_dir_all(&app.home_path).unwrap();
    }

    #[tokio::test]
    async fn hls_transcode_preserves_five_point_one_audio() {
        if !available("surround.mkv").await {
            return;
        }
        let encoders = ffmpeg().arg("-encoders").output().await.unwrap();
        if !String::from_utf8_lossy(&encoders.stdout).contains("aac ") {
            return;
        }
        let app = Arc::new(directory_test_app());
        let source = app.home_path.join("surround.mkv");
        let status = ffmpeg()
            .args(["-f", "lavfi", "-i", "color=s=640x360:r=24", "-f", "lavfi", "-i"])
            .arg("aevalsrc=0.1*sin(440*2*PI*t)|0.1*sin(550*2*PI*t)|0.1*sin(660*2*PI*t)|0.1*sin(770*2*PI*t)|0.1*sin(880*2*PI*t)|0.1*sin(990*2*PI*t):s=48000:c=5.1")
            .args(["-t", "5", "-c:v", "libx264", "-preset", "ultrafast"])
            .args(["-threads:v", "2", "-c:a", "aac", "-b:a", "384k", "-f", "matroska"])
            .arg(&source)
            .status()
            .await
            .unwrap();
        assert!(status.success());
        app.transfers.lock().unwrap().insert(
            "sample".into(),
            (
                Instant::now(),
                Transfer::Download {
                    path: "surround.mkv".into(),
                    stream: true,
                },
            ),
        );
        let mut headers = request();
        headers.insert("x-video-height", "360".parse().unwrap());
        headers.insert("x-video-segment", "0".parse().unwrap());
        let segment = binary(State(app.clone()), headers, Bytes::new()).await;
        assert_eq!(segment.status(), StatusCode::OK);
        assert_eq!(segment.headers()["content-type"], "video/mp2t");
        let bytes = to_bytes(segment.into_body(), MAX_BYTES).await.unwrap();
        let target = app.home_path.join("surround.ts");
        std::fs::write(&target, bytes).unwrap();
        let output = Command::new("ffprobe")
            .args([
                "-v",
                "error",
                "-of",
                "json",
                "-show_entries",
                "stream=codec_name,channels,channel_layout,sample_rate",
            ])
            .arg(&target)
            .output()
            .await
            .unwrap();
        assert!(output.status.success());
        let info: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        let audio = info["streams"]
            .as_array()
            .unwrap()
            .iter()
            .find(|stream| stream["codec_name"] == "aac")
            .expect("transcoded AAC stream");
        assert_eq!(audio["channels"], 6);
        assert_eq!(audio["sample_rate"], "32000");
        assert_eq!(audio["channel_layout"], "5.1");
        std::fs::remove_dir_all(&app.home_path).unwrap();
    }
}
