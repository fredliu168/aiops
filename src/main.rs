use aes_gcm::{Aes256Gcm, KeyInit, aead::Aead};
use argon2::{Argon2, PasswordHash, PasswordHasher, PasswordVerifier, password_hash::SaltString};
use axum::{
    Json, Router,
    extract::{
        DefaultBodyLimit, Query, State,
        ws::{Message, WebSocket, WebSocketUpgrade},
        Form,
    },
    http::{HeaderMap, StatusCode, header},
    response::{Html, IntoResponse, Response},
    routing::{get, post},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use cap_std::fs::{Dir, OpenOptions};
use hkdf::Hkdf;
use rand::{RngCore, rngs::OsRng};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::Sha256;
use std::{
    collections::HashMap,
    env, fs,
    io::{self, Read, Write},
    path::{Component, Path, PathBuf},
    process::{Command, Stdio},
    sync::{Arc, Mutex},
    thread,
    time::{Duration, Instant},
};

mod dashboard;
mod browser_proxy;
mod web_access;
mod playground;
mod terminal;
mod authorization;
mod host_agent;

const MAX_TOTAL: u64 = 1024 * 1024 * 1024 * 1024;
const FILE_LIMIT: usize = 4 * 1024 * 1024;
/// A single command session is killed after this long.
const SHELL_TIMEOUT: Duration = Duration::from_secs(30);
/// How much stdout/stderr a single command may return.
const SHELL_OUTPUT_LIMIT: usize = 1024 * 1024;
/// How long a browser may take to attach to a freshly opened terminal.
const TERMINAL_GRACE: Duration = Duration::from_secs(60);
const TERMINAL_MAX_PENDING: usize = 16;
const TERMINAL_MAX_LIVE: usize = 4;

pub(crate) struct App {
    pub(crate) db: sqlx::SqlitePool,
    secret: [u8; 32],
    transfers: Mutex<HashMap<String, (Instant, Transfer)>>,
    root: Dir,
    home: Dir,
    home_path: PathBuf,
    workspace: Option<String>,
    home_label: String,
    challenges: Mutex<HashMap<String, Instant>>,
    /// One-time terminal tickets: id -> (key salt, created).
    tickets: Mutex<HashMap<String, ([u8; 32], Instant)>>,
    live_terminals: Mutex<usize>,
}
pub(crate) type Shared = Arc<App>;

fn random_id() -> String {
    let mut bytes = [0; 32];
    OsRng.fill_bytes(&mut bytes);
    hex::encode(bytes)
}

async fn challenge(State(app): State<Shared>) -> Response {
    let mut pending = app.challenges.lock().unwrap();
    pending.retain(|_, start| start.elapsed() < Duration::from_secs(60));
    if pending.len() >= 4096 {
        return StatusCode::TOO_MANY_REQUESTS.into_response();
    }
    let id = random_id();
    pending.insert(id.clone(), Instant::now());
    (
        [(header::CACHE_CONTROL, "no-store")],
        Json(json!({"challenge": id})),
    )
        .into_response()
}

#[derive(Deserialize)]
struct AccountForm { username: String, password: String }

async fn account_page() -> Html<&'static str> { Html(include_str!("../web/account.html")) }

fn account_cookie(headers: &HeaderMap) -> Option<String> {
    headers.get(header::COOKIE)?.to_str().ok()?.split(';').find_map(|part| {
        let (name,value)=part.trim().split_once('=')?;
        (name=="xingxun_session" && value.len()==64 && value.bytes().all(|b|b.is_ascii_hexdigit())).then(||value.to_owned())
    })
}

async fn account_session(State(app): State<Shared>, headers: HeaderMap) -> Response {
    let Some(token)=account_cookie(&headers) else {return StatusCode::UNAUTHORIZED.into_response()};
    let user=sqlx::query_as::<_,(String,String)>("SELECT username,role FROM user_sessions JOIN users ON users.id=user_sessions.user_id WHERE token=? AND expires>unixepoch()")
        .bind(token).fetch_optional(&app.db).await;
    match user { Ok(Some((username,role))) => Json(json!({"username":username,"role":role})).into_response(), _ => StatusCode::UNAUTHORIZED.into_response() }
}

async fn account_login(State(app): State<Shared>, headers: HeaderMap, Form(form): Form<AccountForm>) -> Response {
    let username=form.username.trim().to_lowercase();
    let row=sqlx::query_as::<_,(i64,String,String)>("SELECT id,password_hash,role FROM users WHERE username=?").bind(username).fetch_optional(&app.db).await;
    let Ok(Some((user_id,hash,_role)))=row else{return (StatusCode::UNAUTHORIZED,"用户名或密码错误").into_response()};
    let Ok(parsed)=PasswordHash::new(&hash) else{return StatusCode::INTERNAL_SERVER_ERROR.into_response()};
    if Argon2::default().verify_password(form.password.as_bytes(),&parsed).is_err(){return (StatusCode::UNAUTHORIZED,"用户名或密码错误").into_response()}
    let token=random_id();
    if sqlx::query("INSERT INTO user_sessions(token,user_id,expires) VALUES(?,?,unixepoch()+2592000)").bind(&token).bind(user_id).execute(&app.db).await.is_err(){return StatusCode::INTERNAL_SERVER_ERROR.into_response()}
    let mut response=Json(json!({"username":form.username.trim()})).into_response();
    let secure=matches!(headers.get("x-forwarded-proto").and_then(|v|v.to_str().ok()),Some("https"));
    let cookie=format!("xingxun_session={token}; Path=/; HttpOnly; SameSite=Strict; Max-Age=2592000{}",if secure{"; Secure"}else{""});
    response.headers_mut().insert(header::SET_COOKIE,cookie.parse().unwrap());
    response
}

async fn account_logout(State(app): State<Shared>, headers: HeaderMap) -> Response {
    if let Some(token)=account_cookie(&headers){let _=sqlx::query("DELETE FROM user_sessions WHERE token=?").bind(token).execute(&app.db).await;}
    let mut response=StatusCode::NO_CONTENT.into_response();response.headers_mut().insert(header::SET_COOKIE,"xingxun_session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0".parse().unwrap());response
}

async fn admin_user_create(State(app): State<Shared>, headers: HeaderMap, Form(form): Form<AccountForm>) -> Response {
    let Some(token)=account_cookie(&headers) else{return StatusCode::UNAUTHORIZED.into_response()};
    let admin=sqlx::query_scalar::<_,bool>("SELECT users.role='admin' FROM user_sessions JOIN users ON users.id=user_sessions.user_id WHERE token=? AND expires>unixepoch()")
        .bind(token).fetch_optional(&app.db).await;
    if !matches!(admin,Ok(Some(true))){return StatusCode::FORBIDDEN.into_response()}
    let username=form.username.trim().to_lowercase();
    if !(3..=40).contains(&username.len())||!username.bytes().all(|b|b.is_ascii_alphanumeric()||b==b'_'||b==b'-')||!(12..=256).contains(&form.password.len()){
        return (StatusCode::BAD_REQUEST,"用户名需为 3-40 位字母、数字、下划线或连字符；密码需为 12-256 位").into_response()
    }
    let salt=SaltString::generate(&mut rand::thread_rng());
    let Ok(hash)=Argon2::default().hash_password(form.password.as_bytes(),&salt) else{return StatusCode::INTERNAL_SERVER_ERROR.into_response()};
    match sqlx::query("INSERT INTO users(username,password_hash,role) VALUES(?,?,'user')").bind(username).bind(hash.to_string()).execute(&app.db).await{
        Ok(_)=>(StatusCode::CREATED,"用户已创建").into_response(),Err(_)=>(StatusCode::CONFLICT,"用户名已存在").into_response()
    }
}

async fn admin_users(State(app): State<Shared>, headers: HeaderMap) -> Response {
    let Some(token)=account_cookie(&headers) else{return StatusCode::UNAUTHORIZED.into_response()};
    let admin=sqlx::query_scalar::<_,bool>("SELECT users.role='admin' FROM user_sessions JOIN users ON users.id=user_sessions.user_id WHERE token=? AND expires>unixepoch()")
        .bind(token).fetch_optional(&app.db).await;
    if !matches!(admin,Ok(Some(true))){return StatusCode::FORBIDDEN.into_response()}
    match sqlx::query_as::<_,(i64,String,String)>("SELECT id,username,role FROM users ORDER BY username").fetch_all(&app.db).await{
        Ok(rows)=>Json(json!({"users":rows.into_iter().map(|(id,username,role)|json!({"id":id,"username":username,"role":role})).collect::<Vec<_>>()})).into_response(),
        Err(_)=>StatusCode::INTERNAL_SERVER_ERROR.into_response()
    }
}

async fn admin_audit(State(app): State<Shared>, headers: HeaderMap) -> Response {
    let Some(token)=account_cookie(&headers) else{return StatusCode::UNAUTHORIZED.into_response()};
    let admin=sqlx::query_scalar::<_,bool>("SELECT users.role='admin' FROM user_sessions JOIN users ON users.id=user_sessions.user_id WHERE token=? AND expires>unixepoch()")
        .bind(token).fetch_optional(&app.db).await;
    if !matches!(admin,Ok(Some(true))){return StatusCode::FORBIDDEN.into_response()}
    match sqlx::query_as::<_,(String,String,String,i64)>("SELECT users.username,action,origin,created FROM user_host_audit JOIN users ON users.id=user_host_audit.user_id ORDER BY created DESC LIMIT 500").fetch_all(&app.db).await{
        Ok(rows)=>Json(json!({"events":rows.into_iter().map(|(username,action,origin,created)|json!({"username":username,"action":action,"origin":origin,"created":created})).collect::<Vec<_>>()})).into_response(),
        Err(_)=>StatusCode::INTERNAL_SERVER_ERROR.into_response()
    }
}

#[derive(Deserialize)]
struct HostRecord { name: String, origin: String, secret: Option<String>, previous_origin: Option<String> }
async fn account_hosts(State(app): State<Shared>, headers: HeaderMap, method: axum::http::Method, body: axum::body::Bytes) -> Response {
    let Some(token)=account_cookie(&headers) else{return StatusCode::UNAUTHORIZED.into_response()};
    let user=sqlx::query_scalar::<_,i64>("SELECT user_id FROM user_sessions WHERE token=? AND expires>unixepoch()").bind(token).fetch_optional(&app.db).await;
    let Ok(Some(user_id))=user else{return StatusCode::UNAUTHORIZED.into_response()};
    if method==axum::http::Method::GET {
        let rows=sqlx::query_as::<_,(String,String,Option<String>)>("SELECT name,origin,secret FROM user_hosts WHERE user_id=? ORDER BY name,origin").bind(user_id).fetch_all(&app.db).await;
        return match rows {Ok(rows)=>Json(json!({"hosts":rows.into_iter().map(|(name,origin,secret)|json!({"name":name,"origin":origin,"secret":secret.and_then(|v|unseal_host_secret(&app.secret,&v))})).collect::<Vec<_>>()})).into_response(),Err(_)=>StatusCode::INTERNAL_SERVER_ERROR.into_response()};
    }
    if method==axum::http::Method::DELETE {
        let Ok(body)=serde_json::from_slice::<serde_json::Value>(&body) else{return StatusCode::BAD_REQUEST.into_response()};
        let Some(origin)=body["origin"].as_str() else{return StatusCode::BAD_REQUEST.into_response()};
        let removed=sqlx::query("DELETE FROM user_hosts WHERE user_id=? AND origin=?").bind(user_id).bind(origin).execute(&app.db).await;
        return match removed {Ok(result)=>{if result.rows_affected()>0{let _=sqlx::query("INSERT INTO user_host_audit(user_id,action,origin,created) VALUES(?,'删除',?,unixepoch())").bind(user_id).bind(origin).execute(&app.db).await;}StatusCode::NO_CONTENT.into_response()},Err(_)=>StatusCode::INTERNAL_SERVER_ERROR.into_response()};
    }
    let Ok(host)=serde_json::from_slice::<HostRecord>(&body) else{return StatusCode::BAD_REQUEST.into_response()};
    if host.name.len()>80||host.origin.len()>2048||!host.origin.starts_with("https://")&&!host.origin.starts_with("http://127.")&&!host.origin.starts_with("http://localhost")||host.secret.as_ref().is_some_and(|s|!s.is_empty()&&!valid_secret(s)){return StatusCode::BAD_REQUEST.into_response()}
    let previous=host.previous_origin.as_deref().filter(|p|!p.is_empty()&&*p!=host.origin);
    let existing=sqlx::query_scalar::<_,i64>("SELECT 1 FROM user_hosts WHERE user_id=? AND origin=?").bind(user_id).bind(&host.origin).fetch_optional(&app.db).await;
    if previous.is_some()&&matches!(existing,Ok(Some(_))){return (StatusCode::CONFLICT,"目标地址已存在于你的服务器列表中").into_response()}
    let old_exists=if let Some(previous)=previous{sqlx::query_scalar::<_,i64>("SELECT 1 FROM user_hosts WHERE user_id=? AND origin=?").bind(user_id).bind(previous).fetch_optional(&app.db).await.ok().flatten().is_some()}else{false};
    let action=if matches!(existing,Ok(Some(_)))||old_exists {"修改"} else {"新增"};
    let had_secret=host.secret.is_some();
    let encrypted=host.secret.filter(|s|!s.is_empty()).and_then(|s|seal_host_secret(&app.secret,&s));
    if had_secret && encrypted.is_none(){return StatusCode::INTERNAL_SERVER_ERROR.into_response()}
    let mut tx=match app.db.begin().await{Ok(tx)=>tx,Err(_)=>return StatusCode::INTERNAL_SERVER_ERROR.into_response()};
    if let Some(previous)=previous{if sqlx::query("DELETE FROM user_hosts WHERE user_id=? AND origin=?").bind(user_id).bind(previous).execute(&mut *tx).await.is_err(){return StatusCode::INTERNAL_SERVER_ERROR.into_response()}}
    if sqlx::query("INSERT INTO user_hosts(user_id,name,origin,secret) VALUES(?,?,?,?) ON CONFLICT(user_id,origin) DO UPDATE SET name=excluded.name,secret=COALESCE(excluded.secret,user_hosts.secret)").bind(user_id).bind(&host.name).bind(&host.origin).bind(encrypted).execute(&mut *tx).await.is_err(){return StatusCode::INTERNAL_SERVER_ERROR.into_response()}
    if sqlx::query("INSERT INTO user_host_audit(user_id,action,origin,created) VALUES(?,?,?,unixepoch())").bind(user_id).bind(action).bind(&host.origin).execute(&mut *tx).await.is_err(){return StatusCode::INTERNAL_SERVER_ERROR.into_response()}
    match tx.commit().await {Ok(_)=>StatusCode::NO_CONTENT.into_response(),Err(_)=>StatusCode::INTERNAL_SERVER_ERROR.into_response()}
}

fn valid_secret(s:&str)->bool{s.len()==64&&s.bytes().all(|b|b.is_ascii_hexdigit())}
fn seal_host_secret(master:&[u8;32],secret:&str)->Option<String>{let cipher=Aes256Gcm::new(master.into());let mut nonce=[0;12];OsRng.fill_bytes(&mut nonce);let encrypted=cipher.encrypt((&nonce).into(),secret.as_bytes()).ok()?;Some(STANDARD.encode([nonce.as_slice(),encrypted.as_slice()].concat()))}
fn unseal_host_secret(master:&[u8;32],value:&str)->Option<String>{let bytes=STANDARD.decode(value).ok()?;let (nonce,data)=bytes.split_at_checked(12)?;let plain=Aes256Gcm::new(master.into()).decrypt(nonce.into(),data).ok()?;String::from_utf8(plain).ok()}

#[derive(Serialize, Deserialize)]
pub(crate) struct Envelope {
    challenge: String,
    iv: String,
    data: String,
}

pub(crate) fn cipher(secret: &[u8], challenge: &str, direction: &[u8]) -> Aes256Gcm {
    let mut key = [0; 32];
    Hkdf::<Sha256>::new(Some(challenge.as_bytes()), secret)
        .expand(direction, &mut key)
        .unwrap();
    Aes256Gcm::new((&key).into())
}

async fn call(
    axum::extract::OriginalUri(uri): axum::extract::OriginalUri,
    State(app): State<Shared>,
    Json(msg): Json<Envelope>,
) -> Result<Json<Envelope>, StatusCode> {
    let unauthorized = StatusCode::UNAUTHORIZED;
    let start = app
        .challenges
        .lock()
        .unwrap()
        .remove(&msg.challenge)
        .ok_or(unauthorized)?;
    if start.elapsed() >= Duration::from_secs(60) {
        return Err(unauthorized);
    }
    let iv: [u8; 12] = STANDARD
        .decode(msg.iv)
        .ok()
        .and_then(|v| v.try_into().ok())
        .ok_or(unauthorized)?;
    let data = STANDARD.decode(msg.data).map_err(|_| unauthorized)?;
    let plain = cipher(&app.secret, &msg.challenge, b"api-ssh/v1/request")
        .decrypt((&iv).into(), data.as_slice())
        .map_err(|_| unauthorized)?;
    let result: io::Result<Value> = if uri.path() == "/history/v1/call" {
        journal(&app.db, &plain).await
    } else {
        match serde_json::from_slice::<Operation>(&plain) {
            Ok(Operation::Admin { request }) => authorization::handle(&app.db, request).await,
            Ok(Operation::HostRead { operation }) => {
                let action = operation.get("action").and_then(Value::as_str);
                let authorization = if action == Some("session_read") {
                    authorization::require_administrator(
                        &app.db,
                        operation.get("session").and_then(Value::as_str).unwrap_or(""),
                    ).await
                } else {
                    Ok(())
                };
                if let Err(error) = authorization {
                    Err(error)
                } else if !matches!(action, Some("status" | "docker_containers" | "docker_images" | "nginx_list" | "nginx_read" | "session_read" | "session_close")) {
                    Err(io::Error::other("不支持的只读操作"))
                } else {
                    tokio::task::spawn_blocking(move || host_agent::request(&operation))
                        .await.map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?
                }
            },
            Ok(Operation::BrowserProxyTickets { count }) => browser_proxy::batch(count),
            Ok(Operation::BrowserProxy { host, port }) => browser_proxy::ticket(host, port),
            Ok(Operation::Terminal) => open_terminal(&app),
            Ok(Operation::Complete { line, cwd }) => run_complete(&app, &line, cwd.as_deref()),
            Ok(op) if op.is_playground() => playground::operate(&app, op).await,
            Ok(op) => {
                let worker = app.clone();
                match tokio::task::spawn_blocking(move || {
                    if let Operation::Transfer { file } = op {
                        let mut tokens = worker.transfers.lock().unwrap();
                        tokens
                            .retain(|_, (issued, _)| issued.elapsed() < Duration::from_secs(3600));
                        if tokens.len() >= 4096 {
                            return Err(io::Error::other("传输任务过多"));
                        }
                        let token = random_id();
                        tokens.insert(token.clone(), (Instant::now(), file));
                        return Ok(json!({"token":token}));
                    }
                    if let Operation::Home {
                        path,
                        after,
                        hide_hidden,
                    } = op
                    {
                        let mut page = execute(
                            &worker,
                            &worker.home,
                            Operation::Page {
                                path,
                                after,
                                hide_hidden,
                            },
                        )?;
                        page["home_label"] = json!(worker.home_label);
                        page["workspace"] = json!(worker.workspace);
                        Ok(page)
                    } else {
                        execute(&worker, &worker.root, op)
                    }
                })
                .await
                {
                    Ok(inner) => inner,
                    Err(_) => return Err(StatusCode::INTERNAL_SERVER_ERROR),
                }
            }
            Err(_) => Err(io::Error::other("请求格式无效")),
        }
    };
    let body = match result {
        Ok(value) => json!({"ok":value}),
        Err(e) => json!({"error": e.to_string()}),
    };
    let mut iv = [0; 12];
    OsRng.fill_bytes(&mut iv);
    let data = cipher(&app.secret, &msg.challenge, b"api-ssh/v1/response")
        .encrypt((&iv).into(), body.to_string().as_bytes())
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    Ok(Json(Envelope {
        challenge: msg.challenge,
        iv: STANDARD.encode(iv),
        data: STANDARD.encode(data),
    }))
}

#[derive(Deserialize, Serialize)]
struct JournalRecord {
    rid: String,
    direction: String,
    path: String,
    name: String,
    total: u64,
    offset: u64,
    state: String,
    id: String,
}

async fn journal(db: &sqlx::SqlitePool, plain: &[u8]) -> io::Result<Value> {
    #[derive(Deserialize)]
    #[serde(tag = "op", rename_all = "lowercase")]
    enum Request {
        List,
        Save { record: JournalRecord },
    }
    match serde_json::from_slice(plain)? {
        Request::List => {
            let rows: Vec<String> = sqlx::query_scalar(
                "SELECT record FROM transfer_history ORDER BY updated DESC, rowid DESC",
            )
            .fetch_all(db)
            .await
            .map_err(io::Error::other)?;
            let records = rows
                .iter()
                .map(|row| serde_json::from_str(row))
                .collect::<Result<_, _>>()?;
            Ok(Value::Array(records))
        }
        Request::Save { record } => {
            if record.rid.is_empty()
                || record.offset > record.total
                || record.total > MAX_TOTAL
                || !matches!(record.direction.as_str(), "上传" | "下载")
                || !matches!(record.state.as_str(), "传输中" | "已完成" | "待续传")
            {
                return Err(io::Error::other("无效传输记录"));
            }
            sqlx::query("INSERT INTO transfer_history(rid,record,updated) VALUES(?,?,?) ON CONFLICT(rid) DO UPDATE SET record=excluded.record,updated=excluded.updated")
                .bind(&record.rid).bind(serde_json::to_string(&record)?)
                .bind(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_err(io::Error::other)?.as_millis() as i64)
                .execute(db).await.map_err(io::Error::other)?;
            Ok(json!(true))
        }
    }
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum Operation {
    Admin { request: authorization::Request },
    HostRead { operation: Value },
    Browse { url: String },
    BrowserProxyTickets { count: u8 },
    BrowserProxy { host: String, port: u16 },
    ServerStatus,
    NginxCheck { #[serde(default)] reload: bool },
    Docker { action: dashboard::Action, #[serde(default)] id: String, #[serde(default)] path: String },
    Transfer {
        file: Transfer,
    },
    Shell {
        command: String,
        #[serde(default)]
        cwd: Option<String>,
    },
    Complete {
        line: String,
        #[serde(default)]
        cwd: Option<String>,
    },
    Terminal,
    Home {
        #[serde(default)]
        hide_hidden: bool,
        path: String,
        after: Option<String>,
    },
    Page {
        #[serde(default)]
        hide_hidden: bool,
        path: String,
        after: Option<String>,
    },
    Mkdir {
        path: String,
    },
    Edit {
        path: String,
        original: String,
        text: String,
        #[serde(default)]
        append: bool,
    },
    /// 用 base64 编码的二进制内容覆盖已有文件（例如编辑后的 xlsx）。
    Save {
        path: String,
        original: String,
        data: String,
        #[serde(default)]
        create: bool,
    },
    Delete {
        path: String,
        recursive: bool,
    },
    Rename {
        path: String,
        name: String,
    },
    /// 把 path 移动到同一工作目录树内的 target 目录下，文件名保持不变。
    Move {
        path: String,
        target: String,
    },
    Range {
        path: String,
        offset: u64,
    },
    Part {
        path: String,
        id: String,
        total: u64,
        offset: u64,
        data: Option<String>,
    },
    List {
        path: String,
    },
    Read {
        path: String,
    },
    Upload {
        path: String,
        data: String,
    },
    #[serde(rename = "playground_config")]
    PlaygroundConfig,
    #[serde(rename = "playground_save_config")]
    PlaygroundSaveConfig {
        endpoint: String,
        model: String,
        #[serde(default)]
        key: Option<String>,
        #[serde(default)]
        models: Option<Vec<String>>,
    },
    #[serde(rename = "playground_models")]
    PlaygroundModels {
        endpoint: String,
        #[serde(default)]
        key: Option<String>,
    },
    #[serde(rename = "playground_sessions")]
    PlaygroundSessions,
    #[serde(rename = "playground_session")]
    PlaygroundSession {
        id: String,
    },
    #[serde(rename = "playground_save_session")]
    PlaygroundSaveSession {
        id: String,
        title: String,
        messages: Vec<playground::Turn>,
    },
    #[serde(rename = "playground_delete_session")]
    PlaygroundDeleteSession {
        id: String,
    },
}

impl Operation {
    /// Async operations are routed before the blocking file/command executor.
    fn is_playground(&self) -> bool {
        matches!(
            self,
            Operation::PlaygroundConfig
                | Operation::PlaygroundSaveConfig { .. }
                | Operation::PlaygroundModels { .. }
                | Operation::PlaygroundSessions
                | Operation::PlaygroundSession { .. }
                | Operation::PlaygroundSaveSession { .. }
                | Operation::PlaygroundDeleteSession { .. }
        )
    }
}

fn validate_path(path: &Path) -> io::Result<()> {
    if path
        .components()
        .any(|c| c.as_os_str().to_string_lossy().starts_with(".api-part-"))
        || path
            .components()
            .any(|c| c.as_os_str().to_string_lossy().starts_with(".api-ssh"))
        || path
            .components()
            .any(|c| !matches!(c, Component::Normal(_) | Component::CurDir))
    {
        return Err(io::Error::other("需要工作目录内的相对路径"));
    }
    Ok(())
}
fn write_part(
    root: &Dir,
    path: &Path,
    id: &str,
    total: &u64,
    offset: &u64,
    data: Option<&[u8]>,
) -> io::Result<u64> {
    use sha2::Digest;
    use std::io::{Seek, SeekFrom};
    if *total > MAX_TOTAL || id.len() != 64 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(io::Error::other("文件超限或任务标识无效"));
    }
    static LOCK: Mutex<()> = Mutex::new(());
    let _guard = LOCK.lock().unwrap();
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let dir = root.open_dir(parent)?;
    let name = path
        .file_name()
        .ok_or_else(|| io::Error::other("缺少文件名"))?;
    let tmp = format!(
        ".api-part-{}",
        hex::encode(Sha256::digest(format!("{id}/{total}/{}", path.display())))
    );
    let mut f = dir.open_with(
        &tmp,
        OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false),
    )?;
    let pos = f.metadata()?.len();
    let mut next = pos;
    if let Some(data) = data {
        let bytes = data;
        if pos != *offset || bytes.len() > FILE_LIMIT || pos + bytes.len() as u64 > *total {
            return Err(io::Error::other("请重新查询续传位置"));
        }
        f.seek(SeekFrom::Start(pos))?;
        f.write_all(bytes)?;
        f.sync_data()?;
        next += bytes.len() as u64;
        if next == *total {
            dir.hard_link(&tmp, &dir, name)?;
            dir.remove_file(&tmp)?;
        }
    }
    Ok(next)
}
#[derive(Clone, Deserialize)]
#[serde(tag = "direction", rename_all = "lowercase")]
enum Transfer {
    Upload {
        path: String,
        id: String,
        total: u64,
    },
    Download {
        path: String,
    },
}

async fn binary(
    State(app): State<Shared>,
    headers: axum::http::HeaderMap,
    body: axum::body::Bytes,
) -> Response {
    let Some(token) = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
    else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let file = app
        .transfers
        .lock()
        .unwrap()
        .get(token)
        .filter(|(t, _)| t.elapsed() < Duration::from_secs(3600))
        .map(|(_, f)| f.clone());
    let Some(file) = file else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let Some(offset) = headers
        .get("x-offset")
        .and_then(|v| v.to_str().ok()?.parse::<u64>().ok())
    else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    let probe = headers.get("x-probe").is_some();
    let result = tokio::task::spawn_blocking(move || -> io::Result<Response> {
        match file {
            Transfer::Upload { path, id, total } => {
                let path = Path::new(&path);
                validate_path(path)?;
                let next = write_part(
                    &app.root,
                    path,
                    &id,
                    &total,
                    &offset,
                    if probe { None } else { Some(&body) },
                )?;
                Ok(Json(json!({"offset":next})).into_response())
            }
            Transfer::Download { path } => {
                use std::io::{Seek, SeekFrom};
                let path = Path::new(&path);
                validate_path(path)?;
                if !app.root.symlink_metadata(path)?.is_file() {
                    return Err(io::Error::other("需要普通文件"));
                }
                let mut f = app.root.open(path)?;
                let meta = f.metadata()?;
                let total = meta.len();
                if total > MAX_TOTAL || offset > total {
                    return Err(io::Error::other("偏移或大小超限"));
                }
                let mut data = vec![
                    0;
                    if probe {
                        0
                    } else {
                        (total - offset).min(FILE_LIMIT as u64) as usize
                    }
                ];
                f.seek(SeekFrom::Start(offset))?;
                f.read_exact(&mut data)?;
                Ok((
                    [
                        ("x-total", total.to_string()),
                        ("x-version", format!("{:?}", meta.modified()?)),
                        ("cache-control", "no-store".into()),
                    ],
                    data,
                )
                    .into_response())
            }
        }
    })
    .await;
    match result {
        Ok(Ok(r)) => r,
        Ok(Err(e)) => (StatusCode::CONFLICT, e.to_string()).into_response(),
        Err(_) => StatusCode::INTERNAL_SERVER_ERROR.into_response(),
    }
}

fn execute(app: &App, root: &Dir, op: Operation) -> io::Result<Value> {
    let path = match &op {
        Operation::Browse { url } => {
            if url.len() > 4096 { return Err(io::Error::other("网址过长")); }
            static SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(4);
            let _slot = SLOTS.try_acquire().map_err(|_| io::Error::other("浏览请求较多，请稍后重试"))?;
            let output = Command::new("timeout").args(["25", "python3", "-I", "-c", include_str!("web_reader.py"), url]).output()?;
            if !output.status.success() {
                let reason = String::from_utf8_lossy(&output.stderr);
                return Err(io::Error::other(if reason.trim().is_empty() { "网页请求超时" } else { reason.trim() }.to_owned()));
            }
            return Ok(serde_json::from_slice(&output.stdout)?);
        }
        Operation::NginxCheck { reload } => {
            if env::var_os("HOST_AGENT_SOCKET").is_some() {
                return Err(io::Error::other("请切换管理员账号，选择宿主机或 Nginx 容器后执行配置检查"));
            }
            let checked = Command::new("nginx").arg("-t").output()?;
            let message = String::from_utf8_lossy(&checked.stderr).trim().to_owned();
            if !checked.status.success() { return Err(io::Error::other(message)); }
            if *reload {
                let applied = Command::new("systemctl").args(["reload", "nginx"]).output()?;
                if !applied.status.success() {
                    return Err(io::Error::other(String::from_utf8_lossy(&applied.stderr).trim().to_owned()));
                }
            }
            return Ok(json!({"message":message}));
        }
        Operation::ServerStatus => return dashboard::status(),
        Operation::Docker { action, id, path } => return dashboard::docker(root, action, id, path),
        Operation::Shell { command, cwd } => {
            return run_shell(&app.home_path, command, cwd.as_deref());
        }
        Operation::Complete { line, cwd } => {
            return run_complete(app, line, cwd.as_deref());
        }
        Operation::BrowserProxyTickets { .. } | Operation::BrowserProxy { .. } | Operation::Terminal | Operation::Transfer { .. } | Operation::Home { .. } => {
            return Err(io::Error::other("需要 Home 上下文"));
        }
        Operation::HostRead { .. } | Operation::Admin { .. }
        | Operation::PlaygroundConfig
        | Operation::PlaygroundSaveConfig { .. }
        | Operation::PlaygroundModels { .. }
        | Operation::PlaygroundSessions
        | Operation::PlaygroundSession { .. }
        | Operation::PlaygroundSaveSession { .. }
        | Operation::PlaygroundDeleteSession { .. } => {
            return Err(io::Error::other("需要异步上下文"));
        }
        Operation::Page { path, .. }
        | Operation::Mkdir { path }
        | Operation::Edit { path, .. }
        | Operation::Save { path, .. }
        | Operation::Delete { path, .. }
        | Operation::Rename { path, .. }
        | Operation::Move { path, .. }
        | Operation::Range { path, .. }
        | Operation::Part { path, .. }
        | Operation::List { path }
        | Operation::Read { path }
        | Operation::Upload { path, .. } => Path::new(path),
    };
    validate_path(path)?;
    match &op {
        Operation::HostRead { .. } | Operation::Admin { .. } | Operation::Browse { .. } | Operation::NginxCheck { .. } | Operation::ServerStatus | Operation::Docker { .. } | Operation::Shell { .. }
        | Operation::Complete { .. }
        | Operation::BrowserProxyTickets { .. } | Operation::BrowserProxy { .. } | Operation::Terminal
        | Operation::Transfer { .. }
        | Operation::Home { .. }
        | Operation::PlaygroundConfig
        | Operation::PlaygroundSaveConfig { .. }
        | Operation::PlaygroundModels { .. }
        | Operation::PlaygroundSessions
        | Operation::PlaygroundSession { .. }
        | Operation::PlaygroundSaveSession { .. }
        | Operation::PlaygroundDeleteSession { .. } => {
            unreachable!()
        }
        Operation::Range { offset, .. } => {
            use std::io::{Seek, SeekFrom};
            if !root.symlink_metadata(path)?.is_file() {
                return Err(io::Error::other("需要普通文件"));
            }
            let mut f = root.open(path)?;
            let meta = f.metadata()?;
            let total = meta.len();
            if total > MAX_TOTAL || *offset > total {
                return Err(io::Error::other("文件大小或偏移超限"));
            }
            f.seek(SeekFrom::Start(*offset))?;
            let mut bytes = vec![0; (total - offset).min(FILE_LIMIT as u64) as usize];
            f.read_exact(&mut bytes)?;
            Ok(
                json!({"data":STANDARD.encode(bytes),"total":total,"version":format!("{:?}",meta.modified()?)}),
            )
        }
        Operation::Part {
            id,
            total,
            offset,
            data,
            ..
        } => {
            let bytes = data
                .as_ref()
                .map(|v| STANDARD.decode(v))
                .transpose()
                .map_err(io::Error::other)?;
            let next = write_part(root, path, id, total, offset, bytes.as_deref())?;
            Ok(json!({"offset":next}))
        }
        Operation::Page { .. } | Operation::List { .. } => {
            let mut entries = std::collections::BTreeMap::new();
            let paging = matches!(op, Operation::Page { .. });
            for item in root.read_dir(path)? {
                let item = item?;
                let name = item
                    .file_name()
                    .into_string()
                    .map_err(|_| io::Error::other("文件名不是 UTF-8"))?;
                if (matches!(
                    &op,
                    Operation::Page {
                        hide_hidden: true,
                        ..
                    }
                ) && name.starts_with('.'))
                    || name.starts_with(".api-part-")
                    || name.starts_with(".api-ssh")
                    || matches!(&op,Operation::Page {after:Some(cursor),..} if &name<=cursor)
                {
                    continue;
                }
                let m = root.symlink_metadata(path.join(&name))?;
                let modified = m
                    .modified()?
                    .into_std()
                    .duration_since(std::time::UNIX_EPOCH)
                    .ok()
                    .map(|d| d.as_secs());
                use cap_std::fs::PermissionsExt;
                let mode = m.permissions().mode();
                let permissions: String = "rwxrwxrwx"
                    .chars()
                    .enumerate()
                    .map(|(i, c)| if mode & (1 << (8 - i)) != 0 { c } else { '-' })
                    .collect();
                entries.insert(name.clone(),json!({"name":name,"kind":if m.is_dir(){"dir"}else if m.is_file(){"file"}else{"other"},"bytes":m.is_file().then(||m.len()),"modified":modified,"permissions":permissions}));
                if paging && entries.len() > 101 {
                    entries.pop_last();
                }
                if !paging && entries.len() > 4096 {
                    return Err(io::Error::other("请使用分页接口"));
                }
            }
            let more = paging && entries.len() > 100;
            if more {
                entries.pop_last();
            }
            let next = more.then(|| entries.last_key_value().unwrap().0.clone());
            let rows: Vec<_> = entries.into_values().collect();
            if paging {
                Ok(json!({"entries":rows,"next":next}))
            } else {
                Ok(json!(rows))
            }
        }
        Operation::Mkdir { .. } => {
            root.create_dir(path)?;
            Ok(json!(true))
        }
        Operation::Delete { recursive, .. } => {
            if path.file_name().is_none() {
                return Err(io::Error::other("不能删除工作目录"));
            }
            if root.symlink_metadata(path)?.is_dir() {
                if *recursive {
                    root.remove_dir_all(path)?;
                } else {
                    root.remove_dir(path)?;
                }
            } else {
                root.remove_file(path)?;
            }
            Ok(json!(true))
        }
        Operation::Rename { name, .. } => {
            use std::ffi::OsStr;
            if name.is_empty()
                || name.trim() != name
                || name == "."
                || name == ".."
                || name.contains('/')
                || name.contains('\\')
                || name.starts_with(".api-part-")
                || name.starts_with(".api-ssh")
                || Path::new(name)
                    .components()
                    .any(|c| !matches!(c, Component::Normal(_)))
            {
                return Err(io::Error::other("新文件名无效"));
            }
            let source = path
                .file_name()
                .ok_or_else(|| io::Error::other("不能重命名工作目录"))?;
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let dir = root.open_dir(parent)?;
            if source == OsStr::new(name) {
                return Ok(json!(true));
            }
            if root.symlink_metadata(path)?.is_dir() {
                // 目录不能建硬链接：先确认没有同名项，再用重命名。
                if dir.symlink_metadata(OsStr::new(name)).is_ok() {
                    return Err(io::Error::other("同名项已存在"));
                }
                dir.rename(source, &dir, OsStr::new(name))?;
                return Ok(json!(true));
            }
            // hard_link is no-clobber, unlike rename which could replace an existing entry.
            dir.hard_link(source, &dir, OsStr::new(name))?;
            if let Err(error) = dir.remove_file(source) {
                let _ = dir.remove_file(OsStr::new(name));
                return Err(error);
            }
            Ok(json!(true))
        }
        Operation::Move { target, .. } => {
            validate_path(Path::new(target))?;
            let name = path
                .file_name()
                .ok_or_else(|| io::Error::other("不能移动工作目录"))?;
            if name.to_string_lossy().starts_with(".api-part-") {
                return Err(io::Error::other("不能移动临时文件"));
            }
            let destination = Path::new(target);
            if destination.starts_with(path) {
                return Err(io::Error::other("不能移动到自身或子目录"));
            }
            if !root.symlink_metadata(destination)?.is_dir() {
                return Err(io::Error::other("目标不是目录"));
            }
            let moved = destination.join(name);
            if moved == path {
                return Ok(json!(true));
            }
            let to = root.open_dir(destination)?;
            if root.symlink_metadata(&moved).is_ok() {
                return Err(io::Error::other("目标目录已有同名项"));
            }
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let from = root.open_dir(parent)?;
            if root.symlink_metadata(path)?.is_dir() {
                // 目录不能建硬链接：同名项已确认不存在，用重命名完成移动。
                root.rename(path, &root, &moved)?;
            } else {
                from.hard_link(name, &to, name)?;
                if let Err(error) = from.remove_file(name) {
                    let _ = to.remove_file(name);
                    return Err(error);
                }
            }
            Ok(json!(true))
        }
        Operation::Edit {
            original,
            text,
            append,
            ..
        } => {
            use sha2::Digest;
            static EDIT_LOCK: Mutex<()> = Mutex::new(());
            let _guard = EDIT_LOCK.lock().unwrap();
            let meta = root.symlink_metadata(path)?;
            if !meta.is_file() {
                return Err(io::Error::other("仅支持普通文件"));
            }
            let mut old = Vec::new();
            root.open(path)?
                .take(FILE_LIMIT as u64 + 1)
                .read_to_end(&mut old)?;
            if old.len() > FILE_LIMIT || hex::encode(Sha256::digest(&old)) != *original {
                return Err(io::Error::other("文件过大或已更改，请重新打开"));
            }
            if !append {
                old.clear();
            }
            old.extend_from_slice(text.as_bytes());
            if old.len() > FILE_LIMIT {
                return Err(io::Error::other("文本上限 4 MiB"));
            }
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let dir = root.open_dir(parent)?;
            let tmp = format!(".api-part-edit-{}", random_id());
            let mut f = dir.open_with(&tmp, OpenOptions::new().write(true).create_new(true))?;
            let result = (|| {
                f.set_permissions(meta.permissions())?;
                f.write_all(&old)?;
                f.sync_all()?;
                dir.rename(
                    &tmp,
                    &dir,
                    path.file_name()
                        .ok_or_else(|| io::Error::other("缺少文件名"))?,
                )
            })();
            if result.is_err() {
                let _ = dir.remove_file(&tmp);
            }
            result?;
            Ok(json!(true))
        }
        Operation::Save {
            original,
            data,
            create,
            ..
        } => {
            use sha2::Digest;
            use std::io::Write;
            static SAVE_LOCK: Mutex<()> = Mutex::new(());
            let _guard = SAVE_LOCK.lock().unwrap();
            let bytes = STANDARD.decode(data).map_err(io::Error::other)?;
            if bytes.len() > FILE_LIMIT {
                return Err(io::Error::other("文件超过 4 MiB"));
            }
            let existing = root.symlink_metadata(path).ok();
            match &existing {
                Some(meta) if !meta.is_file() => {
                    return Err(io::Error::other("仅支持普通文件"));
                }
                Some(_) => {
                    let mut old = Vec::new();
                    root.open(path)?
                        .take(FILE_LIMIT as u64 + 1)
                        .read_to_end(&mut old)?;
                    if old.len() > FILE_LIMIT || hex::encode(Sha256::digest(&old)) != *original {
                        return Err(io::Error::other("文件已更改，请重新打开"));
                    }
                }
                None if *create => {}
                None => return Err(io::Error::other("文件不存在")),
            }
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let dir = root.open_dir(parent)?;
            let tmp = format!(".api-part-save-{}", random_id());
            let mut f = dir.open_with(&tmp, OpenOptions::new().write(true).create_new(true))?;
            let result = (|| {
                if let Some(meta) = &existing {
                    f.set_permissions(meta.permissions())?;
                }
                f.write_all(&bytes)?;
                f.sync_all()?;
                dir.rename(
                    &tmp,
                    &dir,
                    path.file_name()
                        .ok_or_else(|| io::Error::other("缺少文件名"))?,
                )
            })();
            if result.is_err() {
                let _ = dir.remove_file(&tmp);
            }
            result?;
            Ok(json!({"bytes": bytes.len()}))
        }
        Operation::Read { .. } => {
            if !root.symlink_metadata(path)?.is_file() {
                return Err(io::Error::other("仅支持普通文件"));
            }
            let f = root.open(path)?;
            let mut bytes = Vec::new();
            f.take(FILE_LIMIT as u64 + 1).read_to_end(&mut bytes)?;
            if bytes.len() > FILE_LIMIT {
                return Err(io::Error::other("文件超过 4 MiB"));
            }
            Ok(json!({"data":STANDARD.encode(bytes)}))
        }
        Operation::Upload { data, .. } => {
            let bytes = STANDARD.decode(data).map_err(io::Error::other)?;
            if bytes.len() > FILE_LIMIT {
                return Err(io::Error::other("文件超过 4 MiB"));
            }
            let parent = path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let name = path
                .file_name()
                .ok_or_else(|| io::Error::other("缺少文件名"))?;
            let dir = root.open_dir(parent)?;
            let tmp = format!(".upload-{}", random_id());
            let mut file = dir.open_with(&tmp, OpenOptions::new().write(true).create_new(true))?;
            let result = file
                .write_all(&bytes)
                .and_then(|_| file.sync_all())
                .and_then(|_| dir.hard_link(&tmp, &dir, name));
            dir.remove_file(&tmp)?;
            result?;
            Ok(json!({"bytes":bytes.len()}))
        }
    }
}

enum TermEvent {
    Data(Vec<u8>),
    Exit(Option<i32>),
}

struct LiveGuard(Shared);

impl Drop for LiveGuard {
    fn drop(&mut self) {
        let mut live = self.0.live_terminals.lock().unwrap();
        *live = live.saturating_sub(1);
    }
}

fn open_terminal(app: &App) -> io::Result<Value> {
    let mut tickets = app.tickets.lock().unwrap();
    tickets.retain(|_, (_, created)| created.elapsed() < TERMINAL_GRACE);
    if tickets.len() >= TERMINAL_MAX_PENDING {
        return Err(io::Error::other("终端连接过多，请稍后重试"));
    }
    let mut salt = [0u8; 32];
    OsRng.fill_bytes(&mut salt);
    let id = random_id();
    tickets.insert(id.clone(), (salt, Instant::now()));
    Ok(json!({"session": id, "salt": hex::encode(salt)}))
}

async fn terminal_handler(
    State(app): State<Shared>,
    Query(params): Query<HashMap<String, String>>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    if let Some(origin) = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok()) {
        let host = headers
            .get(header::HOST)
            .and_then(|v| v.to_str().ok())
            .unwrap_or_default();
        if origin != format!("http://{host}") && origin != format!("https://{host}") {
            return StatusCode::FORBIDDEN.into_response();
        }
    }
    let Some(id) = params.get("s") else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    let entry = app.tickets.lock().unwrap().remove(id);
    let Some((salt, created)) = entry else {
        return StatusCode::GONE.into_response();
    };
    if created.elapsed() >= TERMINAL_GRACE {
        return StatusCode::GONE.into_response();
    }
    {
        let mut live = app.live_terminals.lock().unwrap();
        if *live >= TERMINAL_MAX_LIVE {
            return StatusCode::TOO_MANY_REQUESTS.into_response();
        }
        *live += 1;
    }
    let live = LiveGuard(app.clone());
    ws.max_message_size(64 * 1024)
        .on_upgrade(move |socket| async move {
            let _live = live;
            run_terminal(app, socket, salt).await;
        })
}

async fn run_terminal(app: Shared, mut socket: WebSocket, salt: [u8; 32]) {
    let mut c2s = terminal::Channel::new(&app.secret, &salt, b"api-ssh/v1/term/c2s");
    let mut s2c = terminal::Channel::new(&app.secret, &salt, b"api-ssh/v1/term/s2c");

    // The first frame must be the encrypted hello; nothing happens before it.
    let hello = match tokio::time::timeout(Duration::from_secs(15), socket.recv()).await {
        Ok(Some(Ok(Message::Binary(frame)))) => c2s.open(&frame).ok(),
        _ => None,
    };
    let Some(hello) = hello.filter(|plain| plain.first() == Some(&0)) else {
        return;
    };
    let (cols, rows) = if hello.len() >= 5 {
        (
            u16::from_be_bytes([hello[1], hello[2]]),
            u16::from_be_bytes([hello[3], hello[4]]),
        )
    } else {
        (80, 24)
    };

    // An explicitly installed user-owned launcher may bridge a container to its
    // host account without elevating the API service or mounting host devices.
    let host_launcher = app.home_path.join(".config/xingxun/terminal-shell");
    let shell = env::var("TERMINAL_SHELL")
        .or_else(|_| if host_launcher.is_file() {
            Ok(host_launcher.to_string_lossy().into_owned())
        } else { env::var("SHELL") })
        .ok()
        .filter(|path| path.starts_with('/'))
        .unwrap_or_else(|| {
            // The default container shell is sh, which lacks readline completion.
            if Path::new("/bin/bash").is_file() {
                "/bin/bash".into()
            } else {
                "/bin/sh".into()
            }
        });
    let pty = match terminal::spawn(cols, rows, &app.home_path, &app.home_path, &shell) {
        Ok(pty) => pty,
        Err(error) => {
            let mut plain = vec![3u8];
            plain.extend_from_slice(format!("无法启动终端：{error}").as_bytes());
            let _ = socket.send(Message::Binary(s2c.seal(&plain).into())).await;
            return;
        }
    };

    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<TermEvent>();
    let master = pty.master;
    let reader_tx = tx.clone();
    thread::spawn(move || {
        // Owns and closes the master fd; the reader exits once the slave side closes.
        let mut buffer = [0u8; 16384];
        loop {
            let read = unsafe { nix::libc::read(master, buffer.as_mut_ptr().cast(), buffer.len()) };
            if read > 0 {
                if reader_tx
                    .send(TermEvent::Data(buffer[..read as usize].to_vec()))
                    .is_err()
                {
                    break;
                }
            } else if read == 0 {
                break;
            } else if io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                break;
            }
        }
        let _ = reader_tx.send(TermEvent::Exit(None));
        unsafe { nix::libc::close(master) };
    });
    let waiter_tx = tx.clone();
    let child = pty.pid;
    thread::spawn(move || {
        let code = match nix::sys::wait::waitpid(child, None) {
            Ok(nix::sys::wait::WaitStatus::Exited(_, code)) => Some(code),
            Ok(nix::sys::wait::WaitStatus::Signaled(_, signal, _)) => Some(128 + signal as i32),
            _ => None,
        };
        let _ = waiter_tx.send(TermEvent::Exit(code));
    });
    drop(tx);

    let mut exit_code = None;
    loop {
        tokio::select! {
            message = socket.recv() => {
                match message {
                    Some(Ok(Message::Binary(frame))) => match c2s.open(&frame) {
                        Ok(plain) => match plain.first().copied() {
                            Some(1) => {
                                let data = plain[1..].to_vec();
                                let fd = master;
                                let _ = tokio::time::timeout(
                                    Duration::from_secs(5),
                                    tokio::task::spawn_blocking(move || write_all(fd, &data)),
                                ).await;
                            }
                            Some(2) if plain.len() >= 5 => {
                                let cols = u16::from_be_bytes([plain[1], plain[2]]);
                                let rows = u16::from_be_bytes([plain[3], plain[4]]);
                                let _ = terminal::resize(master, cols, rows);
                            }
                            Some(3) => break,
                            _ => {}
                        },
                        Err(_) => break,
                    },
                    Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break,
                    Some(Ok(_)) => {}
                }
            }
            event = rx.recv() => {
                match event {
                    Some(TermEvent::Data(bytes)) => {
                        let mut plain = Vec::with_capacity(bytes.len() + 1);
                        plain.push(1);
                        plain.extend_from_slice(&bytes);
                        if socket.send(Message::Binary(s2c.seal(&plain).into())).await.is_err() {
                            break;
                        }
                    }
                    Some(TermEvent::Exit(code)) => {
                        exit_code = code;
                        let mut plain = vec![2u8];
                        plain.extend_from_slice(&code.unwrap_or(-1).to_be_bytes());
                        let _ = socket.send(Message::Binary(s2c.seal(&plain).into())).await;
                        break;
                    }
                    None => break,
                }
            }
        }
    }
    terminal::kill(pty.pid);
    if exit_code.is_none() {
        let _ = tokio::time::timeout(Duration::from_secs(2), async {
            while let Some(event) = rx.recv().await {
                if let TermEvent::Exit(_) = event {
                    break;
                }
            }
        })
        .await;
    }
    if let Some(path) = &pty.rcfile {
        let _ = std::fs::remove_file(path);
    }
    let _ = socket.send(Message::Close(None)).await;
}

