//! Xingxun two-host virtual network. The relay is an independent unprivileged
//! service and has no access to the operations API or its secrets.
mod link;
mod panel;
mod paths;
mod relay;
#[cfg(all(windows, feature = "node"))]
mod windows_service;
mod wire;

use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{
    env, fs,
    io::{Error, Result, Write},
    net::{Ipv4Addr, SocketAddrV4},
    path::Path,
    time::Duration,
};
use tokio::{
    net::{TcpListener, UdpSocket},
    time::timeout,
};

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct RelayConfig {
    listen: SocketAddrV4,
    keys: [[u8; 32]; 2],
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Node {
    server: SocketAddrV4,
    side: u8,
    local: Ipv4Addr,
    peer: Ipv4Addr,
    login: [u8; 32],
    pair: [u8; 32],
    panel: [u8; 32],
}

fn save(path: &Path, value: impl Serialize) -> Result<()> {
    let mut options = fs::OpenOptions::new();
    options.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path)?.write_all(&serde_json::to_vec(&value)?)
}

fn load<T: DeserializeOwned>(path: &str) -> Result<T> {
    let file = fs::File::open(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if file.metadata()?.permissions().mode() & 0o077 != 0 {
            return Err(Error::other("configuration must be private (chmod 600)"));
        }
    }
    Ok(serde_json::from_reader(file)?)
}

fn check_ips(a: Ipv4Addr, b: Ipv4Addr, server: SocketAddrV4) -> Result<()> {
    let n = u32::from(a);
    if !a.is_private()
        || n % 4 != 1
        || u32::from(b) != n + 1
        || u32::from(*server.ip()) / 4 == n / 4
        || server.port() == 0
        || server.ip().is_unspecified()
        || server.ip().is_multicast()
        || server.ip().is_broadcast()
    {
        return Err(Error::other(
            "choose an unused private /30 and its first host, outside the relay address",
        ));
    }
    Ok(())
}

fn load_node(path: &str) -> Result<Node> {
    let node: Node = load(path)?;
    let (a, b) = match node.side {
        0 => (node.local, node.peer),
        1 => (node.peer, node.local),
        _ => return Err(wire::invalid()),
    };
    check_ips(a, b, node.server)?;
    Ok(node)
}

fn init(server: SocketAddrV4, dir: &Path, a: Ipv4Addr) -> Result<()> {
    let b = Ipv4Addr::from(u32::from(a).wrapping_add(1));
    check_ips(a, b, server)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        fs::DirBuilder::new().mode(0o700).create(dir)?;
    }
    #[cfg(not(unix))]
    fs::create_dir(dir)?;
    let keys = rand::random::<[[u8; 32]; 2]>();
    let pair = rand::random();
    let listen = SocketAddrV4::new(
        if server.ip().is_loopback() {
            Ipv4Addr::LOCALHOST
        } else {
            Ipv4Addr::UNSPECIFIED
        },
        server.port(),
    );
    save(&dir.join("relay.json"), RelayConfig { listen, keys })?;
    for (side, name, local, peer) in [(0, "a.json", a, b), (1, "b.json", b, a)] {
        save(
            &dir.join(name),
            Node {
                server,
                side,
                local,
                peer,
                login: keys[side as usize],
                pair,
                panel: rand::random(),
            },
        )?;
    }
    println!("A {a}   B {b}   relay {server}");
    Ok(())
}

#[cfg(feature = "node")]
fn overlaps_tunnel(ip: Ipv4Addr, netmask: Option<Ipv4Addr>, local: Ipv4Addr) -> bool {
    // A narrower route (e.g. an existing /32 for the peer) also overlaps.
    let mask = u32::from(netmask.unwrap_or(Ipv4Addr::BROADCAST)) & !3;
    !ip.is_unspecified() && (u32::from(ip) & mask) == (u32::from(local) & mask)
}

