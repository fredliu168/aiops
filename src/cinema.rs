//! 星巡影院多设备协同：观影档案、增量同步与短期遥控。
//!
//! 所有数据都保存在现有的 SQLite 数据库中。接口只在现有的加密 `/v1/call`
//! 请求内使用，外层形状为 `{"op":"cinema","request":{"action":"…"}}`。
//! 协议说明见 `docs/cinema-sync.md`。
use argon2::{Argon2, PasswordHash, PasswordHasher, PasswordVerifier, password_hash::SaltString};
use rand::{RngCore, rngs::OsRng};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use sqlx::{Row, SqliteConnection, SqlitePool};
use std::{
    collections::HashSet,
    io,
    time::{SystemTime, UNIX_EPOCH},
};

const DEFAULT_COLOR: &str = "#F2B24C";
/// 一个星巡实例最多保存的观影档案数量。
const MAX_PROFILES: i64 = 12;
/// 连续输错多少次 PIN 后锁定。
const MAX_PIN_FAILURES: i64 = 5;
const PIN_LOCK_MS: i64 = 60_000;
/// 设备令牌有效期 180 天。
const TOKEN_LIFETIME_MS: i64 = 180 * 24 * 60 * 60 * 1000;
/// 超过这个时间没有心跳就视为离线。
const ONLINE_MS: i64 = 15_000;
/// 设备列表只保留最近 30 天出现过的设备。
const DEVICE_RETENTION_MS: i64 = 30 * 24 * 60 * 60 * 1000;
/// 一条遥控指令从创建到过期的时长。
const COMMAND_TTL_MS: i64 = 20_000;
/// 每台设备最多保留的未确认指令数量。
const MAX_PENDING_COMMANDS: i64 = 24;
const MAX_ACK_BATCH: usize = 100;
const MAX_PROGRESS_BATCH: usize = 50;
const MAX_KEY_CHARS: usize = 512;
const MAX_TITLE_CHARS: usize = 512;
const MAX_PATH_CHARS: usize = 2048;
const MAX_SERVER_CHARS: usize = 256;
const MAX_DEVICE_ID_CHARS: usize = 128;
const MAX_DEVICE_NAME_CHARS: usize = 64;
const MAX_PROFILE_ID_CHARS: usize = 128;
const MAX_TOKEN_CHARS: usize = 128;

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum Request {
    ListProfiles,
    CreateProfile {
        name: String,
        #[serde(default)]
        pin: Option<String>,
        #[serde(default)]
        color: Option<String>,
    },
    UnlockProfile {
        id: String,
        #[serde(default)]
        pin: Option<String>,
    },
    UpdateProfile {
        token: String,
        #[serde(default)]
        name: Option<String>,
        #[serde(default)]
        pin: Option<String>,
    },
    DeleteProfile {
        token: String,
    },
    Sync {
        token: String,
        device: DeviceInput,
        #[serde(default)]
        since: Option<i64>,
    },
    UpdateProgress {
        token: String,
        device_id: String,
        entries: Vec<ProgressUpdate>,
    },
    SetList {
        token: String,
        device_id: String,
        kind: String,
        key: String,
        value: bool,
        #[serde(default)]
        item: Option<ListItem>,
    },
    Heartbeat {
        token: String,
        device: DeviceInput,
        /// 缺省或 `null` 都表示设备当前没有播放快照；`sync` 不会改动快照。
        #[serde(default)]
        state: Option<Value>,
    },
    Devices {
        token: String,
    },
    Command {
        token: String,
        device_id: String,
        /// 请求字段叫 `command`，响应对象里的指令名仍叫 `action`。
        command: String,
        #[serde(default)]
        value: Option<f64>,
        #[serde(default)]
        key: Option<String>,
        #[serde(default)]
        title: Option<String>,
        #[serde(default)]
        server_id: Option<String>,
        #[serde(default)]
        path: Option<String>,
    },
    Ack {
        token: String,
        device_id: String,
        ids: Vec<String>,
    },
    RemoveDevice {
        token: String,
        device_id: String,
    },
}

#[derive(Clone, Deserialize)]
pub struct DeviceInput {
    id: String,
    name: String,
    kind: String,
}

impl DeviceInput {
    fn clean(self) -> io::Result<(String, String, String)> {
        check_device_id(&self.id)?;
        let name = self.name.trim();
        let count = name.chars().count();
        if count == 0 || count > MAX_DEVICE_NAME_CHARS {
            return Err(bad("设备名称须为 1–64 个字符"));
        }
        if name.chars().any(char::is_control) {
            return Err(bad("设备名称不能包含控制字符"));
        }
        if !matches!(self.kind.as_str(), "tv" | "iphone" | "mac" | "web") {
            return Err(bad("设备类型须为 tv、iphone、mac 或 web"));
        }
        Ok((self.id, name.to_owned(), self.kind))
    }
}

#[derive(Deserialize)]
pub struct ProgressUpdate {
    key: String,
    #[serde(default)]
    time: Option<f64>,
    #[serde(default)]
    duration: Option<f64>,
    #[serde(default)]
    completed: Option<bool>,
    #[serde(default)]
    remove: Option<bool>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    server_id: Option<String>,
    #[serde(default)]
    path: Option<String>,
    #[serde(default)]
    year: Option<i64>,
    #[serde(default)]
    season: Option<i64>,
    #[serde(default)]
    episode: Option<i64>,
}

#[derive(Clone, Default, Deserialize)]
pub struct ListItem {
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    year: Option<i64>,
    #[serde(default)]
    season: Option<i64>,
    #[serde(default)]
    episode: Option<i64>,
    #[serde(default)]
    server_id: Option<String>,
    #[serde(default)]
    path: Option<String>,
}

impl ListItem {
    fn validate(&self) -> io::Result<()> {
        check_optional(&self.title, "标题", MAX_TITLE_CHARS)?;
        check_optional(&self.server_id, "片库标识", MAX_SERVER_CHARS)?;
        check_optional(&self.path, "影片路径", MAX_PATH_CHARS)?;
        check_episode_numbers(self.year, self.season, self.episode)
    }

    fn into_value(self) -> Value {
        let mut map = Map::new();
        if let Some(title) = self.title {
            map.insert("title".to_owned(), json!(title));
        }
        if let Some(year) = self.year {
            map.insert("year".to_owned(), json!(year));
        }
        if let Some(season) = self.season {
            map.insert("season".to_owned(), json!(season));
        }
        if let Some(episode) = self.episode {
            map.insert("episode".to_owned(), json!(episode));
        }
        if let Some(server_id) = self.server_id {
            map.insert("server_id".to_owned(), json!(server_id));
        }
        if let Some(path) = self.path {
            map.insert("path".to_owned(), json!(path));
        }
        Value::Object(map)
    }
}

/// 校验并规范化后的进度更新条目。
struct NormalizedEntry {
    key: String,
    remove: bool,
    time: f64,
    duration: f64,
    completed: bool,
    title: Option<String>,
    server_id: Option<String>,
    path: Option<String>,
    year: Option<i64>,
    season: Option<i64>,
    episode: Option<i64>,
}

/// 一部影片的元数据（进度行与片单条目共用）。
#[derive(Default, Clone)]
struct MediaMeta {
    title: String,
    server_id: String,
    path: String,
    year: Option<i64>,
    season: Option<i64>,
    episode: Option<i64>,
}

#[derive(Default)]
struct Effects {
    progress: Vec<Value>,
    lists: Vec<Value>,
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn bad(message: &str) -> io::Error {
    io::Error::other(message)
}

fn db_error(error: sqlx::Error) -> io::Error {
    eprintln!("cinema: database error: {error}");
    io::Error::other("数据库操作失败，请稍后重试")
}

fn check_key(key: &str) -> io::Result<()> {
    if key.trim().is_empty() {
        return Err(bad("内容键不能为空"));
    }
    if key.chars().count() > MAX_KEY_CHARS {
        return Err(bad("内容键过长"));
    }
    if key.chars().any(char::is_control) {
        return Err(bad("内容键不能包含控制字符"));
    }
    Ok(())
}

fn check_optional(value: &Option<String>, field: &str, max_chars: usize) -> io::Result<()> {
    if let Some(text) = value
        && text.chars().count() > max_chars
    {
        return Err(bad(&format!("{field}过长")));
    }
    Ok(())
}

fn check_device_id(device_id: &str) -> io::Result<()> {
    let count = device_id.chars().count();
    if count == 0 || count > MAX_DEVICE_ID_CHARS {
        return Err(bad("设备标识无效"));
    }
    if device_id.chars().any(char::is_control) {
        return Err(bad("设备标识无效"));
    }
    Ok(())
}

fn check_episode_numbers(
    year: Option<i64>,
    season: Option<i64>,
    episode: Option<i64>,
) -> io::Result<()> {
    if [year, season, episode]
        .into_iter()
        .flatten()
        .any(|value| value < 0)
    {
        return Err(bad("year、season、episode 不能为负数"));
    }
    if [year, season, episode]
        .into_iter()
        .flatten()
        .any(|value| value > 1_000_000)
    {
        return Err(bad("year、season、episode 数值过大"));
    }
    Ok(())
}

fn clean_name(raw: &str) -> io::Result<String> {
    let name = raw.trim();
    let count = name.chars().count();
    if count == 0 || count > 24 {
        return Err(bad("档案名称须为 1–24 个字符"));
    }
    if name.chars().any(char::is_control) {
        return Err(bad("档案名称不能包含控制字符"));
    }
    Ok(name.to_owned())
}

fn name_key(name: &str) -> String {
    name.to_lowercase()
}

fn valid_pin(pin: &str) -> bool {
    (4..=8).contains(&pin.len()) && pin.bytes().all(|byte| byte.is_ascii_digit())
}

fn clean_color(raw: &str) -> io::Result<String> {
    let color = raw.trim();
    let bytes = color.as_bytes();
    if bytes.len() == 7
        && bytes[0] == b'#'
        && bytes[1..].iter().all(|byte| byte.is_ascii_hexdigit())
    {
        Ok(color.to_ascii_uppercase())
    } else {
        Err(bad("颜色须为 #RRGGBB 格式"))
    }
}

fn hash_pin(pin: &str) -> io::Result<String> {
    let salt = SaltString::generate(&mut rand::thread_rng());
    Argon2::default()
        .hash_password(pin.as_bytes(), &salt)
        .map(|hash| hash.to_string())
        .map_err(|_| bad("PIN 加密失败，请稍后重试"))
}

fn verify_pin(pin: &str, hash: &str) -> bool {
    PasswordHash::new(hash).is_ok_and(|parsed| {
        Argon2::default()
            .verify_password(pin.as_bytes(), &parsed)
            .is_ok()
    })
}

fn new_token() -> String {
    let mut bytes = [0_u8; 32];
    OsRng.fill_bytes(&mut bytes);
    hex::encode(bytes)
}

fn token_digest(token: &str) -> String {
    hex::encode(Sha256::digest(token.as_bytes()))
}

fn new_id() -> String {
    let mut bytes = [0_u8; 16];
    OsRng.fill_bytes(&mut bytes);
    hex::encode(bytes)
}

/// 档案 ID：16 位小写十六进制字符串（对客户端是不透明标识）。
fn new_profile_id() -> String {
    let mut bytes = [0_u8; 8];
    OsRng.fill_bytes(&mut bytes);
    hex::encode(bytes)
}

const PROFILE_COLUMNS: &str =
    "id,name,color,pin_hash,pin_failures,pin_locked_until,revision,created_at,updated_at";
const PROFILE_COLUMNS_P: &str = "p.id,p.name,p.color,p.pin_hash,p.pin_failures,p.pin_locked_until,p.revision,p.created_at,p.updated_at";
const PROGRESS_COLUMNS: &str =
    "time,duration,completed,server_id,path,title,year,season,episode,updated_at,removed,rev";
const LIST_COLUMNS: &str = "content_key,kind,removed,updated_at,item,rev";
const COMMAND_COLUMNS: &str =
    "id,action,value,content_key,title,server_id,path,created_at,expires_at";

#[derive(Clone)]
struct Profile {
    id: String,
    name: String,
    color: String,
    pin_hash: Option<String>,
    pin_failures: i64,
    pin_locked_until: i64,
    revision: i64,
    created_at: i64,
    updated_at: i64,
}

impl Profile {
    fn from_row(row: &sqlx::sqlite::SqliteRow) -> io::Result<Self> {
        Ok(Self {
            id: row.try_get("id").map_err(db_error)?,
            name: row.try_get("name").map_err(db_error)?,
            color: row.try_get("color").map_err(db_error)?,
            pin_hash: row.try_get("pin_hash").map_err(db_error)?,
            pin_failures: row.try_get("pin_failures").map_err(db_error)?,
            pin_locked_until: row.try_get("pin_locked_until").map_err(db_error)?,
            revision: row.try_get("revision").map_err(db_error)?,
            created_at: row.try_get("created_at").map_err(db_error)?,
            updated_at: row.try_get("updated_at").map_err(db_error)?,
        })
    }

    fn public(&self) -> Value {
        json!({
            "id": self.id,
            "name": self.name,
            "color": self.color,
            "has_pin": self.pin_hash.is_some(),
            "created_at": self.created_at,
            "updated_at": self.updated_at,
        })
    }
}

#[derive(Clone)]
struct ProgressRow {
    time: f64,
    duration: f64,
    completed: bool,
    server_id: String,
    path: String,
    title: String,
    year: Option<i64>,
    season: Option<i64>,
    episode: Option<i64>,
    updated_at: i64,
    removed: bool,
    rev: i64,
}

impl ProgressRow {
    fn from_row(row: &sqlx::sqlite::SqliteRow) -> io::Result<Self> {
        Ok(Self {
            time: row.try_get("time").map_err(db_error)?,
            duration: row.try_get("duration").map_err(db_error)?,
            completed: row.try_get::<i64, _>("completed").map_err(db_error)? != 0,
            server_id: row.try_get("server_id").map_err(db_error)?,
            path: row.try_get("path").map_err(db_error)?,
            title: row.try_get("title").map_err(db_error)?,
            year: row.try_get("year").map_err(db_error)?,
            season: row.try_get("season").map_err(db_error)?,
            episode: row.try_get("episode").map_err(db_error)?,
            updated_at: row.try_get("updated_at").map_err(db_error)?,
            removed: row.try_get::<i64, _>("removed").map_err(db_error)? != 0,
            rev: row.try_get("rev").map_err(db_error)?,
        })
    }

    fn to_json(&self, key: &str) -> Value {
        let mut value = json!({
            "key": key,
            "time": self.time,
            "duration": self.duration,
            "completed": self.completed,
            "server_id": self.server_id,
            "path": self.path,
            "title": self.title,
            "updated_at": self.updated_at,
            "removed": self.removed,
        });
        if let Some(year) = self.year {
            value["year"] = json!(year);
        }
        if let Some(season) = self.season {
            value["season"] = json!(season);
        }
        if let Some(episode) = self.episode {
            value["episode"] = json!(episode);
        }
        value
    }
}

#[derive(Clone)]
struct ListRow {
    kind: String,
    key: String,
    removed: bool,
    updated_at: i64,
    item: Value,
    rev: i64,
}

impl ListRow {
    fn from_row(row: &sqlx::sqlite::SqliteRow) -> io::Result<Self> {
        let item_text: String = row.try_get("item").map_err(db_error)?;
        let item = serde_json::from_str::<Value>(&item_text)
            .ok()
            .filter(Value::is_object)
            .unwrap_or_else(|| json!({}));
        Ok(Self {
            kind: row.try_get("kind").map_err(db_error)?,
            key: row.try_get("content_key").map_err(db_error)?,
            removed: row.try_get::<i64, _>("removed").map_err(db_error)? != 0,
            updated_at: row.try_get("updated_at").map_err(db_error)?,
            item,
            rev: row.try_get("rev").map_err(db_error)?,
        })
    }

