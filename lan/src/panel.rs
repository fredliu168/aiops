//! One authenticated request per loopback connection. Never expose peer or
//! relay secrets, arbitrary addresses, command lines or forwarding targets.
#![cfg(feature = "node")]
use crate::{
    Node,
    link::{self, Device, Status},
    wire::invalid,
};
use hmac::{Hmac, KeyInit, Mac};
use sha2::Sha256;
use std::{cell::RefCell, io::Result, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::watch,
    time::{sleep, timeout},
};
use tun_rs::AsyncDevice;

#[derive(Clone, Copy, PartialEq)]
struct Mode {
    paused: bool,
    forced: bool,
}

fn sign(key: &[u8; 32], domain: &[u8], nonce: &[u8], cmd: u8) -> Hmac<Sha256> {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("32 byte key");
    mac.update(domain);
    mac.update(nonce);
    mac.update(&[cmd]);
    mac
}

async fn request(
    mut socket: TcpStream,
    key: &[u8; 32],
    state: &RefCell<Status>,
    mode: &watch::Sender<Mode>,
) -> Result<()> {
    let nonce = rand::random::<[u8; 32]>();
    socket.write_all(&nonce).await?;
    let mut req = [0; 33];
    socket.read_exact(&mut req).await?;
    let cmd = req[0];
    sign(key, b"XLAN/1 request", &nonce, cmd)
        .verify_slice(&req[1..])
        .map_err(|_| invalid())?;
    let mut next = *mode.borrow();
    match cmd {
        0 => {}
        1 => next.paused = false,
        2 => next.paused = true,
        3 => next.forced = false,
        4 => next.forced = true,
        _ => return Err(invalid()),
    }
    if *mode.borrow() != next {
        mode.send_replace(next);
        let mut st = state.borrow_mut();
        st.path = if next.paused { "paused" } else { "connecting" };
        st.relay_only = next.forced;
        st.rtt_ms = None;
    }
    let json = serde_json::to_vec(&*state.borrow())?;
    let mut mac = sign(key, b"XLAN/1 response", &nonce, cmd);
    mac.update(&json);
    socket.write_all(&mac.finalize().into_bytes()).await?;
    socket.write_all(&json).await?;
    socket.shutdown().await
}

pub async fn run(node: Node, tun: AsyncDevice, forced: bool) -> Result<()> {
    run_with_ready(node, tun, forced, || Ok(())).await
}

pub async fn run_with_ready(
    node: Node,
    tun: AsyncDevice,
    forced: bool,
    ready: impl FnOnce() -> Result<()>,
) -> Result<()> {
    let listener = TcpListener::bind("127.0.0.1:27967").await?;
    ready()?;
    let (tx, mut rx) = watch::channel(Mode {
        paused: false,
        forced,
    });
    let status = RefCell::new(Status::new(&node, forced));
    eprintln!("{} <-> {} | panel 127.0.0.1:27967", node.local, node.peer);
    let panel = async {
        loop {
            let (client, _) = listener.accept().await?;
            let _ = timeout(
                Duration::from_secs(2),
                request(client, &node.panel, &status, &tx),
            )
            .await;
        }
        #[allow(unreachable_code)]
        Ok(())
    };
    let reconnect = async {
        loop {
            let mode = *rx.borrow_and_update();
            if mode.paused {
                let _ = rx.changed().await;
                continue;
            }
            status.borrow_mut().path = "connecting";
            tokio::select! {
                _=rx.changed()=>continue,
                result=link::run(&node,mode.forced,Device::Tun(&tun),&status)=>{
                    if let Err(e)=result {eprintln!("reconnecting: {e}");}
                }
            }
            {
                let mut st = status.borrow_mut();
                st.path = "retrying";
                st.rtt_ms = None;
            }
            tokio::select! { _=sleep(Duration::from_secs(2))=>{}, _=rx.changed()=>{} }
        }
    };
    tokio::select! { res=panel=>res, _=reconnect=>Ok(()) }
}
