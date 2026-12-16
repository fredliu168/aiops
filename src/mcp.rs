//! MCP (Model Context Protocol) endpoint.
//!
//! The AI access key is managed through the existing encrypted client API
//! (`mcpkeystatus` / `mcpkeyset` / `mcpkeyexpiry` / `mcpkeyreset` /
//! `mcpkeydelete`). Only a SHA-256 hash of the key is stored, and the plaintext
//! key is returned exactly once when it is created or reset.
//!
//! The endpoint speaks the MCP Streamable HTTP transport (JSON-RPC 2.0 over
//! POST) on the same listener as the encrypted API, so no extra port is
//! exposed. Authentication is a Bearer key (also accepted as `X-MCP-Key`,
//! `X-Api-Key`, or as the last path segment for clients that cannot send
//! custom headers).

use super::{
    App, FILE_LIMIT, MAX_TOTAL, Operation, Shared, execute, random_id, run_shell_timeout,
    validate_path,
};
use axum::{
    Json,
    body::Bytes,
    extract::{Path as AxumPath, State},
    http::{HeaderMap, HeaderValue, StatusCode, header},
    response::{IntoResponse, Response},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use cap_std::fs::OpenOptions;
use rand::{RngCore, rngs::OsRng};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    io::{self, Read, Seek, SeekFrom, Write},
    path::Path as FsPath,
    sync::Mutex,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

/// MCP protocol revisions this server understands, newest first.
const PROTOCOL_VERSIONS: &[&str] = &["2025-06-18", "2025-03-26", "2024-11-05"];
const KEY_MIN: usize = 32;
const KEY_MAX: usize = 128;
const MAX_READ: u64 = 1024 * 1024;
const MAX_DOWNLOAD: u64 = 4 * 1024 * 1024;
const MAX_COMMAND: usize = 8192;
const AUTH_WINDOW: Duration = Duration::from_secs(60);
const AUTH_LIMIT: u32 = 50;

/// Tools exposed to the AI. Keep in sync with [`tools`] and [`execute_tool`].
const TOOL_NAMES: &[&str] = &[
    "server_status",
    "list_directory",
    "read_file",
    "download_file",
    "write_file",
    "delete_path",
    "move_path",
    "execute_command",
    "docker_containers",
    "docker_images",
    "docker_start",
    "docker_stop",
    "docker_restart",
    "docker_remove",
    "docker_remove_image",
    "container_logs",
];

static AUTH_FAILURES: Mutex<Option<(Instant, u32)>> = Mutex::new(None);
static TOOL_SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(8);

pub async fn init(db: &sqlx::SqlitePool) -> Result<(), sqlx::Error> {
    sqlx::query(
        "CREATE TABLE IF NOT EXISTS mcp_access_key(
            id INTEGER PRIMARY KEY CHECK (id = 1),
            hash TEXT NOT NULL,
            prefix TEXT NOT NULL,
            suffix TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            expires_at INTEGER,
            last_used_at INTEGER
        )",
    )
    .execute(db)
    .await?;
    Ok(())
}

fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs() as i64)
        .unwrap_or_default()
}

fn constant_eq(left: &[u8], right: &[u8]) -> bool {
    if left.len() != right.len() {
        return false;
    }
    let mut difference = 0u8;
    for (a, b) in left.iter().zip(right) {
        difference |= a ^ b;
    }
    difference == 0
}

fn generate_key() -> String {
    let mut bytes = [0u8; 32];
    OsRng.fill_bytes(&mut bytes);
    format!("mcp_{}", hex::encode(bytes))
}

fn fingerprint(key: &str) -> (String, String) {
    let prefix = key.chars().take(10).collect::<String>();
    let suffix = key
        .chars()
        .rev()
        .take(4)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect::<String>();
    (prefix, suffix)
}

fn validate_key(key: &str) -> io::Result<()> {
    let length = key.len();
    if !(KEY_MIN..=KEY_MAX).contains(&length) {
        return Err(io::Error::other(format!(
            "访问密钥需要 {KEY_MIN} 到 {KEY_MAX} 个可打印 ASCII 字符"
        )));
    }
    if !key.bytes().all(|b| (0x21..=0x7e).contains(&b)) {
        return Err(io::Error::other(
            "访问密钥只能包含可打印 ASCII 字符，不能有空格",
        ));
    }
    Ok(())
}

