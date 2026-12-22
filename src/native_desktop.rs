//! Ticket lifetime, settings and ordered frame transport shared by native desktops.
use super::*;
#[cfg(target_os = "linux")]
use crate::linux_desktop::bridge;
#[cfg(target_os = "macos")]
use crate::mac_desktop::bridge;
#[cfg(windows)]
use crate::windows_desktop::bridge;
#[cfg(any(target_os = "macos", target_os = "linux", windows))]
use std::sync::LazyLock;
#[cfg(any(target_os = "macos", target_os = "linux", windows))]
use tokio::sync::Semaphore;

#[cfg(target_os = "linux")]
const PROTOCOL: &str = "linuxdesktop.aesgcm.v1";
#[cfg(target_os = "linux")]
const ENDPOINT: &str = "linux-desktop";
#[cfg(target_os = "macos")]
const PROTOCOL: &str = "macdesktop.aesgcm.v1";
#[cfg(windows)]
const PROTOCOL: &str = "windowsdesktop.aesgcm.v1";
#[cfg(target_os = "macos")]
const ENDPOINT: &str = "mac-desktop";
#[cfg(windows)]
const ENDPOINT: &str = "windows-desktop";
#[cfg(any(target_os = "macos", target_os = "linux", windows))]
const TICKET_TTL: Duration = Duration::from_secs(30);
#[cfg(any(target_os = "macos", target_os = "linux", windows))]
pub(super) const SESSION_LIMIT: Duration = Duration::from_secs(3600);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum VideoCodec {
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

    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::Jpeg => "jpeg",
            Self::H264 => "h264",
        }
    }
}

/// Capture size and frame pacing requested by one client session.
///
/// A zero width or height means "do not cap this axis": the helper then uses
/// the display's native pixel dimensions while preserving its aspect ratio.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct SessionSettings {
    pub(super) width: u32,
    pub(super) height: u32,
    pub(super) fps: u32,
    pub(super) codec: VideoCodec,
    pub(super) local_cursor: bool,
}