    fn to_json(&self) -> Value {
        json!({
            "key": self.key,
            "kind": self.kind,
            "removed": self.removed,
            "updated_at": self.updated_at,
            "item": self.item,
        })
    }
}

/// 官方 API：首次启动自动建表；重复调用安全。
pub async fn initialize(db: &SqlitePool) -> io::Result<()> {
    for statement in [
        "CREATE TABLE IF NOT EXISTS cinema_profiles(\
            id TEXT PRIMARY KEY,\
            name TEXT NOT NULL,\
            name_key TEXT NOT NULL UNIQUE,\
            color TEXT NOT NULL,\
            pin_hash TEXT,\
            pin_failures INTEGER NOT NULL DEFAULT 0,\
            pin_locked_until INTEGER NOT NULL DEFAULT 0,\
            revision INTEGER NOT NULL DEFAULT 0,\
            created_at INTEGER NOT NULL,\
            updated_at INTEGER NOT NULL)",
        "CREATE TABLE IF NOT EXISTS cinema_tokens(\
            token_hash TEXT PRIMARY KEY,\
            profile_id TEXT NOT NULL,\
            created_at INTEGER NOT NULL,\
            expires_at INTEGER NOT NULL)",
        "CREATE TABLE IF NOT EXISTS cinema_devices(\
            profile_id TEXT NOT NULL,\
            id TEXT NOT NULL,\
            name TEXT NOT NULL,\
            kind TEXT NOT NULL,\
            last_seen INTEGER NOT NULL,\
            state TEXT,\
            PRIMARY KEY(profile_id, id))",
        "CREATE TABLE IF NOT EXISTS cinema_progress(\
            profile_id TEXT NOT NULL,\
            content_key TEXT NOT NULL,\
            time REAL NOT NULL,\
            duration REAL NOT NULL,\
            completed INTEGER NOT NULL DEFAULT 0,\
            server_id TEXT NOT NULL DEFAULT '',\
            path TEXT NOT NULL DEFAULT '',\
            title TEXT NOT NULL DEFAULT '',\
            year INTEGER,\
            season INTEGER,\
            episode INTEGER,\
            updated_at INTEGER NOT NULL,\
            removed INTEGER NOT NULL DEFAULT 0,\
            rev INTEGER NOT NULL DEFAULT 0,\
            PRIMARY KEY(profile_id, content_key))",
        "CREATE TABLE IF NOT EXISTS cinema_lists(\
            profile_id TEXT NOT NULL,\
            kind TEXT NOT NULL,\
            content_key TEXT NOT NULL,\
            removed INTEGER NOT NULL DEFAULT 0,\
            updated_at INTEGER NOT NULL,\
            item TEXT NOT NULL DEFAULT '{}',\
            rev INTEGER NOT NULL DEFAULT 0,\
            PRIMARY KEY(profile_id, kind, content_key))",
        "CREATE TABLE IF NOT EXISTS cinema_commands(\
            seq INTEGER PRIMARY KEY AUTOINCREMENT,\
            id TEXT NOT NULL UNIQUE,\
            profile_id TEXT NOT NULL,\
            device_id TEXT NOT NULL,\
            action TEXT NOT NULL,\
            value REAL,\
            content_key TEXT,\
            title TEXT,\
            server_id TEXT,\
            path TEXT,\
            created_at INTEGER NOT NULL,\
            expires_at INTEGER NOT NULL,\
            acked INTEGER NOT NULL DEFAULT 0)",
        "CREATE INDEX IF NOT EXISTS cinema_tokens_profile ON cinema_tokens(profile_id)",
        "CREATE INDEX IF NOT EXISTS cinema_devices_profile ON cinema_devices(profile_id, last_seen)",
        "CREATE INDEX IF NOT EXISTS cinema_progress_profile_rev ON cinema_progress(profile_id, rev)",
        "CREATE INDEX IF NOT EXISTS cinema_lists_profile_rev ON cinema_lists(profile_id, rev)",
        "CREATE INDEX IF NOT EXISTS cinema_commands_pending ON cinema_commands(profile_id, device_id, acked, expires_at)",
    ] {
        sqlx::query(statement).execute(db).await.map_err(db_error)?;
    }
    Ok(())
}

pub async fn handle(db: &SqlitePool, request: Request) -> io::Result<Value> {
    match request {
        Request::ListProfiles => list_profiles(db).await,
        Request::CreateProfile { name, pin, color } => create_profile(db, name, pin, color).await,
        Request::UnlockProfile { id, pin } => unlock_profile(db, id, pin).await,
        Request::UpdateProfile { token, name, pin } => update_profile(db, token, name, pin).await,
        Request::DeleteProfile { token } => delete_profile(db, token).await,
        Request::Sync {
            token,
            device,
            since,
        } => sync(db, token, device, since).await,
        Request::UpdateProgress {
            token,
            device_id,
            entries,
        } => update_progress(db, token, device_id, entries).await,
        Request::SetList {
            token,
            device_id,
            kind,
            key,
            value,
            item,
        } => set_list(db, token, device_id, kind, key, value, item).await,
        Request::Heartbeat {
            token,
            device,
            state,
        } => heartbeat(db, token, device, state).await,
        Request::Devices { token } => devices(db, token).await,
        Request::Command {
            token,
            device_id,
            command,
            value,
            key,
            title,
            server_id,
            path,
        } => {
            send_command(
                db, token, device_id, command, value, key, title, server_id, path,
            )
            .await
        }
        Request::Ack {
            token,
            device_id,
            ids,
        } => ack(db, token, device_id, ids).await,
        Request::RemoveDevice { token, device_id } => remove_device(db, token, device_id).await,
    }
}

async fn list_profiles(db: &SqlitePool) -> io::Result<Value> {
    let rows = sqlx::query(&format!(
        "SELECT {PROFILE_COLUMNS} FROM cinema_profiles ORDER BY created_at, rowid"
    ))
    .fetch_all(db)
    .await
    .map_err(db_error)?;
    let mut profiles = Vec::with_capacity(rows.len());
    for row in &rows {
        profiles.push(Profile::from_row(row)?.public());
    }
    Ok(json!({ "profiles": profiles }))
}

async fn create_profile(
    db: &SqlitePool,
    raw_name: String,
    pin: Option<String>,
    color: Option<String>,
) -> io::Result<Value> {
    let name = clean_name(&raw_name)?;
    let key = name_key(&name);
    let pin = match pin {
        Some(pin) if pin.is_empty() => None,
        Some(pin) => {
            if !valid_pin(&pin) {
                return Err(bad("PIN 须为 4–8 位数字"));
            }
            Some(pin)
        }
        None => None,
    };
    let color = match color {
        Some(color) => clean_color(&color)?,
        None => DEFAULT_COLOR.to_owned(),
    };
    let pin_hash = match &pin {
        Some(pin) => Some(hash_pin(pin)?),
        None => None,
    };
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM cinema_profiles")
        .fetch_one(&mut *tx)
        .await
        .map_err(db_error)?;
    if count >= MAX_PROFILES {
        return Err(bad("观影档案数量已达上限（12 个）"));
    }
    let taken: Option<String> =
        sqlx::query_scalar("SELECT id FROM cinema_profiles WHERE name_key=?")
            .bind(&key)
            .fetch_optional(&mut *tx)
            .await
            .map_err(db_error)?;
    if taken.is_some() {
        return Err(bad("已存在同名观影档案"));
    }
    let id = new_profile_id();
    sqlx::query(
        "INSERT INTO cinema_profiles(id,name,name_key,color,pin_hash,pin_failures,pin_locked_until,revision,created_at,updated_at) VALUES(?,?,?,?,?,0,0,0,?,?)",
    )
    .bind(&id)
    .bind(&name)
    .bind(&key)
    .bind(&color)
    .bind(&pin_hash)
    .bind(now)
    .bind(now)
    .execute(&mut *tx)
    .await
    .map_err(db_error)?;
    let token = insert_token(&mut tx, &id, now).await?;
    tx.commit().await.map_err(db_error)?;
    let profile = Profile {
        id,
        name,
        color,
        pin_hash,
        pin_failures: 0,
        pin_locked_until: 0,
        revision: 0,
        created_at: now,
        updated_at: now,
    };
    Ok(json!({
        "profile": profile.public(),
        "token": token,
        "revision": 0,
    }))
}

async fn unlock_profile(db: &SqlitePool, id: String, pin: Option<String>) -> io::Result<Value> {
    if id.is_empty() || id.chars().count() > MAX_PROFILE_ID_CHARS {
        return Err(bad("观影档案不存在"));
    }
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let row = sqlx::query(&format!(
        "SELECT {PROFILE_COLUMNS} FROM cinema_profiles WHERE id=?"
    ))
    .bind(&id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(db_error)?;
    let Some(row) = row else {
        return Err(bad("观影档案不存在"));
    };
    let mut profile = Profile::from_row(&row)?;
    if profile.pin_locked_until > 0 && now >= profile.pin_locked_until {
        sqlx::query("UPDATE cinema_profiles SET pin_failures=0,pin_locked_until=0 WHERE id=?")
            .bind(&id)
            .execute(&mut *tx)
            .await
            .map_err(db_error)?;
        profile.pin_failures = 0;
        profile.pin_locked_until = 0;
    }
    if profile.pin_locked_until > now {
        let seconds = ((profile.pin_locked_until - now) + 999) / 1000;
        return Err(bad(&format!(
            "PIN 连续输错次数过多，已锁定，请 {seconds} 秒后再试"
        )));
    }
    if let Some(hash) = &profile.pin_hash {
        let Some(raw) = pin.as_deref() else {
            return Err(bad("请输入 PIN"));
        };
        if raw.len() > 64 || !verify_pin(raw, hash) {
            let failures = profile.pin_failures + 1;
            let locked = failures >= MAX_PIN_FAILURES;
            let next_failures = if locked { 0 } else { failures };
            let lock_until = if locked { now + PIN_LOCK_MS } else { 0 };
            sqlx::query("UPDATE cinema_profiles SET pin_failures=?,pin_locked_until=? WHERE id=?")
                .bind(next_failures)
                .bind(lock_until)
                .bind(&id)
                .execute(&mut *tx)
                .await
                .map_err(db_error)?;
            tx.commit().await.map_err(db_error)?;
            return Err(bad(if locked {
                "PIN 连续输错 5 次，已锁定 60 秒"
            } else {
                "PIN 不正确"
            }));
        }
        if profile.pin_failures != 0 || profile.pin_locked_until != 0 {
            sqlx::query("UPDATE cinema_profiles SET pin_failures=0,pin_locked_until=0 WHERE id=?")
                .bind(&id)
                .execute(&mut *tx)
                .await
                .map_err(db_error)?;
            profile.pin_failures = 0;
            profile.pin_locked_until = 0;
        }
    }
    sqlx::query("DELETE FROM cinema_tokens WHERE profile_id=? AND expires_at<=?")
        .bind(&id)
        .bind(now)
        .execute(&mut *tx)
        .await
        .map_err(db_error)?;
    let token = insert_token(&mut tx, &id, now).await?;
    tx.commit().await.map_err(db_error)?;
    Ok(json!({
        "profile": profile.public(),
        "token": token,
        "revision": profile.revision,
    }))
}

async fn update_profile(
    db: &SqlitePool,
    token: String,
    name: Option<String>,
    pin: Option<String>,
) -> io::Result<Value> {
    let new_name = match &name {
        Some(raw) => {
            let name = clean_name(raw)?;
            Some((name_key(&name), name))
        }
        None => None,
    };
    if let Some(pin) = &pin
        && !pin.is_empty()
        && !valid_pin(pin)
    {
        return Err(bad("PIN 须为 4–8 位数字"));
    }
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let profile = authenticate(&mut tx, &token, now).await?;
    let mut next_name = profile.name.clone();
    let mut next_key = name_key(&profile.name);
    let mut changed = false;
    if let Some((key, name)) = new_name
        && name != profile.name
    {
        let conflict: Option<String> =
            sqlx::query_scalar("SELECT id FROM cinema_profiles WHERE name_key=? AND id<>?")
                .bind(&key)
                .bind(&profile.id)
                .fetch_optional(&mut *tx)
                .await
                .map_err(db_error)?;
        if conflict.is_some() {
            return Err(bad("已存在同名观影档案"));
        }
        next_name = name;
        next_key = key;
        changed = true;
    }
    let mut next_hash = profile.pin_hash.clone();
    let mut pin_changed = false;
    if let Some(raw) = &pin {
        if raw.is_empty() {
            if next_hash.is_some() {
                next_hash = None;
                pin_changed = true;
            }
        } else {
            let same = next_hash
                .as_deref()
                .is_some_and(|hash| verify_pin(raw, hash));
            if !same {
                next_hash = Some(hash_pin(raw)?);
                pin_changed = true;
            }
        }
    }
    if !changed && !pin_changed {
        tx.commit().await.map_err(db_error)?;
        return Ok(json!({ "profile": profile.public() }));
    }
    sqlx::query(
        "UPDATE cinema_profiles SET name=?,name_key=?,pin_hash=?,pin_failures=?,pin_locked_until=?,updated_at=? WHERE id=?",
    )
    .bind(&next_name)
    .bind(&next_key)
    .bind(&next_hash)
    .bind(if pin_changed { 0 } else { profile.pin_failures })
    .bind(if pin_changed {
        0
    } else {
        profile.pin_locked_until
    })
    .bind(now)
    .bind(&profile.id)
    .execute(&mut *tx)
    .await
    .map_err(db_error)?;
    if pin_changed {
        let digest = token_digest(&token);
        sqlx::query("DELETE FROM cinema_tokens WHERE profile_id=? AND token_hash<>?")
            .bind(&profile.id)
            .bind(digest)
            .execute(&mut *tx)
            .await
            .map_err(db_error)?;
    }
    tx.commit().await.map_err(db_error)?;
    let mut next = profile;
    next.name = next_name;
    next.pin_hash = next_hash;
    next.updated_at = now;
    if pin_changed {
        next.pin_failures = 0;
        next.pin_locked_until = 0;
    }
    Ok(json!({ "profile": next.public() }))
}

async fn delete_profile(db: &SqlitePool, token: String) -> io::Result<Value> {
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let profile = authenticate(&mut tx, &token, now).await?;
    for statement in [
        "DELETE FROM cinema_commands WHERE profile_id=?",
        "DELETE FROM cinema_lists WHERE profile_id=?",
        "DELETE FROM cinema_progress WHERE profile_id=?",
        "DELETE FROM cinema_devices WHERE profile_id=?",
        "DELETE FROM cinema_tokens WHERE profile_id=?",
        "DELETE FROM cinema_profiles WHERE id=?",
    ] {
        sqlx::query(statement)
            .bind(&profile.id)
            .execute(&mut *tx)
            .await
            .map_err(db_error)?;
    }
    tx.commit().await.map_err(db_error)?;
    Ok(json!({ "deleted": true }))
}

async fn insert_token(
    conn: &mut SqliteConnection,
    profile_id: &str,
    now: i64,
) -> io::Result<String> {
    let token = new_token();
    sqlx::query(
        "INSERT INTO cinema_tokens(token_hash,profile_id,created_at,expires_at) VALUES(?,?,?,?)",
    )
    .bind(token_digest(&token))
    .bind(profile_id)
    .bind(now)
    .bind(now.saturating_add(TOKEN_LIFETIME_MS))
    .execute(&mut *conn)
    .await
    .map_err(db_error)?;
    Ok(token)
}

async fn authenticate(conn: &mut SqliteConnection, token: &str, now: i64) -> io::Result<Profile> {
    let denied = || bad("档案令牌无效或已过期，请重新解锁档案");
    if token.is_empty() || token.len() > MAX_TOKEN_CHARS {
        return Err(denied());
    }
    let row = sqlx::query(&format!(
        "SELECT {PROFILE_COLUMNS_P} FROM cinema_profiles p JOIN cinema_tokens t ON t.profile_id=p.id WHERE t.token_hash=? AND t.expires_at>?"
    ))
    .bind(token_digest(token))
    .bind(now)
    .fetch_optional(&mut *conn)
    .await
    .map_err(db_error)?;
    match row {
        Some(row) => Profile::from_row(&row),
        None => Err(denied()),
    }
}

async fn bump_revision(
    conn: &mut SqliteConnection,
    profile_id: &str,
    revision: &mut i64,
) -> io::Result<i64> {
    let next: i64 = sqlx::query_scalar(
        "UPDATE cinema_profiles SET revision=revision+1 WHERE id=? RETURNING revision",
    )
    .bind(profile_id)
    .fetch_one(&mut *conn)
    .await
    .map_err(db_error)?;
    *revision = next;
    Ok(next)
}

async fn fetch_progress(
    conn: &mut SqliteConnection,
    profile_id: &str,
    key: &str,
) -> io::Result<Option<ProgressRow>> {
    let row = sqlx::query(&format!(
        "SELECT {PROGRESS_COLUMNS} FROM cinema_progress WHERE profile_id=? AND content_key=?"
    ))
    .bind(profile_id)
    .bind(key)
    .fetch_optional(&mut *conn)
    .await
    .map_err(db_error)?;
    row.as_ref().map(ProgressRow::from_row).transpose()
}

async fn upsert_progress_row(
    conn: &mut SqliteConnection,
    profile_id: &str,
    key: &str,
    row: &ProgressRow,
) -> io::Result<()> {
    sqlx::query(
        "INSERT INTO cinema_progress(profile_id,content_key,time,duration,completed,server_id,path,title,year,season,episode,updated_at,removed,rev) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(profile_id,content_key) DO UPDATE SET time=excluded.time,duration=excluded.duration,completed=excluded.completed,server_id=excluded.server_id,path=excluded.path,title=excluded.title,year=excluded.year,season=excluded.season,episode=excluded.episode,updated_at=excluded.updated_at,removed=excluded.removed,rev=excluded.rev",
    )
    .bind(profile_id)
    .bind(key)
    .bind(row.time)
    .bind(row.duration)
    .bind(if row.completed { 1_i64 } else { 0_i64 })
    .bind(&row.server_id)
    .bind(&row.path)
    .bind(&row.title)
    .bind(row.year)
    .bind(row.season)
    .bind(row.episode)
    .bind(row.updated_at)
    .bind(if row.removed { 1_i64 } else { 0_i64 })
    .bind(row.rev)
    .execute(&mut *conn)
    .await
    .map_err(db_error)?;
    Ok(())
}

async fn fetch_list(
    conn: &mut SqliteConnection,
    profile_id: &str,
    kind: &str,
    key: &str,
) -> io::Result<Option<ListRow>> {
    let row = sqlx::query(&format!(
        "SELECT {LIST_COLUMNS} FROM cinema_lists WHERE profile_id=? AND kind=? AND content_key=?"
    ))
    .bind(profile_id)
    .bind(kind)
    .bind(key)
    .fetch_optional(&mut *conn)
    .await
    .map_err(db_error)?;
    row.as_ref().map(ListRow::from_row).transpose()
}

async fn upsert_list_row(
    conn: &mut SqliteConnection,
    profile_id: &str,
    row: &ListRow,
) -> io::Result<()> {
    let item = row.item.to_string();
    sqlx::query(
        "INSERT INTO cinema_lists(profile_id,kind,content_key,removed,updated_at,item,rev) VALUES(?,?,?,?,?,?,?) ON CONFLICT(profile_id,kind,content_key) DO UPDATE SET removed=excluded.removed,updated_at=excluded.updated_at,item=excluded.item,rev=excluded.rev",
    )
    .bind(profile_id)
    .bind(&row.kind)
    .bind(&row.key)
    .bind(if row.removed { 1_i64 } else { 0_i64 })
    .bind(row.updated_at)
    .bind(item)
    .bind(row.rev)
    .execute(&mut *conn)
    .await
    .map_err(db_error)?;
    Ok(())
}

async fn load_progress(
    conn: &mut SqliteConnection,
    profile_id: &str,
    since: Option<i64>,
) -> io::Result<Vec<Value>> {
    let rows = match since {
        None => {
            sqlx::query(&format!(
                "SELECT content_key,{PROGRESS_COLUMNS} FROM cinema_progress WHERE profile_id=? AND removed=0 ORDER BY content_key"
            ))
            .bind(profile_id)
            .fetch_all(&mut *conn)
            .await
            .map_err(db_error)?
        }
        Some(since) => {
            sqlx::query(&format!(
                "SELECT content_key,{PROGRESS_COLUMNS} FROM cinema_progress WHERE profile_id=? AND rev>? ORDER BY rev, content_key"
            ))
            .bind(profile_id)
            .bind(since)
            .fetch_all(&mut *conn)
            .await
            .map_err(db_error)?
        }
    };
    let mut values = Vec::with_capacity(rows.len());
    for row in &rows {
        let key: String = row.try_get("content_key").map_err(db_error)?;
        values.push(ProgressRow::from_row(row)?.to_json(&key));
    }
    Ok(values)
}

async fn load_lists(
    conn: &mut SqliteConnection,
    profile_id: &str,
    since: Option<i64>,
) -> io::Result<Vec<Value>> {
    let rows = match since {
        None => {
            sqlx::query(&format!(
                "SELECT {LIST_COLUMNS} FROM cinema_lists WHERE profile_id=? AND removed=0 ORDER BY kind, content_key"
            ))
            .bind(profile_id)
            .fetch_all(&mut *conn)
            .await
            .map_err(db_error)?
        }
        Some(since) => {
            sqlx::query(&format!(
                "SELECT {LIST_COLUMNS} FROM cinema_lists WHERE profile_id=? AND rev>? ORDER BY rev, kind, content_key"
            ))
            .bind(profile_id)
            .bind(since)
            .fetch_all(&mut *conn)
            .await
            .map_err(db_error)?
        }
    };
    let mut values = Vec::with_capacity(rows.len());
    for row in &rows {
        values.push(ListRow::from_row(row)?.to_json());
    }
    Ok(values)
}

async fn sync(
    db: &SqlitePool,
    token: String,
    device: DeviceInput,
    since: Option<i64>,
) -> io::Result<Value> {
    let (device_id, device_name, kind) = device.clean()?;
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let profile = authenticate(&mut tx, &token, now).await?;
    sqlx::query(
        "INSERT INTO cinema_devices(profile_id,id,name,kind,last_seen,state) VALUES(?,?,?,?,?,NULL) ON CONFLICT(profile_id,id) DO UPDATE SET name=excluded.name,kind=excluded.kind,last_seen=excluded.last_seen",
    )
    .bind(&profile.id)
    .bind(&device_id)
    .bind(&device_name)
    .bind(&kind)
    .bind(now)
    .execute(&mut *tx)
    .await
    .map_err(db_error)?;
    let revision = profile.revision;
    let reset = match since {
        None => true,
        Some(since) => since > revision,
    };
    let window = if reset { None } else { since };
    let progress = load_progress(&mut tx, &profile.id, window).await?;
    let lists = load_lists(&mut tx, &profile.id, window).await?;
    tx.commit().await.map_err(db_error)?;
    Ok(json!({
        "profile": profile.public(),
        "revision": revision,
        "reset": reset,
        "progress": progress,
        "lists": lists,
    }))
}

/// 进度条“已看完”的阈值：剩余不足 2%，或最后 3 秒（极短片则取一半）。
fn completion_threshold(duration: f64) -> f64 {
    (duration * 0.98).min((duration / 2.0).max(duration - 3.0))
}

fn normalize_entries(entries: Vec<ProgressUpdate>) -> io::Result<Vec<NormalizedEntry>> {
    if entries.len() > MAX_PROGRESS_BATCH {
        return Err(bad("一次最多更新 50 条进度"));
    }
    let mut normalized = Vec::with_capacity(entries.len());
    for entry in entries {
        check_key(&entry.key)?;
        check_optional(&entry.title, "标题", MAX_TITLE_CHARS)?;
        check_optional(&entry.server_id, "片库标识", MAX_SERVER_CHARS)?;
        check_optional(&entry.path, "影片路径", MAX_PATH_CHARS)?;
        check_episode_numbers(entry.year, entry.season, entry.episode)?;
        let remove = entry.remove.unwrap_or(false);
        if remove {
            normalized.push(NormalizedEntry {
                key: entry.key,
                remove: true,
                time: 0.0,
                duration: 0.0,
                completed: false,
                title: None,
                server_id: None,
                path: None,
                year: None,
                season: None,
                episode: None,
            });
            continue;
        }
        let Some(time) = entry.time else {
            return Err(bad("进度更新缺少 time"));
        };
        let Some(duration) = entry.duration else {
            return Err(bad("进度更新缺少 duration"));
        };
        if !time.is_finite() || !duration.is_finite() || duration <= 0.0 {
            return Err(bad("进度时长 duration 必须大于 0，且 time 必须为有效数字"));
        }
        normalized.push(NormalizedEntry {
            key: entry.key,
            remove: false,
            time,
            duration,
            completed: entry.completed.unwrap_or(false),
            title: entry.title,
            server_id: entry.server_id,
            path: entry.path,
            year: entry.year,
            season: entry.season,
            episode: entry.episode,
        });
    }
    Ok(normalized)
}

fn merge_meta(existing: Option<&ProgressRow>, entry: &NormalizedEntry) -> MediaMeta {
    let mut meta = match existing {
        Some(row) => MediaMeta {
            title: row.title.clone(),
            server_id: row.server_id.clone(),
            path: row.path.clone(),
            year: row.year,
            season: row.season,
            episode: row.episode,
        },
        None => MediaMeta::default(),
    };
    if let Some(title) = &entry.title {
        meta.title = title.clone();
    }
    if let Some(server_id) = &entry.server_id {
        meta.server_id = server_id.clone();
    }
    if let Some(path) = &entry.path {
        meta.path = path.clone();
    }
    if let Some(year) = entry.year {
        meta.year = Some(year);
    }
    if let Some(season) = entry.season {
        meta.season = Some(season);
    }
    if let Some(episode) = entry.episode {
        meta.episode = Some(episode);
    }
    meta
}

async fn update_progress(
    db: &SqlitePool,
    token: String,
    device_id: String,
    entries: Vec<ProgressUpdate>,
) -> io::Result<Value> {
    check_device_id(&device_id)?;
    let entries = normalize_entries(entries)?;
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let profile = authenticate(&mut tx, &token, now).await?;
    let mut revision = profile.revision;
    let mut effects = Effects::default();
    for entry in &entries {
        apply_progress_entry(
            &mut tx,
            &profile.id,
            &mut revision,
            entry,
            now,
            &mut effects,
        )
        .await?;
    }
    tx.commit().await.map_err(db_error)?;
    Ok(json!({
        "revision": revision,
        "progress": effects.progress,
        "lists": effects.lists,
    }))
}

async fn apply_progress_entry(
    conn: &mut SqliteConnection,
    profile_id: &str,
    revision: &mut i64,
    entry: &NormalizedEntry,
    now: i64,
    out: &mut Effects,
) -> io::Result<()> {
    let existing = fetch_progress(conn, profile_id, &entry.key).await?;
    if entry.remove {
        if let Some(row) = &existing
            && !row.removed
        {
            let rev = bump_revision(conn, profile_id, revision).await?;
            let mut next = row.clone();
            next.removed = true;
            next.updated_at = now;
            next.rev = rev;
            upsert_progress_row(conn, profile_id, &entry.key, &next).await?;
            out.progress.push(next.to_json(&entry.key));
        }
        return Ok(());
    }
    let time = entry.time.clamp(0.0, entry.duration);
    let duration = entry.duration;
    let completed = entry.completed || time >= completion_threshold(duration);
    let meta = merge_meta(existing.as_ref(), entry);
    if completed || time < 3.0 {
        if let Some(row) = &existing
            && !row.removed
        {
            let rev = bump_revision(conn, profile_id, revision).await?;
            let mut next = row.clone();
            next.time = time;
            next.duration = duration;
            next.completed = completed;
            next.title = meta.title.clone();
            next.server_id = meta.server_id.clone();
            next.path = meta.path.clone();
            next.year = meta.year;
            next.season = meta.season;
            next.episode = meta.episode;
            next.removed = true;
            next.updated_at = now;
            next.rev = rev;
            upsert_progress_row(conn, profile_id, &entry.key, &next).await?;
            out.progress.push(next.to_json(&entry.key));
        }
        if completed {
            ensure_watched(conn, profile_id, revision, &entry.key, &meta, now, out).await?;
            remove_active_list(conn, profile_id, revision, "later", &entry.key, now, out).await?;
        }
        return Ok(());
    }
    let unchanged = existing.as_ref().is_some_and(|row| {
        !row.removed
            && row.time == time
            && row.duration == duration
            && !row.completed
            && row.title == meta.title
            && row.server_id == meta.server_id
            && row.path == meta.path
            && row.year == meta.year
            && row.season == meta.season
            && row.episode == meta.episode
    });
    if !unchanged {
        let rev = bump_revision(conn, profile_id, revision).await?;
        let next = ProgressRow {
            time,
            duration,
            completed: false,
            server_id: meta.server_id.clone(),
            path: meta.path.clone(),
            title: meta.title.clone(),
            year: meta.year,
            season: meta.season,
            episode: meta.episode,
            updated_at: now,
            removed: false,
            rev,
        };
        upsert_progress_row(conn, profile_id, &entry.key, &next).await?;
        out.progress.push(next.to_json(&entry.key));
    }
    ensure_watched(conn, profile_id, revision, &entry.key, &meta, now, out).await?;
    Ok(())
}

/// 进度达到 3 秒或完成时写入观看记录；只在条目实际变化时增加 revision。
async fn ensure_watched(
    conn: &mut SqliteConnection,
    profile_id: &str,
    revision: &mut i64,
    key: &str,
    meta: &MediaMeta,
    now: i64,
    out: &mut Effects,
) -> io::Result<()> {
    let existing = fetch_list(conn, profile_id, "watched", key).await?;
    let mut item = existing
        .as_ref()
        .map(|row| row.item.clone())
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({}));
    {
        let Some(map) = item.as_object_mut() else {
            return Ok(());
        };
        if !meta.title.is_empty() {
            map.insert("title".to_owned(), json!(meta.title));
        }
        if !meta.server_id.is_empty() {
            map.insert("server_id".to_owned(), json!(meta.server_id));
        }
        if !meta.path.is_empty() {
            map.insert("path".to_owned(), json!(meta.path));
        }
        if let Some(year) = meta.year {
            map.insert("year".to_owned(), json!(year));
        }
        if let Some(season) = meta.season {
            map.insert("season".to_owned(), json!(season));
        }
        if let Some(episode) = meta.episode {
            map.insert("episode".to_owned(), json!(episode));
        }
    }
    if existing
        .as_ref()
        .is_some_and(|row| !row.removed && row.item == item)
    {
        return Ok(());
    }
    let rev = bump_revision(conn, profile_id, revision).await?;
    let next = ListRow {
        kind: "watched".to_owned(),
        key: key.to_owned(),
        removed: false,
        updated_at: now,
        item,
        rev,
    };
    upsert_list_row(conn, profile_id, &next).await?;
    out.lists.push(next.to_json());
    Ok(())
}

/// 完成时自动移出稍后观看；没有有效条目时不写墓碑。
async fn remove_active_list(
    conn: &mut SqliteConnection,
    profile_id: &str,
    revision: &mut i64,
    kind: &str,
    key: &str,
    now: i64,
    out: &mut Effects,
) -> io::Result<()> {
    let Some(row) = fetch_list(conn, profile_id, kind, key).await? else {
        return Ok(());
    };
    if row.removed {
        return Ok(());
    }
    let rev = bump_revision(conn, profile_id, revision).await?;
    let mut next = row;
    next.removed = true;
    next.updated_at = now;
    next.rev = rev;
    upsert_list_row(conn, profile_id, &next).await?;
    out.lists.push(next.to_json());
    Ok(())
}

async fn set_list(
    db: &SqlitePool,
    token: String,
    device_id: String,
    kind: String,
    key: String,
    value: bool,
    item: Option<ListItem>,
) -> io::Result<Value> {
    check_device_id(&device_id)?;
    if !matches!(kind.as_str(), "favorites" | "later" | "watched") {
        return Err(bad("片单类型须为 favorites、later 或 watched"));
    }
    check_key(&key)?;
    let incoming = match item {
        Some(item) => {
            item.validate()?;
            Some(item.into_value())
        }
        None => None,
    };
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let profile = authenticate(&mut tx, &token, now).await?;
    let mut revision = profile.revision;
    let existing = fetch_list(&mut tx, &profile.id, &kind, &key).await?;
    let next_item = match (&incoming, &existing) {
        (Some(item), _) => item.clone(),
        (None, Some(row)) => row.item.clone(),
        (None, None) => json!({}),
    };
    let next_removed = !value;
    let row = match existing {
        Some(row) if row.removed == next_removed && row.item == next_item => row,
        _ => {
            let rev = bump_revision(&mut tx, &profile.id, &mut revision).await?;
            let next = ListRow {
                kind,
                key,
                removed: next_removed,
                updated_at: now,
                item: next_item,
                rev,
            };
            upsert_list_row(&mut tx, &profile.id, &next).await?;
            next
        }
    };
    tx.commit().await.map_err(db_error)?;
    Ok(json!({
        "revision": revision,
        "list": row.to_json(),
    }))
}

async fn heartbeat(
    db: &SqlitePool,
    token: String,
    device: DeviceInput,
    state: Option<Value>,
) -> io::Result<Value> {
    let (device_id, device_name, kind) = device.clean()?;
    // Swift 的合成 Encodable 对 nil 可选字段会省略字段而不是写 null；对 Apple TV 来说
    // 两者都表示“当前没有播放快照”，所以缺省 state 同样清空快照。
    let cleaned_state = match &state {
        Some(value) if !value.is_null() => Some(validate_state(value)?),
        _ => None,
    };
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let profile = authenticate(&mut tx, &token, now).await?;
    sqlx::query(
        "INSERT INTO cinema_devices(profile_id,id,name,kind,last_seen,state) VALUES(?,?,?,?,?,NULL) ON CONFLICT(profile_id,id) DO UPDATE SET name=excluded.name,kind=excluded.kind,last_seen=excluded.last_seen",
    )
    .bind(&profile.id)
    .bind(&device_id)
    .bind(&device_name)
    .bind(&kind)
    .bind(now)
    .execute(&mut *tx)
    .await
    .map_err(db_error)?;
    let stored: Option<String> = cleaned_state.as_ref().map(Value::to_string);
    sqlx::query("UPDATE cinema_devices SET state=? WHERE profile_id=? AND id=?")
        .bind(stored)
        .bind(&profile.id)
        .bind(&device_id)
        .execute(&mut *tx)
        .await
        .map_err(db_error)?;
    sqlx::query("DELETE FROM cinema_commands WHERE profile_id=? AND expires_at<=?")
        .bind(&profile.id)
        .bind(now)
        .execute(&mut *tx)
        .await
        .map_err(db_error)?;
    let commands = load_pending_commands(&mut tx, &profile.id, &device_id, now).await?;
    tx.commit().await.map_err(db_error)?;
    Ok(json!({
        "revision": profile.revision,
        "commands": commands,
        "server_time": now,
    }))
}

fn validate_state(value: &Value) -> io::Result<Value> {
    let invalid = || bad("播放状态格式无效");
    let Some(object) = value.as_object() else {
        return Err(invalid());
    };
    let text = |field: &str, max_chars: usize| -> io::Result<String> {
        let text = object
            .get(field)
            .and_then(Value::as_str)
            .ok_or_else(invalid)?;
        if text.chars().count() > max_chars {
            return Err(invalid());
        }
        Ok(text.to_owned())
    };
    let number = |field: &str| -> io::Result<f64> {
        let number = object
            .get(field)
            .and_then(Value::as_f64)
            .filter(|value| value.is_finite())
            .ok_or_else(invalid)?;
        Ok(number.max(0.0))
    };
    let key = text("key", MAX_KEY_CHARS)?;
    let title = text("title", MAX_TITLE_CHARS)?;
    let server_id = text("server_id", MAX_SERVER_CHARS)?;
    let path = text("path", MAX_PATH_CHARS)?;
    let time = number("time")?;
    let duration = number("duration")?;
    let playing = object
        .get("playing")
        .and_then(Value::as_bool)
        .ok_or_else(invalid)?;
    if key.trim().is_empty() && (time > 0.0 || duration > 0.0 || playing) {
        return Err(invalid());
    }
    let time = if duration > 0.0 {
        time.min(duration)
    } else {
        time
    };
    Ok(json!({
        "key": key,
        "title": title,
        "server_id": server_id,
        "path": path,
        "time": time,
        "duration": duration,
        "playing": playing,
    }))
}

async fn devices(db: &SqlitePool, token: String) -> io::Result<Value> {
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let profile = authenticate(&mut tx, &token, now).await?;
    let cutoff = now.saturating_sub(DEVICE_RETENTION_MS);
    let rows = sqlx::query(
        "SELECT id,name,kind,last_seen,state FROM cinema_devices WHERE profile_id=? AND last_seen>=? ORDER BY last_seen DESC, id",
    )
    .bind(&profile.id)
    .bind(cutoff)
    .fetch_all(&mut *tx)
    .await
    .map_err(db_error)?;
    let mut list = Vec::with_capacity(rows.len());
    for row in &rows {
        let id: String = row.try_get("id").map_err(db_error)?;
        let name: String = row.try_get("name").map_err(db_error)?;
        let kind: String = row.try_get("kind").map_err(db_error)?;
        let last_seen: i64 = row.try_get("last_seen").map_err(db_error)?;
        let state_text: Option<String> = row.try_get("state").map_err(db_error)?;
        let state = state_text
            .and_then(|text| serde_json::from_str::<Value>(&text).ok())
            .filter(Value::is_object)
            .unwrap_or(Value::Null);
        list.push(json!({
            "id": id,
            "name": name,
            "kind": kind,
            "last_seen": last_seen,
            "online": now.saturating_sub(last_seen) <= ONLINE_MS,
            "state": state,
        }));
    }
    tx.commit().await.map_err(db_error)?;
    Ok(json!({ "devices": list, "server_time": now }))
}

#[allow(clippy::too_many_arguments)]
async fn send_command(
    db: &SqlitePool,
    token: String,
    device_id: String,
    action: String,
    value: Option<f64>,
    key: Option<String>,
    title: Option<String>,
    server_id: Option<String>,
    path: Option<String>,
) -> io::Result<Value> {
    check_device_id(&device_id)?;
    if let Some(value) = value
        && !value.is_finite()
    {
        return Err(bad("指令数值无效"));
    }
    if let Some(key) = &key {
        check_key(key)?;
    }
    check_optional(&title, "标题", MAX_TITLE_CHARS)?;
    check_optional(&server_id, "片库标识", MAX_SERVER_CHARS)?;
    check_optional(&path, "影片路径", MAX_PATH_CHARS)?;
    let (value, key) = match action.as_str() {
        "play" | "pause" | "toggle" | "stop" => (value, key),
        "seek" => {
            let Some(value) = value else {
                return Err(bad("seek 指令需要 value"));
            };
            if value < 0.0 {
                return Err(bad("seek 指令的 value 必须为非负数"));
            }
            (Some(value), key)
        }
        "skip" => {
            let Some(value) = value else {
                return Err(bad("skip 指令需要 value"));
            };
            (Some(value), key)
        }
        "open" => {
            let Some(key) = key else {
                return Err(bad("open 指令需要 key"));
            };
            let start = value.unwrap_or(0.0);
            if start < 0.0 {
                return Err(bad("open 指令的起始秒数必须为非负数"));
            }
            (Some(start), Some(key))
        }
        _ => return Err(bad("不支持的遥控指令")),
    };
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let profile = authenticate(&mut tx, &token, now).await?;
    let device_row =
        sqlx::query("SELECT kind,last_seen FROM cinema_devices WHERE profile_id=? AND id=?")
            .bind(&profile.id)
            .bind(&device_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(db_error)?;
    let Some(device_row) = device_row else {
        return Err(bad("设备当前离线"));
    };
    let kind: String = device_row.try_get("kind").map_err(db_error)?;
    let last_seen: i64 = device_row.try_get("last_seen").map_err(db_error)?;
    if now.saturating_sub(last_seen) > ONLINE_MS {
        return Err(bad("设备当前离线"));
    }
    if !matches!(kind.as_str(), "tv" | "mac") {
        return Err(bad("该设备不支持遥控"));
    }
    sqlx::query("DELETE FROM cinema_commands WHERE profile_id=? AND device_id=? AND expires_at<=?")
        .bind(&profile.id)
        .bind(&device_id)
        .bind(now)
        .execute(&mut *tx)
        .await
        .map_err(db_error)?;
    let pending: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM cinema_commands WHERE profile_id=? AND device_id=? AND acked=0 AND expires_at>?",
    )
    .bind(&profile.id)
    .bind(&device_id)
    .bind(now)
    .fetch_one(&mut *tx)
    .await
    .map_err(db_error)?;
    if pending >= MAX_PENDING_COMMANDS {
        return Err(bad("该设备的待执行遥控指令已达 24 条，请稍后再试"));
    }
    let id = new_id();
    let expires_at = now.saturating_add(COMMAND_TTL_MS);
    sqlx::query(
        "INSERT INTO cinema_commands(id,profile_id,device_id,action,value,content_key,title,server_id,path,created_at,expires_at,acked) VALUES(?,?,?,?,?,?,?,?,?,?,?,0)",
    )
    .bind(&id)
    .bind(&profile.id)
    .bind(&device_id)
    .bind(&action)
    .bind(value)
    .bind(&key)
    .bind(&title)
    .bind(&server_id)
    .bind(&path)
    .bind(now)
    .bind(expires_at)
    .execute(&mut *tx)
    .await
    .map_err(db_error)?;
    tx.commit().await.map_err(db_error)?;
    let mut command = json!({
        "id": id,
        "action": action,
        "created_at": now,
        "expires_at": expires_at,
    });
    if let Some(value) = value {
        command["value"] = json!(value);
    }
    if let Some(key) = key {
        command["key"] = json!(key);
    }
    if let Some(title) = title {
        command["title"] = json!(title);
    }
    if let Some(server_id) = server_id {
        command["server_id"] = json!(server_id);
    }
    if let Some(path) = path {
        command["path"] = json!(path);
    }
    Ok(json!({ "command": command }))
}

async fn load_pending_commands(
    conn: &mut SqliteConnection,
    profile_id: &str,
    device_id: &str,
    now: i64,
) -> io::Result<Vec<Value>> {
    let rows = sqlx::query(&format!(
        "SELECT {COMMAND_COLUMNS} FROM cinema_commands WHERE profile_id=? AND device_id=? AND acked=0 AND expires_at>? ORDER BY created_at, seq"
    ))
    .bind(profile_id)
    .bind(device_id)
    .bind(now)
    .fetch_all(&mut *conn)
    .await
    .map_err(db_error)?;
    let mut commands = Vec::with_capacity(rows.len());
    for row in &rows {
        let mut command = json!({
            "id": row.try_get::<String, _>("id").map_err(db_error)?,
            "action": row.try_get::<String, _>("action").map_err(db_error)?,
            "created_at": row.try_get::<i64, _>("created_at").map_err(db_error)?,
            "expires_at": row.try_get::<i64, _>("expires_at").map_err(db_error)?,
        });
        if let Some(value) = row.try_get::<Option<f64>, _>("value").map_err(db_error)? {
            command["value"] = json!(value);
        }
        if let Some(key) = row
            .try_get::<Option<String>, _>("content_key")
            .map_err(db_error)?
        {
            command["key"] = json!(key);
        }
        if let Some(title) = row
            .try_get::<Option<String>, _>("title")
            .map_err(db_error)?
        {
            command["title"] = json!(title);
        }
        if let Some(server_id) = row
            .try_get::<Option<String>, _>("server_id")
            .map_err(db_error)?
        {
            command["server_id"] = json!(server_id);
        }
        if let Some(path) = row.try_get::<Option<String>, _>("path").map_err(db_error)? {
            command["path"] = json!(path);
        }
        commands.push(command);
    }
    Ok(commands)
}

async fn ack(
    db: &SqlitePool,
    token: String,
    device_id: String,
    ids: Vec<String>,
) -> io::Result<Value> {
    check_device_id(&device_id)?;
    if ids.len() > MAX_ACK_BATCH {
        return Err(bad("一次最多确认 100 条指令"));
    }
    if ids.iter().any(|id| id.chars().count() > 128) {
        return Err(bad("指令标识过长"));
    }
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let profile = authenticate(&mut tx, &token, now).await?;
    let mut seen = HashSet::new();
    let mut acked: i64 = 0;
    for id in &ids {
        if id.is_empty() || !seen.insert(id.as_str()) {
            continue;
        }
        let result = sqlx::query(
            "DELETE FROM cinema_commands WHERE id=? AND profile_id=? AND device_id=? AND acked=0",
        )
        .bind(id)
        .bind(&profile.id)
        .bind(&device_id)
        .execute(&mut *tx)
        .await
        .map_err(db_error)?;
        acked += result.rows_affected() as i64;
    }
    tx.commit().await.map_err(db_error)?;
    Ok(json!({ "acked": acked }))
}

async fn remove_device(db: &SqlitePool, token: String, device_id: String) -> io::Result<Value> {
    check_device_id(&device_id)?;
    let now = now_ms();
    let mut tx = db.begin().await.map_err(db_error)?;
    let profile = authenticate(&mut tx, &token, now).await?;
    sqlx::query("DELETE FROM cinema_commands WHERE profile_id=? AND device_id=?")
        .bind(&profile.id)
        .bind(&device_id)
        .execute(&mut *tx)
        .await
        .map_err(db_error)?;
    sqlx::query("DELETE FROM cinema_devices WHERE profile_id=? AND id=?")
        .bind(&profile.id)
        .bind(&device_id)
        .execute(&mut *tx)
        .await
        .map_err(db_error)?;
    tx.commit().await.map_err(db_error)?;
    Ok(json!({ "removed": true }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    async fn database() -> SqlitePool {
        let db = sqlx::sqlite::SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        // 重复建表必须安全（每次服务启动都会调用）。
        initialize(&db).await.unwrap();
        initialize(&db).await.unwrap();
        db
    }

    async fn ask(db: &SqlitePool, request: Value) -> io::Result<Value> {
        let request: Request = serde_json::from_value(request)
            .unwrap_or_else(|error| panic!("request does not match the protocol: {error}"));
        handle(db, request).await
    }

    async fn ok(db: &SqlitePool, request: Value) -> Value {
        ask(db, request).await.unwrap()
    }

    async fn fail(db: &SqlitePool, request: Value) -> String {
        ask(db, request)
            .await
            .expect_err("request should be rejected")
            .to_string()
    }

    async fn profile(db: &SqlitePool, name: &str) -> (String, String) {
        let created = ok(db, json!({"action":"create_profile","name":name})).await;
        (
            created["profile"]["id"].as_str().unwrap().to_owned(),
            created["token"].as_str().unwrap().to_owned(),
        )
    }

    fn device(id: &str, kind: &str) -> Value {
        json!({"id": id, "name": format!("{id} 的设备"), "kind": kind})
    }

    #[tokio::test]
    async fn profiles_pin_lockout_and_token_revocation() {
        let db = database().await;
        assert_eq!(
            ok(&db, json!({"action":"list_profiles"})).await,
            json!({"profiles": []})
        );

        for (request, needle) in [
            (json!({"action":"create_profile","name":""}), "1–24"),
            (
                json!({"action":"create_profile","name":"a".repeat(25)}),
                "1–24",
            ),
            (
                json!({"action":"create_profile","name":"ok","pin":"123"}),
                "4–8",
            ),
            (
                json!({"action":"create_profile","name":"ok","pin":"123456789"}),
                "4–8",
            ),
            (
                json!({"action":"create_profile","name":"ok","pin":"12a4"}),
                "4–8",
            ),
            (
                json!({"action":"create_profile","name":"ok","color":"gold"}),
                "#RRGGBB",
            ),
            (
                json!({"action":"create_profile","name":"ok","color":"#12345G"}),
                "#RRGGBB",
            ),
        ] {
            let message = fail(&db, request).await;
            assert!(
                message.contains(needle),
                "{message} should mention {needle}"
            );
        }
        assert_eq!(
            ok(&db, json!({"action":"list_profiles"})).await,
            json!({"profiles": []})
        );

        let created = ok(&db, json!({"action":"create_profile","name":"  Alice  "})).await;
        let alice_id = created["profile"]["id"].as_str().unwrap().to_owned();
        let alice_token = created["token"].as_str().unwrap().to_owned();
        assert_eq!(alice_id.len(), 16);
        assert!(alice_id.bytes().all(|b| b.is_ascii_hexdigit()));
        assert_eq!(created["profile"]["name"], "Alice");
        assert_eq!(created["profile"]["color"], "#F2B24C");
        assert_eq!(created["profile"]["has_pin"], false);
        assert_eq!(created["revision"], 0);
        assert_eq!(alice_token.len(), 64);
        assert!(alice_token.bytes().all(|b| b.is_ascii_hexdigit()));
        let stored: String =
            sqlx::query_scalar("SELECT token_hash FROM cinema_tokens WHERE profile_id=?")
                .bind(&alice_id)
                .fetch_one(&db)
                .await
                .unwrap();
        assert_eq!(stored, token_digest(&alice_token));
        assert_ne!(stored, alice_token);

        assert!(
            fail(&db, json!({"action":"create_profile","name":"alice"}))
                .await
                .contains("同名")
        );

        let bob = ok(
            &db,
            json!({"action":"create_profile","name":"Bob","pin":"1234","color":"#aabbcc"}),
        )
        .await;
        let bob_id = bob["profile"]["id"].as_str().unwrap().to_owned();
        assert_eq!(bob["profile"]["has_pin"], true);
        assert_eq!(bob["profile"]["color"], "#AABBCC");
        let pin_hash: String =
            sqlx::query_scalar("SELECT pin_hash FROM cinema_profiles WHERE id=?")
                .bind(&bob_id)
                .fetch_one(&db)
                .await
                .unwrap();
        assert!(pin_hash.starts_with("$argon2"), "{pin_hash}");
        assert_ne!(pin_hash, "1234");

        assert!(
            fail(&db, json!({"action":"unlock_profile","id":bob_id}))
                .await
                .contains("请输入 PIN")
        );
        for _ in 0..4 {
            assert!(
                fail(
                    &db,
                    json!({"action":"unlock_profile","id":bob_id,"pin":"9999"})
                )
                .await
                .contains("PIN 不正确")
            );
        }
        let locked = fail(
            &db,
            json!({"action":"unlock_profile","id":bob_id,"pin":"9999"}),
        )
        .await;
        assert!(locked.contains("锁定"), "{locked}");
        let locked_until: i64 =
            sqlx::query_scalar("SELECT pin_locked_until FROM cinema_profiles WHERE id=?")
                .bind(&bob_id)
                .fetch_one(&db)
                .await
                .unwrap();
        assert!(locked_until > now_ms() + 50_000);
        assert!(
            fail(
                &db,
                json!({"action":"unlock_profile","id":bob_id,"pin":"1234"})
            )
            .await
            .contains("锁定")
        );

        // 把锁定截止时间移到过去，模拟等待 60 秒后。
        sqlx::query("UPDATE cinema_profiles SET pin_locked_until=? WHERE id=?")
            .bind(now_ms() - 1)
            .bind(&bob_id)
            .execute(&db)
            .await
            .unwrap();
        let bob_unlock_a = ok(
            &db,
            json!({"action":"unlock_profile","id":bob_id,"pin":"1234"}),
        )
        .await;
        let bob_token_a = bob_unlock_a["token"].as_str().unwrap().to_owned();
        let bob_unlock_b = ok(
            &db,
            json!({"action":"unlock_profile","id":bob_id,"pin":"1234"}),
        )
        .await;
        let bob_token_b = bob_unlock_b["token"].as_str().unwrap().to_owned();
        assert_ne!(bob_token_a, bob_token_b);
        assert_eq!(bob_unlock_a["revision"], 0);
        // 锁定解除后单次输错不会立刻再次锁定，正确 PIN 会清零计数。
        assert!(
            fail(
                &db,
                json!({"action":"unlock_profile","id":bob_id,"pin":"0000"})
            )
            .await
            .contains("PIN 不正确")
        );
        let bob_unlock_c = ok(
            &db,
            json!({"action":"unlock_profile","id":bob_id,"pin":"1234"}),
        )
        .await;
        let bob_token_c = bob_unlock_c["token"].as_str().unwrap().to_owned();
        assert_eq!(bob_unlock_c["profile"]["has_pin"], true);

        // 修改 PIN：撤销其他令牌，保留当前令牌。
        let changed = ok(
            &db,
            json!({"action":"update_profile","token":bob_token_b,"pin":"5678"}),
        )
        .await;
        assert_eq!(changed["profile"]["has_pin"], true);
        assert!(
            fail(
                &db,
                json!({"action":"unlock_profile","id":bob_id,"pin":"1234"})
            )
            .await
            .contains("PIN 不正确")
        );
        let message = fail(&db, json!({"action":"devices","token":bob_token_a})).await;
        assert!(message.contains("令牌"), "{message}");
        assert!(
            fail(&db, json!({"action":"devices","token":bob_token_c}))
                .await
                .contains("令牌")
        );
        ok(&db, json!({"action":"devices","token":bob_token_b})).await;

        // 相同的 PIN 与仅大小写不同的名字不应撤销令牌；同名（忽略大小写）要拒绝。
        let renamed = ok(
            &db,
            json!({"action":"update_profile","token":bob_token_b,"name":"bobby","pin":"5678"}),
        )
        .await;
        assert_eq!(renamed["profile"]["name"], "bobby");
        ok(&db, json!({"action":"devices","token":bob_token_b})).await;
        let duplicate = fail(
            &db,
            json!({"action":"update_profile","token":bob_token_b,"name":"ALICE"}),
        )
        .await;
        assert!(duplicate.contains("同名"), "{duplicate}");

        // 清除 PIN 会撤销其他令牌，但保留当前令牌；之后无 PIN 也能解锁。
        let cleared = ok(
            &db,
            json!({"action":"update_profile","token":bob_token_b,"pin":""}),
        )
        .await;
        assert_eq!(cleared["profile"]["has_pin"], false);
        ok(&db, json!({"action":"devices","token":bob_token_b})).await;
        let bob_unlock_d = ok(&db, json!({"action":"unlock_profile","id":bob_id})).await;
        let bob_token_d = bob_unlock_d["token"].as_str().unwrap().to_owned();
        let bob_unlock_e = ok(
            &db,
            json!({"action":"unlock_profile","id":bob_id,"pin":"0000"}),
        )
        .await;
        assert!(bob_unlock_e["token"].is_string());

        // 删除档案会撤销它的全部令牌。
        assert_eq!(
            ok(&db, json!({"action":"delete_profile","token":bob_token_d})).await,
            json!({"deleted": true})
        );
        assert!(
            fail(&db, json!({"action":"devices","token":bob_token_d}))
                .await
                .contains("令牌")
        );
        assert!(
            fail(&db, json!({"action":"unlock_profile","id":bob_id}))
                .await
                .contains("不存在")
        );
        let listed = ok(&db, json!({"action":"list_profiles"})).await;
        assert_eq!(listed["profiles"].as_array().unwrap().len(), 1);
        assert_eq!(listed["profiles"][0]["id"], alice_id);
        assert!(listed["profiles"][0].get("pin_hash").is_none());

        // 令牌过期后失效，重新解锁会生成新令牌。
        sqlx::query("UPDATE cinema_tokens SET expires_at=? WHERE profile_id=?")
            .bind(now_ms() - 1)
            .bind(&alice_id)
            .execute(&db)
            .await
            .unwrap();
        assert!(
            fail(
                &db,
                json!({"action":"sync","token":alice_token,"device":device("tv-1","tv")})
            )
            .await
            .contains("令牌")
        );
        let renewed = ok(&db, json!({"action":"unlock_profile","id":alice_id})).await;
        let renewed_token = renewed["token"].as_str().unwrap().to_owned();
        assert_ne!(renewed_token, alice_token);
        ok(
            &db,
            json!({"action":"sync","token":renewed_token,"device":device("tv-1","tv")}),
        )
        .await;
        assert!(
            fail(
                &db,
                json!({"action":"sync","token":"deadbeef","device":device("tv-1","tv")})
            )
            .await
            .contains("令牌")
        );
    }

    #[tokio::test]
    async fn sync_deltas_tombstones_and_reset() {
        let db = database().await;
        let (alice_id, alice) = profile(&db, "Alice").await;
        let (_bob_id, bob) = profile(&db, "Bob").await;
        let tv = device("tv-1", "tv");
        let phone = device("phone-1", "iphone");

        let first = ok(&db, json!({"action":"sync","token":alice,"device":tv})).await;
        assert_eq!(first["profile"]["id"], alice_id);
        assert_eq!(first["revision"], 0);
        assert_eq!(first["reset"], true);
        assert_eq!(first["progress"], json!([]));
        assert_eq!(first["lists"], json!([]));

        let updated = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt100","time":10.0,"duration":100.0,"title":"Movie One","server_id":"lib","path":"/movies/one.mkv","year":2024},
                {"key":"tt200","time":99.0,"duration":100.0,"title":"Movie Two","server_id":"lib","path":"/movies/two.mkv","year":2023,"season":2,"episode":3}
            ]}),
        )
        .await;
        assert_eq!(updated["revision"], 3);
        let progress = updated["progress"].as_array().unwrap();
        assert_eq!(progress.len(), 1);
        assert_eq!(progress[0]["key"], "tt100");
        assert_eq!(progress[0]["time"], 10.0);
        assert_eq!(progress[0]["duration"], 100.0);
        assert_eq!(progress[0]["completed"], false);
        assert_eq!(progress[0]["removed"], false);
        assert_eq!(progress[0]["server_id"], "lib");
        assert_eq!(progress[0]["path"], "/movies/one.mkv");
        assert_eq!(progress[0]["title"], "Movie One");
        assert_eq!(progress[0]["year"], 2024);
        assert!(progress[0].get("season").is_none());
        assert!(progress[0]["updated_at"].as_i64().unwrap() > 0);
        let lists = updated["lists"].as_array().unwrap();
        assert_eq!(lists.len(), 2);
        assert_eq!(lists[0]["kind"], "watched");
        assert_eq!(lists[0]["key"], "tt100");
        assert_eq!(lists[0]["item"]["title"], "Movie One");
        assert_eq!(lists[0]["item"]["server_id"], "lib");
        assert_eq!(lists[0]["item"]["path"], "/movies/one.mkv");
        assert_eq!(lists[1]["kind"], "watched");
        assert_eq!(lists[1]["key"], "tt200");
        assert_eq!(lists[1]["item"]["title"], "Movie Two");
        assert_eq!(lists[1]["item"]["season"], 2);
        assert_eq!(lists[1]["item"]["episode"], 3);
        assert_eq!(lists[1]["removed"], false);