fn expiry_from(expires_in: Option<u64>, expires_at: Option<u64>) -> io::Result<Option<i64>> {
    if expires_in.is_some() && expires_at.is_some() {
        return Err(io::Error::other("只能指定 expires_in 或 expires_at 之一"));
    }
    if let Some(at) = expires_at {
        return Ok((at != 0).then_some(at as i64));
    }
    let Some(seconds) = expires_in else {
        return Ok(None);
    };
    if seconds == 0 {
        return Ok(None);
    }
    if seconds > 315_576_000 {
        return Err(io::Error::other("密钥有效期最长 10 年"));
    }
    Ok(Some(now_secs().saturating_add(seconds as i64)))
}

struct McpKey {
    hash: String,
    prefix: String,
    suffix: String,
    created_at: i64,
    expires_at: Option<i64>,
    last_used_at: Option<i64>,
}

fn row_to_key(row: &sqlx::sqlite::SqliteRow) -> McpKey {
    use sqlx::Row;
    McpKey {
        hash: row.get("hash"),
        prefix: row.get("prefix"),
        suffix: row.get("suffix"),
        created_at: row.get("created_at"),
        expires_at: row.get("expires_at"),
        last_used_at: row.get("last_used_at"),
    }
}

async fn load(db: &sqlx::SqlitePool) -> io::Result<Option<McpKey>> {
    let row = sqlx::query(
        "SELECT hash, prefix, suffix, created_at, expires_at, last_used_at
         FROM mcp_access_key WHERE id = 1",
    )
    .fetch_optional(db)
    .await
    .map_err(io::Error::other)?;
    Ok(row.as_ref().map(row_to_key))
}

fn status_value(key: Option<&McpKey>) -> Value {
    let Some(key) = key else {
        return json!({
            "configured": false,
            "endpoint": "/mcp",
            "auth_header": "Authorization: Bearer <key>",
        });
    };
    json!({
        "configured": true,
        "preview": format!("{}...{}", key.prefix, key.suffix),
        "prefix": key.prefix,
        "suffix": key.suffix,
        "created_at": key.created_at,
        "expires_at": key.expires_at,
        "expired": key.expires_at.is_some_and(|at| at <= now_secs()),
        "last_used_at": key.last_used_at,
        "endpoint": "/mcp",
        "auth_header": "Authorization: Bearer <key>",
    })
}

async fn status(db: &sqlx::SqlitePool) -> io::Result<Value> {
    let key = load(db).await?;
    Ok(status_value(key.as_ref()))
}

async fn save_key(
    app: &App,
    key: Option<String>,
    expires_in: Option<u64>,
    expires_at: Option<u64>,
) -> io::Result<Value> {
    let key = key
        .map(|value| value.trim().to_owned())
        .unwrap_or_else(generate_key);
    validate_key(&key)?;
    if key == hex::encode(app.secret) {
        return Err(io::Error::other("访问密钥不能与服务器管理密钥相同"));
    }
    let expires = expiry_from(expires_in, expires_at)?;
    let hash = hex::encode(Sha256::digest(key.as_bytes()));
    let (prefix, suffix) = fingerprint(&key);
    sqlx::query(
        "INSERT INTO mcp_access_key(id, hash, prefix, suffix, created_at, expires_at, last_used_at)
         VALUES (1, ?, ?, ?, ?, ?, NULL)
         ON CONFLICT(id) DO UPDATE SET
             hash = excluded.hash,
             prefix = excluded.prefix,
             suffix = excluded.suffix,
             created_at = excluded.created_at,
             expires_at = excluded.expires_at,
             last_used_at = NULL",
    )
    .bind(&hash)
    .bind(&prefix)
    .bind(&suffix)
    .bind(now_secs())
    .bind(expires)
    .execute(&app.db)
    .await
    .map_err(io::Error::other)?;
    let current = load(&app.db).await?;
    Ok(json!({
        "key": key,
        "status": status_value(current.as_ref()),
        "notice": "密钥只在这里显示一次，请立即复制保存。",
    }))
}