fn write_all(fd: i32, data: &[u8]) {
    let mut offset = 0;
    while offset < data.len() {
        let written =
            unsafe { nix::libc::write(fd, data[offset..].as_ptr().cast(), data.len() - offset) };
        if written <= 0 {
            if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                continue;
            }
            break;
        }
        offset += written as usize;
    }
}

fn drain<R: Read + Send + 'static>(
    mut reader: R,
    limit: usize,
) -> std::sync::mpsc::Receiver<Vec<u8>> {
    let (sender, receiver) = std::sync::mpsc::channel();
    thread::spawn(move || {
        let mut sent = 0usize;
        let mut buffer = [0u8; 8192];
        loop {
            match reader.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if sent < limit {
                        let take = n.min(limit - sent);
                        sent += take;
                        if sender.send(buffer[..take].to_vec()).is_err() {
                            break;
                        }
                    }
                }
            }
        }
    });
    receiver
}

/// Collect streamed chunks, stopping once the reader thread ends or it goes idle.
fn collect(receiver: std::sync::mpsc::Receiver<Vec<u8>>) -> Vec<u8> {
    let grace = Duration::from_millis(400);
    let mut kept = Vec::new();
    let mut deadline = Instant::now() + grace;
    loop {
        let wait = deadline.saturating_duration_since(Instant::now());
        match receiver.recv_timeout(wait.max(Duration::from_millis(1))) {
            Ok(chunk) => {
                kept.extend_from_slice(&chunk);
                deadline = Instant::now() + grace;
            }
            Err(_) => break,
        }
    }
    kept
}

