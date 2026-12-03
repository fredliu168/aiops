//! PTY spawning and the per-session encryption channel used by the web terminal.
//!
//! The child is forked from `forkpty`, so the only code that runs between
//! `fork` and `execve` is a `chdir`, `execve` and `_exit` on pre-built
//! C strings; no allocation happens in the child.

use std::ffi::CString;
use std::io;
use std::os::fd::{IntoRawFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

use aes_gcm::{Aes256Gcm, KeyInit, Nonce, aead::Aead};
use hkdf::Hkdf;
use nix::libc;
use nix::pty::{ForkptyResult, Winsize, forkpty};
use nix::unistd::Pid;
use sha2::Sha256;

/// Slots reserved by the frame header: 12-byte nonce + 16-byte GCM tag.
pub const FRAME_OVERHEAD: usize = 28;

pub struct Pty {
    pub master: RawFd,
    pub pid: Pid,
}

/// Fork a shell on a new pseudo terminal and return the master fd plus child pid.
pub fn spawn(
    cols: u16,
    rows: u16,
    cwd: &Path,
    home: &Path,
    shell: &str,
) -> io::Result<Pty> {
    let winsize = Winsize {
        ws_row: rows.max(1),
        ws_col: cols.max(1),
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    let cwd_c = CString::new(cwd.as_os_str().as_bytes())?;
    let shell_c = CString::new(shell)?;
    // Every string the child needs is allocated before fork.
    let env: Vec<CString> = [
        "PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin".to_string(),
        format!("HOME={}", home.display()),
        "TERM=xterm-256color".to_string(),
        "LANG=C.UTF-8".to_string(),
        "COLORTERM=truecolor".to_string(),
    ]
    .into_iter()
    .map(|item| CString::new(item).expect("env item has no NUL"))
    .collect();
    let mut envp: Vec<*const libc::c_char> = env.iter().map(|item| item.as_ptr()).collect();
    envp.push(std::ptr::null());
    let argv = [shell_c.as_ptr(), std::ptr::null()];

    let result = unsafe { forkpty(Some(&winsize), None) }?;
    match result {
        ForkptyResult::Child => unsafe {
            libc::chdir(cwd_c.as_ptr());
            libc::execve(shell_c.as_ptr(), argv.as_ptr(), envp.as_ptr());
            libc::_exit(127)
        },
        ForkptyResult::Parent { master, child } => Ok(Pty {
            master: master.into_raw_fd(),
            pid: child,
        }),
    }
}

/// Resize the terminal attached to `master`.
pub fn resize(master: RawFd, cols: u16, rows: u16) -> io::Result<()> {
    let winsize = Winsize {
        ws_row: rows.max(1),
        ws_col: cols.max(1),
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    let rc = unsafe { libc::ioctl(master, libc::TIOCSWINSZ, &winsize as *const Winsize) };
    if rc == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Kill the whole process group started for the session.
pub fn kill(pid: Pid) {
    let _ = nix::sys::signal::kill(Pid::from_raw(-pid.as_raw()), nix::sys::signal::SIGKILL);
}

/// Authenticated, ordered frame channel: nonce counter is checked on every frame.
pub struct Channel {
    cipher: Aes256Gcm,
    counter: u64,
}

impl Channel {
    pub fn new(secret: &[u8; 32], salt: &[u8; 32], direction: &[u8]) -> Self {
        let mut key = [0u8; 32];
        Hkdf::<Sha256>::new(Some(salt), secret)
            .expand(direction, &mut key)
            .expect("32-byte HKDF output fits");
        Channel {
            cipher: Aes256Gcm::new((&key).into()),
            counter: 0,
        }
    }

    pub fn seal(&mut self, plain: &[u8]) -> Vec<u8> {
        let nonce = self.nonce();
        self.counter += 1;
        let mut frame = Vec::with_capacity(FRAME_OVERHEAD + plain.len());
        frame.extend_from_slice(&nonce);
        frame.extend_from_slice(
            &self
                .cipher
                .encrypt(Nonce::from_slice(&nonce), plain)
                .expect("GCM encryption cannot fail"),
        );
        frame
    }

    pub fn open(&mut self, frame: &[u8]) -> io::Result<Vec<u8>> {
        if frame.len() < FRAME_OVERHEAD {
            return Err(io::Error::other("帧格式无效"));
        }
        let expected = self.nonce();
        if frame[..12] != expected {
            return Err(io::Error::other("帧序号无效"));
        }
        let plain = self
            .cipher
            .decrypt(Nonce::from_slice(&frame[..12]), &frame[12..])
            .map_err(|_| io::Error::other("帧校验失败"))?;
        self.counter += 1;
        Ok(plain)
    }

    fn nonce(&self) -> [u8; 12] {
        let mut nonce = [0u8; 12];
        nonce[4..].copy_from_slice(&self.counter.to_be_bytes());
        nonce
    }
}