async fn update_expiry(
    db: &sqlx::SqlitePool,
    expires_in: Option<u64>,
    expires_at: Option<u64>,
) -> io::Result<Value> {
    let expires = expiry_from(expires_in, expires_at)?;
    let result = sqlx::query("UPDATE mcp_access_key SET expires_at = ? WHERE id = 1")
        .bind(expires)
        .execute(db)
        .await
        .map_err(io::Error::other)?;
    if result.rows_affected() == 0 {
        return Err(io::Error::other("尚未设置 MCP 访问密钥"));
    }
    let current = load(db).await?;
    Ok(status_value(current.as_ref()))
}

async fn delete_key(db: &sqlx::SqlitePool) -> io::Result<Value> {
    let result = sqlx::query("DELETE FROM mcp_access_key WHERE id = 1")
        .execute(db)
        .await
        .map_err(io::Error::other)?;
    Ok(json!({
        "deleted": result.rows_affected() > 0,
        "status": status_value(None),
    }))
}

/// Handle key-management operations routed from the encrypted client API.
pub async fn operate(app: &App, op: Operation) -> io::Result<Value> {
    match op {
        Operation::McpKeyStatus => status(&app.db).await,
        Operation::McpKeySet {
            key,
            expires_in,
            expires_at,
        } => save_key(app, key, expires_in, expires_at).await,
        Operation::McpKeyReset {
            expires_in,
            expires_at,
        } => save_key(app, None, expires_in, expires_at).await,
        Operation::McpKeyExpiry {
            expires_in,
            expires_at,
        } => update_expiry(&app.db, expires_in, expires_at).await,
        Operation::McpKeyDelete => delete_key(&app.db).await,
        _ => unreachable!("only MCP key operations are routed here"),
    }
}

fn auth_blocked() -> bool {
    let guard = AUTH_FAILURES.lock().unwrap();
    match &*guard {
        Some((start, count)) if start.elapsed() < AUTH_WINDOW => *count >= AUTH_LIMIT,
        _ => false,
    }
}

fn record_failure() {
    let mut guard = AUTH_FAILURES.lock().unwrap();
    match &mut *guard {
        Some((start, count)) if start.elapsed() < AUTH_WINDOW => *count += 1,
        _ => *guard = Some((Instant::now(), 1)),
    }
}

fn clear_failures() {
    *AUTH_FAILURES.lock().unwrap() = None;
}

fn unauthorized() -> Response {
    let mut response = StatusCode::UNAUTHORIZED.into_response();
    let _ = response.headers_mut().insert(
        header::WWW_AUTHENTICATE,
        HeaderValue::from_static("Bearer realm=\"xingxun-mcp\""),
    );
    response
}

fn rate_limited() -> Response {
    let mut response = StatusCode::TOO_MANY_REQUESTS.into_response();
    let _ = response
        .headers_mut()
        .insert(header::RETRY_AFTER, HeaderValue::from_static("60"));
    response
}

fn provided_key(headers: &HeaderMap, path_key: Option<&str>) -> Option<String> {
    let bearer = headers
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| {
            value
                .strip_prefix("Bearer ")
                .or_else(|| value.strip_prefix("bearer "))
                .map(str::trim)
                .filter(|key| !key.is_empty())
                .map(str::to_owned)
        });
    if bearer.is_some() {
        return bearer;
    }
    for name in ["x-mcp-key", "x-api-key"] {
        if let Some(value) = headers.get(name).and_then(|value| value.to_str().ok()) {
            let key = value.trim();
            if !key.is_empty() {
                return Some(key.to_owned());
            }
        }
    }
    path_key
        .map(str::trim)
        .filter(|key| !key.is_empty())
        .map(str::to_owned)
}

