//! XLAN/1. Separate Noise sessions protect the control connection and the
//! end-to-end data. The relay only terminates the former.
use snow::{Builder, HandshakeState, TransportState};
use std::{
    io::{self, Error, Result},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    time::timeout,
};

pub const MTU: usize = 1280;
const MAX: usize = MTU + 128;
pub const FORWARD: u8 = 1;
pub const TICKET: u8 = 2;
pub const CANDIDATE: u8 = 3;
pub const READY: u8 = 4;
pub const VERSION: &[u8; 4] = b"XXL1";

pub fn invalid() -> Error {
    Error::new(io::ErrorKind::InvalidData, "invalid XLAN/1 frame")
}

pub fn handshake(key: &[u8; 32], context: &[u8], initiator: bool) -> Result<HandshakeState> {
    let params = "Noise_NNpsk0_25519_ChaChaPoly_SHA256"
        .parse()
        .map_err(Error::other)?;
    let builder = Builder::new(params)
        .prologue(context)
        .map_err(Error::other)?
        .psk(0, key)
        .map_err(Error::other)?;
    if initiator {
        builder.build_initiator()
    } else {
        builder.build_responder()
    }
    .map_err(Error::other)
}

pub fn hello(state: &mut HandshakeState) -> Result<Vec<u8>> {
    let mut buf = [0; 128];
    let n = state.write_message(&[], &mut buf).map_err(Error::other)?;
    Ok(buf[..n].to_vec())
}

pub fn verify(state: &mut HandshakeState, msg: &[u8]) -> Result<()> {
    if msg.len() != 48 {
        return Err(invalid());
    }
    state
        .read_message(msg, &mut [0; 48])
        .map_err(|_| invalid())?;
    Ok(())
}

pub struct Pipe {
    tcp: TcpStream,
    noise: TransportState,
    // Retain partial frames across cancelled select! branches.
    pending: Vec<u8>,
}

impl Pipe {
    pub async fn login(mut tcp: TcpStream, key: &[u8; 32], server: bool) -> Result<Self> {
        tcp.set_nodelay(true)?;
        let mut hs = handshake(key, b"XLAN/1 control", server)?;
        if server {
            tcp.write_all(&hello(&mut hs)?).await?;
        }
        let mut remote = [0; 48];
        tcp.read_exact(&mut remote).await?;
        verify(&mut hs, &remote)?;
        if !server {
            tcp.write_all(&hello(&mut hs)?).await?;
        }
        Ok(Self {
            tcp,
            noise: hs.into_transport_mode().map_err(Error::other)?,
            pending: Vec::with_capacity(MAX * 2),
        })
    }

    pub async fn send(&mut self, msg: &[u8]) -> Result<()> {
        let mut frame = [0; MAX + 2];
        if msg.is_empty() || msg.len() + 16 > MAX {
            return Err(invalid());
        }
        let n = self
            .noise
            .write_message(msg, &mut frame[2..])
            .map_err(Error::other)?;
        frame[..2].copy_from_slice(&(n as u16).to_be_bytes());
        timeout(Duration::from_secs(6), self.tcp.write_all(&frame[..n + 2])).await??;
        Ok(())
    }

    pub async fn recv(&mut self) -> Result<Vec<u8>> {
        loop {
            if self.pending.len() >= 2 {
                let len = u16::from_be_bytes([self.pending[0], self.pending[1]]) as usize;
                if !(17..=MAX).contains(&len) {
                    return Err(invalid());
                }
                if self.pending.len() >= len + 2 {
                    let mut out = vec![0; len];
                    let n = self
                        .noise
                        .read_message(&self.pending[2..len + 2], &mut out)
                        .map_err(|_| invalid())?;
                    self.pending.drain(..len + 2);
                    out.truncate(n);
                    return Ok(out);
                }
            }
            let mut buf = [0; MAX + 2];
            let n = self.tcp.read(&mut buf).await?;
            if n == 0 {
                return Err(Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "peer disconnected",
                ));
            }
            self.pending.extend_from_slice(&buf[..n]);
        }
    }
}
