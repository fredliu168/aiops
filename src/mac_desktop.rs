//! Native macOS desktop streaming over the existing authenticated server.
//!
//! The server runs a small ScreenCaptureKit/CGEvent helper on the Mac. Frames
//! are H.264-encoded by VideoToolbox (with a JPEG fallback) and sealed with
//! the same ordered AES-GCM channel as terminal and proxy traffic. No Screen
//! Sharing, VNC or RDP service is required on the target Mac.

use super::*;

#[cfg(target_os = "macos")]
use std::sync::LazyLock;

#[cfg(target_os = "macos")]
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    process::{Child, ChildStdin},
    sync::{Semaphore, mpsc, watch},
};

#[cfg(target_os = "macos")]
const PROTOCOL: &str = "macdesktop.aesgcm.v1";
#[cfg(target_os = "macos")]
const TICKET_TTL: Duration = Duration::from_secs(30);
#[cfg(target_os = "macos")]
const SESSION_LIMIT: Duration = Duration::from_secs(3600);
#[cfg(target_os = "macos")]
const MAX_HELPER_FRAME: usize = 16 * 1024 * 1024;

/// Capture size and frame pacing requested by one client session.
///
/// A zero width or height means "do not cap this axis": the helper then uses
/// the display's native pixel dimensions while preserving its aspect ratio.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum VideoCodec {
    Jpeg,
    H264,
}

