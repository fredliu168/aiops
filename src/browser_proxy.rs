//! Authenticated TCP forwarding for the desktop's local WebKit browser.
use super::*;
use std::sync::LazyLock;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    sync::Semaphore,
    time::{sleep, timeout},
};
static TICKETS: LazyLock<Mutex<HashMap<String, (Instant, Option<(String, u16)>)>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static SLOTS: Semaphore = Semaphore::const_new(128);
const TTL: Duration = Duration::from_secs(30);
const PROTOCOL: &str = "tcp.aesgcm.v1";

fn validate_target(host: &str, port: u16) -> io::Result<()> {
    // The Windows desktop host only offers the local RDP service. Both
    // legacy tickets and v2 first frames must pass the same restriction.
    if cfg!(windows) && (host != "127.0.0.1" || port != 3389) {
        return Err(io::Error::other("Windows 桌面服务仅允许转发本机 RDP 端口 3389"));
    }
    if host.is_empty()
        || host.len() > 253
        || port == 0
        || host
            .chars()
            .any(|c| !(c.is_ascii_alphanumeric() || ".:-_".contains(c)))
    {
        return Err(io::Error::other("无效的代理目标地址"));
    }
    Ok(())
}

fn issue(count: usize, target: Option<(String, u16)>) -> io::Result<Vec<String>> {
    if !(1..=32).contains(&count) {
        return Err(io::Error::other("无效的代理票据数量"));
    }
    let mut tickets = TICKETS.lock().unwrap();
    tickets.retain(|_, (created, _)| created.elapsed() < TTL);
    if tickets.len() + count > 256 {
        return Err(io::Error::other("代理连接请求过多"));
    }
    let mut sessions = Vec::with_capacity(count);
    for _ in 0..count {
        let id = random_id();
        tickets.insert(id.clone(), (Instant::now(), target.clone()));
        sessions.push(id);
    }
    Ok(sessions)
}

pub(super) fn ticket(host: String, port: u16) -> io::Result<Value> {
    validate_target(&host, port)?;
    Ok(json!({"session": issue(1, Some((host, port)))?[0]}))
}

pub(super) fn batch(count: u8) -> io::Result<Value> {
    Ok(
        json!({"sessions": issue(count.into(), None)?, "ttl_seconds": TTL.as_secs(), "protocol": "tcp.aesgcm.v2"}),
    )
}

#[derive(Deserialize)]
struct Target {
    host: String,
    port: u16,
}

pub(super) async fn connect(
    State(app): State<Shared>,
    Query(params): Query<HashMap<String, String>>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    let host = headers
        .get(header::HOST)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let origin = headers
        .get(header::ORIGIN)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    if origin != format!("https://{host}") && origin != format!("http://{host}") {
        return StatusCode::FORBIDDEN.into_response();
    }
    let protocol = match headers
        .get(header::SEC_WEBSOCKET_PROTOCOL)
        .and_then(|v| v.to_str().ok())
    {
        Some(PROTOCOL) => PROTOCOL,
        Some("tcp.aesgcm.v2") => "tcp.aesgcm.v2",
        _ => return StatusCode::BAD_REQUEST.into_response(),
    };
    let Some(ticket) = params.get("s") else {
        return StatusCode::GONE.into_response();
    };
    let entry = {
        let mut tickets = TICKETS.lock().unwrap();
        if let Some((_, target)) = tickets.get(ticket) {
            if target.is_none() != (protocol == "tcp.aesgcm.v2") {
                return StatusCode::BAD_REQUEST.into_response();
            }
        }
        tickets.remove(ticket)
    };
    let Some((created, target)) = entry else {
        return StatusCode::GONE.into_response();
    };
    if created.elapsed() >= TTL {
        return StatusCode::GONE.into_response();
    }
    let Ok(slot) = SLOTS.try_acquire() else {
        return StatusCode::TOO_MANY_REQUESTS.into_response();
    };
    let mut salt = [0; 32];
    hex::decode_to_slice(ticket, &mut salt).expect("issued ticket");
    let mut outgoing = channel::Channel::new(&app.secret, &salt, b"api-ssh/v1/proxy/s2c");
    let mut incoming = channel::Channel::new(&app.secret, &salt, b"api-ssh/v1/proxy/c2s");
    ws.protocols([protocol]).max_message_size(1024*1024).on_upgrade(move |mut ws| async move {
        let _slot = slot;
        // A batch ticket has no destination until its authenticated first frame.
        // Never resolve or connect to a target before AES-GCM verification.
        let target = match target {
            Some(target) => target,
            None => {
                let Ok(Some(Ok(Message::Binary(frame)))) = timeout(Duration::from_secs(10), ws.recv()).await else { return; };
                if frame.len() > 4096 { return; }
                let Ok(bytes) = incoming.open(&frame) else { return; };
                let Ok(target) = serde_json::from_slice::<Target>(&bytes) else { return; };
                if validate_target(&target.host, target.port).is_err() { return; }
                (target.host, target.port)
            }
        };
        let (host, port) = target;
        let result = timeout(Duration::from_secs(15), TcpStream::connect((host.as_str(),port))).await;
        let mut stream = match result {
            Ok(Ok(stream)) => stream,
            error => {
                let message = match error { Ok(Err(e)) => e.to_string(), _ => "目标连接超时".into() };
                let _ = ws.send(Message::Binary(outgoing.seal(format!("ERROR {message}").as_bytes()).into())).await;
                let _ = ws.send(Message::Close(None)).await;
                return;
            }
        };
        let _ = stream.set_nodelay(true);
        if ws.send(Message::Binary(outgoing.seal(b"OK").into())).await.is_err() { return; }
        let mut buffer = [0;32768];
        let expiry = sleep(Duration::from_secs(3600));
        tokio::pin!(expiry);
        loop {
            tokio::select! {
                _ = &mut expiry => break,
                part = stream.read(&mut buffer) => {
                    let Ok(n) = part else { break; };
                    if n == 0 { break; }
                    if ws.send(Message::Binary(outgoing.seal(&buffer[..n]).into())).await.is_err() { break; }
                }
                part = ws.recv() => match part {
                    Some(Ok(Message::Binary(data))) => {
                        let Ok(bytes) = incoming.open(&data) else { break; };
                        if stream.write_all(&bytes).await.is_err() { break; }
                    }
                    Some(Ok(Message::Ping(_) | Message::Pong(_))) => (),
                    _ => break,
                }
            }
        }
        let _ = ws.send(Message::Close(None)).await;
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validates_targets() {
        assert!(ticket("127.0.0.1".into(), 3389).is_ok());
        if cfg!(windows) {
            assert!(ticket("127.0.0.1".into(), 22).is_err());
            assert!(ticket("example.com".into(), 3389).is_err());
            return;
        }
        assert!(ticket("example.com".into(), 443).is_ok());
        assert!(ticket("::1".into(), 80).is_ok());
        for host in ["", "host/path", "host@evil", "host\r\n"] {
            assert!(ticket(host.into(), 443).is_err());
        }
        assert!(ticket("example.com".into(), 0).is_err());
    }
}
