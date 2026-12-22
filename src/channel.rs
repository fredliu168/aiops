use aes_gcm::{Aes256Gcm, KeyInit, Nonce, aead::Aead};
use hkdf::Hkdf;
use sha2::Sha256;
use std::io;

/// Slots reserved by the frame header: 12-byte nonce + 16-byte GCM tag.
pub const FRAME_OVERHEAD: usize = 28;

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
