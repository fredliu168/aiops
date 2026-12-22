//! Exchange a small set of same-subnet candidates *inside* the encrypted
//! peer session. Never publish a machine's LAN addresses to the coordinator.
use getifaddrs::{Address, InterfaceFlags, getifaddrs};
use std::net::{Ipv4Addr, SocketAddr};
use tokio::time::{Duration, Instant};

#[derive(Clone, Copy)]
struct Route {
    addr: SocketAddr,
    kind: Kind,
    last: Option<(Instant, u128)>,
    challenge: Option<(Instant, [u8; 16])>,
}

#[derive(Clone, Copy, PartialEq)]
enum Kind {
    Local,
    Observed,
    Reflexive,
}

#[derive(Default)]
pub struct Paths {
    routes: Vec<Route>,
    interfaces: Vec<(Ipv4Addr, Ipv4Addr)>,
}

impl Paths {
    pub fn new() -> Self {
        let mut paths = Self::default();
        if let Ok(addrs) = getifaddrs() {
            for nic in addrs {
                if let Address::V4(addr) = nic.address
                    && addr.address.is_private()
                    && nic
                        .flags
                        .contains(InterfaceFlags::UP | InterfaceFlags::BROADCAST)
                    && !nic
                        .flags
                        .intersects(InterfaceFlags::LOOPBACK | InterfaceFlags::POINTTOPOINT)
                    && let Some(mask) = addr.netmask
                    && mask.to_bits().count_ones() >= 16
                {
                    paths.interfaces.push((addr.address, mask));
                    if paths.interfaces.len() == 4 {
                        break;
                    }
                }
            }
        }
        paths
    }
    pub fn offer(&self, port: u16) -> Vec<u8> {
        let mut offer = port.to_be_bytes().to_vec();
        for (ip, _) in &self.interfaces {
            offer.extend(ip.octets());
        }
        offer
    }
    pub fn receive_offer(&mut self, bytes: &[u8]) {
        if bytes.len() < 6 || bytes.len() > 18 || bytes.len() % 4 != 2 {
            return;
        }
        let port = u16::from_be_bytes([bytes[0], bytes[1]]);
        if port < 1024 {
            return;
        }
        for ip in bytes[2..].chunks_exact(4) {
            let ip = Ipv4Addr::new(ip[0], ip[1], ip[2], ip[3]);
            if !ip.is_private() || self.interfaces.iter().any(|(own, _)| *own == ip) {
                continue;
            }
            if self.interfaces.iter().any(|(own, mask)| {
                (ip & mask) == (own & mask) && ip != (ip & mask) && ip != (ip | !mask)
            }) && self.routes.iter().filter(|r| r.kind == Kind::Local).count() < 4
            {
                self.add(SocketAddr::new(ip.into(), port), Kind::Local);
            }
        }
    }
    pub fn set_public(&mut self, addr: SocketAddr) {
        self.routes
            .retain(|r| r.kind != Kind::Observed || r.addr == addr);
        self.add(addr, Kind::Observed);
    }
    fn add(&mut self, addr: SocketAddr, kind: Kind) {
        if self.routes.iter().all(|r| r.addr != addr) {
            self.routes.push(Route {
                addr,
                kind,
                last: None,
                challenge: None,
            });
        }
    }
    pub fn known(&self, addr: SocketAddr) -> bool {
        self.routes.iter().any(|r| r.addr == addr)
    }
    // Some NATs map the port differently for the peer and coordinator.
    // Accept only authenticated probes from the same observed IP and
    // require a fresh round trip on that port before using it for traffic.
    pub fn possible_mapping(&self, addr: SocketAddr) -> bool {
        addr.port() >= 1024
            && self
                .routes
                .iter()
                .any(|r| r.kind == Kind::Observed && r.addr.ip() == addr.ip())
    }

    pub fn learn(&mut self, addr: SocketAddr) {
        if self.possible_mapping(addr) && !self.known(addr) {
            self.routes.retain(|r| r.kind != Kind::Reflexive);
            self.add(addr, Kind::Reflexive);
        }
    }
    pub fn probes(&mut self) -> Vec<(SocketAddr, [u8; 16])> {
        self.routes
            .iter_mut()
            .map(|r| {
                let token = rand::random();
                r.challenge = Some((Instant::now(), token));
                (r.addr, token)
            })
            .collect()
    }
    pub fn pong(&mut self, addr: SocketAddr, data: &[u8]) {
        if let Some(route) = self.routes.iter_mut().find(|r| r.addr == addr)
            && let Some((time, id)) = route.challenge
            && data == id
        {
            route.challenge = None;
            route.last = Some((Instant::now(), time.elapsed().as_millis()));
        }
    }
    pub fn failed(&mut self, addr: SocketAddr) {
        if let Some(route) = self.routes.iter_mut().find(|r| r.addr == addr) {
            route.last = None;
        }
    }
    pub fn best(&self) -> Option<(SocketAddr, u128, bool)> {
        self.routes
            .iter()
            .filter_map(|r| {
                let (t, ms) = r.last?;
                (t.elapsed() < Duration::from_secs(5)).then_some((
                    r.addr,
                    ms,
                    r.kind == Kind::Local,
                ))
            })
            .min_by_key(|(_, ms, local)| (!local, *ms))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_recent_challenged_paths_are_selected() {
        let mut paths = Paths::default();
        let addr = "192.0.2.22:33000".parse().unwrap();
        paths.set_public(addr);
        let (_, token) = paths.probes()[0];
        paths.pong(addr, b"wrong");
        assert!(paths.best().is_none());
        paths.pong(addr, &token);
        assert_eq!(paths.best().unwrap().0, addr);
        paths.failed(addr);
        paths.pong(addr, &token);
        assert!(paths.best().is_none());
    }

    #[test]
    fn port_remapping_needs_a_new_round_trip() {
        let mut p = Paths::default();
        p.set_public("192.0.2.1:11111".parse().unwrap());
        let observed = "192.0.2.1:22222".parse().unwrap();
        p.learn("192.0.2.3:22222".parse().unwrap());
        assert_eq!(p.routes.len(), 1);
        p.learn(observed);
        assert!(p.best().is_none());
        let (_, token) = p.probes()[1];
        p.pong(observed, &token);
        assert_eq!(p.best().unwrap().0, observed);
    }
    #[test]
    fn local_candidates_stay_in_the_attached_subnet() {
        let mut p = Paths::default();
        p.interfaces.push((
            Ipv4Addr::new(192, 168, 1, 4),
            Ipv4Addr::new(255, 255, 255, 0),
        ));
        p.receive_offer(&[
            8, 0, 192, 168, 1, 5, 192, 168, 1, 255, 192, 168, 1, 4, 10, 0, 0, 15,
        ]);
        assert_eq!(p.routes.len(), 1);
        assert!(p.known("192.168.1.5:2048".parse().unwrap()));
    }
}