async fn authorize(app: &App, headers: &HeaderMap, path_key: Option<&str>) -> Result<(), Response> {
    if auth_blocked() {
        return Err(rate_limited());
    }
    let Some(key) = provided_key(headers, path_key) else {
        record_failure();
        return Err(unauthorized());
    };
    let stored = match load(&app.db).await {
        Ok(stored) => stored,
        Err(_) => return Err(StatusCode::INTERNAL_SERVER_ERROR.into_response()),
    };
    let verified = stored.as_ref().is_some_and(|row| {
        let expired = row.expires_at.is_some_and(|at| at <= now_secs());
        let expected = hex::decode(&row.hash).unwrap_or_default();
        let actual = Sha256::digest(key.as_bytes());
        !expired && constant_eq(&expected, actual.as_slice())
    });
    if !verified {
        record_failure();
        return Err(unauthorized());
    }
    clear_failures();
    let now = now_secs();
    let _ = sqlx::query(
        "UPDATE mcp_access_key SET last_used_at = ?
         WHERE id = 1 AND (last_used_at IS NULL OR last_used_at < ?)",
    )
    .bind(now)
    .bind(now - 30)
    .execute(&app.db)
    .await;
    Ok(())
}

pub async fn endpoint(State(app): State<Shared>, headers: HeaderMap, body: Bytes) -> Response {
    handle(app, None, headers, body).await
}

pub async fn endpoint_with_key(
    State(app): State<Shared>,
    AxumPath(key): AxumPath<String>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    handle(app, Some(key), headers, body).await
}

pub async fn get_endpoint() -> Response {
    let mut response = StatusCode::METHOD_NOT_ALLOWED.into_response();
    let _ = response
        .headers_mut()
        .insert(header::ALLOW, HeaderValue::from_static("POST"));
    response
}

async fn handle(
    app: Shared,
    path_key: Option<String>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    if let Err(response) = authorize(&app, &headers, path_key.as_deref()).await {
        return response;
    }
    let content_type = headers
        .get(header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .unwrap_or("")
        .to_ascii_lowercase();
    if !content_type.starts_with("application/json") {
        return StatusCode::UNSUPPORTED_MEDIA_TYPE.into_response();
    }
    let accept = headers
        .get(header::ACCEPT)
        .and_then(|value| value.to_str().ok())
        .map(str::to_owned);
    let request: Value = match serde_json::from_slice(&body) {
        Ok(value) => value,
        Err(_) => {
            return respond(
                error_response(Value::Null, -32700, "Parse error"),
                accept.as_deref(),
            );
        }
    };
    if request.is_array() {
        return respond(
            error_response(Value::Null, -32600, "Batch requests are not supported"),
            accept.as_deref(),
        );
    }
    let Some(object) = request.as_object() else {
        return respond(
            error_response(Value::Null, -32600, "Invalid Request"),
            accept.as_deref(),
        );
    };
    let method = object
        .get("method")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let id = object.get("id").cloned().unwrap_or(Value::Null);
    if !object.contains_key("id") {
        // JSON-RPC notification: acknowledge without a body.
        return StatusCode::ACCEPTED.into_response();
    }
    let params = object.get("params").cloned().unwrap_or_else(|| json!({}));
    match method {
        "initialize" => respond(ok_response(id, initialize(&params)), accept.as_deref()),
        "ping" => respond(ok_response(id, json!({})), accept.as_deref()),
        "tools/list" => respond(
            ok_response(id, json!({"tools": tools()})),
            accept.as_deref(),
        ),
        "tools/call" => match call_tool(&app, &params).await {
            Ok(result) => respond(ok_response(id, result), accept.as_deref()),
            Err(message) => respond(error_response(id, -32602, message), accept.as_deref()),
        },
        "resources/list" => respond(ok_response(id, json!({"resources": []})), accept.as_deref()),
        "prompts/list" => respond(ok_response(id, json!({"prompts": []})), accept.as_deref()),
        "notifications/initialized" | "notifications/cancelled" => {
            StatusCode::ACCEPTED.into_response()
        }
        _ => respond(
            error_response(id, -32601, "Method not found"),
            accept.as_deref(),
        ),
    }
}

fn ok_response(id: Value, result: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "result": result})
}

fn error_response(id: Value, code: i64, message: impl Into<String>) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {"code": code, "message": message.into()},
    })
}

