mod session;

use std::{
    collections::{HashMap, VecDeque},
    env,
    sync::{Arc, Mutex},
    time::Duration,
};

use axum::{
    Router,
    extract::{
        State,
        ws::{Message, WebSocket, WebSocketUpgrade},
    },
    http::{HeaderMap, StatusCode, header},
    middleware::{self, Next},
    response::{Html, IntoResponse, Response},
    routing::get,
};
use futures_util::{Sink, SinkExt};
use rand::{Rng, rngs::OsRng};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use tokio::{
    sync::{Semaphore, oneshot},
    time::{Instant, timeout},
};

const MAX_JPEG: usize = 1024 * 1024;
const MAX_TEXT: usize = 4096;
const INVITE_LIFETIME: Duration = Duration::from_secs(300);
const PING: Duration = Duration::from_secs(15);
const IDLE: Duration = Duration::from_secs(45);
const WRITE_TIMEOUT: Duration = Duration::from_secs(3);

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let key = env::var("ASSIST_KEY").unwrap_or_default();
    if key.trim().chars().count() < 32 {
        return Err("请为 ASSIST_KEY 设置至少 32 个字符的独立随机密钥".into());
    }
    let addr = env::var("ASSIST_LISTEN").unwrap_or_else(|_| "127.0.0.1:8030".into());
    let listener = tokio::net::TcpListener::bind(&addr).await?;
    println!(
        "星巡安卓协助正在监听 {}，远程访问请配置 HTTPS 反向代理",
        listener.local_addr()?
    );
    axum::serve(listener, app(&key)).await?;
    Ok(())
}

fn app(key: &str) -> Router {
    let index = || async { Html(include_str!("../../web/index.html")) };
    Router::new()
        .route("/", get(index))
        .route("/join", get(index))
        .route(
            "/style.css",
            get(|| async {
                (
                    [(header::CONTENT_TYPE, "text/css; charset=utf-8")],
                    include_str!("../../web/style.css"),
                )
            }),
        )
        .route(
            "/app.js",
            get(|| async {
                (
                    [(header::CONTENT_TYPE, "text/javascript; charset=utf-8")],
                    include_str!("../../web/app.js"),
                )
            }),
        )
        .route("/health", get(|| async { "ok" }))
        .route("/ws", get(upgrade))
        .layer(middleware::from_fn(headers))
        .with_state(Arc::new(Relay::new(key)))
}

async fn headers(request: axum::extract::Request, next: Next) -> Response {
    let mut response = next.run(request).await;
    let headers = response.headers_mut();
    headers.insert(header::CACHE_CONTROL, "no-store".parse().unwrap());
    headers.insert(header::REFERRER_POLICY, "no-referrer".parse().unwrap());
    headers.insert(header::X_CONTENT_TYPE_OPTIONS, "nosniff".parse().unwrap());
    headers.insert(
        header::CONTENT_SECURITY_POLICY,
        concat!(
            "default-src 'self'; connect-src 'self'; img-src 'self' blob: data:; ",
            "frame-ancestors 'none'; base-uri 'none'; object-src 'none'; form-action 'none'"
        )
        .parse()
        .unwrap(),
    );
    response
}

struct Relay {
    key: [u8; 32],
    slots: Semaphore,
    handshakes: Arc<Semaphore>,
    registry: Mutex<Registry>,
}

struct Invitation {
    created: Instant,
    phone: Option<oneshot::Sender<WebSocket>>,
}

#[derive(Default)]
struct Registry {
    waiting: HashMap<String, Invitation>,
    failures: VecDeque<Instant>,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "lowercase", deny_unknown_fields)]
enum Hello {
    Create { key: String, name: String },
    Join { code: String },
}

enum Authenticated {
    Helper(String),
    Phone(oneshot::Sender<WebSocket>),
}

async fn upgrade(
    State(relay): State<Arc<Relay>>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    // Native clients omit Origin. Browsers must use the same public host and port.
    if let Some(origin) = headers.get(header::ORIGIN) {
        let host = headers.get(header::HOST).and_then(|v| v.to_str().ok());
        let origin_host = origin.to_str().ok().and_then(|v| {
            v.strip_prefix("https://")
                .or_else(|| v.strip_prefix("http://"))
        });
        if origin_host.is_none() || origin_host != host {
            return StatusCode::FORBIDDEN.into_response();
        }
    }
    let Ok(permit) = relay.handshakes.clone().try_acquire_owned() else {
        return StatusCode::TOO_MANY_REQUESTS.into_response();
    };
    ws.max_message_size(MAX_JPEG)
        .max_frame_size(MAX_JPEG)
        .on_upgrade(move |socket| async move {
            let _permit = permit;
            relay.connect(socket).await;
        })
}

fn text(value: Value) -> Message {
    Message::Text(value.to_string().into())
}

fn error(message: &str) -> Message {
    text(json!({"type": "error", "message": message}))
}

async fn send(
    socket: &mut (impl Sink<Message> + Unpin),
    packet: Message,
) -> Result<(), &'static str> {
    timeout(WRITE_TIMEOUT, socket.send(packet))
        .await
        .ok()
        .and_then(Result::ok)
        .ok_or("连接已断开")
}

