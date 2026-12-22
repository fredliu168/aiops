//! The capture worker owns the DCs and DIB for their entire lifetime.
use super::*;
use std::ptr::null_mut;
use windows_sys::Win32::{
    Graphics::Gdi::*,
    System::StationsAndDesktops::*,
    UI::{HiDpi::*, Input::KeyboardAndMouse::*, WindowsAndMessaging::*},
};

fn desktop_available() -> bool {
    // Do not follow the system onto a lock screen or secure desktop.
    let mut name = [0u16; 128];
    unsafe {
        let desktop = OpenInputDesktop(0, 0, DESKTOP_READOBJECTS);
        if desktop.is_null() {
            return false;
        }
        let ok = GetUserObjectInformationW(
            desktop,
            UOI_NAME,
            name.as_mut_ptr().cast(),
            size_of_val(&name) as u32,
            null_mut(),
        );
        CloseDesktop(desktop);
        ok != 0
            && String::from_utf16_lossy(&name)
                .trim_end_matches('\0')
                .eq_ignore_ascii_case("Default")
    }
}

struct Surface {
    screen: HDC,
    memory: HDC,
    bitmap: HBITMAP,
    previous: HGDIOBJ,
    pixels: *mut u8,
    source: (u32, u32),
    size: (u32, u32),
    rgb: Vec<u8>,
    first: bool,
}

impl Drop for Surface {
    fn drop(&mut self) {
        // Handles are initialized in acquisition order, including on errors.
        unsafe {
            if !self.previous.is_null() {
                SelectObject(self.memory, self.previous);
            }
            if !self.bitmap.is_null() {
                DeleteObject(self.bitmap);
            }
            if !self.memory.is_null() {
                DeleteDC(self.memory);
            }
            if !self.screen.is_null() {
                ReleaseDC(null_mut(), self.screen);
            }
        }
    }
}

impl Surface {
    fn new(source: (u32, u32), settings: SessionSettings) -> io::Result<Self> {
        let (w, h) = dimensions(source, settings)?;
        let mut surface = Self {
            screen: null_mut(),
            memory: null_mut(),
            bitmap: null_mut(),
            previous: null_mut(),
            pixels: null_mut(),
            source,
            size: (w, h),
            first: true,
            rgb: vec![0; w as usize * h as usize * 3],
        };
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w as i32,
                biHeight: -(h as i32), // top-down, 4 bytes/pixel, no row padding
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB,
                ..Default::default()
            },
            ..Default::default()
        };
        unsafe {
            surface.screen = GetDC(null_mut());
            if surface.screen.is_null() {
                return Err(io::Error::last_os_error());
            }
            surface.memory = CreateCompatibleDC(surface.screen);
            if surface.memory.is_null() {
                return Err(io::Error::last_os_error());
            }
            let mut data = null_mut();
            surface.bitmap = CreateDIBSection(
                surface.screen,
                &info,
                DIB_RGB_COLORS,
                &mut data,
                null_mut(),
                0,
            );
            if surface.bitmap.is_null() || data.is_null() {
                return Err(io::Error::last_os_error());
            }
            surface.pixels = data.cast();
            surface.previous = SelectObject(surface.memory, surface.bitmap);
            if surface.previous.is_null() {
                return Err(io::Error::last_os_error());
            }
            SetStretchBltMode(surface.memory, HALFTONE);
            SetBrushOrgEx(surface.memory, 0, 0, null_mut());
        }
        Ok(surface)
    }

    fn read(&mut self, sequence: u32) -> io::Result<Option<Frame>> {
        let (w, h) = self.size;
        // GdiFlush completes writes before we borrow the top-down BGRX DIB.
        // The bitmap remains selected on this thread until Surface::drop.
        let pixels = unsafe {
            if StretchBlt(
                self.memory,
                0,
                0,
                w as i32,
                h as i32,
                self.screen,
                0,
                0,
                self.source.0 as i32,
                self.source.1 as i32,
                SRCCOPY | CAPTUREBLT,
            ) == 0
                || GdiFlush() == 0
            {
                return Err(io::Error::other("Windows 屏幕采集失败，请确认桌面已解锁"));
            }
            std::slice::from_raw_parts(self.pixels, w as usize * h as usize * 4)
        };
        if !update_rgb(pixels, &mut self.rgb) && !self.first {
            return Ok(None);
        }
        self.first = false;
        Frame::encode(sequence, self.size, &self.rgb).map(Some)
    }
}

pub(super) fn capture(
    settings: SessionSettings,
    tx: &tokio::sync::mpsc::Sender<io::Result<Frame>>,
) -> io::Result<()> {
    // Dedicated thread, never returned to a thread pool. Metrics and screen
    // coordinates must both use physical pixels at non-100% display scaling.
    unsafe {
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    let interval = Duration::from_secs_f64(1.0 / settings.fps as f64);
    let mut surface: Option<Surface> = None;
    let mut sequence = 1u32;
    while !tx.is_closed() {
        let start = Instant::now();
        if !desktop_available() {
            return Err(io::Error::other(
                "请在已登录且解锁的 Windows 用户桌面中运行星巡，然后重新连接",
            ));
        }
        let source = unsafe {
            (
                GetSystemMetrics(SM_CXSCREEN) as u32,
                GetSystemMetrics(SM_CYSCREEN) as u32,
            )
        };
        if surface.as_ref().is_none_or(|s| s.source != source) {
            surface = Some(Surface::new(source, settings)?);
        }
        if let Some(frame) = surface.as_mut().unwrap().read(sequence)? {
            if tx.blocking_send(Ok(frame)).is_err() {
                break;
            }
            sequence = sequence.wrapping_add(1);
        }
        std::thread::sleep(interval.saturating_sub(start.elapsed()));
    }
    Ok(())
}

pub(super) fn send(event: Event) -> io::Result<()> {
    let mouse = |dw_flags, dx, dy, data| INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                dwFlags: dw_flags,
                mouseData: data,
                ..Default::default()
            },
        },
    };
    let input = match event {
        Event::Move(x, y) => mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE, x, y, 0),
        Event::Button(bit, down) => {
            let flags = match (bit, down) {
                (1, true) => MOUSEEVENTF_LEFTDOWN,
                (1, false) => MOUSEEVENTF_LEFTUP,
                (2, true) => MOUSEEVENTF_RIGHTDOWN,
                (2, false) => MOUSEEVENTF_RIGHTUP,
                (4, true) => MOUSEEVENTF_MIDDLEDOWN,
                (4, false) => MOUSEEVENTF_MIDDLEUP,
                _ => return Ok(()),
            };
            mouse(flags, 0, 0, 0)
        }
        Event::Wheel { horizontal, delta } => mouse(
            if horizontal {
                MOUSEEVENTF_HWHEEL
            } else {
                MOUSEEVENTF_WHEEL
            },
            0,
            0,
            delta as u32,
        ),
        Event::Key(code, down) => {
            let mut flags = KEYEVENTF_SCANCODE;
            if code >> 8 == 0xe0 {
                flags |= KEYEVENTF_EXTENDEDKEY;
            }
            if !down {
                flags |= KEYEVENTF_KEYUP;
            }
            INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wScan: code & 0xff,
                        dwFlags: flags,
                        ..Default::default()
                    },
                },
            }
        }
    };
    // Only normal user input. Windows enforces desktop and integrity checks.
    if unsafe { SendInput(1, &input, size_of::<INPUT>() as i32) } != 1 {
        return Err(io::Error::other(
            "Windows 拒绝键鼠输入，请确认桌面已解锁且目标窗口为普通权限",
        ));
    }
    Ok(())
}
