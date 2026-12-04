use super::*;
use std::sync::LazyLock;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixStream,
    sync::Semaphore,
    time::{sleep, timeout},
};

static TICKETS: LazyLock<Mutex<HashMap<String, (Instant, String)>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static SLOTS: Semaphore = Semaphore::const_new(2);
const TTL: Duration = Duration::from_secs(30);
const HELPER: &str = "/opt/xingxun-aiops/browser-session.sh";

pub(super) fn ticket(url: String) -> io::Result<Value> {
    let url = if url.is_empty() {
        "about:blank".to_owned()
    } else {
        let uri = url.parse::<axum::http::Uri>().map_err(io::Error::other)?;
        if url.len() > 4096
            || !matches!(uri.scheme_str(), Some("https" | "http"))
            || uri.host().is_none()
            || uri.authority().is_some_and(|a| a.as_str().contains('@'))
            || url.chars().any(char::is_control)
        {
            return Err(io::Error::other("请输入有效的 HTTP 或 HTTPS 网址"));
        }
        url
    };
    let mut tickets = TICKETS.lock().unwrap();
    tickets.retain(|_, (created, _)| created.elapsed() < TTL);
    if tickets.len() >= 32 {
        return Err(io::Error::other("浏览会话请求过多"));
    }
    let id = random_id();
    tickets.insert(id.clone(), (Instant::now(), url));
    Ok(json!({"session": id}))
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
    const PROTOCOL: &str = "rfb.aesgcm.v1";
    if headers
        .get(header::SEC_WEBSOCKET_PROTOCOL)
        .and_then(|v| v.to_str().ok())
        != Some(PROTOCOL)
    {
        return StatusCode::BAD_REQUEST.into_response();
    }
    let Some(ticket) = params.get("s") else {
        return StatusCode::GONE.into_response();
    };
    let Some((created, url)) = TICKETS.lock().unwrap().remove(ticket) else {
        return StatusCode::GONE.into_response();
    };
    if created.elapsed() >= TTL {
        return StatusCode::GONE.into_response();
    }
    let Ok(slot) = SLOTS.try_acquire() else {
        return StatusCode::TOO_MANY_REQUESTS.into_response();
    };
    // Only server-issued, random 32-byte tickets can reach this point.
    let mut salt = [0u8; 32];
    hex::decode_to_slice(ticket, &mut salt).expect("valid issued browser ticket");
    let outgoing = terminal::Channel::new(&app.secret, &salt, b"api-ssh/v1/browser/s2c");
    let incoming = terminal::Channel::new(&app.secret, &salt, b"api-ssh/v1/browser/c2s");
    ws.protocols([PROTOCOL])
        .max_message_size(1024 * 1024)
        .on_upgrade(move |mut ws| async move {
            let _slot = slot;
            let id = random_id();
            if let Err(e) = session(&id, &url, &mut ws, outgoing, incoming).await {
                eprintln!("browser session: {e}");
            }
            let _ = tokio::process::Command::new("sh")
                .args([HELPER, &id, "stop"])
                .status()
                .await;
        })
}

async fn session(
    id: &str,
    url: &str,
    ws: &mut WebSocket,
    mut outgoing: terminal::Channel,
    mut incoming: terminal::Channel,
) -> io::Result<()> {
    let mut child = tokio::process::Command::new("sh")
        .args([HELPER, id])
        .stdin(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    child
        .stdin
        .take()
        .unwrap()
        .write_all(url.as_bytes())
        .await?;
    if !timeout(Duration::from_secs(45), child.wait())
        .await??
        .success()
    {
        return Err(io::Error::other("浏览器启动失败"));
    }
    let path = format!("/run/xingxun-browser/{id}/rfb");
    let mut stream = timeout(Duration::from_secs(20), async {
        loop {
            if let Ok(sock) = UnixStream::connect(&path).await {
                break sock;
            }
            sleep(Duration::from_millis(200)).await;
        }
    })
    .await?;
    let mut buffer = [0; 32768];
    let expiry = sleep(Duration::from_secs(3600));
    tokio::pin!(expiry);
    loop {
        tokio::select! {
            _ = &mut expiry => break,
            part = stream.read(&mut buffer) => {
                let n = part?;
                if n == 0 { break; }
                ws.send(Message::Binary(outgoing.seal(&buffer[..n]).into())).await.map_err(io::Error::other)?;
            }
            part = ws.recv() => match part {
                Some(Ok(Message::Binary(data))) => stream.write_all(&incoming.open(&data)?).await?,
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => (),
                _ => break,
            }
        }
    }
    Ok(())
}