fn respond(value: Value, accept: Option<&str>) -> Response {
    if accept.is_some_and(|value| {
        value.contains("text/event-stream") && !value.contains("application/json")
    }) {
        let body = format!("event: message\ndata: {value}\n\n");
        (
            [
                (header::CONTENT_TYPE, "text/event-stream"),
                (header::CACHE_CONTROL, "no-store"),
            ],
            body,
        )
            .into_response()
    } else {
        (
            [
                (header::CONTENT_TYPE, "application/json"),
                (header::CACHE_CONTROL, "no-store"),
            ],
            Json(value),
        )
            .into_response()
    }
}

fn initialize(params: &Value) -> Value {
    let requested = params.get("protocolVersion").and_then(Value::as_str);
    let version = requested
        .filter(|value| PROTOCOL_VERSIONS.contains(value))
        .unwrap_or(PROTOCOL_VERSIONS[0]);
    json!({
        "protocolVersion": version,
        "capabilities": {"tools": {"listChanged": false}},
        "serverInfo": {
            "name": "xingxun-aiops",
            "version": env!("CARGO_PKG_VERSION"),
        },
        "instructions": "Xingxun AI server administration. Every tool needs the access key configured in the desktop client. File tools are limited to the managed file root (FILE_ROOT) and take relative paths; shell and Docker tools run as the server service user.",
    })
}

fn tool(name: &str, description: &str, properties: Value, required: Value) -> Value {
    json!({
        "name": name,
        "description": description,
        "inputSchema": {
            "type": "object",
            "properties": properties,
            "required": required,
            "additionalProperties": false,
        },
    })
}