/// Programs that need a real terminal; the single-command runner has none.
fn interactive_program(command: &str) -> Option<String> {
    let first = command.split_whitespace().next()?;
    let name = Path::new(first).file_name()?.to_str()?;
    const BLOCK: &[&str] = &[
        "vim", "vi", "view", "vimdiff", "nvim", "nano", "pico", "emacs", "less", "more", "man",
        "htop", "watch", "tmux", "screen", "ssh", "sftp", "telnet", "ftp", "su", "sudo", "passwd",
    ];
    if BLOCK.contains(&name) {
        return Some(name.to_string());
    }
    if name == "top" && !command.split_whitespace().any(|part| part == "-b") {
        return Some(name.to_string());
    }
    None
}

/// Resolve the working directory a request asked for.
fn resolve_dir(home: &Path, requested: Option<&str>) -> io::Result<PathBuf> {
    match requested {
        Some(raw) if !raw.trim().is_empty() => {
            let candidate = Path::new(raw);
            if !candidate.is_absolute() {
                return Err(io::Error::other("工作目录需要绝对路径"));
            }
            let canonical =
                fs::canonicalize(candidate).map_err(|_| io::Error::other("工作目录不存在"))?;
            if !canonical.is_dir() {
                return Err(io::Error::other("工作目录不是目录"));
            }
            Ok(canonical)
        }
        _ => Ok(home.to_path_buf()),
    }
}