        // 另一台设备用 since 做增量拉取。
        let delta = ok(
            &db,
            json!({"action":"sync","token":alice,"device":phone,"since":0}),
        )
        .await;
        assert_eq!(delta["revision"], 3);
        assert_eq!(delta["reset"], false);
        assert_eq!(delta["progress"].as_array().unwrap().len(), 1);
        assert_eq!(delta["progress"][0]["key"], "tt100");
        assert_eq!(delta["lists"].as_array().unwrap().len(), 2);
        assert_eq!(delta["profile"]["name"], "Alice");

        // 没有实际变化：revision 不变，返回空数组。
        let same = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"phone-1","entries":[
                {"key":"tt100","time":10.0,"duration":100.0,"title":"Movie One","server_id":"lib","path":"/movies/one.mkv","year":2024},
                {"key":"tt200","time":99.0,"duration":100.0,"title":"Movie Two","server_id":"lib","path":"/movies/two.mkv","year":2023,"season":2,"episode":3}
            ]}),
        )
        .await;
        assert_eq!(same["revision"], 3);
        assert_eq!(same["progress"], json!([]));
        assert_eq!(same["lists"], json!([]));

        let moved = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"phone-1","entries":[
                {"key":"tt100","time":11.0,"duration":100.0}
            ]}),
        )
        .await;
        assert_eq!(moved["revision"], 4);
        assert_eq!(moved["progress"].as_array().unwrap().len(), 1);
        assert_eq!(moved["progress"][0]["time"], 11.0);
        assert_eq!(moved["progress"][0]["title"], "Movie One");
        assert_eq!(moved["progress"][0]["server_id"], "lib");
        assert_eq!(moved["lists"], json!([]));
        let after_move = ok(
            &db,
            json!({"action":"sync","token":alice,"device":phone,"since":3}),
        )
        .await;
        assert_eq!(after_move["progress"].as_array().unwrap().len(), 1);
        assert_eq!(after_move["progress"][0]["time"], 11.0);
        assert_eq!(after_move["lists"], json!([]));

        let favorite = ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"phone-1","kind":"favorites","key":"tt100","value":true,"item":{"title":"Movie One","year":2024}}),
        )
        .await;
        assert_eq!(favorite["revision"], 5);
        assert_eq!(favorite["list"]["kind"], "favorites");
        assert_eq!(favorite["list"]["key"], "tt100");
        assert_eq!(favorite["list"]["removed"], false);
        assert_eq!(
            favorite["list"]["item"],
            json!({"title":"Movie One","year":2024})
        );
        let favorites_delta = ok(
            &db,
            json!({"action":"sync","token":alice,"device":phone,"since":4}),
        )
        .await;
        assert_eq!(favorites_delta["progress"], json!([]));
        assert_eq!(favorites_delta["lists"].as_array().unwrap().len(), 1);
        assert_eq!(favorites_delta["lists"][0]["kind"], "favorites");
        assert_eq!(favorites_delta["lists"][0]["removed"], false);

        let unfavorite = ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"phone-1","kind":"favorites","key":"tt100","value":false}),
        )
        .await;
        assert_eq!(unfavorite["revision"], 6);
        assert_eq!(unfavorite["list"]["removed"], true);
        assert_eq!(
            unfavorite["list"]["item"],
            json!({"title":"Movie One","year":2024})
        );
        let unfavorite_updated_at = unfavorite["list"]["updated_at"].clone();
        let tombstone_delta = ok(
            &db,
            json!({"action":"sync","token":alice,"device":phone,"since":5}),
        )
        .await;
        assert_eq!(tombstone_delta["lists"].as_array().unwrap().len(), 1);
        assert_eq!(tombstone_delta["lists"][0]["removed"], true);
        // 重复取消收藏不是实际变化：不改 revision，也不改 updated_at。
        let repeat = ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"phone-1","kind":"favorites","key":"tt100","value":false}),
        )
        .await;
        assert_eq!(repeat["revision"], 6);
        assert_eq!(repeat["list"]["updated_at"], unfavorite_updated_at);
        // 对从未收藏过的条目写 false 会生成墓碑。
        let unseen = ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"phone-1","kind":"favorites","key":"never-seen","value":false}),
        )
        .await;
        assert_eq!(unseen["revision"], 7);
        assert_eq!(unseen["list"]["removed"], true);
        let unseen_delta = ok(
            &db,
            json!({"action":"sync","token":alice,"device":phone,"since":6}),
        )
        .await;
        assert_eq!(unseen_delta["lists"].as_array().unwrap().len(), 1);
        assert_eq!(unseen_delta["lists"][0]["key"], "never-seen");
        assert_eq!(unseen_delta["lists"][0]["removed"], true);
        let no_repeat = ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"phone-1","kind":"favorites","key":"never-seen","value":false}),
        )
        .await;
        assert_eq!(no_repeat["revision"], 7);

        let later = ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"phone-1","kind":"later","key":"tt100","value":true,"item":{"title":"Movie One","server_id":"lib","path":"/movies/one.mkv"}}),
        )
        .await;
        assert_eq!(later["revision"], 8);

        // since 超过服务端 revision：reset，返回当前有效数据（不含墓碑）。
        let reset = ok(
            &db,
            json!({"action":"sync","token":alice,"device":phone,"since":999}),
        )
        .await;
        assert_eq!(reset["reset"], true);
        assert_eq!(reset["revision"], 8);
        let reset_progress = reset["progress"].as_array().unwrap();
        assert_eq!(reset_progress.len(), 1);
        assert_eq!(reset_progress[0]["key"], "tt100");
        let reset_lists = reset["lists"].as_array().unwrap();
        assert_eq!(reset_lists.len(), 3);
        assert!(reset_lists.iter().all(|row| row["removed"] == false));
        let kinds: Vec<&str> = reset_lists
            .iter()
            .map(|row| row["kind"].as_str().unwrap())
            .collect();
        assert_eq!(kinds, vec!["later", "watched", "watched"]);

        let empty = ok(
            &db,
            json!({"action":"sync","token":alice,"device":phone,"since":8}),
        )
        .await;
        assert_eq!(empty["reset"], false);
        assert_eq!(empty["revision"], 8);
        assert_eq!(empty["progress"], json!([]));
        assert_eq!(empty["lists"], json!([]));
        // 不带 since 与 since 超过 revision 一样是 reset。
        let no_since = ok(&db, json!({"action":"sync","token":alice,"device":tv})).await;
        assert_eq!(no_since["reset"], true);
        assert_eq!(no_since["revision"], 8);
        // sync 更新设备 last_seen，但不改变 revision。
        let again = ok(
            &db,
            json!({"action":"sync","token":alice,"device":phone,"since":8}),
        )
        .await;
        assert_eq!(again["revision"], 8);
        assert_eq!(again["reset"], false);
        assert_eq!(again["progress"], json!([]));
        assert_eq!(again["lists"], json!([]));

        // Bob 的档案从 revision 0 开始，看不到 Alice 的任何记录。
        let bob_first = ok(
            &db,
            json!({"action":"sync","token":bob,"device":device("bob-tv","tv")}),
        )
        .await;
        assert_eq!(bob_first["profile"]["name"], "Bob");
        assert_eq!(bob_first["revision"], 0);
        assert_eq!(bob_first["reset"], true);
        assert_eq!(bob_first["progress"], json!([]));
        assert_eq!(bob_first["lists"], json!([]));
    }

    #[tokio::test]
    async fn completion_moves_to_watched_and_clears_later() {
        let db = database().await;
        let (_alice_id, alice) = profile(&db, "Alice").await;
        let tv = device("tv-1", "tv");
        ok(&db, json!({"action":"sync","token":alice,"device":tv})).await;

        // 先把 tt1 加入稍后观看，再一次上报即完成（没有旧的进度行）。
        let later = ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"later","key":"tt1","value":true,"item":{"title":"One","year":2020}}),
        )
        .await;
        let first_rev = later["revision"].as_i64().unwrap();
        assert_eq!(first_rev, 1);
        let completed = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt1","time":97.0,"duration":100.0,"title":"One","server_id":"lib","path":"/1.mkv","year":2020}
            ]}),
        )
        .await;
        // 原来没有进度行 → progress 不含墓碑；watched 新建，later 写墓碑。
        assert_eq!(completed["progress"], json!([]));
        let lists = completed["lists"].as_array().unwrap();
        assert_eq!(lists.len(), 2);
        assert_eq!(lists[0]["kind"], "watched");
        assert_eq!(lists[0]["removed"], false);
        assert_eq!(lists[0]["item"]["title"], "One");
        assert_eq!(lists[0]["item"]["path"], "/1.mkv");
        assert_eq!(lists[1]["kind"], "later");
        assert_eq!(lists[1]["removed"], true);
        assert_eq!(completed["revision"], 3);
        let delta = ok(
            &db,
            json!({"action":"sync","token":alice,"device":tv,"since":first_rev}),
        )
        .await;
        assert_eq!(delta["progress"], json!([]));
        let delta_lists = delta["lists"].as_array().unwrap();
        assert_eq!(delta_lists.len(), 2);
        assert_eq!(delta_lists[0]["kind"], "watched");
        assert_eq!(delta_lists[1]["kind"], "later");
        assert_eq!(delta_lists[1]["removed"], true);

        // 先有继续观看进度，再有稍后观看，然后完成：
        // 进度变墓碑、稍后观看被清掉、已有的 watched 不再变化。
        let active = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt2","time":10.0,"duration":100.0,"title":"Two","year":2021,"season":1,"episode":2}
            ]}),
        )
        .await;
        assert_eq!(active["progress"].as_array().unwrap().len(), 1);
        assert_eq!(active["lists"].as_array().unwrap().len(), 1);
        assert_eq!(active["lists"][0]["kind"], "watched");
        let rev = active["revision"].as_i64().unwrap();
        ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"later","key":"tt2","value":true,"item":{"title":"Two","year":2021,"season":1,"episode":2}}),
        )
        .await;
        let finished = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt2","time":98.5,"duration":100.0}
            ]}),
        )
        .await;
        let finished_progress = finished["progress"].as_array().unwrap();
        assert_eq!(finished_progress.len(), 1);
        assert_eq!(finished_progress[0]["removed"], true);
        assert_eq!(finished_progress[0]["completed"], true);
        assert_eq!(finished_progress[0]["time"], 98.5);
        let finished_lists = finished["lists"].as_array().unwrap();
        assert_eq!(finished_lists.len(), 1);
        assert_eq!(finished_lists[0]["kind"], "later");
        assert_eq!(finished_lists[0]["removed"], true);
        let delta = ok(
            &db,
            json!({"action":"sync","token":alice,"device":tv,"since":rev}),
        )
        .await;
        assert!(
            delta["progress"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row["key"] == "tt2" && row["removed"] == true)
        );
        assert!(
            delta["lists"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row["kind"] == "later" && row["key"] == "tt2" && row["removed"] == true)
        );
        let full = ok(
            &db,
            json!({"action":"sync","token":alice,"device":tv,"since":9999}),
        )
        .await;
        assert!(full["progress"].as_array().unwrap().is_empty());
        assert!(
            full["lists"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|row| row["kind"] == "watched")
                .all(|row| row["removed"] == false)
        );

        // completed: true 即使 time 小于 3 秒也直接完成并写入 watched。
        ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"later","key":"tt3","value":true,"item":{"title":"Three"}}),
        )
        .await;
        let forced = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt3","time":1.0,"duration":100.0,"completed":true,"title":"Three"}
            ]}),
        )
        .await;
        assert_eq!(forced["progress"], json!([]));
        let forced_lists = forced["lists"].as_array().unwrap();
        assert_eq!(forced_lists.len(), 2);
        assert_eq!(forced_lists[0]["kind"], "watched");
        assert_eq!(forced_lists[0]["removed"], false);
        assert_eq!(forced_lists[0]["key"], "tt3");
        assert_eq!(forced_lists[1]["kind"], "later");
        assert_eq!(forced_lists[1]["removed"], true);

        // time < 3 清除旧进度，且不产生 watched。
        let small = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt4","time":10.0,"duration":100.0,"title":"Four"}
            ]}),
        )
        .await;
        let rev = small["revision"].as_i64().unwrap();
        let cleared = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt4","time":2.5,"duration":100.0}
            ]}),
        )
        .await;
        assert_eq!(cleared["revision"], rev + 1);
        assert_eq!(cleared["progress"].as_array().unwrap().len(), 1);
        assert_eq!(cleared["progress"][0]["removed"], true);
        assert_eq!(cleared["progress"][0]["time"], 2.5);
        assert_eq!(cleared["lists"], json!([]));
        // 重新上报活跃进度，再 remove: true：进度写墓碑，列表不变。
        let replayed = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt4","time":10.0,"duration":100.0}
            ]}),
        )
        .await;
        assert_eq!(replayed["progress"][0]["removed"], false);
        assert_eq!(replayed["lists"], json!([]));
        let rev = replayed["revision"].as_i64().unwrap();
        let removed = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt4","remove":true}
            ]}),
        )
        .await;
        assert_eq!(removed["revision"], rev + 1);
        assert_eq!(removed["progress"][0]["removed"], true);
        assert_eq!(removed["lists"], json!([]));
        // 对没有进度的内容键 remove / time<3：没有变化，revision 不变。
        let rev = removed["revision"].as_i64().unwrap();
        let missing = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"never-seen","remove":true},
                {"key":"tt5","time":1.0,"duration":100.0}
            ]}),
        )
        .await;
        assert_eq!(missing["revision"], rev);
        assert_eq!(missing["progress"], json!([]));
        assert_eq!(missing["lists"], json!([]));

        // time 被限制在 [0, duration]；超过完成阈值时按完成处理。
        let clamped = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt6","time":500.0,"duration":1000.0,"title":"Six"}
            ]}),
        )
        .await;
        assert_eq!(clamped["progress"][0]["time"], 500.0);
        let huge = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt6","time":9999.0,"duration":1000.0}
            ]}),
        )
        .await;
        assert_eq!(huge["progress"][0]["removed"], true);
        assert_eq!(huge["progress"][0]["completed"], true);
        assert_eq!(huge["progress"][0]["time"], 1000.0);

        // 负数 time 会被限制到 0：清除旧进度，而不是完成。
        let before_negative = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt7","time":10.0,"duration":1000.0}
            ]}),
        )
        .await;
        assert_eq!(before_negative["progress"][0]["removed"], false);
        let negative = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"tt7","time":-5.0,"duration":1000.0}
            ]}),
        )
        .await;
        assert_eq!(negative["progress"][0]["time"], 0.0);
        assert_eq!(negative["progress"][0]["removed"], true);
        assert_eq!(negative["progress"][0]["completed"], false);
    }

    #[tokio::test]
    async fn lists_and_profile_isolation() {
        let db = database().await;
        let (alice_id, alice) = profile(&db, "Alice").await;
        let (bob_id, bob) = profile(&db, "Bob").await;
        let tv = device("tv-1", "tv");
        let phone = device("phone-1", "iphone");
        ok(&db, json!({"action":"sync","token":alice,"device":tv})).await;

        let updated = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"shared-key","time":12.0,"duration":100.0,"title":"Alice's Movie","server_id":"lib-a","path":"/a.mkv"}
            ]}),
        )
        .await;
        let rev_after_progress = updated["revision"].as_i64().unwrap();
        let favorite = ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"favorites","key":"shared-key","value":true,"item":{"title":"Alice's Movie","server_id":"lib-a","path":"/a.mkv"}}),
        )
        .await;
        let rev_after_favorite = favorite["revision"].as_i64().unwrap();
        assert_eq!(rev_after_favorite, rev_after_progress + 1);
        ok(
            &db,
            json!({"action":"heartbeat","token":alice,"device":tv,"state":{
                "key":"shared-key","title":"Alice's Movie","server_id":"lib-a","path":"/a.mkv","time":12.0,"duration":100.0,"playing":true
            }}),
        )
        .await;

        // Bob 的档案从 0 开始，没有 Alice 的进度、片单或设备。
        let bob_first = ok(&db, json!({"action":"sync","token":bob,"device":phone})).await;
        assert_eq!(bob_first["profile"]["id"], bob_id);
        assert_eq!(bob_first["revision"], 0);
        assert_eq!(bob_first["progress"], json!([]));
        assert_eq!(bob_first["lists"], json!([]));
        let bob_devices = ok(&db, json!({"action":"devices","token":bob})).await;
        assert_eq!(bob_devices["devices"].as_array().unwrap().len(), 1);
        assert_eq!(bob_devices["devices"][0]["id"], "phone-1");
        assert!(
            bob_devices["devices"]
                .as_array()
                .unwrap()
                .iter()
                .all(|row| row["id"] != "tv-1")
        );
        assert!(
            fail(
                &db,
                json!({"action":"command","token":bob,"device_id":"tv-1","command":"pause"})
            )
            .await
            .contains("设备当前离线")
        );
        assert_eq!(
            ok(&db, json!({"action":"set_list","token":bob,"device_id":"phone-1","kind":"favorites","key":"never","value":false})).await["revision"],
            1
        );
        let bob_update = ok(
            &db,
            json!({"action":"update_progress","token":bob,"device_id":"phone-1","entries":[
                {"key":"shared-key","time":50.0,"duration":100.0,"title":"Bob's Movie","server_id":"lib-b","path":"/b.mkv"}
            ]}),
        )
        .await;
        assert_eq!(bob_update["revision"], 3);
        let bob_favorite = ok(
            &db,
            json!({"action":"set_list","token":bob,"device_id":"phone-1","kind":"favorites","key":"shared-key","value":true,"item":{"title":"Bob's Movie"}}),
        )
        .await;
        assert_eq!(bob_favorite["revision"], 4);
        let bob_full = ok(
            &db,
            json!({"action":"sync","token":bob,"device":phone,"since":999}),
        )
        .await;
        assert_eq!(bob_full["progress"].as_array().unwrap().len(), 1);
        assert_eq!(bob_full["progress"][0]["title"], "Bob's Movie");
        assert_eq!(bob_full["progress"][0]["time"], 50.0);
        assert_eq!(bob_full["lists"].as_array().unwrap().len(), 2);

        // Alice 的记录没有被 Bob 影响。
        let alice_delta = ok(
            &db,
            json!({"action":"sync","token":alice,"device":tv,"since":rev_after_progress}),
        )
        .await;
        assert_eq!(alice_delta["revision"], rev_after_favorite);
        assert_eq!(alice_delta["progress"], json!([]));
        assert_eq!(alice_delta["lists"].as_array().unwrap().len(), 1);
        assert_eq!(alice_delta["lists"][0]["kind"], "favorites");
        assert_eq!(alice_delta["lists"][0]["item"]["title"], "Alice's Movie");
        let alice_full = ok(
            &db,
            json!({"action":"sync","token":alice,"device":tv,"since":999}),
        )
        .await;
        assert_eq!(alice_full["progress"].as_array().unwrap().len(), 1);
        assert_eq!(alice_full["progress"][0]["title"], "Alice's Movie");
        assert_eq!(alice_full["progress"][0]["server_id"], "lib-a");
        assert_eq!(alice_full["progress"][0]["time"], 12.0);
        let alice_devices = ok(&db, json!({"action":"devices","token":alice})).await;
        let alice_device_ids: Vec<&str> = alice_devices["devices"]
            .as_array()
            .unwrap()
            .iter()
            .map(|row| row["id"].as_str().unwrap())
            .collect();
        assert_eq!(alice_device_ids, vec!["tv-1"]);

        // 删除 Bob 的档案不影响 Alice。
        let bob_token = ok(&db, json!({"action":"unlock_profile","id":bob_id})).await["token"]
            .as_str()
            .unwrap()
            .to_owned();
        assert_eq!(
            ok(&db, json!({"action":"delete_profile","token":bob_token})).await,
            json!({"deleted": true})
        );
        let alice_still = ok(
            &db,
            json!({"action":"sync","token":alice,"device":tv,"since":999}),
        )
        .await;
        assert_eq!(alice_still["profile"]["id"], alice_id);
        assert_eq!(alice_still["progress"].as_array().unwrap().len(), 1);
        assert_eq!(alice_still["lists"].as_array().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn remote_commands_poll_ack_online_and_expiry() {
        let db = database().await;
        let (alice_id, alice) = profile(&db, "Alice").await;
        let (_bob_id, bob) = profile(&db, "Bob").await;
        let tv = device("tv-1", "tv");
        let phone = device("phone-1", "iphone");

        let beat = ok(
            &db,
            json!({"action":"heartbeat","token":alice,"device":tv,"state":{
                "key":"tt1","title":"Movie","server_id":"lib","path":"/1.mkv","time":10.0,"duration":100.0,"playing":true
            }}),
        )
        .await;
        assert_eq!(beat["revision"], 0);
        assert_eq!(beat["commands"], json!([]));
        assert!(beat["server_time"].as_i64().unwrap() > 0);

        let listed = ok(&db, json!({"action":"devices","token":alice})).await;
        let devices = listed["devices"].as_array().unwrap();
        assert_eq!(devices.len(), 1);
        assert_eq!(devices[0]["id"], "tv-1");
        assert_eq!(devices[0]["kind"], "tv");
        assert_eq!(devices[0]["online"], true);
        assert_eq!(devices[0]["state"]["title"], "Movie");
        assert_eq!(devices[0]["state"]["playing"], true);
        assert!(listed["server_time"].as_i64().unwrap() > 0);

        // 用 `command` 字段发送指令，返回对象里仍叫 `action`。
        let issued = ok(
            &db,
            json!({"action":"command","token":alice,"device_id":"tv-1","command":"pause"}),
        )
        .await;
        let pause = issued["command"].clone();
        assert_eq!(pause["action"], "pause");
        assert!(pause.get("value").is_none());
        assert!(pause.get("key").is_none());
        assert_eq!(
            pause["expires_at"].as_i64().unwrap() - pause["created_at"].as_i64().unwrap(),
            20_000
        );
        let pause_id = pause["id"].as_str().unwrap().to_owned();
        assert_eq!(pause_id.len(), 32);

        let poll = ok(
            &db,
            json!({"action":"heartbeat","token":alice,"device":tv,"state":{
                "key":"tt1","title":"Movie","server_id":"lib","path":"/1.mkv","time":10.0,"duration":100.0,"playing":true
            }}),
        )
        .await;
        assert_eq!(poll["commands"].as_array().unwrap().len(), 1);
        assert_eq!(poll["commands"][0]["id"], pause_id);
        assert_eq!(poll["commands"][0]["action"], "pause");
        assert_eq!(poll["revision"], 0);
        // 带 state 的心跳保留快照；iPhone 不带 state 也可以登记（自己的快照为 null）。
        ok(
            &db,
            json!({"action":"heartbeat","token":alice,"device":phone}),
        )
        .await;
        let listed = ok(&db, json!({"action":"devices","token":alice})).await;
        let rows = listed["devices"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        let tv_row = rows.iter().find(|row| row["id"] == "tv-1").unwrap();
        assert_eq!(tv_row["state"]["playing"], true);
        let phone_row = rows.iter().find(|row| row["id"] == "phone-1").unwrap();
        assert_eq!(phone_row["kind"], "iphone");
        assert_eq!(phone_row["online"], true);
        assert_eq!(phone_row["state"], Value::Null);

        // ack：只对拥有该指令的设备和档案生效。
        assert_eq!(
            ok(
                &db,
                json!({"action":"ack","token":bob,"device_id":"tv-1","ids":[pause_id]})
            )
            .await["acked"],
            0
        );
        assert_eq!(
            ok(
                &db,
                json!({"action":"ack","token":alice,"device_id":"phone-1","ids":[pause_id]})
            )
            .await["acked"],
            0
        );
        assert_eq!(
            ok(
                &db,
                json!({"action":"ack","token":alice,"device_id":"tv-1","ids":[]})
            )
            .await["acked"],
            0
        );
        assert_eq!(
            ok(&db, json!({"action":"ack","token":alice,"device_id":"tv-1","ids":[pause_id,pause_id,"unknown"]})).await["acked"],
            1
        );
        assert_eq!(
            ok(
                &db,
                json!({"action":"ack","token":alice,"device_id":"tv-1","ids":[pause_id]})
            )
            .await["acked"],
            0
        );
        let after_ack = ok(&db, json!({"action":"heartbeat","token":alice,"device":tv})).await;
        assert_eq!(after_ack["commands"], json!([]));

        // iPhone 不是遥控目标；不存在的设备/别人的设备一律报“设备当前离线”。
        assert!(
            fail(
                &db,
                json!({"action":"command","token":alice,"device_id":"phone-1","command":"pause"})
            )
            .await
            .contains("不支持遥控")
        );
        assert!(
            fail(
                &db,
                json!({"action":"command","token":alice,"device_id":"missing","command":"pause"})
            )
            .await
            .contains("设备当前离线")
        );
        assert!(
            fail(
                &db,
                json!({"action":"command","token":bob,"device_id":"tv-1","command":"pause"})
            )
            .await
            .contains("设备当前离线")
        );

        // 在线阈值 15 秒：把 last_seen 往回拨 16 秒。
        let stale = now_ms() - 16_000;
        sqlx::query("UPDATE cinema_devices SET last_seen=? WHERE profile_id=? AND id=?")
            .bind(stale)
            .bind(&alice_id)
            .bind("tv-1")
            .execute(&db)
            .await
            .unwrap();
        let listed = ok(&db, json!({"action":"devices","token":alice})).await;
        let tv_row = listed["devices"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["id"] == "tv-1")
            .unwrap()
            .clone();
        assert_eq!(tv_row["online"], false);
        assert!(
            fail(
                &db,
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"pause"})
            )
            .await
            .contains("设备当前离线")
        );
        // 14 秒内仍是在线。
        let fresh = now_ms() - 14_000;
        sqlx::query("UPDATE cinema_devices SET last_seen=? WHERE profile_id=? AND id=?")
            .bind(fresh)
            .bind(&alice_id)
            .bind("tv-1")
            .execute(&db)
            .await
            .unwrap();
        ok(
            &db,
            json!({"action":"command","token":alice,"device_id":"tv-1","command":"toggle"}),
        )
        .await;

        // 各种指令与参数。
        ok(&db, json!({"action":"heartbeat","token":alice,"device":tv})).await;
        for payload in [
            json!({"command":"seek","value":42.0}),
            json!({"command":"skip","value":-5.0}),
            json!({"command":"open","key":"tt9","value":12.5,"title":"Nine","server_id":"lib","path":"/9.mkv"}),
            json!({"command":"play"}),
            json!({"command":"stop"}),
            json!({"command":"open","key":"tt10"}),
        ] {
            let mut request = payload;
            request["action"] = json!("command");
            request["token"] = json!(alice);
            request["device_id"] = json!("tv-1");
            ok(&db, request).await;
        }
        let poll = ok(&db, json!({"action":"heartbeat","token":alice,"device":tv})).await;
        let commands = poll["commands"].as_array().unwrap();
        let names: Vec<&str> = commands
            .iter()
            .map(|row| row["action"].as_str().unwrap())
            .collect();
        assert_eq!(
            names,
            vec!["toggle", "seek", "skip", "open", "play", "stop", "open"]
        );
        assert_eq!(commands[1]["value"], 42.0);
        assert!(commands[1].get("key").is_none());
        assert_eq!(commands[2]["value"], -5.0);
        assert_eq!(commands[3]["key"], "tt9");
        assert_eq!(commands[3]["value"], 12.5);
        assert_eq!(commands[3]["title"], "Nine");
        assert_eq!(commands[3]["server_id"], "lib");
        assert_eq!(commands[3]["path"], "/9.mkv");
        assert_eq!(commands[6]["key"], "tt10");
        assert_eq!(commands[6]["value"], 0.0);
        let ids: Vec<Value> = commands.iter().map(|row| row["id"].clone()).collect();
        let acked = ok(
            &db,
            json!({"action":"ack","token":alice,"device_id":"tv-1","ids":ids}),
        )
        .await;
        assert_eq!(acked["acked"], 7);
        assert_eq!(
            ok(&db, json!({"action":"heartbeat","token":alice,"device":tv})).await["commands"],
            json!([])
        );

        for (request, needle) in [
            (
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"rewind"}),
                "不支持",
            ),
            (
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"seek"}),
                "value",
            ),
            (
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"seek","value":-1.0}),
                "非负",
            ),
            (
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"skip"}),
                "value",
            ),
            (
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"open"}),
                "key",
            ),
            (
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"open","key":"tt10","value":-1.0}),
                "非负",
            ),
            (
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"open","key":""}),
                "内容键",
            ),
        ] {
            let message = fail(&db, request).await;
            assert!(
                message.contains(needle),
                "{message} should mention {needle}"
            );
        }

        // 每台设备最多 24 条未确认指令；确认一条后释放名额。
        ok(&db, json!({"action":"heartbeat","token":alice,"device":tv})).await;
        for _ in 0..24 {
            ok(
                &db,
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"play"}),
            )
            .await;
        }
        let limit = fail(
            &db,
            json!({"action":"command","token":alice,"device_id":"tv-1","command":"play"}),
        )
        .await;
        assert!(limit.contains("24"), "{limit}");
        let poll = ok(&db, json!({"action":"heartbeat","token":alice,"device":tv})).await;
        assert_eq!(poll["commands"].as_array().unwrap().len(), 24);
        let first_id = poll["commands"][0]["id"].as_str().unwrap().to_owned();
        assert_eq!(
            ok(
                &db,
                json!({"action":"ack","token":alice,"device_id":"tv-1","ids":[first_id]})
            )
            .await["acked"],
            1
        );
        ok(
            &db,
            json!({"action":"command","token":alice,"device_id":"tv-1","command":"play"}),
        )
        .await;

        // 过期：过期的指令不再返回，也不占用 24 条名额。
        sqlx::query(
            "UPDATE cinema_commands SET expires_at=? WHERE profile_id=? AND device_id='tv-1'",
        )
        .bind(now_ms() - 1)
        .bind(&alice_id)
        .execute(&db)
        .await
        .unwrap();
        let poll = ok(&db, json!({"action":"heartbeat","token":alice,"device":tv})).await;
        assert_eq!(poll["commands"], json!([]));
        let count: i64 =
            sqlx::query_scalar("SELECT COUNT(*) FROM cinema_commands WHERE profile_id=?")
                .bind(&alice_id)
                .fetch_one(&db)
                .await
                .unwrap();
        assert_eq!(count, 0);
        for _ in 0..24 {
            ok(
                &db,
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"play"}),
            )
            .await;
        }
        assert!(
            fail(
                &db,
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"play"})
            )
            .await
            .contains("24")
        );
        // 只让其中一条提前过期：返回剩余 23 条。
        let some_id: String = sqlx::query_scalar(
            "SELECT id FROM cinema_commands WHERE profile_id=? AND device_id='tv-1' ORDER BY seq LIMIT 1",
        )
        .bind(&alice_id)
        .fetch_one(&db)
        .await
        .unwrap();
        sqlx::query("UPDATE cinema_commands SET expires_at=? WHERE id=?")
            .bind(now_ms() - 1000)
            .bind(&some_id)
            .execute(&db)
            .await
            .unwrap();
        let poll = ok(&db, json!({"action":"heartbeat","token":alice,"device":tv})).await;
        let rows = poll["commands"].as_array().unwrap();
        assert_eq!(rows.len(), 23);
        assert!(rows.iter().all(|row| row["id"] != some_id.as_str()));
        let server_time = poll["server_time"].as_i64().unwrap();
        assert!(
            rows.iter()
                .all(|row| row["expires_at"].as_i64().unwrap() > server_time)
        );

        // remove_device 会删除设备与它的全部指令。
        assert_eq!(
            ok(
                &db,
                json!({"action":"remove_device","token":alice,"device_id":"tv-1"})
            )
            .await,
            json!({"removed": true})
        );
        assert_eq!(
            ok(
                &db,
                json!({"action":"remove_device","token":alice,"device_id":"tv-1"})
            )
            .await,
            json!({"removed": true})
        );
        assert!(
            fail(
                &db,
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"pause"})
            )
            .await
            .contains("设备当前离线")
        );
        let poll = ok(&db, json!({"action":"heartbeat","token":alice,"device":tv})).await;
        assert_eq!(poll["commands"], json!([]));
        let count: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM cinema_commands WHERE profile_id=? AND device_id='tv-1'",
        )
        .bind(&alice_id)
        .fetch_one(&db)
        .await
        .unwrap();
        assert_eq!(count, 0);

        // 心跳带有效 state 时设备列表返回快照；显式 null 与缺省 state 都会清空快照
        // （Swift 对 nil 可选字段会省略字段，对 Apple TV 两者都表示当前没有在播放）。
        let valid_state = json!({
            "key":"tt1","title":"Movie","server_id":"lib","path":"/1.mkv","time":10.0,"duration":100.0,"playing":true
        });
        ok(
            &db,
            json!({"action":"heartbeat","token":alice,"device":tv,"state":valid_state}),
        )
        .await;
        let listed = ok(&db, json!({"action":"devices","token":alice})).await;
        let tv_row = listed["devices"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["id"] == "tv-1")
            .unwrap();
        assert_eq!(tv_row["state"]["playing"], true);
        ok(
            &db,
            json!({"action":"heartbeat","token":alice,"device":tv,"state":null}),
        )
        .await;
        let listed = ok(&db, json!({"action":"devices","token":alice})).await;
        let tv_row = listed["devices"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["id"] == "tv-1")
            .unwrap();
        assert_eq!(tv_row["state"], Value::Null);
        ok(
            &db,
            json!({"action":"heartbeat","token":alice,"device":tv,"state":valid_state}),
        )
        .await;
        ok(&db, json!({"action":"heartbeat","token":alice,"device":tv})).await;
        let listed = ok(&db, json!({"action":"devices","token":alice})).await;
        let tv_row = listed["devices"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["id"] == "tv-1")
            .unwrap();
        assert_eq!(tv_row["state"], Value::Null);
        // sync 更新设备心跳时间，但不会改动已有快照。
        ok(
            &db,
            json!({"action":"heartbeat","token":alice,"device":tv,"state":valid_state}),
        )
        .await;
        ok(
            &db,
            json!({"action":"sync","token":alice,"device":device("tv-1","tv")}),
        )
        .await;
        let listed = ok(&db, json!({"action":"devices","token":alice})).await;
        let tv_row = listed["devices"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["id"] == "tv-1")
            .unwrap();
        assert_eq!(tv_row["state"]["playing"], true);
        assert!(
            fail(
                &db,
                json!({"action":"heartbeat","token":alice,"device":tv,"state":{"key":"x"}})
            )
            .await
            .contains("播放状态")
        );
        assert!(
            fail(&db, json!({"action":"heartbeat","token":alice,"device":tv,"state":{"key":"x","title":"t","server_id":"s","path":"p","time":1.0,"duration":10.0,"playing":"yes"}}))
                .await
                .contains("播放状态")
        );

        // 设备列表只保留最近 30 天出现过的设备；在线标志仍按 15 秒判断。
        let old = now_ms() - 31 * 24 * 60 * 60 * 1000;
        sqlx::query("UPDATE cinema_devices SET last_seen=? WHERE profile_id=? AND id='phone-1'")
            .bind(old)
            .bind(&alice_id)
            .execute(&db)
            .await
            .unwrap();
        let listed = ok(&db, json!({"action":"devices","token":alice})).await;
        assert!(
            listed["devices"]
                .as_array()
                .unwrap()
                .iter()
                .all(|row| row["id"] != "phone-1")
        );
        let within = now_ms() - 29 * 24 * 60 * 60 * 1000;
        sqlx::query("UPDATE cinema_devices SET last_seen=? WHERE profile_id=? AND id='phone-1'")
            .bind(within)
            .bind(&alice_id)
            .execute(&db)
            .await
            .unwrap();
        let listed = ok(&db, json!({"action":"devices","token":alice})).await;
        let phone_row = listed["devices"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["id"] == "phone-1")
            .unwrap();
        assert_eq!(phone_row["online"], false);
    }

    #[tokio::test]
    async fn validation_and_limits() {
        let db = database().await;
        let (_alice_id, alice) = profile(&db, "Alice").await;
        let tv = device("tv-1", "tv");
        ok(&db, json!({"action":"sync","token":alice,"device":tv})).await;

        // 未知 action、缺少字段等结构错误在反序列化阶段被拒绝。
        assert!(serde_json::from_value::<Request>(json!({"action":"unknown"})).is_err());
        assert!(serde_json::from_value::<Request>(json!({"action":"create_profile"})).is_err());
        assert!(
            serde_json::from_value::<Request>(
                json!({"action":"command","token":alice,"device_id":"tv-1"})
            )
            .is_err()
        );
        assert!(
            serde_json::from_value::<Request>(
                json!({"action":"command","token":alice,"device_id":"tv-1","command":"pause"})
            )
            .is_ok()
        );
        assert!(
            serde_json::from_value::<Request>(
                json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[]})
            )
            .is_ok()
        );

        // 空批次是合法的无操作。
        let empty = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[]}),
        )
        .await;
        assert_eq!(empty["revision"], 0);
        assert_eq!(empty["progress"], json!([]));
        assert_eq!(empty["lists"], json!([]));
        let empty_list = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[{"key":"k0","time":10.0,"duration":100.0}]}),
        )
        .await;
        assert_eq!(empty_list["progress"].as_array().unwrap().len(), 1);

        // 一条请求最多 50 条进度。
        let batch = |count: usize| -> Vec<Value> {
            (0..count)
                .map(|i| json!({"key": format!("batch-{i}"), "time": 10.0, "duration": 100.0}))
                .collect()
        };
        let message = fail(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":batch(51)}),
        )
        .await;
        assert!(message.contains("50"), "{message}");
        let fifty = ok(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":batch(50)}),
        )
        .await;
        assert_eq!(fifty["progress"].as_array().unwrap().len(), 50);
        assert_eq!(fifty["lists"].as_array().unwrap().len(), 50);

        // 单条进度校验。
        for entry in [
            json!({"key":"x","time":1.0,"duration":0.0}),
            json!({"key":"x","time":1.0,"duration":-5.0}),
            json!({"key":"x","time":1.0}),
            json!({"key":"x","duration":10.0}),
            json!({"key":"","time":1.0,"duration":10.0}),
            json!({"key":"   ","time":1.0,"duration":10.0}),
            json!({"key":"x".repeat(513),"time":1.0,"duration":10.0}),
            json!({"key":"x","time":1.0,"duration":10.0,"title":"t".repeat(513)}),
            json!({"key":"x","time":1.0,"duration":10.0,"path":"p".repeat(2049)}),
            json!({"key":"x","time":1.0,"duration":10.0,"server_id":"s".repeat(257)}),
            json!({"key":"x","time":1.0,"duration":10.0,"year":-1}),
            json!({"key":"x","time":1.0,"duration":10.0,"season":-1}),
            json!({"key":"x","time":1.0,"duration":10.0,"episode":-1}),
        ] {
            assert!(
                ask(
                    &db,
                    json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[entry]})
                )
                .await
                .is_err()
            );
        }

        // 批次里有一条非法：整批回滚，合法的条目也不会写入。
        let before = ok(
            &db,
            json!({"action":"sync","token":alice,"device":tv,"since":10_000}),
        )
        .await;
        let rev_before = before["revision"].as_i64().unwrap();
        let atomic = fail(
            &db,
            json!({"action":"update_progress","token":alice,"device_id":"tv-1","entries":[
                {"key":"atomic-ok","time":10.0,"duration":100.0},
                {"key":"atomic-bad","time":10.0,"duration":0.0}
            ]}),
        )
        .await;
        assert!(atomic.contains("duration"), "{atomic}");
        let after = ok(
            &db,
            json!({"action":"sync","token":alice,"device":tv,"since":10_000}),
        )
        .await;
        assert_eq!(after["revision"], rev_before);
        assert!(
            after["progress"]
                .as_array()
                .unwrap()
                .iter()
                .all(|row| row["key"] != "atomic-ok")
        );

        // set_list 校验。
        for (request, needle) in [
            (
                json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"liked","key":"k","value":true}),
                "片单类型",
            ),
            (
                json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"favorites","key":"","value":true}),
                "内容键",
            ),
            (
                json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"favorites","key":"x".repeat(513),"value":true}),
                "内容键",
            ),
            (
                json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"favorites","key":"k","value":true,"item":{"title":"t".repeat(513)}}),
                "标题",
            ),
            (
                json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"favorites","key":"k","value":true,"item":{"year":-2}}),
                "不能为负数",
            ),
            (
                json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"favorites","key":"k","value":true,"item":{"path":"p".repeat(2049)}}),
                "影片路径",
            ),
        ] {
            let message = fail(&db, request).await;
            assert!(
                message.contains(needle),
                "{message} should mention {needle}"
            );
        }
        // set_list 的合法边界：watch=false 建墓碑；key 长度上限可接受。
        let boundary = ok(
            &db,
            json!({"action":"set_list","token":alice,"device_id":"tv-1","kind":"watched","key":"x".repeat(512),"value":false}),
        )
        .await;
        assert_eq!(boundary["list"]["removed"], true);

        // 设备输入校验。
        for (request, needle) in [
            (
                json!({"action":"sync","token":alice,"device":{"id":"tv-2","name":"TV","kind":"watch"}}),
                "设备类型",
            ),
            (
                json!({"action":"sync","token":alice,"device":{"id":"tv-2","name":"","kind":"tv"}}),
                "设备名称",
            ),
            (
                json!({"action":"sync","token":alice,"device":{"id":"tv-2","name":"n".repeat(65),"kind":"tv"}}),
                "设备名称",
            ),
            (
                json!({"action":"sync","token":alice,"device":{"id":"","name":"TV","kind":"tv"}}),
                "设备标识",
            ),
            (
                json!({"action":"sync","token":alice,"device":{"id":"i".repeat(129),"name":"TV","kind":"tv"}}),
                "设备标识",
            ),
            (
                json!({"action":"heartbeat","token":alice,"device":tv,"state":"playing"}),
                "播放状态",
            ),
            (
                json!({"action":"heartbeat","token":alice,"device":tv,"state":{"key":"x","title":"t","server_id":"s","path":"p","time":-1.0,"duration":10.0,"playing":true}}),
                "",
            ),
        ] {
            let result = ask(&db, request).await;
            if needle.is_empty() {
                assert!(result.is_ok());
            } else {
                let message = result.expect_err("request should fail").to_string();
                assert!(
                    message.contains(needle),
                    "{message} should mention {needle}"
                );
            }
        }
        // ack 批量上限。
        let too_many: Vec<String> = (0..101).map(|i| format!("id-{i}")).collect();
        assert!(
            fail(
                &db,
                json!({"action":"ack","token":alice,"device_id":"tv-1","ids":too_many})
            )
            .await
            .contains("100")
        );
        // 无令牌访问其余操作。
        for request in [
            json!({"action":"sync","token":"","device":tv}),
            json!({"action":"update_progress","token":"bad","device_id":"tv-1","entries":[]}),
            json!({"action":"set_list","token":"bad","device_id":"tv-1","kind":"favorites","key":"k","value":true}),
            json!({"action":"heartbeat","token":"bad","device":tv}),
            json!({"action":"devices","token":"bad"}),
            json!({"action":"command","token":"bad","device_id":"tv-1","command":"pause"}),
            json!({"action":"ack","token":"bad","device_id":"tv-1","ids":[]}),
            json!({"action":"remove_device","token":"bad","device_id":"tv-1"}),
            json!({"action":"update_profile","token":"bad","name":"New"}),
            json!({"action":"delete_profile","token":"bad"}),
        ] {
            let message = fail(&db, request).await;
            assert!(message.contains("令牌"), "{message}");
        }
    }

    #[tokio::test]
    async fn profile_limit_and_delete_cascade() {
        let db = database().await;
        let mut first_token = String::new();
        let mut first_id = String::new();
        for i in 0..12 {
            let created = ok(
                &db,
                json!({"action":"create_profile","name":format!("Profile {i}")}),
            )
            .await;
            if i == 0 {
                first_token = created["token"].as_str().unwrap().to_owned();
                first_id = created["profile"]["id"].as_str().unwrap().to_owned();
            }
        }
        let message = fail(&db, json!({"action":"create_profile","name":"Profile 12"})).await;
        assert!(message.contains("12"), "{message}");

        ok(
            &db,
            json!({"action":"sync","token":first_token,"device":device("tv-1","tv")}),
        )
        .await;
        ok(
            &db,
            json!({"action":"update_progress","token":first_token,"device_id":"tv-1","entries":[
                {"key":"k1","time":10.0,"duration":100.0}
            ]}),
        )
        .await;
        ok(
            &db,
            json!({"action":"set_list","token":first_token,"device_id":"tv-1","kind":"favorites","key":"k1","value":true}),
        )
        .await;
        ok(
            &db,
            json!({"action":"command","token":first_token,"device_id":"tv-1","command":"pause"}),
        )
        .await;

        assert_eq!(
            ok(&db, json!({"action":"delete_profile","token":first_token})).await,
            json!({"deleted": true})
        );
        for table in [
            "cinema_tokens",
            "cinema_devices",
            "cinema_progress",
            "cinema_lists",
            "cinema_commands",
            "cinema_profiles",
        ] {
            let column = if table == "cinema_profiles" {
                "id"
            } else {
                "profile_id"
            };
            let count: i64 =
                sqlx::query_scalar(&format!("SELECT COUNT(*) FROM {table} WHERE {column}=?"))
                    .bind(&first_id)
                    .fetch_one(&db)
                    .await
                    .unwrap();
            assert_eq!(count, 0, "{table} should be cleaned up");
        }
        assert_eq!(
            ok(&db, json!({"action":"list_profiles"})).await["profiles"]
                .as_array()
                .unwrap()
                .len(),
            11
        );
        // 删除后名额释放。
        ok(&db, json!({"action":"create_profile","name":"Profile 12"})).await;
    }
}
