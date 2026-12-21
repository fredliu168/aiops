//! Pi Playground: an AI operations assistant backed by a Node worker.
//!
//! Configuration, saved conversations and the API key live in SQLite. Chat
//! replies are streamed over a separate endpoint so every chunk can be sealed
//! with the same per-request keys the browser negotiated for `/v1/call`.

use crate::{App, Envelope, Operation, Shared, cipher, run_shell_timeout};
use aes_gcm::{Aes256Gcm, aead::Aead};
use axum::{
    Json,
    body::{Body, Bytes},
    extract::State,
    http::StatusCode,
    response::{IntoResponse, Response},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sqlx::SqlitePool;
use std::{
    io::{self, Read},
    path::{Component, Path, PathBuf},
    process::Stdio,
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    process::{Child, ChildStdin, ChildStdout, Command},
    sync::{Semaphore, mpsc},
};
use tokio_stream::wrappers::ReceiverStream;

const DB_ERROR: &str = "无法读写模型配置";
const WORKER_ERROR: &str = "AI 工作进程启动或通信失败，请检查 Node.js、playground 目录和依赖";
const CHAT_BUDGET: Duration = Duration::from_secs(610);
static RUNS: Semaphore = Semaphore::const_new(3);

pub async fn initialize(db: &SqlitePool) -> Result<(), sqlx::Error> {
    sqlx::query("CREATE TABLE IF NOT EXISTS playground_config(id INTEGER PRIMARY KEY CHECK(id=1), endpoint TEXT NOT NULL, model TEXT NOT NULL, api_key TEXT NOT NULL)").execute(db).await?;
    sqlx::query("CREATE TABLE IF NOT EXISTS playground_model_selection(id INTEGER PRIMARY KEY CHECK(id=1), models TEXT NOT NULL)").execute(db).await?;
    sqlx::query("CREATE TABLE IF NOT EXISTS playground_sessions(id TEXT PRIMARY KEY, title TEXT NOT NULL, messages TEXT NOT NULL, updated INTEGER NOT NULL)").execute(db).await?;
    Ok(())
}

fn http_endpoint(endpoint: &str) -> bool {
    endpoint.parse::<axum::http::Uri>().ok().is_some_and(|u| {
        matches!(u.scheme_str(), Some("http" | "https"))
            && u.host().is_some()
            && !u.authority().unwrap().as_str().contains('@')
            && u.query().is_none()
    })
}

fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

// Report names and command lines are both fixed by the service.
const PI_REPORTS: &[(&str, &str)] = &[
    ("gpu", "nvidia-smi"),
    ("stopped_containers", "docker ps -a --filter status=exited"),
    ("disk", "df -h"),
    ("uptime", "uptime"),
    ("memory", "free -h"),
    ("kernel", "uname -a"),
    ("clock", "date"),
    ("directory", "pwd"),
];

fn valid_session_id(id: &str) -> bool {
    (1..=64).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Spawn the Node worker that talks to the model provider.
///
/// `PLAYGROUND_DIR` names the directory with `agent.mjs` / `models.mjs`
/// (default `playground`), and `PLAYGROUND_NODE` overrides the `node` binary.
async fn worker(script: &str) -> io::Result<(Child, ChildStdin, Lines<BufReader<ChildStdout>>)> {
    let directory = std::env::var("PLAYGROUND_DIR").unwrap_or_else(|_| "playground".into());
    let node = std::env::var("PLAYGROUND_NODE").unwrap_or_else(|_| "node".into());
    let script = Path::new(&directory).join(script);
    let mut command = Command::new(node);
    command
        .arg(script)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .kill_on_drop(true);
    let mut child = command
        .spawn()
        .map_err(|e| io::Error::other(format!("无法启动 AI 工作进程（Node.js）：{e}")))?;
    let input = child
        .stdin
        .take()
        .ok_or_else(|| io::Error::other(WORKER_ERROR))?;
    let lines = BufReader::new(
        child
            .stdout
            .take()
            .ok_or_else(|| io::Error::other(WORKER_ERROR))?,
    )
    .lines();
    Ok((child, input, lines))
}

async fn settings(db: &SqlitePool) -> Result<Option<(String, String, String, String)>, io::Error> {
    sqlx::query_as("SELECT endpoint,model,api_key,COALESCE(models,json_array(model)) FROM playground_config LEFT JOIN playground_model_selection USING(id) WHERE id=1")
        .fetch_optional(db)
        .await
        .map_err(|_| io::Error::other(DB_ERROR))
}

#[derive(Deserialize, Serialize, Clone)]
pub struct Turn {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    meta: Option<ReplyMeta>,
    role: String,
    text: String,
}

#[derive(Deserialize, Serialize, Clone)]
struct ReplyMeta {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    process: Vec<ProcessEntry>,
    completed: u64,
    elapsed: u64,
    input: Option<u64>,
    output: Option<u64>,
}

#[derive(Deserialize, Serialize, Clone)]
struct ProcessEntry {
    kind: String,
    text: String,
}

#[derive(Deserialize)]
pub struct Chat {
    #[serde(default)]
    summarize: bool,
    #[serde(default)]
    desktop_diagnostics: bool,
    #[serde(default)]
    model: Option<String>,
    messages: Vec<Turn>,
}

#[derive(Deserialize)]
pub struct ConfigBody {
    models: Option<Vec<String>>,
    endpoint: String,
    model: String,
    key: Option<String>,
}

fn validate_messages(messages: &[Turn]) -> Result<(), io::Error> {
    if messages.is_empty()
        || messages.len() > 24
        || messages
            .iter()
            .any(|m| !matches!(m.role.as_str(), "user" | "assistant") || m.text.trim().is_empty())
        || messages.last().is_none_or(|m| m.role != "user")
        || messages.iter().map(|m| m.text.len()).sum::<usize>() > 65536
    {
        return Err(io::Error::other("对话超出限制或内容为空，请开始新对话"));
    }
    Ok(())
}

async fn read_config(app: &App) -> Result<Value, io::Error> {
    Ok(match settings(&app.db).await? {
        Some((endpoint, model, key, models)) => json!({
            "endpoint":endpoint,
            "model":model,
            "hasKey":!key.is_empty(),
            "desktopDiagnostics":true,
            "models":serde_json::from_str::<Vec<String>>(&models).map_err(|_| io::Error::other(DB_ERROR))?
        }),
        None => {
            json!({"endpoint":"","model":"","hasKey":false,"desktopDiagnostics":true,"models":[]})
        }
    })
}

async fn save_config(app: &App, body: ConfigBody) -> Result<Value, io::Error> {
    let endpoint = body.endpoint.trim().trim_end_matches('/');
    let model = body.model.trim();
    let models = body.models.unwrap_or_else(|| vec![model.to_owned()]);
    if models.len() > 500
        || models
            .iter()
            .any(|m| m.trim() != m || m.is_empty() || m.len() > 200)
        || (!models.is_empty() && !models.iter().any(|m| m == model))
        || (models.is_empty() && !model.is_empty())
        || !http_endpoint(endpoint)
        || endpoint.len() > 2048
        || model.len() > 200
        || body.key.as_ref().is_some_and(|k| k.len() > 4096)
    {
        return Err(io::Error::other(
            "请填写有效的模型 ID 和 HTTP(S) API 基础地址",
        ));
    }
    let mut tx = app
        .db
        .begin()
        .await
        .map_err(|_| io::Error::other(DB_ERROR))?;
    // A missing key retains the stored credential only for the same endpoint.
    sqlx::query("INSERT INTO playground_config VALUES(1,?,?,COALESCE(?,'')) ON CONFLICT(id) DO UPDATE SET endpoint=excluded.endpoint, model=excluded.model, api_key=CASE WHEN ? IS NULL AND playground_config.endpoint=excluded.endpoint THEN playground_config.api_key ELSE excluded.api_key END")
        .bind(endpoint).bind(model).bind(&body.key).bind(&body.key).execute(&mut *tx).await.map_err(|_| io::Error::other(DB_ERROR))?;
    sqlx::query("INSERT OR REPLACE INTO playground_model_selection VALUES(1,?)")
        .bind(json!(models).to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| io::Error::other(DB_ERROR))?;
    tx.commit().await.map_err(|_| io::Error::other(DB_ERROR))?;
    Ok(json!(true))
}

async fn model_list(app: &App, endpoint: &str, key: Option<&str>) -> Result<Value, io::Error> {
    let endpoint = endpoint.trim().trim_end_matches('/');
    if !http_endpoint(endpoint) || endpoint.len() > 2048 || key.is_some_and(|k| k.len() > 4096) {
        return Err(io::Error::other("请填写有效的 HTTP(S) API 基础地址"));
    }
    // A missing key reuses the stored credential only for the same endpoint.
    let key = match key.map(str::trim).filter(|key| !key.is_empty()) {
        Some(key) => key.to_owned(),
        None => match settings(&app.db).await? {
            Some((saved, _, saved_key, _)) if saved == endpoint => saved_key,
            _ => String::new(),
        },
    };
    let (_child, mut input, mut lines) = worker("models.mjs").await?;
    let task = async {
        input
            .write_all(format!("{}\n", json!({"endpoint":endpoint,"key":key})).as_bytes())
            .await
            .map_err(|_| io::Error::other(WORKER_ERROR))?;
        let line = lines
            .next_line()
            .await
            .map_err(|_| io::Error::other(WORKER_ERROR))?
            .ok_or_else(|| io::Error::other(WORKER_ERROR))?;
        let event: Value =
            serde_json::from_str(&line).map_err(|_| io::Error::other(WORKER_ERROR))?;
        event
            .get("models")
            .cloned()
            .map(|models| json!({"models": models}))
            .ok_or_else(|| io::Error::other("无法获取模型列表，请检查服务地址和 API Key"))
    };
    tokio::time::timeout(Duration::from_secs(20), task)
        .await
        .map_err(|_| io::Error::other("获取模型列表超时，请稍后重试"))?
}

async fn sessions(app: &App) -> Result<Value, io::Error> {
    let rows: Vec<(String, String, i64)> = sqlx::query_as(
        "SELECT id,title,updated FROM playground_sessions ORDER BY updated DESC LIMIT 50",
    )
    .fetch_all(&app.db)
    .await
    .map_err(|_| io::Error::other(DB_ERROR))?;
    Ok(json!(
        rows.into_iter()
            .map(|(id, title, updated)| json!({"id":id,"title":title,"updated":updated}))
            .collect::<Vec<_>>()
    ))
}

async fn session(app: &App, id: &str) -> Result<Value, io::Error> {
    if !valid_session_id(id) {
        return Err(io::Error::other("无效的会话 ID"));
    }
    let row: Option<(String, i64, String)> =
        sqlx::query_as("SELECT title,updated,messages FROM playground_sessions WHERE id=?")
            .bind(id)
            .fetch_optional(&app.db)
            .await
            .map_err(|_| io::Error::other(DB_ERROR))?;
    let (title, updated, messages) = row.ok_or_else(|| io::Error::other("会话不存在"))?;
    let messages: Value =
        serde_json::from_str(&messages).map_err(|_| io::Error::other(DB_ERROR))?;
    Ok(json!({"id":id,"title":title,"updated":updated,"messages":messages}))
}

async fn save_session(
    app: &App,
    id: &str,
    title: &str,
    messages: &[Turn],
) -> Result<Value, io::Error> {
    if !valid_session_id(id) {
        return Err(io::Error::other("无效的会话 ID"));
    }
    let title = title.trim();
    if title.is_empty()
        || title.chars().count() > 120
        || messages.len() > 24
        || messages
            .iter()
            .any(|m| !matches!(m.role.as_str(), "user" | "assistant") || m.text.trim().is_empty())
        || messages.iter().map(|m| m.text.len()).sum::<usize>() > 65536
    {
        return Err(io::Error::other("会话内容超出限制"));
    }
    let messages = serde_json::to_string(messages).map_err(|_| io::Error::other(DB_ERROR))?;
    sqlx::query("INSERT INTO playground_sessions(id,title,messages,updated) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET title=excluded.title,messages=excluded.messages,updated=excluded.updated")
        .bind(id)
        .bind(title)
        .bind(messages)
        .bind(now())
        .execute(&app.db)
        .await
        .map_err(|_| io::Error::other(DB_ERROR))?;
    Ok(json!(true))
}

async fn remove_session(app: &App, id: &str) -> Result<Value, io::Error> {
    if !valid_session_id(id) {
        return Err(io::Error::other("无效的会话 ID"));
    }
    sqlx::query("DELETE FROM playground_sessions WHERE id=?")
        .bind(id)
        .execute(&app.db)
        .await
        .map_err(|_| io::Error::other(DB_ERROR))?;
    Ok(json!(true))
}

/// Handle the Playground operations that need async SQLite or a worker.
pub async fn operate(app: &App, op: Operation) -> io::Result<Value> {
    match op {
        Operation::PlaygroundConfig => read_config(app).await,
        Operation::PlaygroundSaveConfig {
            endpoint,
            model,
            key,
            models,
        } => {
            save_config(
                app,
                ConfigBody {
                    endpoint,
                    model,
                    key,
                    models,
                },
            )
            .await
        }
        Operation::PlaygroundModels { endpoint, key } => {
            model_list(app, &endpoint, key.as_deref()).await
        }
        Operation::PlaygroundSessions => sessions(app).await,
        Operation::PlaygroundSession { id } => session(app, &id).await,
        Operation::PlaygroundSaveSession {
            id,
            title,
            messages,
        } => save_session(app, &id, &title, &messages).await,
        Operation::PlaygroundDeleteSession { id } => remove_session(app, &id).await,
        _ => Err(io::Error::other("需要同步上下文")),
    }
}

// ---------------------------------------------------------------------------
// File tools
// ---------------------------------------------------------------------------

/// Resolve an assistant-supplied path against the service account's home.
/// Absolute-looking paths are treated as home-relative; `~` is accepted.
fn home_relative(raw: &str) -> io::Result<PathBuf> {
    let trimmed = raw.trim();
    let rest = if trimmed == "~" {
        ""
    } else if let Some(rest) = trimmed.strip_prefix("~/") {
        rest
    } else {
        trimmed.trim_start_matches('/')
    };
    let path = Path::new(rest);
    if path.components().any(|component| {
        !matches!(component, Component::Normal(_) | Component::CurDir) || {
            let name = component.as_os_str().to_string_lossy();
            name.starts_with(".api-ssh") || name.starts_with(".api-part-")
        }
    }) {
        return Err(io::Error::other("需要服务账号主目录内的相对路径"));
    }
    Ok(path.to_path_buf())
}

fn permission_string(mode: u32) -> String {
    "rwxrwxrwx"
        .chars()
        .enumerate()
        .map(|(i, c)| if mode & (1 << (8 - i)) != 0 { c } else { '-' })
        .collect()
}

fn list_directory(app: &App, raw: &str, offset: usize) -> io::Result<Value> {
    let path = home_relative(raw)?;
    let path = if path.as_os_str().is_empty() {
        PathBuf::from(".")
    } else {
        path
    };
    use cap_std::fs::PermissionsExt;
    let mut entries = std::collections::BTreeMap::new();
    for item in app.home.read_dir(&path)? {
        let item = item?;
        let name = item
            .file_name()
            .into_string()
            .map_err(|_| io::Error::other("文件名不是 UTF-8"))?;
        if name.starts_with(".api-part-") || name.starts_with(".api-ssh") {
            continue;
        }
        if entries.len() >= 4096 {
            return Err(io::Error::other("目录项目过多，请缩小目录范围"));
        }
        let metadata = app.home.symlink_metadata(path.join(&name))?;
        let modified = metadata
            .modified()?
            .into_std()
            .duration_since(std::time::UNIX_EPOCH)
            .ok()
            .map(|d| d.as_secs());
        let kind = if metadata.is_dir() {
            "dir"
        } else if metadata.is_file() {
            "file"
        } else {
            "other"
        };
        let bytes = metadata.is_file().then(|| metadata.len());
        entries.insert(
            name.clone(),
            json!({
                "name":name,
                "kind":kind,
                "bytes":bytes,
                "modified":modified,
                "permissions":permission_string(metadata.permissions().mode()),
            }),
        );
    }
    let total = entries.len();
    let entries: Vec<_> = entries.into_values().skip(offset).take(100).collect();
    Ok(json!({"total":total,"offset":offset,"entries":entries}))
}

fn read_text_file(app: &App, raw: &str, offset: usize) -> io::Result<Value> {
    let path = home_relative(raw)?;
    if path.as_os_str().is_empty() {
        return Err(io::Error::other("请指定文件路径"));
    }
    let metadata = app.home.symlink_metadata(&path)?;
    if !metadata.is_file() {
        return Err(io::Error::other("仅支持普通文件"));
    }
    let mut bytes = Vec::new();
    app.home
        .open(&path)?
        .take(4 * 1024 * 1024 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() > 4 * 1024 * 1024 {
        return Err(io::Error::other("文件超过 4 MiB"));
    }
    let text = String::from_utf8_lossy(&bytes);
    let mut chars = text.chars().skip(offset);
    let text: String = chars.by_ref().take(8000).collect();
    Ok(json!({"text":text,"offset":offset,"more":chars.next().is_some()}))
}

fn file_tool(app: &App, event: &Value) -> Value {
    let Some(path) = event["path"].as_str() else {
        return json!({"error":"请指定路径"});
    };
    let offset = event["offset"].as_u64().unwrap_or(0) as usize;
    let result = if event["type"] == "list_directory" {
        list_directory(app, path, offset)
    } else {
        read_text_file(app, path, offset)
    };
    result.unwrap_or_else(|error| json!({"error": error.to_string()}))
}

async fn shell_tool(app: &App, event: &Value) -> Value {
    let Some(command) = event["command"]
        .as_str()
        .filter(|s| !s.is_empty() && s.len() <= 16000)
    else {
        return json!({"error":"命令为空或过长"});
    };
    let home = app.home_path.clone();
    let command = command.to_owned();
    match tokio::task::spawn_blocking(move || {
        run_shell_timeout(&home, &command, None, Duration::from_secs(30))
    })
    .await
    {
        Ok(Ok(value)) => value,
        Ok(Err(error)) => json!({"error": error.to_string()}),
        Err(_) => json!({"error":"Shell 执行失败"}),
    }
}

// ---------------------------------------------------------------------------
// Encrypted streaming chat
// ---------------------------------------------------------------------------

fn seal_line(cipher: &Aes256Gcm, challenge: &str, seq: u64, value: &Value) -> io::Result<String> {
    let mut iv = [0u8; 12];
    iv[4..].copy_from_slice(&seq.to_be_bytes());
    let data = cipher
        .encrypt((&iv).into(), value.to_string().as_bytes())
        .map_err(|_| io::Error::other("无法加密回复"))?;
    Ok(format!(
        "{}\n",
        json!({"challenge":challenge,"iv":STANDARD.encode(iv),"data":STANDARD.encode(data)})
    ))
}

fn stream_response(cipher: &Aes256Gcm, challenge: &str, seq: u64, value: &Value) -> Response {
    let body = seal_line(cipher, challenge, seq, value)
        .map(Body::from)
        .unwrap_or_else(|_| Body::empty());
    (
        [
            ("content-type", "application/x-ndjson; charset=utf-8"),
            ("cache-control", "no-store"),
            ("x-accel-buffering", "no"),
        ],
        body,
    )
        .into_response()
}

fn chat_headers() -> [(&'static str, &'static str); 3] {
    [
        ("content-type", "application/x-ndjson; charset=utf-8"),
        ("cache-control", "no-store"),
        ("x-accel-buffering", "no"),
    ]
}

fn unauthorized() -> Response {
    StatusCode::UNAUTHORIZED.into_response()
}

pub async fn chat(State(app): State<Shared>, Json(msg): Json<Envelope>) -> Response {
    let Some(start) = app.challenges.lock().unwrap().remove(&msg.challenge) else {
        return unauthorized();
    };
    if start.elapsed() >= Duration::from_secs(60) {
        return unauthorized();
    }
    let Ok(iv): Result<[u8; 12], _> = STANDARD
        .decode(&msg.iv)
        .ok()
        .and_then(|value| value.try_into().ok())
        .ok_or_else(unauthorized)
    else {
        return unauthorized();
    };
    let Ok(data) = STANDARD.decode(&msg.data) else {
        return unauthorized();
    };
    let request_cipher = cipher(&app.secret, &msg.challenge, b"api-ssh/v1/request");
    let Ok(plain) = request_cipher.decrypt((&iv).into(), data.as_slice()) else {
        return unauthorized();
    };
    let response_cipher = cipher(&app.secret, &msg.challenge, b"api-ssh/v1/response");
    let Ok(request) = serde_json::from_slice::<Chat>(&plain) else {
        return stream_response(
            &response_cipher,
            &msg.challenge,
            0,
            &json!({"type":"error","message":"请求格式无效"}),
        );
    };
    if let Err(error) = validate_messages(&request.messages) {
        return stream_response(
            &response_cipher,
            &msg.challenge,
            0,
            &json!({"type":"error","message":error.to_string()}),
        );
    }
    let Ok(permit) = RUNS.try_acquire() else {
        return stream_response(
            &response_cipher,
            &msg.challenge,
            0,
            &json!({"type":"error","message":"AI 正忙，请稍后再试"}),
        );
    };
    let stored = match settings(&app.db).await {
        Ok(Some(settings)) => settings,
        Ok(None) => {
            return stream_response(
                &response_cipher,
                &msg.challenge,
                0,
                &json!({"type":"error","message":"请先保存模型配置"}),
            );
        }
        Err(error) => {
            return stream_response(
                &response_cipher,
                &msg.challenge,
                0,
                &json!({"type":"error","message":error.to_string()}),
            );
        }
    };
    let (endpoint, default_model, key, models) = stored;
    let model = request.model.clone().unwrap_or(default_model);
    let allowed = serde_json::from_str::<Vec<String>>(&models)
        .map(|models| models.contains(&model))
        .unwrap_or(false);
    if !allowed || model.is_empty() {
        return stream_response(
            &response_cipher,
            &msg.challenge,
            0,
            &json!({"type":"error","message":"请先在模型配置中加入此模型"}),
        );
    }
    let (mut child, mut input, mut lines) = match worker("agent.mjs").await {
        Ok(worker) => worker,
        Err(error) => {
            return stream_response(
                &response_cipher,
                &msg.challenge,
                0,
                &json!({"type":"error","message":error.to_string()}),
            );
        }
    };
    let (sender, receiver) = mpsc::channel::<Result<Bytes, std::convert::Infallible>>(32);
    let app = app.clone();
    let challenge = msg.challenge.clone();
    let summarize = request.summarize;
    let diagnostics = request.desktop_diagnostics;
    let messages = request.messages;
    tokio::spawn(async move {
        let _permit = permit;
        let mut seq = 0u64;
        let reports: std::collections::BTreeMap<_, _> = PI_REPORTS.iter().copied().collect();
        let initial = json!({"endpoint":endpoint,"model":model,"key":key,"messages":messages,"stream":true,"summarize":summarize,"diagnostics":diagnostics,"reports":reports});
        if input
            .write_all(format!("{initial}\n").as_bytes())
            .await
            .is_err()
        {
            emit(
                &sender,
                &response_cipher,
                &challenge,
                &mut seq,
                json!({"type":"error","message":WORKER_ERROR}),
            )
            .await;
            return;
        }
        let deadline = tokio::time::Instant::now() + CHAT_BUDGET;
        let mut calls = 0u32;
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                emit(
                    &sender,
                    &response_cipher,
                    &challenge,
                    &mut seq,
                    json!({"type":"error","message":"AI 请求超时，请稍后重试"}),
                )
                .await;
                break;
            }
            let received = tokio::select! {
                _ = sender.closed() => break,
                received = tokio::time::timeout(remaining, lines.next_line()) => received,
            };
            let line = match received {
                Ok(Ok(Some(line))) => line,
                Ok(Ok(None)) => {
                    emit(
                        &sender,
                        &response_cipher,
                        &challenge,
                        &mut seq,
                        json!({"type":"error","message":"AI 工作进程已退出，请检查服务日志"}),
                    )
                    .await;
                    break;
                }
                Ok(Err(_)) => {
                    emit(
                        &sender,
                        &response_cipher,
                        &challenge,
                        &mut seq,
                        json!({"type":"error","message":WORKER_ERROR}),
                    )
                    .await;
                    break;
                }
                Err(_) => {
                    emit(
                        &sender,
                        &response_cipher,
                        &challenge,
                        &mut seq,
                        json!({"type":"error","message":"AI 请求超时，请稍后重试"}),
                    )
                    .await;
                    break;
                }
            };
            let event: Value = match serde_json::from_str(&line) {
                Ok(event) => event,
                Err(_) => {
                    emit(
                        &sender,
                        &response_cipher,
                        &challenge,
                        &mut seq,
                        json!({"type":"error","message":WORKER_ERROR}),
                    )
                    .await;
                    break;
                }
            };
            if matches!(
                event["type"].as_str(),
                Some("delta" | "thinking" | "tool" | "begin")
            ) {
                if !emit(&sender, &response_cipher, &challenge, &mut seq, event).await {
                    break;
                }
                continue;
            }
            let next = match event["type"].as_str() {
                Some("list_directory" | "read_text_file") => file_tool(&app, &event),
                Some("shell") if diagnostics || summarize => {
                    json!({"error":"当前模式仅支持只读诊断"})
                }
                Some("diagnostic_report") if diagnostics && !summarize => {
                    let command = PI_REPORTS.iter().find_map(|(name, command)| {
                        (Some(*name) == event["report"].as_str()).then_some(*command)
                    });
                    match command {
                        Some(command) => shell_tool(&app, &json!({"command":command})).await,
                        None => json!({"error":"未知诊断项目"}),
                    }
                }
                Some("server_status") if diagnostics && !summarize => {
                    match tokio::task::spawn_blocking(crate::dashboard::status).await {
                        Ok(Ok(value)) => value,
                        Ok(Err(error)) => json!({"error":error.to_string()}),
                        Err(error) => json!({"error":error.to_string()}),
                    }
                }
                Some("shell") => shell_tool(&app, &event).await,
                Some("done") => {
                    let mut event = event;
                    event["type"] = json!("done");
                    if event.get("actions").is_none() {
                        event["actions"] = json!([]);
                    }
                    emit(&sender, &response_cipher, &challenge, &mut seq, event).await;
                    break;
                }
                Some("error") => {
                    let message = event["message"]
                        .as_str()
                        .unwrap_or("模型调用失败，请检查服务地址、模型 ID、API Key 和工具调用支持");
                    emit(
                        &sender,
                        &response_cipher,
                        &challenge,
                        &mut seq,
                        json!({"type":"error","message":message}),
                    )
                    .await;
                    break;
                }
                _ => {
                    emit(
                        &sender,
                        &response_cipher,
                        &challenge,
                        &mut seq,
                        json!({"type":"error","message":WORKER_ERROR}),
                    )
                    .await;
                    break;
                }
            };
            calls += 1;
            if calls > 16 {
                emit(
                    &sender,
                    &response_cipher,
                    &challenge,
                    &mut seq,
                    json!({"type":"error","message":"本轮工具调用次数达到上限"}),
                )
                .await;
                break;
            }
            if input
                .write_all(format!("{next}\n").as_bytes())
                .await
                .is_err()
            {
                break;
            }
        }
        let _ = child.kill().await;
    });
    (
        chat_headers(),
        Body::from_stream(ReceiverStream::new(receiver)),
    )
        .into_response()
}

async fn emit(
    sender: &mpsc::Sender<Result<Bytes, std::convert::Infallible>>,
    cipher: &Aes256Gcm,
    challenge: &str,
    seq: &mut u64,
    value: Value,
) -> bool {
    let Ok(line) = seal_line(cipher, challenge, *seq, &value) else {
        return false;
    };
    *seq += 1;
    sender.send(Ok(Bytes::from(line))).await.is_ok()
}