/// Split a completion token into (directory to scan, display prefix, name prefix).
fn path_parts(home: &Path, dir: &Path, token: &str) -> (PathBuf, String, String) {
    if let Some(rest) = token.strip_prefix("~/") {
        let cut = rest.rfind('/').map(|index| index + 1).unwrap_or(0);
        let (dir_rel, prefix) = rest.split_at(cut);
        (
            home.join(dir_rel),
            format!("~/{dir_rel}"),
            prefix.to_string(),
        )
    } else if token == "~" {
        (home.to_path_buf(), "~/".to_string(), String::new())
    } else if token.starts_with('/') {
        let cut = token.rfind('/').map(|index| index + 1).unwrap_or(1);
        (
            PathBuf::from(&token[..cut]),
            token[..cut].to_string(),
            token[cut..].to_string(),
        )
    } else if let Some(slash) = token.rfind('/') {
        let (dir_rel, prefix) = token.split_at(slash + 1);
        (dir.join(dir_rel), dir_rel.to_string(), prefix.to_string())
    } else {
        (dir.to_path_buf(), String::new(), token.to_string())
    }
}

/// Tab completion for the stateless command box: commands from PATH or file paths.
fn run_complete(app: &App, line: &str, requested: Option<&str>) -> io::Result<Value> {
    let dir = resolve_dir(&app.home_path, requested)?;
    let token = line
        .rsplit(|c: char| c.is_whitespace())
        .next()
        .unwrap_or("")
        .to_string();
    let first = line.split_whitespace().next().unwrap_or("");
    let command_name = Path::new(first)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("");
    let directories_only = matches!(command_name, "cd" | "pushd" | "popd");
    // A word after the command is an argument, not a command name: complete paths.
    let token_start = line.len() - token.len();
    let is_argument = line[..token_start].chars().any(|c| c.is_whitespace());
    let mut matches: Vec<String> = Vec::new();
    if is_argument
        || token.is_empty()
        || token.contains('/')
        || token.starts_with('.')
        || token.starts_with('~')
    {
        let (base, shown, prefix) = path_parts(&app.home_path, &dir, &token);
        if let Ok(entries) = fs::read_dir(&base) {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().into_owned();
                if !name.starts_with(&prefix) {
                    continue;
                }
                if prefix.is_empty() && name.starts_with('.') {
                    continue;
                }
                let is_dir = entry
                    .path()
                    .metadata()
                    .map(|meta| meta.is_dir())
                    .unwrap_or(false);
                if directories_only && !is_dir {
                    continue;
                }
                let mut full = format!("{shown}{name}");
                if is_dir {
                    full.push('/');
                }
                matches.push(full);
            }
        }
    } else {
        let mut seen = std::collections::BTreeSet::new();
        const BUILTINS: &[&str] = &[
            "cd", "echo", "pwd", "export", "unset", "exit", "source", "type", "which", "history",
        ];
        for name in BUILTINS {
            if name.starts_with(&token) {
                seen.insert((*name).to_string());
            }
        }
        if let Ok(path) = env::var("PATH") {
            for directory in path.split(':').filter(|part| !part.is_empty()) {
                if let Ok(entries) = fs::read_dir(directory) {
                    for entry in entries.flatten() {
                        let name = entry.file_name().to_string_lossy().into_owned();
                        if name.starts_with(&token)
                            && entry
                                .file_type()
                                .map(|kind| kind.is_file() || kind.is_symlink())
                                .unwrap_or(false)
                        {
                            seen.insert(name);
                        }
                    }
                }
            }
        }
        matches.extend(seen);
    }
    matches.sort();
    matches.dedup();
    matches.truncate(200);
    Ok(json!({"token": token, "matches": matches}))
}

