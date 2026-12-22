use super::*;
use x11rb::protocol::xproto::{
    BUTTON_PRESS_EVENT, BUTTON_RELEASE_EVENT, KEY_PRESS_EVENT, KEY_RELEASE_EVENT,
    MOTION_NOTIFY_EVENT,
};
use x11rb::protocol::xtest::ConnectionExt;

#[derive(Deserialize)]
#[serde(tag = "t", rename_all = "lowercase")]
pub(super) enum Input {
    Pointer {
        x: f64,
        y: f64,
        b: u8,
    },
    Scroll {
        x: f64,
        y: f64,
        dx: f64,
        dy: f64,
    },
    Key {
        code: u8,
        down: bool,
    },
    Paste {
        text: String,
        #[serde(default)]
        shift: bool,
    },
    Keyframe,
}

// Wire bits are left, right, middle. X11 button numbers are left, middle, right.
const BUTTONS: [(u8, u8); 3] = [(1, 1), (2, 3), (4, 2)];

pub(super) struct Controller<'a> {
    conn: &'a RustConnection,
    root: u32,
    pub available: bool,
    keys: Vec<u8>,
    buttons: u8,
    wheel: [f64; 2],
}

fn coordinate(value: f64, span: u16) -> i16 {
    (value.clamp(0.0, 1.0) * f64::from(span - 1)).round() as i16
}

impl<'a> Controller<'a> {
    pub fn new(conn: &'a RustConnection, root: u32) -> Self {
        let available = conn
            .xtest_get_version(2, 2)
            .is_ok_and(|c| c.reply().is_ok());
        Self {
            conn,
            root,
            available,
            keys: Vec::new(),
            buttons: 0,
            wheel: [0.0; 2],
        }
    }

    fn emit(&self, kind: u8, detail: u8, x: i16, y: i16) -> Result<()> {
        self.conn
            .xtest_fake_input(kind, detail, 0, self.root, x, y, 0)?
            .check()?;
        Ok(())
    }

    pub fn paste(&mut self, shift: bool) -> Result<()> {
        // Use the same X11 evdev keycodes as the viewer. Release only keys
        // held by this session so a Mac Command key cannot turn into Super+V.
        for code in [37, 105, 50, 62, 133, 134] {
            self.key(code, false)?;
        }
        let shift = shift || clipboard::terminal_focused(self.conn, self.root).unwrap_or(false);
        self.key(37, true)?;
        if shift {
            self.key(50, true)?;
        }
        self.key(55, true)?;
        self.key(55, false)?;
        self.key(50, false)?;
        self.key(37, false)
    }

    fn key(&mut self, code: u8, down: bool) -> Result<()> {
        let setup = self.conn.setup();
        if !(setup.min_keycode..=setup.max_keycode).contains(&code) {
            return Ok(());
        }
        // X11 handles autorepeat. Ignore repeats and unmatched releases.
        if down && !self.keys.contains(&code) {
            self.emit(KEY_PRESS_EVENT, code, 0, 0)?;
            self.keys.push(code);
        } else if !down && self.keys.contains(&code) {
            self.emit(KEY_RELEASE_EVENT, code, 0, 0)?;
            self.keys.retain(|&k| k != code);
        }
        Ok(())
    }

    pub fn apply(&mut self, input: Input, (w, h): (u16, u16)) -> Result<()> {
        if !self.available {
            return Ok(());
        }
        let move_to = |x, y| self.emit(MOTION_NOTIFY_EVENT, 0, coordinate(x, w), coordinate(y, h));
        match input {
            Input::Pointer { x, y, b } if b <= 7 => {
                move_to(x, y)?;
                for (bit, button) in BUTTONS {
                    if (b ^ self.buttons) & bit != 0 {
                        let kind = if b & bit != 0 {
                            BUTTON_PRESS_EVENT
                        } else {
                            BUTTON_RELEASE_EVENT
                        };
                        self.emit(kind, button, 0, 0)?;
                        self.buttons ^= bit;
                    }
                }
            }
            Input::Scroll { x, y, dx, dy } => {
                move_to(x, y)?;
                // Accumulate high-resolution touchpad deltas. Positive is left/up.
                for (axis, delta, positive, negative) in [(0, dx, 6, 7), (1, dy, 4, 5)] {
                    self.wheel[axis] += delta.clamp(-1200.0, 1200.0);
                    let steps = (self.wheel[axis] / 100.0).trunc() as i32;
                    self.wheel[axis] -= f64::from(steps) * 100.0;
                    let button = if steps > 0 { positive } else { negative };
                    for _ in 0..steps.unsigned_abs() {
                        self.emit(BUTTON_PRESS_EVENT, button, 0, 0)?;
                        self.emit(BUTTON_RELEASE_EVENT, button, 0, 0)?;
                    }
                }
            }
            Input::Key { code, down } => self.key(code, down)?,
            _ => {}
        }
        Ok(())
    }
}

impl Drop for Controller<'_> {
    fn drop(&mut self) {
        for (bit, button) in BUTTONS {
            if self.buttons & bit != 0 {
                let _ = self.emit(BUTTON_RELEASE_EVENT, button, 0, 0);
            }
        }
        for &code in self.keys.iter().rev() {
            let _ = self.emit(KEY_RELEASE_EVENT, code, 0, 0);
        }
    }
}
