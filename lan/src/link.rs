use crate::{Node, paths::Paths, wire::*};
use serde::Serialize;
use snow::{HandshakeState, StatelessTransportState};
use std::{
    cell::RefCell,
    io::{Error, ErrorKind, Result},
    net::{Ipv4Addr, SocketAddr},
    time::Duration,
};
use tokio::{
    io::AsyncWriteExt,
    net::{TcpStream, UdpSocket},
    time::{Instant, MissedTickBehavior, interval, timeout},
};

const IP: u8 = 1;
const PING: u8 = 2;
const PONG: u8 = 3;
const TEST: u8 = 4;
const TEST_ACK: u8 = 5;
const OFFER: u8 = 6;

#[derive(Serialize, Clone)]
pub struct Status {
    pub local: Ipv4Addr,
    pub peer: Ipv4Addr,
    pub path: &'static str,
    pub relay_only: bool,
    pub same_lan: bool,
    pub public_candidate: bool,
    pub rtt_ms: Option<u128>,
    pub sent: u64,
    pub received: u64,
    pub direct_replies: u64,
    pub relay_replies: u64,
}

impl Status {
    pub fn new(n: &Node, relay_only: bool) -> Self {
        Self {
            local: n.local,
            peer: n.peer,
            path: "connecting",
            relay_only,
            same_lan: false,
            public_candidate: false,
            rtt_ms: None,
            sent: 0,
            received: 0,
            direct_replies: 0,
            relay_replies: 0,
        }
    }
}

// Distinct nonce spaces for the two paths. A delayed TCP frame must not
// age out a UDP packet, or vice versa. Commit the window only after AEAD.
#[derive(Default)]
struct Window {
    high: u64,
    seen: u128,
}
impl Window {
    fn accept(&mut self, n: u64) -> bool {
        if n > self.high {
            let shift = n - self.high;
            self.seen = if shift >= 128 { 0 } else { self.seen << shift };
            self.high = n;
        }
        let age = self.high - n;
        if age >= 128 || self.seen & (1 << age) != 0 {
            return false;
        }
        self.seen |= 1 << age;
        true
    }
}

struct Codec {
    session: StatelessTransportState,
    next: [u64; 2],
    windows: [Window; 2],
}

impl Codec {
    fn new(hs: HandshakeState) -> Result<Self> {
        Ok(Self {
            session: hs.into_stateless_transport_mode().map_err(Error::other)?,
            next: [0, 1],
            windows: Default::default(),
        })
    }
    fn seal(&mut self, direct: bool, kind: u8, data: &[u8]) -> Result<Vec<u8>> {
        let slot = &mut self.next[direct as usize];
        let counter = *slot;
        *slot = counter.checked_add(2).ok_or_else(invalid)?;
        let mut frame = vec![FORWARD; 9 + data.len() + 1 + 16];
        frame[1..9].copy_from_slice(&counter.to_be_bytes());
        self.session
            .write_message(counter, &[&[kind][..], data].concat(), &mut frame[9..])
            .map_err(Error::other)?;
        Ok(frame)
    }
    fn open(&mut self, direct: bool, frame: &[u8]) -> Option<Vec<u8>> {
        if !(26..=MTU + 26).contains(&frame.len()) || frame[0] != FORWARD {
            return None;
        }
        let counter = u64::from_be_bytes(frame[1..9].try_into().ok()?);
        if counter % 2 != direct as u64 {
            return None;
        }
        let mut out = vec![0; frame.len() - 9];
        let n = self
            .session
            .read_message(counter, &frame[9..], &mut out)
            .ok()?;
        out.truncate(n);
        self.windows[direct as usize]
            .accept(counter / 2)
            .then_some(out)
    }
}

struct Link {
    pipe: Pipe,
    udp: Option<UdpSocket>,
    codec: Codec,
    paths: Paths,
    relay_ping: Option<(Instant, [u8; 16])>,
    relay_rtt: Option<u128>,
}