/// Run one non-interactive command through `sh -c`, capped in time and output.
///
/// The final `$PWD` is reported back over an extra pipe, so the web client can
/// pass it as `cwd` on the next command and `cd` behaves like a shell session.
fn run_shell(cwd: &Path, command: &str, requested: Option<&str>) -> io::Result<Value> {
    run_shell_timeout(cwd, command, requested, SHELL_TIMEOUT)
}

/// Like [`run_shell`], but with an explicit timeout for other callers.
pub(crate) fn run_shell_timeout(
    cwd: &Path,
    command: &str,
    requested: Option<&str>,
    limit: Duration,
) -> io::Result<Value> {
    use std::os::unix::process::CommandExt;
    if command.trim().is_empty() {
        return Err(io::Error::other("命令为空"));
    }
    if let Some(name) = interactive_program(command) {
        return Err(io::Error::other(format!(
            "{name} 是交互式程序，单次命令没有终端；请点「连接终端」在 PTY 中运行"
        )));
    }
    let dir = resolve_dir(cwd, requested)?;
    let mut fds = [0i32; 2];
    if unsafe { nix::libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let (read_fd, write_fd) = (fds[0], fds[1]);
    let script = format!(
        "{command}\n__api_ssh_status=$?; printf '%s' \"$PWD\" >&3 2>/dev/null; exit $__api_ssh_status"
    );
    let mut command = Command::new("/bin/sh");
    command
        .arg("-c")
        .arg(script)
        .current_dir(&dir)
        .env_clear()
        .env("PATH", "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        .env("HOME", &dir)
        .env("TERM", "dumb")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    unsafe {
        command.pre_exec(move || {
            if nix::libc::setsid() == -1 {
                return Err(io::Error::last_os_error());
            }
            if nix::libc::dup2(write_fd, 3) == -1 {
                return Err(io::Error::last_os_error());
            }
            if write_fd != 3 {
                nix::libc::close(write_fd);
            }
            Ok(())
        });
    }
    let mut child = command.spawn()?;
    unsafe { nix::libc::close(write_fd) };
    let stdout = drain(child.stdout.take().unwrap(), SHELL_OUTPUT_LIMIT);
    let stderr = drain(child.stderr.take().unwrap(), SHELL_OUTPUT_LIMIT);
    let start = Instant::now();
    let mut timed_out = false;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break Some(status);
        }
        if start.elapsed() >= limit {
            timed_out = true;
            terminal::kill(nix::unistd::Pid::from_raw(child.id() as i32));
            break child.wait().ok();
        }
        thread::sleep(Duration::from_millis(20));
    };
    let flags = unsafe { nix::libc::fcntl(read_fd, nix::libc::F_GETFL) };
    if flags != -1 {
        unsafe { nix::libc::fcntl(read_fd, nix::libc::F_SETFL, flags | nix::libc::O_NONBLOCK) };
    }
    let mut buffer = [0u8; 4096];
    let read = unsafe { nix::libc::read(read_fd, buffer.as_mut_ptr().cast(), buffer.len()) };
    unsafe { nix::libc::close(read_fd) };
    let reported = if read > 0 {
        String::from_utf8_lossy(&buffer[..read as usize]).to_string()
    } else {
        String::new()
    };
    // Background children may keep the pipes open; never wait on them forever.
    let out = collect(stdout);
    let err = collect(stderr);
    Ok(json!({
        "stdout": String::from_utf8_lossy(&out),
        "stderr": String::from_utf8_lossy(&err),
        "code": status.and_then(|status| status.code()),
        "timed_out": timed_out,
        "cwd": if reported.is_empty() { dir.display().to_string() } else { reported }
    }))
}