impl VideoCodec {
    fn parse(value: Option<&str>) -> io::Result<Self> {
        match value.unwrap_or("jpeg") {
            "jpeg" => Ok(Self::Jpeg),
            "h264" => Ok(Self::H264),
            _ => Err(io::Error::other("不支持的画面编码")),
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Jpeg => "jpeg",
            Self::H264 => "h264",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct SessionSettings {
    width: u32,
    height: u32,
    fps: u32,
    codec: VideoCodec,
    local_cursor: bool,
}

impl SessionSettings {
    fn resolve(
        width: Option<u32>,
        height: Option<u32>,
        fps: Option<u32>,
        codec: Option<&str>,
    ) -> io::Result<Self> {
        let settings = Self {
            width: width.unwrap_or_else(|| configured("MAC_DESKTOP_MAX_WIDTH", 1440)),
            height: height.unwrap_or_else(|| configured("MAC_DESKTOP_MAX_HEIGHT", 0)),
            fps: fps.unwrap_or_else(|| configured("MAC_DESKTOP_FPS", 8)),
            codec: VideoCodec::parse(codec)?,
            local_cursor: false,
        };
        if (settings.width != 0 && !(320..=7680).contains(&settings.width))
            || (settings.height != 0 && !(240..=4320).contains(&settings.height))
            || !(1..=144).contains(&settings.fps)
        {
            return Err(io::Error::other("分辨率或刷新率超出范围"));
        }
        Ok(settings)
    }
}

fn configured(name: &str, default: u32) -> u32 {
    env::var(name)
        .ok()
        .and_then(|value| value.trim().parse().ok())
        .unwrap_or(default)
}

#[cfg(target_os = "macos")]
struct Ticket {
    created: Instant,
    settings: SessionSettings,
}

#[cfg(target_os = "macos")]
static TICKETS: LazyLock<Mutex<HashMap<String, Ticket>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
#[cfg(target_os = "macos")]
static SLOTS: Semaphore = Semaphore::const_new(4);

/// Issue a one-time WebSocket ticket for a native Mac desktop session.
pub(super) fn ticket(
    width: Option<u32>,
    height: Option<u32>,
    fps: Option<u32>,
    codec: Option<String>,
    local_cursor: bool,
) -> io::Result<Value> {
    #[cfg(not(target_os = "macos"))]
    let _ = (width, height, fps, codec, local_cursor);
    #[cfg(target_os = "macos")]
    {
        let mut settings = SessionSettings::resolve(width, height, fps, codec.as_deref())?;
        settings.local_cursor = local_cursor;
        let mut tickets = TICKETS.lock().unwrap();
        tickets.retain(|_, ticket| ticket.created.elapsed() < TICKET_TTL);
        if tickets.len() >= 64 {
            return Err(io::Error::other("原生 Mac 桌面连接请求过多，请稍后再试"));
        }
        let id = random_id();
        tickets.insert(
            id.clone(),
            Ticket {
                created: Instant::now(),
                settings,
            },
        );
        Ok(json!({
            "session": id,
            "ttl_seconds": TICKET_TTL.as_secs(),
            "protocol": PROTOCOL,
            "width": settings.width,
            "height": settings.height,
            "fps": settings.fps,
            "codec": settings.codec.as_str(),
        }))
    }
    #[cfg(not(target_os = "macos"))]
    {
        Err(io::Error::other(
            "原生 Mac 桌面仅支持在 macOS 上运行的服务端；其他系统请使用 RDP 或 VNC",
        ))
    }
}

#[cfg(not(target_os = "macos"))]
pub(super) async fn connect(
    State(_app): State<Shared>,
    Query(_params): Query<HashMap<String, String>>,
    _headers: HeaderMap,
    _ws: WebSocketUpgrade,
) -> Response {
    StatusCode::NOT_IMPLEMENTED.into_response()
}

#[cfg(target_os = "macos")]
pub(super) async fn connect(
    State(app): State<Shared>,
    Query(params): Query<HashMap<String, String>>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    let host = headers
        .get(header::HOST)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let origin = headers
        .get(header::ORIGIN)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    if origin != format!("https://{host}") && origin != format!("http://{host}") {
        return StatusCode::FORBIDDEN.into_response();
    }
    let offered = headers
        .get(header::SEC_WEBSOCKET_PROTOCOL)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    if !offered.split(',').any(|item| item.trim() == PROTOCOL) {
        return StatusCode::BAD_REQUEST.into_response();
    }
    let Some(ticket) = params.get("s") else {
        return StatusCode::GONE.into_response();
    };
    let Some(entry) = ({
        let mut tickets = TICKETS.lock().unwrap();
        tickets.remove(ticket)
    }) else {
        return StatusCode::GONE.into_response();
    };
    if entry.created.elapsed() >= TICKET_TTL {
        return StatusCode::GONE.into_response();
    }
    let settings = entry.settings;
    let Ok(salt) = hex::decode(ticket).and_then(|bytes| {
        <[u8; 32]>::try_from(bytes).map_err(|_| hex::FromHexError::InvalidStringLength)
    }) else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    let Ok(slot) = SLOTS.try_acquire() else {
        return StatusCode::TOO_MANY_REQUESTS.into_response();
    };
    let mut outgoing = terminal::Channel::new(&app.secret, &salt, b"api-ssh/v1/mac-desktop/s2c");
    let mut incoming = terminal::Channel::new(&app.secret, &salt, b"api-ssh/v1/mac-desktop/c2s");
    ws.protocols([PROTOCOL])
        .max_message_size(1024 * 1024)
        .on_upgrade(move |socket| async move {
            let _slot = slot;
            bridge(socket, &mut outgoing, &mut incoming, settings).await;
        })
}

// ---------------------------------------------------------------------------
// Input translation (pure logic, unit-tested below)

/// USB HID keyboard usage on usage page 0x07 to a macOS virtual key code.
/// Sorted by the HID usage so it can be binary searched.
const HID_TO_MAC_KEY: &[(u16, u16)] = &[
    (0x04, 0x00),
    (0x05, 0x0B),
    (0x06, 0x08),
    (0x07, 0x02),
    (0x08, 0x0E),
    (0x09, 0x03),
    (0x0A, 0x05),
    (0x0B, 0x04),
    (0x0C, 0x22),
    (0x0D, 0x26),
    (0x0E, 0x28),
    (0x0F, 0x25),
    (0x10, 0x2E),
    (0x11, 0x2D),
    (0x12, 0x1F),
    (0x13, 0x23),
    (0x14, 0x0C),
    (0x15, 0x0F),
    (0x16, 0x01),
    (0x17, 0x11),
    (0x18, 0x20),
    (0x19, 0x09),
    (0x1A, 0x0D),
    (0x1B, 0x07),
    (0x1C, 0x10),
    (0x1D, 0x06),
    (0x1E, 0x12),
    (0x1F, 0x13),
    (0x20, 0x14),
    (0x21, 0x15),
    (0x22, 0x17),
    (0x23, 0x16),
    (0x24, 0x1A),
    (0x25, 0x1C),
    (0x26, 0x19),
    (0x27, 0x1D),
    (0x28, 0x24),
    (0x29, 0x35),
    (0x2A, 0x33),
    (0x2B, 0x30),
    (0x2C, 0x31),
    (0x2D, 0x1B),
    (0x2E, 0x18),
    (0x2F, 0x21),
    (0x30, 0x1E),
    (0x31, 0x2A),
    (0x33, 0x29),
    (0x34, 0x27),
    (0x35, 0x32),
    (0x36, 0x2B),
    (0x37, 0x2F),
    (0x38, 0x2C),
    (0x39, 0x39),
    (0x3A, 0x7A),
    (0x3B, 0x78),
    (0x3C, 0x63),
    (0x3D, 0x76),
    (0x3E, 0x60),
    (0x3F, 0x61),
    (0x40, 0x62),
    (0x41, 0x64),
    (0x42, 0x65),
    (0x43, 0x6D),
    (0x44, 0x67),
    (0x45, 0x6F),
    (0x49, 0x72),
    (0x4A, 0x73),
    (0x4B, 0x74),
    (0x4C, 0x75),
    (0x4D, 0x77),
    (0x4E, 0x79),
    (0x4F, 0x7C),
    (0x50, 0x7B),
    (0x51, 0x7D),
    (0x52, 0x7E),
    (0x53, 0x47),
    (0x54, 0x4B),
    (0x55, 0x43),
    (0x56, 0x4E),
    (0x57, 0x45),
    (0x58, 0x4C),
    (0x59, 0x53),
    (0x5A, 0x54),
    (0x5B, 0x55),
    (0x5C, 0x56),
    (0x5D, 0x57),
    (0x5E, 0x58),
    (0x5F, 0x59),
    (0x60, 0x5B),
    (0x61, 0x5C),
    (0x62, 0x52),
    (0x63, 0x41),
    (0x64, 0x0A),
    (0x65, 0x6E),
    (0x67, 0x51),
    (0x68, 0x69),
    (0x69, 0x6B),
    (0x6A, 0x71),
    (0x6B, 0x6A),
    (0x6C, 0x40),
    (0x6D, 0x4F),
    (0x6E, 0x50),
    (0x6F, 0x5A),
    (0xE0, 0x3B),
    (0xE1, 0x38),
    (0xE2, 0x3A),
    (0xE3, 0x37),
    (0xE4, 0x3E),
    (0xE5, 0x3C),
    (0xE6, 0x3D),
    (0xE7, 0x36),
];

/// CGEventFlags values used by the input translator.
const FLAG_SHIFT: u64 = 0x0002_0000;
const FLAG_CONTROL: u64 = 0x0004_0000;
const FLAG_ALTERNATE: u64 = 0x0008_0000;
const FLAG_COMMAND: u64 = 0x0010_0000;
const FLAG_CAPS_LOCK: u64 = 0x0001_0000;

fn hid_to_mac_key(usage: u16) -> Option<u16> {
    HID_TO_MAC_KEY
        .binary_search_by_key(&usage, |pair| pair.0)
        .ok()
        .map(|index| HID_TO_MAC_KEY[index].1)
}

fn modifier_bit(usage: u16) -> Option<u16> {
    match usage {
        0xE0 => Some(1 << 0), // left control
        0xE1 => Some(1 << 1), // left shift
        0xE2 => Some(1 << 2), // left option
        0xE3 => Some(1 << 3), // left command
        0xE4 => Some(1 << 4), // right control
        0xE5 => Some(1 << 5), // right shift
        0xE6 => Some(1 << 6), // right option
        0xE7 => Some(1 << 7), // right command
        _ => None,
    }
}

#[derive(Default)]
pub(crate) struct InputState {
    modifiers: u16,
    caps_lock: bool,
    caps_down: bool,
}

impl InputState {
    fn flags(&self) -> u64 {
        let mut flags = 0;
        if self.modifiers & (1 << 1 | 1 << 5) != 0 {
            flags |= FLAG_SHIFT;
        }
        if self.modifiers & (1 << 0 | 1 << 4) != 0 {
            flags |= FLAG_CONTROL;
        }
        if self.modifiers & (1 << 2 | 1 << 6) != 0 {
            flags |= FLAG_ALTERNATE;
        }
        if self.modifiers & (1 << 3 | 1 << 7) != 0 {
            flags |= FLAG_COMMAND;
        }
        if self.caps_lock {
            flags |= FLAG_CAPS_LOCK;
        }
        flags
    }

    fn key(&mut self, usage: u16, down: bool) -> Option<(u16, u64)> {
        let key = hid_to_mac_key(usage)?;
        if let Some(bit) = modifier_bit(usage) {
            if down {
                self.modifiers |= bit;
            } else {
                self.modifiers &= !bit;
            }
        }
        if usage == 0x39 {
            if down && !self.caps_down {
                self.caps_lock = !self.caps_lock;
            }
            self.caps_down = down;
        }
        Some((key, self.flags()))
    }

    /// Translate one authenticated client message into one JSON line for the
    /// native helper. Unsupported or malformed input is ignored instead of
    /// being forwarded to the helper's event injector.
    pub(crate) fn translate(&mut self, plain: &[u8]) -> Option<String> {
        let value: Value = serde_json::from_slice(plain).ok()?;
        let kind = value.get("t")?.as_str()?;
        match kind {
            "pointer" => {
                let x = value.get("x")?.as_f64()?;
                let y = value.get("y")?.as_f64()?;
                if !x.is_finite() || !y.is_finite() {
                    return None;
                }
                let buttons = value.get("b").and_then(Value::as_u64).unwrap_or(0) & 7;
                Some(
                    json!({
                        "t": "pointer",
                        "x": x.clamp(0.0, 1.0),
                        "y": y.clamp(0.0, 1.0),
                        "b": buttons,
                    })
                    .to_string(),
                )
            }
            "scroll" => {
                let x = value.get("x")?.as_f64()?;
                let y = value.get("y")?.as_f64()?;
                let dx = value.get("dx")?.as_f64()?;
                let dy = value.get("dy")?.as_f64()?;
                if ![x, y, dx, dy].iter().all(|n| n.is_finite()) {
                    return None;
                }
                Some(
                    json!({
                        "t": "scroll",
                        "x": x.clamp(0.0, 1.0),
                        "y": y.clamp(0.0, 1.0),
                        "dx": dx.clamp(-2000.0, 2000.0),
                        "dy": dy.clamp(-2000.0, 2000.0),
                    })
                    .to_string(),
                )
            }
            "key" => {
                let usage = u16::try_from(value.get("code")?.as_u64()?).ok()?;
                let down = value.get("down")?.as_bool()?;
                let (key, flags) = self.key(usage, down)?;
                Some(
                    json!({
                        "t": "key",
                        "k": key,
                        "f": flags,
                        "d": down,
                    })
                    .to_string(),
                )
            }
            // Heartbeats are accepted and ignored; the transport is ordered.
            "ping" => None,
            "fileClipboard" => {
                value.get("id")?.as_u64()?;
                match value.get("op")?.as_str()? {
                    "copy" | "read" | "begin" | "file" | "chunk" | "commit" | "reset" | "paste" => {
                        Some(value.to_string())
                    }
                    _ => None,
                }
            }
            // The H.264 decoder asks for an IDR frame after a gap. No
            // coordinates or user text cross this message.
            "keyframe" => Some(json!({"t": "keyframe"}).to_string()),
            _ => None,
        }
    }
}

fn error_payload(code: &str, message: &str) -> Vec<u8> {
    let mut payload = vec![1];
    payload.extend_from_slice(
        json!({"t": "error", "code": code, "message": message})
            .to_string()
            .as_bytes(),
    );
    payload
}

#[cfg(target_os = "macos")]
enum HelperEvent {
    Ordered(Vec<u8>),
    Closed,
}

#[cfg(target_os = "macos")]
async fn bridge(
    mut socket: WebSocket,
    outgoing: &mut terminal::Channel,
    incoming: &mut terminal::Channel,
    settings: SessionSettings,
) {
    let mut helper = match spawn_helper(settings).await {
        Ok(helper) => helper,
        Err(error) => {
            let payload =
                error_payload("helper", &format!("无法启动原生 Mac 桌面辅助程序：{error}"));
            let _ = send_payload(&mut socket, outgoing, payload).await;
            let _ = socket.send(Message::Close(None)).await;
            return;
        }
    };
    let Some(stdout) = helper.child.stdout.take() else {
        return;
    };
    let (frame_tx, mut frame_rx) = watch::channel::<Option<Vec<u8>>>(None);
    let (event_tx, mut event_rx) = mpsc::channel(4);
    let reader = tokio::spawn(read_helper(stdout, frame_tx, event_tx));

    let mut input = InputState::default();
    let expiry = tokio::time::sleep(SESSION_LIMIT);
    tokio::pin!(expiry);
    let mut hello_sent = false;

    loop {
        tokio::select! {
            event = event_rx.recv() => {
                match event {
                    Some(HelperEvent::Ordered(payload)) => {
                        hello_sent = true;
                        if send_payload(&mut socket, outgoing, payload).await.is_err() {
                            break;
                        }
                    }
                    Some(HelperEvent::Closed) | None => {
                        let payload = error_payload("disconnected", "Mac 桌面辅助程序已退出");
                        let _ = send_payload(&mut socket, outgoing, payload).await;
                        break;
                    }
                }
            }
            changed = frame_rx.changed(), if hello_sent => {
                if changed.is_err() { break; }
                let next = frame_rx.borrow_and_update().clone();
                if let Some(payload) = next {
                    if send_payload(&mut socket, outgoing, payload).await.is_err() { break; }
                }
            }
            message = socket.recv() => {
                match message {
                    Some(Ok(Message::Binary(data))) => {
                        let Ok(plain) = incoming.open(&data) else { break; };
                        let Some(line) = input.translate(&plain) else { continue; };
                        if helper.stdin.write_all(line.as_bytes()).await.is_err()
                            || helper.stdin.write_all(b"\n").await.is_err()
                            || helper.stdin.flush().await.is_err()
                        {
                            break;
                        }
                    }
                    Some(Ok(Message::Ping(data))) => {
                        if socket.send(Message::Pong(data)).await.is_err() {
                            break;
                        }
                    }
                    Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                    Some(Ok(_)) => {}
                }
            }
            _ = &mut expiry => break,
        }
    }

    let _ = helper.child.kill().await;
    let _ = helper.child.wait().await;
    reader.abort();
    let _ = socket.send(Message::Close(None)).await;
}

#[cfg(target_os = "macos")]
struct Helper {
    child: Child,
    stdin: ChildStdin,
}

#[cfg(target_os = "macos")]
async fn spawn_helper(settings: SessionSettings) -> io::Result<Helper> {
    let executable = helper_executable()?;
    let mut command = tokio::process::Command::new(executable);
    command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .kill_on_drop(true);
    for (flag, value) in [
        ("--max-width", settings.width),
        ("--max-height", settings.height),
        ("--fps", settings.fps),
    ] {
        command.arg(flag).arg(value.to_string());
    }
    if settings.local_cursor {
        command.args(["--local-cursor", "1"]);
    }
    if settings.codec == VideoCodec::H264 {
        command.args(["--codec", "h264"]);
    }
    if let Ok(value) = env::var("MAC_DESKTOP_QUALITY") {
        if value.parse::<f64>().is_ok() {
            command.args(["--quality", &value]);
        }
    }
    let mut child = command.spawn()?;
    let stdin = child
        .stdin
        .take()
        .ok_or_else(|| io::Error::other("无法连接原生 Mac 桌面辅助程序输入"))?;
    Ok(Helper { child, stdin })
}

#[cfg(target_os = "macos")]
fn helper_executable() -> io::Result<PathBuf> {
    use std::sync::OnceLock;
    static PREPARED: OnceLock<Result<PathBuf, String>> = OnceLock::new();
    match PREPARED.get_or_init(|| prepare_helper().map_err(|error| error.to_string())) {
        Ok(path) => Ok(path.clone()),
        Err(message) => Err(io::Error::other(message.clone())),
    }
}

#[cfg(target_os = "macos")]
fn prepare_helper() -> io::Result<PathBuf> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    const BYTES: &[u8] = include_bytes!(env!("XINGXUN_MAC_DESKTOP_HELPER"));
    let tag = {
        use sha2::{Digest, Sha256};
        hex::encode(&Sha256::digest(BYTES)[..8])
    };
    // SAFETY: getuid has no preconditions and never fails.
    let uid = unsafe { nix::libc::getuid() };
    let directory = env::temp_dir().join(format!("xingxun-mac-desktop-{uid}"));
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true).mode(0o700);
    match builder.create(&directory) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error),
    }
    let path = directory.join(format!("xingxun-mac-desktop-{tag}"));
    if std::fs::read(&path).ok().as_deref() != Some(BYTES) {
        let temporary = directory.join(format!(
            "xingxun-mac-desktop-{tag}-{}.tmp",
            std::process::id()
        ));
        std::fs::write(&temporary, BYTES)?;
        std::fs::set_permissions(&temporary, std::fs::Permissions::from_mode(0o700))?;
        std::fs::rename(&temporary, &path)?;
    }
    Ok(path)
}