fn tools() -> Value {
    json!([
        tool(
            "server_status",
            "Return host status: server version, hostname, kernel, uptime, load average, memory and disk usage.",
            json!({}),
            json!([]),
        ),
        tool(
            "list_directory",
            "List the immediate children of a directory inside the managed file root. Returns up to 100 entries per call; pass `next` from the previous result as `after` to continue.",
            json!({
                "path": {"type": "string", "description": "Directory path relative to the managed file root; defaults to \".\"."},
                "hide_hidden": {"type": "boolean", "description": "Skip entries whose name starts with a dot."},
                "after": {"type": "string", "description": "Paging cursor from the previous call."},
            }),
            json!([]),
        ),
        tool(
            "read_file",
            "Read a file inside the managed file root. Returns UTF-8 text when the bytes are valid UTF-8, otherwise base64. Reads at most 1 MiB unless max_bytes is smaller.",
            json!({
                "path": {"type": "string", "description": "File path relative to the managed file root."},
                "max_bytes": {"type": "integer", "minimum": 1, "maximum": 1048576, "description": "Maximum bytes to read."},
            }),
            json!(["path"]),
        ),
        tool(
            "download_file",
            "Download a byte range of a file as base64. Use offset and the returned next value to page through large files; up to 4 MiB per call.",
            json!({
                "path": {"type": "string", "description": "File path relative to the managed file root."},
                "offset": {"type": "integer", "minimum": 0, "description": "Byte offset to start reading."},
                "length": {"type": "integer", "minimum": 1, "maximum": 4194304, "description": "Bytes to read."},
            }),
            json!(["path"]),
        ),
        tool(
            "write_file",
            "Create or overwrite a file inside the managed file root. Use encoding=base64 for binary uploads. Existing files require overwrite=true; missing parent directories require create_parents=true.",
            json!({
                "path": {"type": "string", "description": "Target file path relative to the managed file root."},
                "content": {"type": "string", "description": "UTF-8 text or base64 bytes."},
                "encoding": {"type": "string", "enum": ["utf8", "base64"], "description": "Content encoding; defaults to utf8."},
                "overwrite": {"type": "boolean", "description": "Replace an existing file atomically."},
                "create_parents": {"type": "boolean", "description": "Create missing parent directories."},
            }),
            json!(["path", "content"]),
        ),
        tool(
            "delete_path",
            "Delete a file or directory inside the managed file root. Deleting a non-empty directory requires recursive=true.",
            json!({
                "path": {"type": "string", "description": "Path relative to the managed file root."},
                "recursive": {"type": "boolean", "description": "Delete a directory tree recursively."},
            }),
            json!(["path"]),
        ),
        tool(
            "move_path",
            "Move a file or directory into another directory inside the managed file root.",
            json!({
                "path": {"type": "string", "description": "Source path relative to the managed file root."},
                "target": {"type": "string", "description": "Destination directory relative to the managed file root."},
            }),
            json!(["path", "target"]),
        ),
        tool(
            "execute_command",
            "Run a non-interactive shell command as the server service user. Returns stdout, stderr, exit code and the final working directory. Maximum timeout is 120 seconds.",
            json!({
                "command": {"type": "string", "description": "Command passed to /bin/sh -c."},
                "cwd": {"type": "string", "description": "Absolute working directory; defaults to BROWSE_HOME."},
                "timeout_seconds": {"type": "integer", "minimum": 1, "maximum": 120, "description": "Kill the command after this many seconds; defaults to 30."},
            }),
            json!(["command"]),
        ),
        tool(
            "docker_containers",
            "List Docker containers, including stopped ones.",
            json!({}),
            json!([]),
        ),
        tool("docker_images", "List Docker images.", json!({}), json!([]),),
        tool(
            "docker_start",
            "Start a Docker container by ID or name.",
            json!({"id": {"type": "string", "description": "Container ID or name."}}),
            json!(["id"]),
        ),
        tool(
            "docker_stop",
            "Stop a Docker container by ID or name.",
            json!({"id": {"type": "string", "description": "Container ID or name."}}),
            json!(["id"]),
        ),
        tool(
            "docker_restart",
            "Restart a Docker container by ID or name.",
            json!({"id": {"type": "string", "description": "Container ID or name."}}),
            json!(["id"]),
        ),
        tool(
            "docker_remove",
            "Remove a Docker container. Running containers need force=true.",
            json!({
                "id": {"type": "string", "description": "Container ID or name."},
                "force": {"type": "boolean", "description": "Force removal of a running container."},
            }),
            json!(["id"]),
        ),
        tool(
            "docker_remove_image",
            "Remove a Docker image by ID or repository:tag.",
            json!({"id": {"type": "string", "description": "Image ID or repository:tag."}}),
            json!(["id"]),
        ),
        tool(
            "container_logs",
            "Read the last N lines of a container's logs.",
            json!({
                "id": {"type": "string", "description": "Container ID or name."},
                "tail": {"type": "integer", "minimum": 1, "maximum": 2000, "description": "Number of lines; defaults to 200."},
            }),
            json!(["id"]),
        ),
    ])
}

async fn call_tool(app: &Shared, params: &Value) -> Result<Value, String> {
    let name = params
        .get("name")
        .and_then(Value::as_str)
        .filter(|name| !name.is_empty())
        .ok_or_else(|| "缺少工具名称".to_owned())?;
    if !TOOL_NAMES.contains(&name) {
        return Err(format!("未知工具：{name}"));
    }
    let arguments = params
        .get("arguments")
        .cloned()
        .unwrap_or_else(|| json!({}));
    if !arguments.is_object() {
        return Err("arguments 必须是对象".to_owned());
    }
    let _slot = TOOL_SLOTS
        .acquire()
        .await
        .map_err(|_| "工具执行器已关闭".to_owned())?;
    let app = app.clone();
    let name = name.to_owned();
    match tokio::task::spawn_blocking(move || execute_tool(&app, &name, &arguments)).await {
        Ok(Ok(value)) => {
            let text = serde_json::to_string_pretty(&value)
                .unwrap_or_else(|error| format!("{{\"error\":\"{error}\"}}"));
            Ok(json!({
                "content": [{"type": "text", "text": text}],
                "isError": false,
            }))
        }
        Ok(Err(error)) => Ok(json!({
            "content": [{"type": "text", "text": error.to_string()}],
            "isError": true,
        })),
        Err(error) => Ok(json!({
            "content": [{"type": "text", "text": format!("工具执行失败：{error}")}],
            "isError": true,
        })),
    }
}

fn arg_str<'a>(args: &'a Value, name: &str) -> Option<&'a str> {
    args.get(name).and_then(Value::as_str)
}

