use axum::{
    body::Bytes,
    extract::ws::{Message, WebSocket},
};
use futures_util::{StreamExt, stream::SplitStream};
use serde::Deserialize;
use serde_json::json;
use tokio::{
    sync::{mpsc, watch},
    time::{Duration, Instant},
};

use crate::{IDLE, MAX_TEXT, PING, error, finish, send, text};

const SESSION_LIMIT: Duration = Duration::from_secs(30 * 60);
const APPROVAL_LIMIT: Duration = Duration::from_secs(5 * 60);

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "lowercase", deny_unknown_fields)]
enum Status {
    Ready { control: bool, point: bool },
    Stop {},
}

#[derive(Deserialize)]
#[serde(
    tag = "type",
    rename_all = "lowercase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum Input {
    Point {
        x: f64,
        y: f64,
    },
    Tap {
        x: f64,
        y: f64,
    },
    Swipe {
        x: f64,
        y: f64,
        to_x: f64,
        to_y: f64,
        duration: u16,
    },
    Home {},
    Back {},
    Stop {},
}

struct Permissions {
    control: bool,
    point: bool,
}

impl Permissions {
    fn allows(&self, input: Input) -> bool {
        let valid = |x, y| (0.0..=1.0).contains(&x) && (0.0..=1.0).contains(&y);
        match input {
            Input::Point { x, y } => self.point && valid(x, y),
            Input::Tap { x, y } => self.control && valid(x, y),
            Input::Swipe {
                x,
                y,
                to_x,
                to_y,
                duration,
            } => {
                self.control && valid(x, y) && valid(to_x, to_y) && (100..=1500).contains(&duration)
            }
            Input::Home {} | Input::Back {} => self.control,
            Input::Stop {} => false,
        }
    }
}

// A bounded control queue keeps the ready message ahead of the first JPEG.
// Only the newest pending frame is retained while a slow browser is writing.
struct Browser {
    events: mpsc::Sender<Message>,
    frames: watch::Sender<Bytes>,
}

impl Browser {
    fn event(&self, message: Message) -> Result<(), &'static str> {
        self.events.try_send(message).map_err(|_| "协助端连接过慢")
    }
}

pub async fn run(mut helper: WebSocket, mut phone: WebSocket, name: &str) {
    if send(&mut helper, text(json!({"type": "paired"})))
        .await
        .is_err()
        || send(&mut phone, text(json!({"type": "request", "name": name})))
            .await
            .is_err()
    {
        return;
    }

    let (mut output, mut input) = helper.split();
    let (events, mut queue) = mpsc::channel(4);
    let (frames, mut latest) = watch::channel(Bytes::new());
    let browser = Browser { events, frames };
    let write = async {
        loop {
            let packet = tokio::select! {
                biased;
                Some(message) = queue.recv() => message,
                Ok(()) = latest.changed() => Message::Binary(latest.borrow_and_update().clone()),
            };
            send(&mut output, packet).await?;
        }
    };
    // Both halves and the pending frame are dropped together on disconnect.
    let result = tokio::select! {
        result = forward(&mut input, &mut phone, &browser) => result,
        result = write => result,
        _ = tokio::time::sleep(SESSION_LIMIT) => Err("协助已达 30 分钟，请重新连接"),
    };
    let last = match result {
        Ok(()) => text(json!({"type": "ended"})),
        Err(message) => error(message),
    };
    tokio::join!(finish(&mut output, last.clone()), finish(&mut phone, last));
}

async fn forward(
    helper: &mut SplitStream<WebSocket>,
    phone: &mut WebSocket,
    browser: &Browser,
) -> Result<(), &'static str> {
    let start = Instant::now();
    let mut seen_helper = start;
    let mut seen_phone = start;
    let mut heartbeat = tokio::time::interval_at(start + PING, PING);
    let mut permissions: Option<Permissions> = None;
    let mut helper_rate = Rate::new(20);
    let mut phone_rate = Rate::new(35);

    loop {
        tokio::select! {
            _ = tokio::time::sleep_until(start + APPROVAL_LIMIT), if permissions.is_none() => {
                return Err("手机授权超时，请重新连接");
            }
            _ = heartbeat.tick() => {
                if seen_helper.elapsed() > IDLE || seen_phone.elapsed() > IDLE {
                    return Err("对方连接超时");
                }
                browser.event(Message::Ping(Bytes::new()))?;
                send(phone, Message::Ping(Bytes::new())).await?;
            }
            packet = helper.next() => {
                seen_helper = Instant::now();
                let Some(Ok(packet)) = packet else { return Ok(()) };
                helper_rate.check()?;
                match packet {
                    Message::Ping(_) | Message::Pong(_) => {}
                    Message::Close(_) => return Ok(()),
                    Message::Text(raw) if raw.len() <= MAX_TEXT => {
                        let input = serde_json::from_str::<Input>(&raw).map_err(|_| "不支持的操作")?;
                        if matches!(input, Input::Stop {}) {
                            return Ok(());
                        }
                        if permissions.as_ref().is_some_and(|p| p.allows(input)) {
                            send(phone, Message::Text(raw)).await?;
                        }
                    }
                    _ => return Err("协助端请求格式不正确"),
                }
            }
            packet = phone.recv() => {
                seen_phone = Instant::now();
                let Some(Ok(packet)) = packet else { return Ok(()) };
                phone_rate.check()?;
                match packet {
                    Message::Ping(_) | Message::Pong(_) => {}
                    Message::Close(_) => return Ok(()),
                    Message::Text(raw) if raw.len() <= MAX_TEXT => {
                        match serde_json::from_str::<Status>(&raw).map_err(|_| "手机状态无效")? {
                            Status::Stop {} => return Ok(()),
                            Status::Ready { control, point } if permissions.is_none() => {
                                permissions = Some(Permissions { control, point });
                                browser.event(Message::Text(raw))?;
                            }
                            Status::Ready { .. } => return Err("本次协助权限已确定，请重新连接"),
                        }
                    }
                    Message::Binary(frame) => {
                        if permissions.is_none() {
                            continue;
                        }
                        if !frame.starts_with(&[0xff, 0xd8, 0xff]) || !frame.ends_with(&[0xff, 0xd9]) {
                            return Err("屏幕画面格式不正确");
                        }
                        browser.frames.send_replace(frame);
                    }
                    _ => return Err("手机请求格式不正确"),
                }
            }
        }
    }
}

struct Rate {
    limit: u32,
    count: u32,
    since: Instant,
}

impl Rate {
    fn new(limit: u32) -> Self {
        Self {
            limit,
            count: 0,
            since: Instant::now(),
        }
    }

    fn check(&mut self) -> Result<(), &'static str> {
        if self.since.elapsed() >= Duration::from_secs(1) {
            self.since = Instant::now();
            self.count = 0;
        }
        self.count += 1;
        if self.count > self.limit {
            return Err("发送过于频繁，协助已结束");
        }
        Ok(())
    }
}
