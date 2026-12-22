//! Desktop-only Windows host. No shell, file system or general TCP proxy.
use super::*;
use crate::native_desktop::{self, SessionSettings};
use image::{ExtendedColorType, codecs::jpeg::JpegEncoder};

#[cfg(windows)]
mod win32;

#[cfg(windows)]
pub(super) fn read_key() -> io::Result<String> {
    if let Some(path) = env::var_os("KEY_FILE") {
        return fs::read_to_string(path);
    }
    let base = env::var_os("LOCALAPPDATA").ok_or_else(|| io::Error::other("请设置 KEY_FILE"))?;
    let path = std::path::PathBuf::from(base)
        .join("Xingxun")
        .join("desktop.key");
    let key = load_or_create_key(&path)?;
    eprintln!("Windows desktop key file: {}", path.display());
    Ok(key)
}

fn load_or_create_key(path: &std::path::Path) -> io::Result<String> {
    use std::io::Write;
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    match fs::File::create_new(path) {
        Ok(mut file) => {
            let key = random_id();
            file.write_all(key.as_bytes())?;
            Ok(key)
        }
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => fs::read_to_string(path),
        Err(error) => Err(error),
    }
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum Request {
    ServerStatus,
    WindowsDesktop {
        width: Option<u32>,
        height: Option<u32>,
        fps: Option<u32>,
        codec: Option<String>,
    },
    BrowserProxyTickets {
        count: u8,
    },
    BrowserProxy {
        host: String,
        port: u16,
    },
}

pub(super) fn operate(plain: &[u8]) -> io::Result<Value> {
    match serde_json::from_slice(plain).map_err(|_| io::Error::other("请求格式无效"))? {
        Request::ServerStatus => Ok(json!({
            "platform": "windows", "desktopOnly": true,
            "serverVersion": env!("CARGO_PKG_VERSION"),
            "host": env::var("COMPUTERNAME").unwrap_or_else(|_| "Windows".into()),
        })),
        Request::WindowsDesktop {
            width,
            height,
            fps,
            codec,
        } => native_desktop::ticket(width, height, fps, codec, true),
        Request::BrowserProxyTickets { count } => browser_proxy::batch(count),
        Request::BrowserProxy { host, port } => browser_proxy::ticket(host, port),
    }
}

fn dimensions((w, h): (u32, u32), settings: SessionSettings) -> io::Result<(u32, u32)> {
    if w == 0 || h == 0 {
        return Err(io::Error::other("无法获取 Windows 主显示器尺寸"));
    }
    let mut scale = 1.0_f64;
    if settings.width > 0 {
        scale = scale.min(settings.width as f64 / w as f64);
    }
    if settings.height > 0 {
        scale = scale.min(settings.height as f64 / h as f64);
    }
    let fit = |n| (n as f64 * scale).round().max(1.0) as u32;
    let size = (fit(w), fit(h));
    if size.0 as u64 * size.1 as u64 > 7680 * 4320 {
        return Err(io::Error::other("画面过大，请选择较低的分辨率"));
    }
    Ok(size)
}

/// Ignore the unused DIB alpha byte. Do not encode or send identical frames.
fn update_rgb(pixels: &[u8], rgb: &mut [u8]) -> bool {
    let mut changed = false;
    for (bgrx, dest) in pixels.chunks_exact(4).zip(rgb.chunks_exact_mut(3)) {
        let color = [bgrx[2], bgrx[1], bgrx[0]];
        changed |= dest != color;
        dest.copy_from_slice(&color);
    }
    changed
}

struct Frame {
    size: (u32, u32),
    payload: Vec<u8>,
}

impl Frame {
    fn encode(sequence: u32, size: (u32, u32), rgb: &[u8]) -> io::Result<Self> {
        let (w, h) = size;
        let mut payload = vec![2];
        for n in [sequence, w, h] {
            payload.extend_from_slice(&n.to_be_bytes());
        }
        JpegEncoder::new_with_quality(&mut payload, 75)
            .encode(rgb, w, h, ExtendedColorType::Rgb8)
            .map_err(io::Error::other)?;
        Ok(Self { size, payload })
    }

    fn hello(&self) -> Vec<u8> {
        let mut payload = vec![1];
        payload.extend_from_slice(
            json!({
                "t":"hello", "platform":"windows", "codec":"jpeg",
                "width":self.size.0, "height":self.size.1,
                "localCursor":true, "accessibility":true, "fileClipboard":false,
            })
            .to_string()
            .as_bytes(),
        );
        payload
    }
}

#[derive(Deserialize)]
#[serde(tag = "t", rename_all = "lowercase")]
enum Input {
    Pointer { x: f64, y: f64, b: u8 },
    Scroll { x: f64, y: f64, dx: f64, dy: f64 },
    Key { code: u16, down: bool },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Event {
    Move(i32, i32),
    Button(u8, bool),
    Wheel { horizontal: bool, delta: i32 },
    Key(u16, bool),
}

struct Controller<F: FnMut(Event) -> io::Result<()>> {
    emit: F,
    keys: Vec<u16>,
    buttons: u8,
    wheel: [f64; 2],
}

impl<F: FnMut(Event) -> io::Result<()>> Controller<F> {
    fn new(emit: F) -> Self {
        Self {
            emit,
            keys: Vec::new(),
            buttons: 0,
            wheel: [0.0; 2],
        }
    }

    fn apply(&mut self, bytes: &[u8]) -> io::Result<()> {
        let Ok(input) = serde_json::from_slice::<Input>(bytes) else {
            return Ok(());
        };
        let absolute = |v: f64| (v.clamp(0.0, 1.0) * 65535.0).round() as i32;
        match input {
            Input::Pointer { x, y, b } if b <= 7 => {
                (self.emit)(Event::Move(absolute(x), absolute(y)))?;
                for bit in [1, 2, 4] {
                    if (b ^ self.buttons) & bit != 0 {
                        (self.emit)(Event::Button(bit, b & bit != 0))?;
                        self.buttons ^= bit;
                    }
                }
            }
            Input::Scroll { x, y, dx, dy } => {
                (self.emit)(Event::Move(absolute(x), absolute(y)))?;
                // The native wire format uses left/up positive, Win32 right/up.
                for (axis, value) in [-dx, dy].into_iter().enumerate() {
                    self.wheel[axis] += value.clamp(-2000.0, 2000.0);
                    let delta = self.wheel[axis].trunc() as i32;
                    if delta != 0 {
                        self.wheel[axis] -= delta as f64;
                        (self.emit)(Event::Wheel {
                            horizontal: axis == 0,
                            delta,
                        })?;
                    }
                }
            }
            // Only set-1 make codes, optionally prefixed with E0. Key-up
            // and extended-key flags are created locally, never on the wire.
            Input::Key { code, down } if matches!(code, 1..=0x7f | 0xe001..=0xe07f) => {
                let held = self.keys.contains(&code);
                if down || held {
                    (self.emit)(Event::Key(code, down))?;
                    if !down {
                        self.keys.retain(|k| *k != code);
                    } else if !held {
                        self.keys.push(code);
                    }
                }
            }
            _ => {}
        }
        Ok(())
    }
}

impl<F: FnMut(Event) -> io::Result<()>> Drop for Controller<F> {
    fn drop(&mut self) {
        for bit in [1, 2, 4] {
            if self.buttons & bit != 0 {
                let _ = (self.emit)(Event::Button(bit, false));
            }
        }
        for &code in self.keys.iter().rev() {
            let _ = (self.emit)(Event::Key(code, false));
        }
    }
}

#[cfg(windows)]
pub(super) async fn bridge(
    mut socket: WebSocket,
    outgoing: &mut channel::Channel,
    incoming: &mut channel::Channel,
    settings: SessionSettings,
) {
    use native_desktop::{SESSION_LIMIT, error_payload, send_payload};
    // Keep all GDI objects on one thread. A bounded queue backpressures the
    // encoder and dropping the receiver stops the worker on every exit path.
    let (tx, mut frames) = tokio::sync::mpsc::channel(1);
    let worker = std::thread::Builder::new()
        .name("desktop-capture".into())
        .spawn(move || {
            if let Err(error) = win32::capture(settings, &tx) {
                let _ = tx.blocking_send(Err(error));
            }
        });
    if worker.is_err() {
        let _ = send_payload(
            &mut socket,
            outgoing,
            error_payload("capture", "无法启动屏幕采集"),
        )
        .await;
        return;
    }
    eprintln!("Windows desktop session started");
    let mut controller = Controller::new(win32::send);
    let mut ready = false;
    let expiry = tokio::time::sleep(SESSION_LIMIT);
    tokio::pin!(expiry);
    loop {
        tokio::select! {
            _ = &mut expiry => break,
            frame = frames.recv() => {
                let Some(frame) = frame else { break };
                let frame = match frame {
                    Ok(frame) => frame,
                    Err(error) => {
                        let _ = send_payload(&mut socket, outgoing, error_payload("capture", &error.to_string())).await;
                        break;
                    }
                };
                if !ready {
                    if send_payload(&mut socket, outgoing, frame.hello()).await.is_err() { break; }
                    ready = true;
                }
                if send_payload(&mut socket, outgoing, frame.payload).await.is_err() { break; }
            }
            msg = socket.recv() => match msg {
                Some(Ok(Message::Binary(bytes))) if ready => {
                    let Ok(plain) = incoming.open(&bytes) else { break; };
                    if let Err(error) = controller.apply(&plain) {
                        let _ = send_payload(&mut socket, outgoing, error_payload("input", &error.to_string())).await;
                        break;
                    }
                }
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => {}
                _ => break,
            }
        }
    }
    drop(controller);
    drop(frames);
    eprintln!("Windows desktop session ended");
    let _ = tokio::time::timeout(Duration::from_secs(1), socket.send(Message::Close(None))).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_launch_creates_a_persistent_key_without_overwriting_files() {
        let dir = env::temp_dir().join(random_id());
        let path = dir.join("desktop.key");
        let key = load_or_create_key(&path).unwrap();
        assert_eq!(hex::decode(&key).unwrap().len(), 32);
        assert_eq!(load_or_create_key(&path).unwrap(), key);
        fs::write(&path, "existing").unwrap();
        assert_eq!(load_or_create_key(&path).unwrap(), "existing");
        fs::remove_file(path).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn windows_login_only_exposes_desktop_operations() {
        let status = operate(br#"{"op":"serverstatus"}"#).unwrap();
        assert_eq!(status["platform"], "windows");
        assert_eq!(status["desktopOnly"], true);
        assert!(operate(br#"{"op":"shell","command":"dir"}"#).is_err());
        assert!(operate(br#"{"op":"macdesktop"}"#).is_err());
        assert!(operate(br#"{"op":"windowsdesktop","fps":0}"#).is_err());
    }

    #[cfg(windows)]
    #[test]
    fn windows_ticket_uses_jpeg_and_its_own_protocol() {
        let ticket =
            operate(br#"{"op":"windowsdesktop","width":960,"height":540,"fps":15}"#).unwrap();
        assert_eq!(ticket["protocol"], "windowsdesktop.aesgcm.v1");
        assert_eq!(ticket["codec"], "jpeg");
        assert_eq!(ticket["width"], 960);
        assert_eq!(ticket["fps"], 15);
        assert!(operate(br#"{"op":"windowsdesktop","codec":"h264"}"#).is_err());
    }

    #[test]
    fn fits_portrait_landscape_and_native_without_upscaling() {
        let settings = SessionSettings::resolve(Some(1280), Some(720), Some(15), None).unwrap();
        assert_eq!(dimensions((2560, 1440), settings).unwrap(), (1280, 720));
        assert_eq!(dimensions((1080, 1920), settings).unwrap(), (405, 720));
        assert_eq!(dimensions((800, 600), settings).unwrap(), (800, 600));
        assert!(dimensions((0, 600), settings).is_err());
        let native = SessionSettings::resolve(Some(0), Some(0), Some(8), None).unwrap();
        assert_eq!(dimensions((3840, 2160), native).unwrap(), (3840, 2160));
        assert!(dimensions((16000, 9000), native).is_err());
    }

    #[test]
    fn converts_bgrx_and_skips_static_frames() {
        let mut rgb = [0u8; 6];
        assert!(update_rgb(&[1, 2, 3, 0, 4, 5, 6, 255], &mut rgb));
        assert_eq!(rgb, [3, 2, 1, 6, 5, 4]);
        assert!(!update_rgb(&[1, 2, 3, 255, 4, 5, 6, 0], &mut rgb));
    }

    #[test]
    fn handshake_and_big_endian_header_match_the_encoded_image() {
        let frame = Frame::encode(257, (16, 8), &[125; 16 * 8 * 3]).unwrap();
        let hello = frame.hello();
        assert_eq!(hello[0], 1);
        let msg: Value = serde_json::from_slice(&hello[1..]).unwrap();
        assert_eq!(msg["platform"], "windows");
        assert_eq!(msg["localCursor"], true);
        assert_eq!(msg["width"], 16);
        assert_eq!(msg["height"], 8);
        assert_eq!(
            &frame.payload[..13],
            &[2, 0, 0, 1, 1, 0, 0, 0, 16, 0, 0, 0, 8]
        );
        let image = image::load_from_memory(&frame.payload[13..]).unwrap();
        assert_eq!((image.width(), image.height()), frame.size);
    }

    fn events(messages: &[&str]) -> Vec<Event> {
        let mut events = Vec::new();
        let mut controller = Controller::new(|e| {
            events.push(e);
            Ok(())
        });
        for message in messages {
            controller.apply(message.as_bytes()).unwrap();
        }
        drop(controller);
        events
    }

    #[test]
    fn repeats_and_disconnect_release_only_keys_pressed_by_this_session() {
        assert_eq!(
            events(&[
                r#"{"t":"key","code":29,"down":false}"#,
                r#"{"t":"key","code":57373,"down":true}"#,
                r#"{"t":"key","code":30,"down":true}"#,
                r#"{"t":"key","code":30,"down":true}"#,
                r#"{"t":"key","code":65535,"down":true}"#,
                r#"{"t":"pointer","x":1.1,"y":-1,"b":5}"#,
                r#"{"t":"pointer","x":0.5,"y":0.5,"b":1}"#,
            ]),
            [
                Event::Key(0xe01d, true),
                Event::Key(30, true),
                Event::Key(30, true),
                Event::Move(65535, 0),
                Event::Button(1, true),
                Event::Button(4, true),
                Event::Move(32768, 32768),
                Event::Button(4, false),
                Event::Button(1, false),
                Event::Key(30, false),
                Event::Key(0xe01d, false),
            ]
        );
        assert!(
            events(&[
                "",
                "{}",
                r#"{"t":"pointer","x":0,"b":1}"#,
                r#"{"t":"fileClipboard","op":"read"}"#
            ])
            .is_empty()
        );
    }

    #[test]
    fn wheel_preserves_direction_and_accumulates_fractional_deltas() {
        assert_eq!(
            events(&[
                r#"{"t":"scroll","x":0,"y":1,"dx":-0.5,"dy":-120}"#,
                r#"{"t":"scroll","x":0,"y":1,"dx":-0.5,"dy":0}"#,
            ]),
            [
                Event::Move(0, 65535),
                Event::Wheel {
                    horizontal: false,
                    delta: -120
                },
                Event::Move(0, 65535),
                Event::Wheel {
                    horizontal: true,
                    delta: 1
                },
            ]
        );
    }
}