impl SessionSettings {
    pub(super) fn resolve(
        width: Option<u32>,
        height: Option<u32>,
        fps: Option<u32>,
        codec: Option<&str>,
    ) -> io::Result<Self> {
        let settings = Self {
            width: width.unwrap_or_else(|| configured("MAX_WIDTH", 1440)),
            height: height.unwrap_or_else(|| configured("MAX_HEIGHT", 0)),
            fps: fps.unwrap_or_else(|| configured("FPS", 8)),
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
    let prefix = match env::consts::OS {
        "windows" => "WINDOWS",
        "linux" => "LINUX",
        _ => "MAC",
    };
    env::var(format!("{prefix}_DESKTOP_{name}"))
        .ok()
        .and_then(|value| value.trim().parse().ok())
        .unwrap_or(default)
}

#[cfg(any(target_os = "macos", target_os = "linux", windows))]
struct Ticket {
    created: Instant,
    settings: SessionSettings,
}

#[cfg(any(target_os = "macos", target_os = "linux", windows))]
static TICKETS: LazyLock<Mutex<HashMap<String, Ticket>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
#[cfg(any(target_os = "macos", target_os = "linux", windows))]
static SLOTS: Semaphore = Semaphore::const_new(4);

#[cfg(any(target_os = "macos", target_os = "linux", windows))]
fn take_ticket(id: &str) -> Option<SessionSettings> {
    let entry = TICKETS.lock().unwrap().remove(id)?;
    (entry.created.elapsed() < TICKET_TTL).then_some(entry.settings)
}

#[cfg(unix)]
#[derive(Deserialize)]
pub(super) struct Request {
    width: Option<u32>,
    height: Option<u32>,
    fps: Option<u32>,
    codec: Option<String>,
    #[serde(default)]
    local_cursor: bool,
}

#[cfg(unix)]
impl Request {
    pub(super) fn issue(self, platform: &str) -> io::Result<Value> {
        if platform != env::consts::OS {
            return Err(io::Error::other("原生桌面类型与服务器系统不匹配"));
        }
        #[cfg(target_os = "linux")]
        crate::linux_desktop::check_session()?;
        ticket(
            self.width,
            self.height,
            self.fps,
            self.codec,
            self.local_cursor,
        )
    }
}

/// Issue a one-time WebSocket ticket for a native desktop session.
pub(super) fn ticket(
    width: Option<u32>,
    height: Option<u32>,
    fps: Option<u32>,
    codec: Option<String>,
    local_cursor: bool,
) -> io::Result<Value> {
    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    let _ = (width, height, fps, codec, local_cursor);
    #[cfg(any(target_os = "macos", target_os = "linux", windows))]
    {
        let mut settings = SessionSettings::resolve(width, height, fps, codec.as_deref())?;
        if cfg!(windows) && settings.codec != VideoCodec::Jpeg {
            return Err(io::Error::other("Windows 桌面仅支持 JPEG"));
        }
        settings.local_cursor = local_cursor;
        let mut tickets = TICKETS.lock().unwrap();
        tickets.retain(|_, ticket| ticket.created.elapsed() < TICKET_TTL);
        if tickets.len() >= 64 {
            return Err(io::Error::other("原生桌面连接请求过多，请稍后再试"));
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
    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    {
        Err(io::Error::other("此平台不支持原生桌面，请使用 RDP 或 VNC"))
    }
}

#[cfg(any(target_os = "macos", target_os = "linux", windows))]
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
    let Some(settings) = take_ticket(ticket) else {
        return StatusCode::GONE.into_response();
    };
    let Ok(salt) = hex::decode(ticket).and_then(|bytes| {
        <[u8; 32]>::try_from(bytes).map_err(|_| hex::FromHexError::InvalidStringLength)
    }) else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    let Ok(slot) = SLOTS.try_acquire() else {
        return StatusCode::TOO_MANY_REQUESTS.into_response();
    };
    let channel = |direction| {
        channel::Channel::new(
            &app.secret,
            &salt,
            format!("api-ssh/v1/{ENDPOINT}/{direction}").as_bytes(),
        )
    };
    let mut outgoing = channel("s2c");
    let mut incoming = channel("c2s");
    #[cfg(target_os = "linux")]
    let max_message = crate::linux_desktop::MAX_MESSAGE;
    #[cfg(target_os = "macos")]
    let max_message = 1024 * 1024;
    #[cfg(windows)]
    let max_message = 4096;
    ws.protocols([PROTOCOL])
        .max_message_size(max_message)
        .on_upgrade(move |socket| async move {
            let _slot = slot;
            bridge(socket, &mut outgoing, &mut incoming, settings).await;
        })
}

pub(super) fn error_payload(code: &str, message: &str) -> Vec<u8> {
    let mut payload = vec![1];
    payload.extend_from_slice(
        json!({"t": "error", "code": code, "message": message})
            .to_string()
            .as_bytes(),
    );
    payload
}

#[cfg(any(target_os = "macos", target_os = "linux", windows))]
pub(super) async fn send_payload(
    socket: &mut WebSocket,
    channel: &mut channel::Channel,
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

#[cfg(all(test, any(target_os = "macos", target_os = "linux", windows)))]
#[test]
fn native_tickets_are_single_use_and_expire() {
    let issue = || {
        ticket(Some(1440), Some(0), Some(8), None, true).unwrap()["session"]
            .as_str()
            .unwrap()
            .to_owned()
    };
    let live = issue();
    assert!(take_ticket(&live).is_some());
    assert!(take_ticket(&live).is_none());
    let stale = issue();
    TICKETS.lock().unwrap().get_mut(&stale).unwrap().created -= TICKET_TTL;
    assert!(take_ticket(&stale).is_none());
}
