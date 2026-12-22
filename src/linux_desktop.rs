//! Capture the current user's X11 root window and control that same X server.
//! All blocking X11 requests and encoding run on one worker per session.
use super::*;
use crate::native_desktop::{SESSION_LIMIT, SessionSettings, error_payload, send_payload};
use input::{Controller, Input};
use std::sync::mpsc::{self, RecvTimeoutError};
use video::Video;
use x11rb::{
    connection::Connection,
    protocol::{
        Event,
        damage::{ConnectionExt as _, ReportLevel},
        xproto::{ConnectionExt as _, ImageFormat, ImageOrder},
    },
    rust_connection::RustConnection,
};

mod clipboard;
mod input;
#[cfg(test)]
mod tests;
mod video;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

// JSON escapes can expand a byte to six characters. Allow the envelope too.
pub(super) const MAX_MESSAGE: usize = 6 * clipboard::MAX_TEXT + 4096;

pub(super) fn check_session() -> io::Result<()> {
    let session = env::var("XDG_SESSION_TYPE").unwrap_or_default();
    if session == "wayland" || (session != "x11" && env::var_os("WAYLAND_DISPLAY").is_some()) {
        return Err(io::Error::other(
            "暂不支持 Wayland，请登录 Xorg 桌面并在该会话中启动星巡服务端",
        ));
    }
    let display = env::var("DISPLAY").unwrap_or_default();
    if !(display.starts_with(':') || display.starts_with("unix:") || display.starts_with("unix/:"))
    {
        return Err(io::Error::other(
            "未找到本机 X11 桌面，请在已登录的 Linux 图形会话中启动星巡服务端",
        ));
    }
    Ok(())
}

// XDamage lets a static desktop go idle. On older servers without the
// extension, sample the display at the requested frame rate instead.
fn subscribe(conn: &RustConnection, root: u32) -> Result<u32> {
    conn.damage_query_version(1, 1)?.reply()?;
    let id = conn.generate_id()?;
    conn.damage_create(id, root, ReportLevel::NON_EMPTY)?
        .check()?;
    Ok(id)
}