impl Link {
    async fn send(&mut self, dst: Option<SocketAddr>, kind: u8, data: &[u8]) -> Result<()> {
        if let (Some(udp), Some(addr)) = (&self.udp, dst) {
            let bytes = self.codec.seal(true, kind, data)?;
            if udp.send_to(&bytes, addr).await.is_ok() {
                return Ok(());
            }
            self.paths.failed(addr);
            if matches!(kind, PING | PONG) {
                return Ok(());
            }
        }
        self.pipe.send(&self.codec.seal(false, kind, data)?).await
    }
    async fn probe_routes(&mut self) -> Result<()> {
        let id = rand::random();
        self.relay_ping = Some((Instant::now(), id));
        self.send(None, PING, &id).await?;
        for (addr, token) in self.paths.probes() {
            self.send(Some(addr), PING, &token).await?;
        }
        Ok(())
    }
    fn pong(&mut self, src: Option<SocketAddr>, data: &[u8]) {
        if let Some(addr) = src {
            self.paths.pong(addr, data);
        } else if let Some((t, id)) = self.relay_ping
            && id == data
        {
            self.relay_ping = None;
            self.relay_rtt = Some(t.elapsed().as_millis());
        }
    }

    async fn control(&mut self, node: &Node, msg: &[u8]) -> Result<()> {
        let Some(udp) = &self.udp else { return Ok(()) };
        match msg {
            [TICKET, token @ ..] if token.len() == 32 => {
                let _ = udp.send_to(token, node.server).await;
            }
            [CANDIDATE, addr @ ..] => {
                let addr: SocketAddr = std::str::from_utf8(addr)
                    .map_err(|_| invalid())?
                    .parse()
                    .map_err(|_| invalid())?;
                let SocketAddr::V4(v4) = addr else {
                    return Ok(());
                };
                let ip = v4.ip();
                if ip.is_multicast()
                    || ip.is_broadcast()
                    || ip.is_unspecified()
                    || v4.port() == 0
                    || (ip.is_loopback() && !node.server.ip().is_loopback())
                    || (ip.is_private() && !node.server.ip().is_private())
                    || ip.is_link_local()
                    || u32::from(*ip) / 4 == u32::from(node.local) / 4
                {
                    return Ok(());
                }
                self.paths.set_public(addr);
            }
            _ => return Err(invalid()),
        }
        Ok(())
    }
}

async fn peer_hello(pipe: &mut Pipe, node: &Node) -> Result<Codec> {
    let first = node.side == 0;
    let mut context = b"XLAN/1 end-to-end".to_vec();
    for ip in if first {
        [node.local, node.peer]
    } else {
        [node.peer, node.local]
    } {
        context.extend(ip.octets());
    }
    let mut hs = handshake(&node.pair, &context, first)?;
    if first {
        pipe.send(&[&[FORWARD][..], &hello(&mut hs)?].concat())
            .await?;
    }
    loop {
        let msg = pipe.recv().await?;
        if msg[0] == FORWARD {
            verify(&mut hs, &msg[1..])?;
            break;
        }
        if msg[0] != TICKET {
            return Err(invalid());
        }
    }
    if !first {
        pipe.send(&[&[FORWARD][..], &hello(&mut hs)?].concat())
            .await?;
    }
    Codec::new(hs)
}

fn valid_ip(packet: &[u8], src: Ipv4Addr, dst: Ipv4Addr) -> bool {
    (20..=MTU).contains(&packet.len())
        && packet[0] == 0x45
        && usize::from(u16::from_be_bytes([packet[2], packet[3]])) == packet.len()
        && packet[12..16] == src.octets()
        && packet[16..20] == dst.octets()
}

pub enum Device<'a> {
    #[cfg(feature = "node")]
    Tun(&'a tun_rs::AsyncDevice),
    Test(&'a [u8; MTU]),
}

impl Device<'_> {
    fn payload(&self) -> Option<&[u8; MTU]> {
        match self {
            #[cfg(feature = "node")]
            Self::Tun(_) => None,
            Self::Test(bytes) => Some(bytes),
        }
    }

    async fn recv(&self, _buf: &mut [u8]) -> Result<usize> {
        match self {
            #[cfg(feature = "node")]
            Self::Tun(tun) => tun.recv(_buf).await,
            Self::Test(_) => std::future::pending().await,
        }
    }
}

