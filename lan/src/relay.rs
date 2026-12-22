use crate::{RelayConfig, wire::*};
use std::{io::Result, sync::Arc, time::Duration};
use tokio::{
    io::AsyncReadExt,
    net::{TcpListener, TcpStream, UdpSocket},
    task::JoinSet,
    time::{Instant, interval, timeout},
};

async fn accept(mut tcp: TcpStream, cfg: Arc<RelayConfig>) -> Result<(usize, Pipe)> {
    let mut header = [0; 5];
    tcp.read_exact(&mut header).await?;
    let side = header[4] as usize;
    if &header[..4] != VERSION || side > 1 {
        return Err(invalid());
    }
    Ok((side, Pipe::login(tcp, &cfg.keys[side], true).await?))
}

pub async fn run(cfg: RelayConfig, tcp: TcpListener, udp: UdpSocket) -> Result<()> {
    let cfg = Arc::new(cfg);
    let mut logins = JoinSet::new();
    let mut slots = [None, None];
    let mut cleanup = interval(Duration::from_secs(5));
    let udp = Arc::new(udp);
    let mut session = JoinSet::new();
    loop {
        tokio::select! {
            client=tcp.accept() => {
                let (socket,_)=client?;
                if logins.len()<32 && session.is_empty() {
                    logins.spawn(timeout(Duration::from_secs(5),accept(socket,cfg.clone())));
                }
            }
            Some(auth)=logins.join_next() => {
                if session.is_empty() && let Ok(Ok(Ok((side,pipe))))=auth {
                    slots[side]=Some((Instant::now(),pipe));
                    if slots.iter().all(Option::is_some) {
                        let [a,b]=slots.each_mut().map(|s|s.take().unwrap().1);
                        logins.abort_all();
                        session.spawn(bridge(a,b,udp.clone()));
                    }
                }
            }
            Some(_)=session.join_next()=>{}
            _=cleanup.tick()=>{
                for slot in &mut slots {
                    if slot.as_ref().is_some_and(|(t,_)| t.elapsed()>Duration::from_secs(30)) { *slot=None; }
                }
            }
        }
    }
}

async fn bridge(mut a: Pipe, mut b: Pipe, udp: Arc<UdpSocket>) -> Result<()> {
    a.send(&[READY]).await?;
    b.send(&[READY]).await?;
    let mut tickets = [None, None];
    let mut next_ticket = interval(Duration::from_secs(3));
    let mut last = [Instant::now(); 2];
    let mut datagram = [0; 64];
    loop {
        tokio::select! {
            msg=a.recv()=>{ forward(&mut b,&msg?).await?; last[0]=Instant::now(); }
            msg=b.recv()=>{ forward(&mut a,&msg?).await?; last[1]=Instant::now(); }
            _=next_ticket.tick()=>{
                if last.iter().any(|t| t.elapsed()>Duration::from_secs(18)) { return Ok(()); }
                for (i,pipe) in [&mut a,&mut b].into_iter().enumerate() {
                    // One use. The TCP session delivers this unpredictable token
                    // only to its owner. The UDP source supplies the NAT mapping.
                    let token=rand::random::<[u8;32]>();
                    tickets[i]=Some(token);
                    pipe.send(&[&[TICKET][..],&token].concat()).await?;
                }
            }
            Ok((32,addr))=udp.recv_from(&mut datagram)=>{
                let Some(i)=tickets.iter().position(|t|t.as_ref().is_some_and(|v|v==&datagram[..32])) else {continue};
                tickets[i]=None;
                let mut dst=vec![CANDIDATE];
                dst.extend_from_slice(addr.to_string().as_bytes());
                if i==0 { b.send(&dst).await?; } else { a.send(&dst).await?; }
            }
        }
    }
}

async fn forward(other: &mut Pipe, msg: &[u8]) -> Result<()> {
    if msg.first() != Some(&FORWARD) {
        return Err(invalid());
    }
    other.send(msg).await
}
