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
const AUDIO_TYPES: &[&str] = &["mp3", "wav", "flac", "aac", "m4a", "aiff"];

pub(super) fn is_mkv(path: &Path) -> bool {
    has_extension(path, &["mkv"])
}

// Streaming is bounded per chunk or segment, independent of source length.
// Keep this list in sync with mediaTypes in desktop_client/lib/media_stream.dart.
pub(super) fn size_allowed(path: &Path, total: u64, stream: bool) -> bool {
    total <= MAX_TOTAL
        || (stream && (has_extension(path, VIDEO_TYPES) || has_extension(path, AUDIO_TYPES)))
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

// Supply the metadata needed for a local VOD playlist without exposing a path to ffprobe.
pub(super) async fn video_metadata(file: File, mkv: bool) -> Option<HeaderMap> {
    let _slot = timeout(Duration::from_secs(5), SLOTS.acquire())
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
        .args([
            "-select_streams",
            "V:0",
            "-show_entries",
            "stream=width,height:format=duration",
        ])
        .args(["-of", "json", "/dev/stdin"]);
    let output = timeout(Duration::from_secs(8), cmd.output())
        .await
        .ok()?
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let info: serde_json::Value = serde_json::from_slice(&output.stdout).ok()?;
    let seconds: f64 = info["format"]["duration"].as_str()?.parse().ok()?;
    let duration = (seconds * 1000.0).round() as u64;
    let stream = &info["streams"][0];
    let width = stream["width"].as_u64()?;
    let height = stream["height"].as_u64()?;
    if duration == 0
        || duration > u64::from(MAX_SEGMENTS * SEGMENT_SECS) * 1000
        || width == 0
        || height == 0
        || width.checked_mul(height)? > 33_554_432
    {
        return None;
    }
    let mut headers = HeaderMap::new();
    headers.insert("x-video-duration-ms", duration.into());
    headers.insert("x-video-width", width.into());
    headers.insert("x-video-height", height.into());
    Some(headers)
}

async fn encode(file: &File, spec: Segment, mkv: bool) -> io::Result<Vec<u8>> {
    let start = spec.start.to_string();
    let short = spec.height;
    let scale = format!(
        "scale=w='min(iw,if(gte(iw,ih),4096,{short}))':h='min(ih,if(gte(iw,ih),{short},4096))':force_original_aspect_ratio=decrease:force_divisible_by=2,format=yuv420p"
    );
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
        .args(["-vf", &scale, "-r", "30", "-c:v", "libx264"])
        .args(["-preset", "veryfast", "-tune", "zerolatency"])
        .args(["-threads:v", "2", "-crf", "24", "-g", "60"])
        .args(["-maxrate", &format!("{}k", spec.max_kbps)])
        .args(["-bufsize", &format!("{}k", 2 * spec.max_kbps)])
        .args(["-c:a", "aac", "-ac", "2", "-ar", "32000", "-b:a", "96k"])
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
    let Ok(Ok(file)) =
        tokio::task::spawn_blocking(move || open(&app.root, Path::new(&path), stream)).await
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
    let data = match timeout(Duration::from_secs(20), encode(&file, spec, mkv)).await {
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
}