fn capture(
    display: Option<&str>,
    settings: SessionSettings,
    inputs: mpsc::Receiver<Input>,
    frames: &tokio::sync::mpsc::Sender<Vec<u8>>,
) -> Result<()> {
    let (conn, index) = RustConnection::connect(display)
        .map_err(|_| "无法连接 X11，请检查服务账号的 DISPLAY 和 XAUTHORITY")?;
    if conn.query_extension(b"XWAYLAND")?.reply()?.present {
        return Err("XWayland 无法共享完整桌面，请使用 Xorg 会话".into());
    }
    let setup = conn.setup();
    let screen = &setup.roots[index];
    let root = screen.root;
    let bgrx = setup.image_byte_order == ImageOrder::LSB_FIRST
        && setup
            .pixmap_formats
            .iter()
            .any(|f| f.depth == screen.root_depth && f.bits_per_pixel == 32)
        && screen
            .allowed_depths
            .iter()
            .flat_map(|d| &d.visuals)
            .any(|v| {
                v.visual_id == screen.root_visual
                    && (v.red_mask, v.green_mask, v.blue_mask) == (0xff0000, 0xff00, 0xff)
            });
    if !bgrx {
        return Err("不支持此 X11 像素格式，请使用 24 位真彩色桌面".into());
    }

    let mut controller = Controller::new(&conn, root);
    let mut clipboard = if controller.available {
        clipboard::Clipboard::new(&conn, root).ok()
    } else {
        None
    };
    let damage = subscribe(&conn, root).ok();
    let mut dirty = true;
    let mut idr = false;
    let (w, h) = (screen.width_in_pixels, screen.height_in_pixels);
    let size = (u32::from(w), u32::from(h));
    if w.max(h) > i16::MAX as u16 || size.0 * size.1 > 7680 * 4320 {
        return Err("X11 桌面过大，请降低主机分辨率".into());
    }
    let mut video = Video::new(size, settings)?;
    let interval = Duration::from_secs_f64(1.0 / f64::from(settings.fps));
    let mut next = Instant::now();

    let mut pasting_until = next;
    while !frames.is_closed() {
        // Even when encoding takes longer than the requested frame interval,
        // drain queued input before capturing again. Bound the batch so that
        // continuous mouse movement cannot starve the next picture.
        for _ in 0..64 {
            let now = Instant::now();
            let mut wait = next.saturating_duration_since(now);
            if now < pasting_until {
                wait = wait.min(Duration::from_millis(10));
            }
            match inputs.recv_timeout(wait) {
                Ok(Input::Keyframe) => idr = true,
                Ok(Input::Paste { text, shift }) => {
                    if let Some(clip) = &mut clipboard {
                        clip.publish(&conn, text)?;
                        controller.paste(shift)?;
                        pasting_until = Instant::now() + Duration::from_secs(1);
                    }
                }
                Ok(event) => controller.apply(event, (w, h))?,
                Err(RecvTimeoutError::Disconnected) => return Ok(()),
                Err(RecvTimeoutError::Timeout) => break,
            }
        }
        // Serve selection requests even on an idle display or a slow link.
        while let Some(event) = conn.poll_for_event()? {
            if matches!(event, Event::DamageNotify(_)) {
                dirty = true;
            } else if let Some(clip) = &mut clipboard {
                clip.event(&conn, &event)?;
            }
        }
        if Instant::now() < next || frames.is_closed() {
            continue;
        }
        next = Instant::now() + interval;
        if frames.capacity() == 0 || (damage.is_some() && !dirty && !idr) {
            continue;
        }
        if let Some(id) = damage {
            conn.damage_subtract(id, 0u32, 0u32)?;
        }
        dirty = false;
        let geometry = conn.get_geometry(root)?.reply()?;
        if (geometry.width, geometry.height) != (w, h) {
            // Use the client's reconnect path to update both texture and input.
            return Err("Linux 显示器尺寸已改变，正在重新连接".into());
        }
        let pixels = conn
            .get_image(ImageFormat::Z_PIXMAP, root, 0, 0, w, h, u32::MAX)?
            .reply()?;
        let Some(payload) = video.encode(size, pixels.data, idr)? else {
            // Rate control skipped the picture. Retry even if XDamage goes
            // quiet, or the viewer could miss the last update to the screen.
            dirty = true;
            continue;
        };
        idr = false;
        if video.first_frame() {
            let mut hello = vec![1];
            hello.extend_from_slice(&serde_json::to_vec(&json!({
                "t":"hello", "platform":"linux", "codec":video.codec().as_str(),
                "width":video.size.0, "height":video.size.1,
                "localCursor":true, "accessibility":controller.available, "fileClipboard":false,
                "textPaste":clipboard.is_some(),
            }))?);
            if frames.blocking_send(hello).is_err() {
                break;
            }
        }
        if frames.blocking_send(payload).is_err() {
            break;
        }
    }
    Ok(())
}

pub(super) async fn bridge(
    mut socket: WebSocket,
    outgoing: &mut channel::Channel,
    incoming: &mut channel::Channel,
    settings: SessionSettings,
) {
    let (commands, inputs) = mpsc::sync_channel(256);
    let (tx, mut frames) = tokio::sync::mpsc::channel(1);
    let worker = thread::Builder::new()
        .name("linux-desktop".into())
        .spawn(move || {
            if let Err(error) = capture(None, settings, inputs, &tx) {
                let _ = tx.blocking_send(error_payload("desktop", &error.to_string()));
            }
        });
    if worker.is_err() {
        let _ = send_payload(
            &mut socket,
            outgoing,
            error_payload("capture", "无法启动 Linux 桌面采集"),
        )
        .await;
        return;
    }
    let expiry = tokio::time::sleep(SESSION_LIMIT);
    tokio::pin!(expiry);
    let mut ready = false;
    loop {
        tokio::select! {
            _ = &mut expiry => break,
            frame = frames.recv() => {
                let Some(frame) = frame else { break };
                if send_payload(&mut socket, outgoing, frame).await.is_err() { break; }
                ready = true;
            }
            msg = socket.recv() => match msg {
                Some(Ok(Message::Binary(data))) if ready => {
                    let Ok(plain) = incoming.open(&data) else { break };
                    let Ok(input) = serde_json::from_slice::<Input>(&plain) else { continue };
                    if let Input::Paste { text, .. } = &input {
                        if text.is_empty() || text.len() > clipboard::MAX_TEXT || text.contains('\0') {
                            continue;
                        }
                    }
                    // Never silently drop a key-up or button release on overload.
                    if commands.try_send(input).is_err() { break; }
                }
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => {}
                _ => break,
            }
        }
    }
    drop(frames);
    drop(commands);
    let _ = tokio::time::timeout(Duration::from_secs(1), socket.send(Message::Close(None))).await;
}