fn required_str<'a>(args: &'a Value, name: &str) -> io::Result<&'a str> {
    arg_str(args, name)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| io::Error::other(format!("缺少参数 {name}")))
}

/// Like [`required_str`] but allows an empty string (for file content).
fn required_text<'a>(args: &'a Value, name: &str) -> io::Result<&'a str> {
    arg_str(args, name).ok_or_else(|| io::Error::other(format!("缺少参数 {name}")))
}

fn arg_bool(args: &Value, name: &str, default: bool) -> bool {
    args.get(name).and_then(Value::as_bool).unwrap_or(default)
}

fn arg_u64(args: &Value, name: &str) -> Option<u64> {
    args.get(name).and_then(Value::as_u64)
}

fn execute_tool(app: &App, name: &str, args: &Value) -> io::Result<Value> {
    match name {
        "server_status" => super::dashboard::status(),
        "list_directory" => {
            let path = arg_str(args, "path").unwrap_or(".").to_owned();
            let after = arg_str(args, "after").map(str::to_owned);
            let hide_hidden = arg_bool(args, "hide_hidden", false);
            execute(
                app,
                &app.root,
                Operation::Page {
                    path,
                    after,
                    hide_hidden,
                    folder_preview: false,
                },
            )
        }
        "read_file" => read_file(app, args),
        "download_file" => download_file(app, args),
        "write_file" => write_file(app, args),
        "delete_path" => {
            let path = required_str(args, "path")?.to_owned();
            execute(
                app,
                &app.root,
                Operation::Delete {
                    path,
                    recursive: arg_bool(args, "recursive", false),
                },
            )
        }
        "move_path" => {
            let path = required_str(args, "path")?.to_owned();
            let target = required_str(args, "target")?.to_owned();
            execute(app, &app.root, Operation::Move { path, target })
        }
        "execute_command" => execute_command(app, args),
        "docker_containers" => {
            super::dashboard::docker(&app.root, &super::dashboard::Action::Containers, "", "")
        }
        "docker_images" => {
            super::dashboard::docker(&app.root, &super::dashboard::Action::Images, "", "")
        }
        "docker_start" => super::dashboard::container(
            &super::dashboard::Action::Start,
            required_str(args, "id")?,
            false,
        ),
        "docker_stop" => super::dashboard::container(
            &super::dashboard::Action::Stop,
            required_str(args, "id")?,
            false,
        ),
        "docker_restart" => super::dashboard::container(
            &super::dashboard::Action::Restart,
            required_str(args, "id")?,
            false,
        ),
        "docker_remove" => super::dashboard::container(
            &super::dashboard::Action::Remove,
            required_str(args, "id")?,
            arg_bool(args, "force", false),
        ),
        "docker_remove_image" => super::dashboard::container(
            &super::dashboard::Action::RemoveImage,
            required_str(args, "id")?,
            false,
        ),
        "container_logs" => super::dashboard::logs(
            required_str(args, "id")?,
            arg_u64(args, "tail").unwrap_or(200),
        ),
        _ => Err(io::Error::other(format!("未知工具：{name}"))),
    }
}

fn read_file(app: &App, args: &Value) -> io::Result<Value> {
    let raw = required_str(args, "path")?;
    let path = FsPath::new(raw);
    validate_path(path)?;
    if !app.root.symlink_metadata(path)?.is_file() {
        return Err(io::Error::other("仅支持普通文件"));
    }
    let limit = arg_u64(args, "max_bytes")
        .unwrap_or(MAX_READ)
        .clamp(1, MAX_READ);
    let file = app.root.open(path)?;
    let total = file.metadata()?.len();
    let mut bytes = Vec::new();
    file.take(limit).read_to_end(&mut bytes)?;
    let (encoding, content) = match String::from_utf8(bytes.clone()) {
        Ok(text) => ("utf8", json!(text)),
        Err(_) => ("base64", json!(STANDARD.encode(&bytes))),
    };
    Ok(json!({
        "path": raw,
        "total": total,
        "bytes": bytes.len(),
        "truncated": (bytes.len() as u64) < total,
        "encoding": encoding,
        "content": content,
    }))
}