// A peer finishing the probe can close the relay stream just before our
// last tick. Winsock reports WSAECONNABORTED (10053) in this case.
fn finished_probe(replies: u64, kind: ErrorKind) -> bool {
    replies >= 8
        && matches!(
            kind,
            ErrorKind::UnexpectedEof
                | ErrorKind::ConnectionReset
                | ErrorKind::ConnectionAborted
                | ErrorKind::BrokenPipe
        )
}

pub async fn probe(node: &Node, forced: bool) -> Result<Status> {
    let status = RefCell::new(Status::new(node, forced));
    // Unprivileged data-plane test. Both endpoints must return the complete
    // random MTU-sized payload. A relay acknowledgement cannot pass this.
    let mut bytes = [0; MTU];
    rand::RngCore::fill_bytes(&mut rand::rngs::OsRng, &mut bytes);
    let result = run(node, forced, Device::Test(&bytes), &status).await;
    let st = status.into_inner();
    if let Err(err) = result
        && !finished_probe(st.relay_replies + st.direct_replies, err.kind())
    {
        return Err(err);
    }
    if st.relay_replies + st.direct_replies == 0 {
        return Err(Error::other("no verified echo"));
    }
    Ok(st)
}

pub async fn run(
    node: &Node,
    forced: bool,
    device: Device<'_>,
    status: &RefCell<Status>,
) -> Result<()> {
    let mut pipe = timeout(Duration::from_secs(8), async {
        let mut tcp = TcpStream::connect(node.server).await?;
        tcp.write_all(&[VERSION.as_slice(), &[node.side]].concat())
            .await?;
        Pipe::login(tcp, &node.login, false).await
    })
    .await??;
    {
        let mut st = status.borrow_mut();
        st.path = "waiting";
        st.public_candidate = false;
        st.same_lan = false;
    }
    if timeout(Duration::from_secs(38), pipe.recv()).await?? != [READY] {
        return Err(invalid());
    }
    let codec = timeout(Duration::from_secs(8), peer_hello(&mut pipe, node)).await??;
    let udp = if forced {
        None
    } else {
        UdpSocket::bind("0.0.0.0:0").await.ok()
    };
    let mut link = Link {
        pipe,
        codec,
        udp,
        paths: Paths::new(),
        relay_ping: None,
        relay_rtt: None,
    };
    if let Some(socket) = &link.udp {
        let offer = link.paths.offer(socket.local_addr()?.port());
        link.send(None, OFFER, &offer).await?;
    }
    let mut tick = interval(Duration::from_secs(1));
    tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let started = Instant::now();
    let mut last = started;
    let mut raw = [0; MTU + 64];
    let mut packet = [0; MTU + 1];
    loop {
        let best = link.paths.best();
        let direct = best.map(|r| r.0);
        {
            let mut st = status.borrow_mut();
            st.path = if direct.is_some() { "direct" } else { "relay" };
            st.rtt_ms = best.map(|r| r.1).or(link.relay_rtt);
            st.same_lan = best.is_some_and(|r| r.2);
        }
        let (msg, src) = tokio::select! {
            _ = tick.tick() => {
                if last.elapsed() > Duration::from_secs(14) {
                    return Err(Error::other("relay heartbeat timeout"));
                }
                link.probe_routes().await?;
                if let Some(bytes) = device.payload() {
                    if started.elapsed() >= Duration::from_secs(12) { return Ok(()); }
                    link.send(direct, TEST, bytes).await?;
                    status.borrow_mut().sent += MTU as u64;
                }
                continue;
            }
            incoming = link.pipe.recv() => {
                let msg = incoming?;
                last = Instant::now();
                if msg[0] != FORWARD {
                    link.control(node, &msg).await?;
                    if msg[0] == CANDIDATE { status.borrow_mut().public_candidate = true; }
                    continue;
                }
                (msg, None)
            }
            Ok((n, addr)) = async {
                match &link.udp {
                    Some(udp) => udp.recv_from(&mut raw).await,
                    None => std::future::pending().await,
                }
            } => {
                if !link.paths.known(addr) && !link.paths.possible_mapping(addr) { continue; }
                (raw[..n].to_vec(), Some(addr))
            }
            n = device.recv(&mut packet) => {
                let n = n?;
                if valid_ip(&packet[..n], node.local, node.peer) {
                    link.send(direct, IP, &packet[..n]).await?;
                    status.borrow_mut().sent += n as u64;
                }
                continue;
            }
        };
        let Some(plain) = link.codec.open(src.is_some(), &msg) else {
            continue;
        };
        let data = &plain[1..];
        if let Some(addr) = src
            && !link.paths.known(addr)
        {
            if plain[0] != PING || data.len() != 16 {
                continue;
            }
            link.paths.learn(addr);
        }
        match plain[0] {
            PING if data.len() == 16 => link.send(src, PONG, data).await?,
            PONG => link.pong(src, data),
            OFFER if src.is_none() && link.udp.is_some() => link.paths.receive_offer(data),
            #[cfg(feature = "node")]
            IP if valid_ip(data, node.peer, node.local) => {
                if let Device::Tun(tun) = device {
                    tun.send(data).await?;
                    status.borrow_mut().received += data.len() as u64;
                }
            }
            TEST if data.len() == MTU => link.send(src, TEST_ACK, data).await?,
            TEST_ACK => {
                if let Some(bytes) = device.payload()
                    && data == bytes
                {
                    let mut st = status.borrow_mut();
                    st.received += MTU as u64;
                    if src.is_some() {
                        st.direct_replies += 1;
                    } else {
                        st.relay_replies += 1;
                    }
                }
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn probe_only_tolerates_late_disconnects_after_verified_echoes() {
        assert!(finished_probe(8, ErrorKind::ConnectionAborted));
        assert!(!finished_probe(7, ErrorKind::ConnectionAborted));
        assert!(!finished_probe(12, ErrorKind::InvalidData));
        assert!(!finished_probe(12, ErrorKind::TimedOut));
    }

    fn endpoints() -> (Codec, Codec) {
        let key = rand::random();
        let mut a = handshake(&key, b"test", true).unwrap();
        let mut b = handshake(&key, b"test", false).unwrap();
        verify(&mut b, &hello(&mut a).unwrap()).unwrap();
        verify(&mut a, &hello(&mut b).unwrap()).unwrap();
        (Codec::new(a).unwrap(), Codec::new(b).unwrap())
    }

    #[test]
    fn datagrams_survive_reordering_but_not_tampering_or_replay() {
        let (mut a, mut b) = endpoints();
        let first = a.seal(true, IP, &[42; MTU]).unwrap();
        let next = a.seal(true, IP, b"second").unwrap();
        let mut bad = next.clone();
        bad[9] ^= 0x80;
        assert!(b.open(true, &bad).is_none());
        assert!(b.open(false, &next).is_none());
        assert_eq!(&b.open(true, &next).unwrap()[1..], b"second");
        assert_eq!(&b.open(true, &first).unwrap()[1..], &[42; MTU]);
        assert!(b.open(true, &first).is_none());
        let other = a.seal(false, IP, b"relay").unwrap();
        assert_eq!(&b.open(false, &other).unwrap()[1..], b"relay");
        let (_, mut stranger) = endpoints();
        assert!(stranger.open(true, &first).is_none());
    }

    #[test]
    fn window_handles_large_jumps() {
        let mut w = Window::default();
        assert!(w.accept(0));
        assert!(w.accept(500));
        assert!(!w.accept(372));
        assert!(w.accept(373));
        assert!(!w.accept(373));
    }

    #[test]
    fn rejects_wrong_host_and_inconsistent_ipv4_lengths() {
        let mut p = [0; 20];
        let a = Ipv4Addr::new(10, 0, 0, 1);
        let b = Ipv4Addr::new(10, 0, 0, 2);
        p[0] = 0x45;
        p[3] = 20;
        p[12..16].copy_from_slice(&a.octets());
        p[16..].copy_from_slice(&b.octets());
        assert!(valid_ip(&p, a, b));
        assert!(!valid_ip(&p, b, a));
        assert!(!valid_ip(&p, a, Ipv4Addr::LOCALHOST));
        p[3] = 21;
        assert!(!valid_ip(&p, a, b));
        assert!(!valid_ip(&p[..15], a, b));
    }
}