async fn finish(socket: &mut (impl Sink<Message> + Unpin), packet: Message) {
    if send(socket, packet).await.is_ok() {
        let _ = send(socket, Message::Close(None)).await;
    }
}

impl Relay {
    fn new(key: &str) -> Self {
        Self {
            key: Sha256::digest(key).into(),
            slots: Semaphore::new(32),
            handshakes: Arc::new(Semaphore::new(96)),
            registry: Mutex::default(),
        }
    }

    fn authenticate(&self, hello: Hello) -> Result<Authenticated, &'static str> {
        let mut registry = self.registry.lock().unwrap();
        // Count globally so a proxy or a forged X-Forwarded-For cannot reset the budget.
        while registry
            .failures
            .front()
            .is_some_and(|t| t.elapsed() >= Duration::from_secs(60))
        {
            registry.failures.pop_front();
        }
        if registry.failures.len() >= 60 {
            return Err("尝试次数过多，请稍后再试");
        }
        let message = match hello {
            Hello::Create { key, name } => {
                if name.trim().is_empty()
                    || name.chars().count() > 24
                    || name.contains(char::is_control)
                {
                    return Err("请输入 1 至 24 个字符的协助人姓名");
                }
                if self.key.ct_eq(&Sha256::digest(key)).into() {
                    return Ok(Authenticated::Helper(name.trim().to_owned()));
                }
                "协助密钥不正确"
            }
            Hello::Join { code } => {
                if let Some(invitation) = registry.waiting.get_mut(&code)
                    && invitation.created.elapsed() < INVITE_LIFETIME
                    && let Some(sender) = invitation.phone.take()
                {
                    return Ok(Authenticated::Phone(sender));
                }
                "协助码无效、已使用或已过期"
            }
        };
        registry.failures.push_back(Instant::now());
        Err(message)
    }

    async fn connect(&self, mut socket: WebSocket) {
        let hello = match timeout(Duration::from_secs(10), socket.recv()).await {
            Ok(Some(Ok(Message::Text(text)))) if text.len() <= MAX_TEXT => {
                serde_json::from_str(&text)
                    .map_err(|_| "请求格式不正确")
                    .and_then(|h| self.authenticate(h))
            }
            _ => Err("连接请求无效或超时"),
        };
        match hello {
            Err(message) => {
                finish(&mut socket, error(message)).await;
            }
            Ok(Authenticated::Phone(sender)) => {
                if let Err(mut phone) = sender.send(socket) {
                    finish(&mut phone, error("协助人已离开")).await;
                }
            }
            Ok(Authenticated::Helper(name)) => {
                let Ok(_slot) = self.slots.try_acquire() else {
                    finish(&mut socket, error("当前协助人数已满，请稍后再试")).await;
                    return;
                };
                let (code, receiver) = self.invite();
                let result = wait_for_phone(&mut socket, &code, receiver).await;
                self.registry.lock().unwrap().waiting.remove(&code);
                match result {
                    Ok(phone) => session::run(socket, phone, &name).await,
                    Err(message) => {
                        finish(&mut socket, message).await;
                    }
                }
            }
        }
    }

    fn invite(&self) -> (String, oneshot::Receiver<WebSocket>) {
        let mut registry = self.registry.lock().unwrap();
        let code = loop {
            let code = format!("{:08}", OsRng.gen_range(0..100_000_000));
            if !registry.waiting.contains_key(&code) {
                break code;
            }
        };
        let (sender, receiver) = oneshot::channel();
        registry.waiting.insert(
            code.clone(),
            Invitation {
                created: Instant::now(),
                phone: Some(sender),
            },
        );
        (code, receiver)
    }
}

async fn wait_for_phone(
    helper: &mut WebSocket,
    code: &str,
    mut receiver: oneshot::Receiver<WebSocket>,
) -> Result<WebSocket, Message> {
    let ended = || text(json!({"type": "ended"}));
    let deadline = Instant::now() + INVITE_LIFETIME;
    send(
        helper,
        text(json!({
            "type": "invite", "code": code, "expiresIn": INVITE_LIFETIME.as_secs()
        })),
    )
    .await
    .map_err(error)?;
    let mut heartbeat = tokio::time::interval_at(Instant::now() + PING, PING);
    let mut last_seen = Instant::now();
    loop {
        tokio::select! {
            _ = tokio::time::sleep_until(deadline) => return Err(error("协助码已过期，请重新创建")),
            result = &mut receiver => return result.map_err(|_| ended()),
            _ = heartbeat.tick() => {
                if last_seen.elapsed() > IDLE {
                    return Err(ended());
                }
                send(helper, Message::Ping(Default::default())).await.map_err(error)?;
            }
            message = helper.recv() => match message {
                Some(Ok(Message::Ping(_) | Message::Pong(_))) => last_seen = Instant::now(),
                _ => return Err(ended()),
            }
        }
    }
}

#[cfg(test)]
mod tests;