#[cfg(all(windows, feature = "node"))]
fn wintun_path() -> Result<String> {
    // Never let the service or elevated CLI look up Wintun via CWD or PATH.
    let dll = env::current_exe()?.with_file_name("wintun.dll");
    if !dll.is_absolute() || !fs::symlink_metadata(&dll).is_ok_and(|m| m.is_file()) {
        return Err(Error::other(
            "install a regular wintun.dll file next to xingxun-lan.exe",
        ));
    }
    dll.into_os_string()
        .into_string()
        .map_err(|_| Error::other("invalid Wintun DLL path"))
}

#[cfg(feature = "node")]
fn create_tun(node: &Node) -> Result<tun_rs::AsyncDevice> {
    #[cfg(windows)]
    const ALIAS: &str = "Xingxun LAN";
    for nic in getifaddrs::getifaddrs()? {
        // tun-rs may reuse an existing Wintun adapter with the same alias.
        // Never change another application's adapter addresses or routes.
        #[cfg(windows)]
        if nic.description.eq_ignore_ascii_case(ALIAS) {
            return Err(Error::other("Xingxun LAN adapter already exists"));
        }
        if let getifaddrs::Address::V4(addr) = nic.address
            && overlaps_tunnel(addr.address, addr.netmask, node.local)
        {
            return Err(Error::other(
                "virtual subnet conflicts with a local interface",
            ));
        }
    }
    let builder = tun_rs::DeviceBuilder::new();
    #[cfg(windows)]
    let builder = builder
        .name(ALIAS)
        .wintun_file(wintun_path()?)
        // Windows treats the third argument as a default gateway. The
        // connected /30 route alone covers the peer. Leave IPv6 untouched.
        .ipv4(node.local, 30, None)
        .mtu_v4(wire::MTU as u16);
    #[cfg(not(windows))]
    let builder = builder
        .ipv4(node.local, 30, Some(node.peer))
        .mtu(wire::MTU as u16);
    builder.build_async()
}