async fn security_headers(
    request: axum::extract::Request,
    next: axum::middleware::Next,
) -> Response {
    let mut response = next.run(request).await;
    let headers = response.headers_mut();
    headers.insert(
        header::HeaderName::from_static("x-content-type-options"),
        "nosniff".parse().unwrap(),
    );
    headers.insert(header::CACHE_CONTROL, "no-store".parse().unwrap());
    headers.insert(
        header::HeaderName::from_static("content-security-policy"),
        "default-src 'self'; img-src 'self' data:; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self' ws: wss:; object-src 'none'; frame-ancestors 'none'; base-uri 'none'"
            .parse()
            .unwrap(),
    );
    response
}

async fn viewer_asset(axum::extract::Path(name): axum::extract::Path<String>) -> Result<Response, StatusCode> {
    let path = Path::new(&name);
    if !path.components().all(|c| matches!(c, Component::Normal(_))) {
        return Err(StatusCode::NOT_FOUND);
    }
    let mime = match path.extension().and_then(|s| s.to_str()) {
        Some("js" | "mjs") => "text/javascript",
        Some("wasm") => "application/wasm",
        Some("css") => "text/css",
        Some("json") => "application/json",
        Some("svg") => "image/svg+xml",
        Some("html") => "text/html",
        Some("png") => "image/png",
        Some("woff2") => "font/woff2",
        _ => "application/octet-stream",
    };
    let bytes = tokio::task::spawn_blocking(move || {
        let assets = Dir::open_ambient_dir("file-viewer", cap_std::ambient_authority())?;
        assets.read(name)
    }).await.map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?.map_err(|_| StatusCode::NOT_FOUND)?;
    Ok(([(header::CONTENT_TYPE, mime)], bytes).into_response())
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let secret = fs::read_to_string(env::var("KEY_FILE")?)?;
    let secret: [u8; 32] = hex::decode(secret.trim())?
        .try_into()
        .map_err(|_| "需要 64 个十六进制字符")?;
    let home_path = fs::canonicalize(
        env::var("BROWSE_HOME")
            .or_else(|_| env::var("HOME"))
            .or_else(|_| env::var("FILE_ROOT"))?,
    )?;
    let root_path = fs::canonicalize(env::var("FILE_ROOT")?)?;
    // Keep state next to the managed files so a read-only root filesystem and a
    // writable data mount work without extra configuration. An explicitly
    // configured database path keeps whatever permissions its directory has.
    let (db_path, private_state) = match env::var_os("PLAYGROUND_DB") {
        Some(path) => (PathBuf::from(path), false),
        None => (root_path.join(".api-ssh/playground.sqlite3"), true),
    };
    if let Some(parent) = db_path.parent() {
        fs::create_dir_all(parent)?;
        if private_state {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
        }
    }
    let db = sqlx::sqlite::SqlitePoolOptions::new()
        // SQLite has one writer. Queue application requests in the pool instead
        // of letting independent connections compete for the write lock.
        .max_connections(1)
        .connect_with(
            sqlx::sqlite::SqliteConnectOptions::new()
                .filename(&db_path)
                .create_if_missing(true)
                .journal_mode(sqlx::sqlite::SqliteJournalMode::Wal)
                .busy_timeout(Duration::from_secs(5)),
        )
        .await?;
    sqlx::query("CREATE TABLE IF NOT EXISTS transfer_history(rid TEXT PRIMARY KEY, record TEXT NOT NULL, updated INTEGER NOT NULL)").execute(&db).await?;
    sqlx::query("CREATE TABLE IF NOT EXISTS users(id INTEGER PRIMARY KEY,username TEXT NOT NULL UNIQUE,password_hash TEXT NOT NULL,role TEXT NOT NULL DEFAULT 'user')").execute(&db).await?;
    let _=sqlx::query("ALTER TABLE users ADD COLUMN role TEXT NOT NULL DEFAULT 'user'").execute(&db).await;
    sqlx::query("CREATE TABLE IF NOT EXISTS user_sessions(token TEXT PRIMARY KEY,user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,expires INTEGER NOT NULL)").execute(&db).await?;
    sqlx::query("CREATE TABLE IF NOT EXISTS user_hosts(user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,name TEXT NOT NULL,origin TEXT NOT NULL,secret TEXT,PRIMARY KEY(user_id,origin))").execute(&db).await?;
    sqlx::query("CREATE TABLE IF NOT EXISTS user_host_audit(id INTEGER PRIMARY KEY,user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,action TEXT NOT NULL,origin TEXT NOT NULL,created INTEGER NOT NULL)").execute(&db).await?;
    authorization::initialize(&db).await?;
    match (env::var("ADMIN_USERNAME"),env::var("ADMIN_PASSWORD")){
        (Ok(username),Ok(password))=>{
            let username=username.trim().to_lowercase();
            if !(3..=40).contains(&username.len())||!username.bytes().all(|b|b.is_ascii_alphanumeric()||b==b'_'||b==b'-')||!(12..=256).contains(&password.len()){return Err("ADMIN_USERNAME/ADMIN_PASSWORD 格式无效（密码至少 12 位）".into())}
            let salt=SaltString::generate(&mut rand::thread_rng());
            let hash=Argon2::default().hash_password(password.as_bytes(),&salt).map_err(|_|io::Error::other("管理员密码哈希失败"))?.to_string();
            sqlx::query("INSERT INTO users(username,password_hash,role) VALUES(?,?,'admin') ON CONFLICT(username) DO UPDATE SET role='admin'").bind(username).bind(hash).execute(&db).await?;
        }
        (Err(env::VarError::NotPresent),Err(env::VarError::NotPresent))=>{},
        _=>return Err("ADMIN_USERNAME 与 ADMIN_PASSWORD 必须同时设置".into()),
    }
    playground::initialize(&db).await?;
    let app = Arc::new(App {
        db,
        transfers: Mutex::default(),
        home_label: home_path.display().to_string(),
        home_path: home_path.clone(),
        workspace: root_path
            .strip_prefix(&home_path)
            .ok()
            .and_then(Path::to_str)
            .map(str::to_owned),
        home: Dir::open_ambient_dir(&home_path, cap_std::ambient_authority())?,
        secret,
        root: Dir::open_ambient_dir(env::var("FILE_ROOT")?, cap_std::ambient_authority())?,
        challenges: Mutex::default(),
        tickets: Mutex::default(),
        live_terminals: Mutex::default(),
    });
    let website = Router::new()
        .route("/", get(async || Html(include_str!("../web/index.html"))))
        .route("/account", get(account_page))
        .route("/account.js", get(async || ([(header::CONTENT_TYPE,"text/javascript")],include_str!("../web/account.js"))))
        .route("/api/account/login", post(account_login))
        .route("/api/account/logout", post(account_logout))
        .route("/api/account/session", get(account_session))
        .route("/api/account/hosts", get(account_hosts).post(account_hosts).delete(account_hosts))
        .route("/api/admin/users", get(admin_users).post(admin_user_create))
        .route("/api/admin/audit", get(admin_audit))
        .route(
            "/vendor/xterm.js",
            get(async || {
                (
                    [(header::CONTENT_TYPE, "text/javascript")],
                    include_str!("../web/vendor/xterm.js"),
                )
            }),
        )
        .route(
            "/vendor/addon-fit.js",
            get(async || {
                (
                    [(header::CONTENT_TYPE, "text/javascript")],
                    include_str!("../web/vendor/addon-fit.js"),
                )
            }),
        )
        .route(
            "/vendor/xterm.css",
            get(async || {
                (
                    [(header::CONTENT_TYPE, "text/css")],
                    include_str!("../web/vendor/xterm.css"),
                )
            }),
        )
        .route(
            "/vendor/marked.umd.js",
            get(async || {
                (
                    [(header::CONTENT_TYPE, "text/javascript")],
                    include_str!("../web/vendor/marked.umd.js"),
                )
            }),
        )
        .route(
            "/vendor/purify.min.js",
            get(async || {
                (
                    [(header::CONTENT_TYPE, "text/javascript")],
                    include_str!("../web/vendor/purify.min.js"),
                )
            }),
        )
        .route(
            "/vendor/marked-LICENSE",
            get(async || {
                (
                    [(header::CONTENT_TYPE, "text/plain; charset=utf-8")],
                    include_str!("../web/vendor/marked-LICENSE"),
                )
            }),
        )
        .route(
            "/vendor/dompurify-LICENSE",
            get(async || {
                (
                    [(header::CONTENT_TYPE, "text/plain; charset=utf-8")],
                    include_str!("../web/vendor/dompurify-LICENSE"),
                )
            }),
        )
        .route(
            "/playground.js",
            get(async || {
                (
                    [(header::CONTENT_TYPE, "text/javascript")],
                    include_str!("../web/playground.js"),
                )
            }),
        )
        .route(
            "/app.js",
            get(async || {
                (
                    [(header::CONTENT_TYPE, "text/javascript")],
                    include_str!("../web/app.js"),
                )
            }),
        )
        .route("/file-viewer/{*name}", get(viewer_asset))
        .route("/xingxun.svg", get(async || ([(header::CONTENT_TYPE, "image/svg+xml")], include_str!("../web/xingxun.svg"))))
        ;
    let api = Router::new()
        .route("/health", get(async || "ok"))
        .route("/v1/data", post(binary))
        .route("/history/v1/challenge", post(challenge))
        .route("/history/v1/call", post(call))
        .route("/v1/challenge", post(challenge))
        .route("/v1/call", post(call))
        .route("/v1/playground", post(playground::chat))
        .route("/v1/browser-proxy", get(browser_proxy::connect))
        .route("/v1/term", get(terminal_handler));
    let configure = |router: Router<Shared>| router
        .layer(DefaultBodyLimit::max(8 * 1024 * 1024))
        .layer(axum::middleware::from_fn(security_headers))
        .with_state(app.clone());
    let website = configure(website.merge(api.clone()));
    web_access::serve(configure(api), website).await?;
    Ok(())
}