#[cfg(target_os = "macos")]
async fn read_helper(
    mut stdout: impl tokio::io::AsyncRead + Unpin,
    frames: watch::Sender<Option<Vec<u8>>>,
    events: mpsc::Sender<HelperEvent>,
) {
    loop {
        let mut size = [0u8; 4];
        if stdout.read_exact(&mut size).await.is_err() {
            break;
        }
        let length = u32::from_be_bytes(size) as usize;
        if length == 0 || length > MAX_HELPER_FRAME {
            break;
        }
        let mut payload = vec![0; length];
        if stdout.read_exact(&mut payload).await.is_err() {
            break;
        }
        match payload.first() {
            // H.264 delta frames depend on previous frames. Keep the handshake,
            // keyframes and deltas in FIFO order. Only JPEG may skip stale frames.
            Some(1 | 4) => {
                if events.send(HelperEvent::Ordered(payload)).await.is_err() {
                    return;
                }
            }
            Some(2) => {
                frames.send_replace(Some(payload));
            }
            _ => {}
        }
    }
    let _ = events.send(HelperEvent::Closed).await;
}

#[cfg(target_os = "macos")]
async fn send_payload(
    socket: &mut WebSocket,
    channel: &mut terminal::Channel,
    payload: Vec<u8>,
) -> Result<(), ()> {
    let sealed = channel.seal(&payload);
    match tokio::time::timeout(
        Duration::from_secs(10),
        socket.send(Message::Binary(sealed.into())),
    )
    .await
    {
        Ok(Ok(())) => Ok(()),
        _ => Err(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn helper_preserves_h264_and_coalesces_only_jpeg() {
        let mut bytes = vec![];
        for packet in [[1, 0], [4, 1], [4, 2], [4, 3], [2, 4], [2, 5]] {
            bytes.extend_from_slice(&2u32.to_be_bytes());
            bytes.extend_from_slice(&packet);
        }
        let (tx, mut rx) = mpsc::channel(1);
        let (frames, latest) = watch::channel(None);
        let read = read_helper(&bytes[..], frames, tx);
        let check = async {
            for expected in [[1, 0], [4, 1], [4, 2], [4, 3]] {
                let Some(HelperEvent::Ordered(actual)) = rx.recv().await else {
                    panic!("missing frame")
                };
                assert_eq!(actual, expected);
            }
            assert!(matches!(rx.recv().await, Some(HelperEvent::Closed)));
            assert_eq!(latest.borrow().as_deref(), Some(&[2, 5][..]));
        };
        tokio::join!(read, check);
    }

    fn key(state: &mut InputState, usage: u16, down: bool) -> Value {
        let message = json!({"t": "key", "code": usage, "down": down});
        let line = state.translate(message.to_string().as_bytes()).unwrap();
        serde_json::from_str(&line).unwrap()
    }

    #[test]
    fn translates_physical_keys_to_mac_key_codes() {
        let mut state = InputState::default();
        assert_eq!(hid_to_mac_key(0x04), Some(0x00)); // A
        assert_eq!(hid_to_mac_key(0x28), Some(0x24)); // Return
        assert_eq!(hid_to_mac_key(0x50), Some(0x7B)); // Left arrow
        assert_eq!(hid_to_mac_key(0xE3), Some(0x37)); // Left Command
        assert_eq!(hid_to_mac_key(0x7F), None);
        let down = key(&mut state, 0x04, true);
        assert_eq!(down, json!({"t":"key","k":0,"f":0,"d":true}));
        let up = key(&mut state, 0x04, false);
        assert_eq!(up["d"], false);
        let bad = json!({"t":"key","code":0x7F,"down":true});
        assert!(state.translate(bad.to_string().as_bytes()).is_none());
    }

    #[test]
    fn tracks_left_right_modifiers_and_caps_lock() {
        let mut state = InputState::default();
        // Command is held while C is pressed, and the modifier is released
        // before the matching key-up. Both events carry consistent flags.
        let command = key(&mut state, 0xE3, true);
        assert_eq!(command["f"].as_u64().unwrap(), FLAG_COMMAND);
        let c = key(&mut state, 0x06, true);
        assert_eq!(c["k"], 8);
        assert_eq!(c["f"].as_u64().unwrap(), FLAG_COMMAND);
        let up = key(&mut state, 0xE3, false);
        assert_eq!(up["f"].as_u64().unwrap(), 0);
        // Left shift + right shift keep Shift set until both are released.
        key(&mut state, 0xE1, true);
        key(&mut state, 0xE5, true);
        assert_eq!(
            key(&mut state, 0x04, true)["f"].as_u64().unwrap(),
            FLAG_SHIFT
        );
        key(&mut state, 0xE1, false);
        assert_eq!(
            key(&mut state, 0x04, true)["f"].as_u64().unwrap(),
            FLAG_SHIFT
        );
        key(&mut state, 0xE5, false);
        assert_eq!(key(&mut state, 0x04, true)["f"].as_u64().unwrap(), 0);
        // Caps Lock toggles once per press even when auto-repeat keys arrive.
        let on = key(&mut state, 0x39, true);
        assert_ne!(on["f"].as_u64().unwrap() & FLAG_CAPS_LOCK, 0);
        let again = key(&mut state, 0x39, true);
        assert_ne!(again["f"].as_u64().unwrap() & FLAG_CAPS_LOCK, 0);
        key(&mut state, 0x39, false);
        let off = key(&mut state, 0x39, true);
        assert_eq!(off["f"].as_u64().unwrap() & FLAG_CAPS_LOCK, 0);
    }

    #[test]
    fn resolves_client_resolution_and_refresh_rate_limits() {
        assert_eq!(
            SessionSettings::resolve(Some(1280), Some(720), Some(15), Some("h264")).unwrap(),
            SessionSettings {
                width: 1280,
                height: 720,
                fps: 15,
                local_cursor: false,
                codec: VideoCodec::H264,
            }
        );
        assert_eq!(
            SessionSettings::resolve(Some(0), Some(0), Some(30), None).unwrap(),
            SessionSettings {
                width: 0,
                height: 0,
                fps: 30,
                local_cursor: false,
                codec: VideoCodec::Jpeg,
            }
        );
        assert!(SessionSettings::resolve(None, None, None, Some("av1")).is_err());
        for fps in [90, 144] {
            let settings =
                SessionSettings::resolve(Some(0), Some(0), Some(fps), Some("h264")).unwrap();
            assert_eq!(settings.fps, fps);
        }
        for (width, height, fps) in [
            (Some(100), None, None),
            (None, Some(100), None),
            (None, None, Some(0)),
            (None, None, Some(145)),
            (Some(9000), None, None),
            (None, Some(5000), None),
        ] {
            assert!(
                SessionSettings::resolve(width, height, fps, None).is_err(),
                "{width:?} {height:?} {fps:?} should be rejected"
            );
        }
    }

    #[test]
    fn clipboard_requires_known_operation_and_request_id() {
        let mut state = InputState::default();
        let valid = br#"{"t":"fileClipboard","op":"read","id":1,"index":0}"#;
        let line = state.translate(valid).unwrap();
        assert_eq!(serde_json::from_str::<Value>(&line).unwrap()["index"], 0);
        assert!(
            state
                .translate(br#"{"t":"fileClipboard","op":"copy"}"#)
                .is_none()
        );
        assert!(
            state
                .translate(br#"{"t":"fileClipboard","op":"open","id":1}"#)
                .is_none()
        );
    }

    #[test]
    fn clamps_pointer_and_scroll_and_rejects_malformed_input() {
        let mut state = InputState::default();
        let pointer = state
            .translate(br#"{"t":"pointer","x":1.5,"y":-0.2,"b":7}"#)
            .unwrap();
        let value: Value = serde_json::from_str(&pointer).unwrap();
        assert_eq!(value, json!({"t":"pointer","x":1.0,"y":0.0,"b":7}));
        let scroll = state
            .translate(br#"{"t":"scroll","x":0.5,"y":0.5,"dx":40,"dy":-120}"#)
            .unwrap();
        let value: Value = serde_json::from_str(&scroll).unwrap();
        assert_eq!(value["dy"], -120.0);
        let keyframe = state.translate(br#"{"t":"keyframe"}"#).unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&keyframe).unwrap(),
            json!({"t":"keyframe"})
        );
        for invalid in [
            &b"not json"[..],
            br#"{"t":"pointer","x":1}"#,
            br#"{"t":"key","code":"a","down":true}"#,
            br#"{"t":"unknown"}"#,
        ] {
            assert!(state.translate(invalid).is_none());
        }
        assert!(
            state
                .translate(br#"{"t":"pointer","x":0.5,"y":0.5,"b":2}"#)
                .is_some()
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn ticket_reports_the_negotiated_codec() {
        let issued = ticket(
            Some(1280),
            Some(720),
            Some(8),
            Some("h264".to_string()),
            true,
        )
        .unwrap();
        assert_eq!(issued["codec"], "h264");
        assert_eq!(issued["width"], 1280);
        assert!(ticket(None, None, None, Some("av1".to_string()), false).is_err());
    }
}