fn download_file(app: &App, args: &Value) -> io::Result<Value> {
    let raw = required_str(args, "path")?;
    let path = FsPath::new(raw);
    validate_path(path)?;
    if !app.root.symlink_metadata(path)?.is_file() {
        return Err(io::Error::other("仅支持普通文件"));
    }
    let offset = arg_u64(args, "offset").unwrap_or(0);
    let length = arg_u64(args, "length")
        .unwrap_or(MAX_DOWNLOAD)
        .clamp(1, MAX_DOWNLOAD);
    let mut file = app.root.open(path)?;
    let meta = file.metadata()?;
    let total = meta.len();
    if total > MAX_TOTAL || offset > total {
        return Err(io::Error::other("偏移或大小超限"));
    }
    let take = (total - offset).min(length) as usize;
    file.seek(SeekFrom::Start(offset))?;
    let mut bytes = vec![0u8; take];
    file.read_exact(&mut bytes)?;
    let next = offset + take as u64;
    Ok(json!({
        "path": raw,
        "data": STANDARD.encode(&bytes),
        "offset": offset,
        "next": next,
        "total": total,
        "eof": next >= total,
        "version": format!("{:?}", meta.modified()?),
    }))
}

fn write_file(app: &App, args: &Value) -> io::Result<Value> {
    let raw = required_str(args, "path")?;
    let path = FsPath::new(raw);
    validate_path(path)?;
    let content = required_text(args, "content")?;
    let encoding = arg_str(args, "encoding").unwrap_or("utf8");
    let bytes = if encoding.eq_ignore_ascii_case("base64") {
        STANDARD
            .decode(content)
            .map_err(|_| io::Error::other("content 不是有效的 base64"))?
    } else if encoding.eq_ignore_ascii_case("utf8") || encoding.eq_ignore_ascii_case("text") {
        content.as_bytes().to_vec()
    } else {
        return Err(io::Error::other("encoding 只能是 utf8 或 base64"));
    };
    if bytes.len() > FILE_LIMIT {
        return Err(io::Error::other("文件超过 4 MiB"));
    }
    let overwrite = arg_bool(args, "overwrite", false);
    let create_parents = arg_bool(args, "create_parents", false);
    let parent = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or(FsPath::new("."));
    if create_parents {
        app.root.create_dir_all(parent)?;
    }
    let dir = app.root.open_dir(parent)?;
    let name = path
        .file_name()
        .ok_or_else(|| io::Error::other("缺少文件名"))?;
    let existing = dir.symlink_metadata(name).ok();
    if let Some(meta) = &existing {
        if !meta.is_file() {
            return Err(io::Error::other("仅支持普通文件"));
        }
        if !overwrite {
            return Err(io::Error::other(
                "目标已存在；如需覆盖请设置 overwrite=true",
            ));
        }
    }
    let tmp = format!(".api-part-mcp-{}", random_id());
    let mut file = dir.open_with(&tmp, OpenOptions::new().write(true).create_new(true))?;
    let result = (|| -> io::Result<()> {
        if let Some(meta) = &existing {
            file.set_permissions(meta.permissions())?;
        }
        file.write_all(&bytes)?;
        file.sync_all()?;
        if overwrite {
            dir.rename(&tmp, &dir, name)?;
        } else {
            dir.hard_link(&tmp, &dir, name)?;
            dir.remove_file(&tmp)?;
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = dir.remove_file(&tmp);
    }
    result?;
    Ok(json!({
        "path": raw,
        "bytes": bytes.len(),
        "overwritten": existing.is_some(),
    }))
}

fn execute_command(app: &App, args: &Value) -> io::Result<Value> {
    let command = required_str(args, "command")?;
    if command.len() > MAX_COMMAND {
        return Err(io::Error::other("命令过长"));
    }
    let timeout = arg_u64(args, "timeout_seconds").unwrap_or(30).clamp(1, 120);
    run_shell_timeout(
        &app.home_path,
        command,
        arg_str(args, "cwd"),
        Duration::from_secs(timeout),
    )
}
