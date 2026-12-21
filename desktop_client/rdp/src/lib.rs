//! All handles are owned by one Dart isolate. The RDP runtime only shares the
//! latest output with it; a slow UI never queues a backlog of desktop images.
use ironrdp_client::{
    config::{ConfigBuilder, Destination},
    output_channel::output_channel,
    rdp::{RdpClient, RdpInputEvent, RdpInputSender, RdpOutputEvent},
};
use ironrdp_input::{Database, MouseButton, MousePosition, Operation, Scancode};
use ironrdp_pdu::rdp::capability_sets::MajorPlatformType;
use ironrdp_tls::CertificateValidation;
use sha2::{Digest, Sha256};
use std::{
    ffi::{CStr, c_char},
    sync::{Arc, Mutex, mpsc},
    time::Duration,
};
use tokio::runtime::Builder;

enum Output {
    Image(Vec<u32>, u16, u16),
    Certificate(Vec<u8>),
    Failed,
    End,
}

pub struct Session {
    pending: Arc<Mutex<Option<Output>>>,
    current: Option<Output>,
    input: RdpInputSender,
    db: Database,
    decision: mpsc::SyncSender<bool>,
}

// SAFETY: Dart passes valid NUL-terminated UTF-8 strings for this call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xx_rdp_open(
    port: u16,
    host: *const c_char,
    user: *const c_char,
    pass: *const c_char,
) -> *mut Session {
    let read = |p| unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
    let username = read(user);
    let host = read(host);
    let pending = Arc::new(Mutex::new(None));
    let cert = Arc::clone(&pending);
    let (decision, rx) = mpsc::sync_channel(1);
    let rx = Mutex::new(rx);
    let mut builder = ConfigBuilder::new()
        .with_destination(Destination::from_parts(host, 3389))
        .with_initial_tcp_destination(Destination::from_parts("127.0.0.1", port))
        .with_client_name("Xingxun")
        .with_client_build(1)
        .with_client_dir("Xingxun")
        .with_platform(MajorPlatformType::UNSPECIFIED)
        .with_desktop_width(1440)
        .with_desktop_height(900)
        .with_credssp(true)
        .with_tls(true)
        .with_connection_timeout(Duration::from_secs(90))
        .with_certificate_validation(CertificateValidation::Strict)
        .with_certificate_validation_callback(Arc::new(move |der, _, _| {
            *cert.lock().unwrap() = Some(Output::Certificate(Sha256::digest(der).to_vec()));
            rx.lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(60))
                .unwrap_or(false)
        }))
        .with_password(read(pass));
    if let Some((domain, name)) = username.split_once('\\') {
        builder = builder.with_domain(domain).with_username(name);
    } else {
        builder = builder.with_username(username);
    }
    let Ok(config) = builder.build() else {
        return std::ptr::null_mut();
    };
    let (tx, mut events) = output_channel(16);
    let client = RdpClient::new(config, tx);
    let input = client.input_sender();
    let state = Arc::clone(&pending);
    let worker = std::thread::Builder::new()
        .name("xingxun-rdp".into())
        .spawn(move || {
            let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
            let Ok(rt) = Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
            else {
                *state.lock().unwrap() = Some(Output::Failed);
                return;
            };
            tokio::task::LocalSet::new().block_on(&rt, async {
                let task = tokio::task::spawn_local(client.run());
                let end = loop {
                    match events.recv().await {
                        Some(RdpOutputEvent::Image {
                            mut buffer,
                            width,
                            height,
                        }) => {
                            let size = usize::from(width.get()) * usize::from(height.get());
                            if size > 16777216 || buffer.len() != size {
                                break Output::Failed;
                            }
                            for pixel in &mut buffer {
                                *pixel |= 0xff000000;
                            }
                            *state.lock().unwrap() =
                                Some(Output::Image(buffer, width.get(), height.get()));
                        }
                        Some(
                            RdpOutputEvent::ConnectionFailure(_)
                            | RdpOutputEvent::ServerRedirected { .. }
                            | RdpOutputEvent::Terminated(Err(_)),
                        ) => break Output::Failed,
                        Some(RdpOutputEvent::Terminated(Ok(_))) | None => break Output::End,
                        _ => {}
                    }
                };
                task.abort();
                *state.lock().unwrap() = Some(end);
            });
        });
    if worker.is_err() {
        return std::ptr::null_mut();
    }
    Box::into_raw(Box::new(Session {
        pending,
        current: None,
        input,
        db: Database::new(),
        decision,
    }))
}

// The returned bytes are borrowed until the next poll or close. Dart copies
// them before yielding. Status 1 = BGRA frame, 2 = SHA-256 fingerprint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xx_rdp_poll(
    session: &mut Session,
    data: &mut *const u8,
    width: &mut u16,
    height: &mut u16,
) -> i32 {
    session.current = session.pending.lock().unwrap().take();
    match &session.current {
        Some(Output::Image(buf, w, h)) => {
            *width = *w;
            *height = *h;
            *data = buf.as_ptr().cast();
            1
        }
        Some(Output::Certificate(bytes)) => {
            *data = bytes.as_ptr();
            2
        }
        Some(Output::Failed) => -1,
        Some(Output::End) => -2,
        None => 0,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn xx_rdp_input(session: &mut Session, kind: u16, value: u16, x: u16, y: u16) {
    use Operation::*;
    let db = &mut session.db;
    let events = match kind {
        0 => {
            let mut ops = vec![MouseMove(MousePosition { x, y })];
            for (bit, b) in [
                (1, MouseButton::Left),
                (2, MouseButton::Middle),
                (4, MouseButton::Right),
            ] {
                let pressed = value & bit != 0;
                if db.is_mouse_button_pressed(b) != pressed {
                    ops.push(if pressed {
                        MouseButtonPressed(b)
                    } else {
                        MouseButtonReleased(b)
                    });
                }
            }
            if value & 24 != 0 {
                ops.push(WheelRotations(ironrdp_input::WheelRotations {
                    is_vertical: true,
                    rotation_units: if value & 8 != 0 { 120 } else { -120 },
                }));
            }
            db.apply(ops)
        }
        1 => db.apply([KeyPressed(Scancode::from_u16(value))]),
        2 => db.apply([KeyReleased(Scancode::from_u16(value))]),
        3 => db.release_all(),
        4 => {
            let _ = session.decision.try_send(value != 0);
            return;
        }
        _ => return,
    };
    if !events.is_empty()
        && session
            .input
            .try_send(RdpInputEvent::FastPath(events))
            .is_err()
    {
        session.input.request_close();
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn xx_rdp_close(ptr: *mut Session) {
    let session = unsafe { Box::from_raw(ptr) };
    let _ = session.decision.try_send(false);
    session.input.request_close();
}

// Some Apple linker versions leave the Mach-O string table unaligned if
// the indirect symbol table has an odd length. The build hook can request
// one additional GOT entry on affected toolchains.
#[cfg(all(target_os = "macos", feature = "align-linkedit"))]
#[unsafe(no_mangle)]
pub extern "C" fn xx_core_foundation_version() -> f64 {
    unsafe extern "C" {
        static kCFCoreFoundationVersionNumber: f64;
    }
    unsafe { kCFCoreFoundationVersionNumber }
}
