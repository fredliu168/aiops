//! X11 clipboard data is supplied on demand by the owner of CLIPBOARD.
//! A session owns a hidden window only. It never reads the remote clipboard.
use super::*;
use x11rb::{
    CURRENT_TIME, NONE,
    protocol::xproto::{
        AtomEnum, CreateWindowAux, EventMask, PropMode, SELECTION_NOTIFY_EVENT,
        SelectionNotifyEvent, SelectionRequestEvent, WindowClass,
    },
    wrapper::ConnectionExt as _,
};

x11rb::atom_manager! {
    Atoms: AtomsCookie {
        CLIPBOARD, TARGETS, UTF8_STRING, TEXT,
        plain: b"text/plain", utf8: b"text/plain;charset=utf-8",
    }
}

pub(super) const MAX_TEXT: usize = 64 * 1024;

pub(super) struct Clipboard {
    window: u32,
    atoms: Atoms,
    text: Option<String>,
}

impl Clipboard {
    pub fn new(conn: &RustConnection, root: u32) -> Result<Self> {
        let atoms = Atoms::new(conn)?.reply()?;
        let window = conn.generate_id()?;
        conn.create_window(
            0,
            window,
            root,
            0,
            0,
            1,
            1,
            0,
            WindowClass::INPUT_ONLY,
            0,
            &CreateWindowAux::new(),
        )?
        .check()?;
        Ok(Self {
            window,
            atoms,
            text: None,
        })
    }

    pub fn publish(&mut self, conn: &RustConnection, text: String) -> Result<()> {
        let selection = self.atoms.CLIPBOARD;
        conn.set_selection_owner(self.window, selection, CURRENT_TIME)?
            .check()?;
        if conn.get_selection_owner(selection)?.reply()?.owner != self.window {
            return Err("无法写入 Linux 剪贴板".into());
        }
        self.text = Some(text);
        Ok(())
    }

    pub fn event(&mut self, conn: &RustConnection, event: &Event) -> Result<()> {
        match event {
            Event::SelectionClear(e) if e.selection == self.atoms.CLIPBOARD => {
                // An earlier clear can still be queued after a subsequent paste.
                if conn.get_selection_owner(e.selection)?.reply()?.owner != self.window {
                    self.text = None;
                }
            }
            Event::SelectionRequest(e)
                if e.owner == self.window && e.selection == self.atoms.CLIPBOARD =>
            {
                self.respond(conn, e)?;
            }
            _ => {}
        }
        Ok(())
    }

    fn respond(&self, conn: &RustConnection, e: &SelectionRequestEvent) -> Result<()> {
        let a = self.atoms;
        let property = if e.property == NONE {
            e.target
        } else {
            e.property
        };
        let mut reply = SelectionNotifyEvent {
            response_type: SELECTION_NOTIFY_EVENT,
            sequence: 0,
            time: e.time,
            requestor: e.requestor,
            selection: e.selection,
            target: e.target,
            property: NONE,
        };
        if let Some(text) = &self.text {
            let utf8 = [a.UTF8_STRING, a.utf8, a.plain, a.TEXT];
            if e.target == a.TARGETS {
                let mut targets = vec![a.TARGETS, a.UTF8_STRING, a.utf8, a.plain, a.TEXT];
                if text.is_ascii() {
                    targets.push(AtomEnum::STRING.into());
                }
                conn.change_property32(
                    PropMode::REPLACE,
                    e.requestor,
                    property,
                    AtomEnum::ATOM,
                    &targets,
                )?;
                reply.property = property;
            } else if utf8.contains(&e.target)
                || (text.is_ascii() && e.target == u32::from(AtomEnum::STRING))
            {
                let kind = if e.target == a.TEXT {
                    a.UTF8_STRING
                } else {
                    e.target
                };
                conn.change_property8(
                    PropMode::REPLACE,
                    e.requestor,
                    property,
                    kind,
                    text.as_bytes(),
                )?;
                reply.property = property;
            }
        }
        conn.send_event(false, e.requestor, EventMask::NO_EVENT, reply)?;
        conn.flush()?;
        Ok(())
    }
}

// Common Linux terminal emulators use Ctrl+Shift+V. The focused X window may
// be a widget below the top-level window which carries WM_CLASS.
pub(super) fn terminal_focused(conn: &RustConnection, root: u32) -> Result<bool> {
    let mut window = conn.get_input_focus()?.reply()?.focus;
    for _ in 0..8 {
        if window <= 1 || window == root {
            break;
        }
        let class = conn
            .get_property(false, window, AtomEnum::WM_CLASS, AtomEnum::STRING, 0, 256)?
            .reply()?;
        if !class.value.is_empty() {
            return Ok(class.value.split(|&b| b == 0).any(|part| {
                matches!(
                    part.to_ascii_lowercase().as_slice(),
                    b"xfce4-terminal"
                        | b"gnome-terminal"
                        | b"gnome-terminal-server"
                        | b"org.gnome.console"
                        | b"kgx"
                        | b"konsole"
                        | b"tilix"
                        | b"terminator"
                        | b"alacritty"
                        | b"kitty"
                        | b"org.wezfurlong.wezterm"
                        | b"mate-terminal"
                        | b"lxterminal"
                        | b"qterminal"
                        | b"org.gnome.ptyxis"
                )
            }));
        }
        window = conn.query_tree(window)?.reply()?.parent;
    }
    Ok(false)
}