/// sudo is needed to create the TUN, not to forward packets. Restrict the
/// single-threaded process before opening the control port or dialing out.
#[cfg(all(unix, feature = "node"))]
fn drop_sudo_privileges() -> Result<()> {
    let Ok(uid) = env::var("SUDO_UID") else {
        return Ok(());
    };
    let uid: libc::uid_t = uid.parse().map_err(Error::other)?;
    let gid: libc::gid_t = env::var("SUDO_GID")
        .map_err(Error::other)?
        .parse()
        .map_err(Error::other)?;
    // SAFETY: gid lives for the entire setgroups call. No other threads
    // are spawned by this code before switching to the invoking user.
    unsafe {
        if libc::geteuid() == 0
            && uid != 0
            && (libc::setgroups(1, &gid) != 0 || libc::setgid(gid) != 0 || libc::setuid(uid) != 0)
        {
            return Err(Error::last_os_error());
        }
    }
    Ok(())
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    let usage = "xingxun-lan init IPv4:PORT NEW_DIR [FIRST_IP] | relay relay.json | node a.json [--relay-only] | panel-key a.json | probe a.json [--relay-only]";
    match args.first().map(String::as_str) {
        #[cfg(all(windows, feature = "node"))]
        Some("service") if args.len() == 1 => windows_service::dispatch(),
        Some("init") if (3..=4).contains(&args.len()) => {
            let first = args.get(3).map(String::as_str).unwrap_or("10.231.247.1");
            init(
                args[1].parse().map_err(Error::other)?,
                Path::new(&args[2]),
                first.parse().map_err(Error::other)?,
            )
        }
        Some("relay") if args.len() == 2 => {
            let cfg: RelayConfig = load(&args[1])?;
            let tcp = TcpListener::bind(cfg.listen).await?;
            let udp = UdpSocket::bind(cfg.listen).await?;
            eprintln!("XLAN/1 TCP+UDP listening on {}", cfg.listen);
            relay::run(cfg, tcp, udp).await
        }
        Some(cmd @ ("node" | "probe" | "panel-key"))
            if args.len() == 2 || (args.len() == 3 && args[2] == "--relay-only") =>
        {
            let node = load_node(&args[1])?;
            let forced = args.len() == 3;
            if cmd == "panel-key" {
                println!("{}", hex::encode(node.panel));
                return Ok(());
            }
            if cmd == "probe" {
                let summary = timeout(Duration::from_secs(48), link::probe(&node, forced))
                    .await
                    .map_err(|_| Error::other("probe timeout, check relay and peer"))??;
                println!("{}", serde_json::to_string(&summary)?);
                return Ok(());
            }
            #[cfg(feature = "node")]
            {
                let tun = create_tun(&node)?;
                #[cfg(unix)]
                drop_sudo_privileges()?;
                tokio::select! {
                    res=panel::run(node,tun,forced)=>res,
                    res=tokio::signal::ctrl_c()=>res,
                }
            }
            #[cfg(not(feature = "node"))]
            Err(Error::other("built without node support"))
        }
        _ => Err(Error::other(usage)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(feature = "node")]
    #[test]
    fn reject_overlaps_on_both_ends_of_the_virtual_subnet() {
        let local = Ipv4Addr::new(10, 1, 0, 1);
        let peer = Ipv4Addr::new(10, 1, 0, 2);
        let other = Ipv4Addr::new(10, 1, 0, 5);
        assert!(overlaps_tunnel(peer, Some(Ipv4Addr::BROADCAST), local));
        assert!(overlaps_tunnel(peer, None, local));
        assert!(overlaps_tunnel(
            other,
            Some(Ipv4Addr::new(255, 255, 255, 0)),
            local
        ));
        assert!(!overlaps_tunnel(
            other,
            Some(Ipv4Addr::new(255, 255, 255, 252)),
            local
        ));
        assert!(!overlaps_tunnel(
            Ipv4Addr::UNSPECIFIED,
            Some(Ipv4Addr::UNSPECIFIED),
            local
        ));
    }

    #[test]
    fn paired_addresses_only() {
        let server = "192.0.2.1:27966".parse().unwrap();
        let check =
            |a: &str, b: &str| check_ips(a.parse().unwrap(), b.parse().unwrap(), server).is_ok();
        assert!(check("10.0.0.5", "10.0.0.6"));
        assert!(!check("10.0.0.4", "10.0.0.5"));
        assert!(!check("10.0.0.1", "10.0.1.2"));
        assert!(!check("127.0.0.1", "127.0.0.2"));
    }
    #[tokio::test]
    async fn direct_and_forced_relay() {
        async fn exercise(forced: bool) {
            let tcp = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let SocketAddr::V4(server) = tcp.local_addr().unwrap() else {
                unreachable!()
            };
            let udp = UdpSocket::bind(server).await.unwrap();
            let keys = rand::random::<[[u8; 32]; 2]>();
            let pair = rand::random();
            let a = Ipv4Addr::new(10, 1, 0, 1);
            let b = Ipv4Addr::new(10, 1, 0, 2);
            let node = |side, local, peer| Node {
                server,
                side,
                local,
                peer,
                login: keys[side as usize],
                pair,
                panel: rand::random(),
            };
            let (one, two) = (node(0, a, b), node(1, b, a));
            let relay = tokio::spawn(relay::run(
                RelayConfig {
                    listen: server,
                    keys,
                },
                tcp,
                udp,
            ));
            let (x, y) = tokio::join!(link::probe(&one, forced), link::probe(&two, false));
            for outcome in [x, y] {
                let result = outcome.unwrap();
                assert!(result.relay_replies > 0);
                assert_eq!(result.direct_replies > 0, !forced);
            }
            relay.abort();
        }
        use std::net::SocketAddr;
        timeout(Duration::from_secs(22), async {
            tokio::join!(exercise(true), exercise(false));
        })
        .await
        .unwrap();
    }
}
