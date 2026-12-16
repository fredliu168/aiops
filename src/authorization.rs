//! Administrator identity for the encrypted desktop API. Ordinary calls do not
//! inherit this identity, and the session never changes the server's OS user.
use argon2::{Argon2, PasswordHash, PasswordHasher, PasswordVerifier, password_hash::SaltString};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::{SqliteConnection, SqlitePool};
use std::{
    env, fs,
    io::{self, Read},
    path::Path,
};

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum Request {
    Login { username: String, password: String },
    Session { session: String },
    Logout { session: String },
    Executions { session: String },
}

const SESSION_SECONDS: i64 = 3600;

fn digest(value: &str) -> String {
    hex::encode(Sha256::digest(value.as_bytes()))
}

fn denied() -> io::Error {
    io::Error::other("认证或授权无效，请重新登录")
}

fn password_from_file(path: &Path) -> io::Result<String> {
    let mut text = String::new();
    fs::File::open(path)?.take(259).read_to_string(&mut text)?;
    if text.ends_with('\n') {
        text.pop();
        if text.ends_with('\r') {
            text.pop();
        }
    }
    Ok(text)
}

pub async fn initialize(db: &SqlitePool) -> io::Result<()> {
    initialize_schema(db).await?;
    let (username, password) = match (
        env::var("ADMIN_USERNAME"),
        env::var("ADMIN_PASSWORD"),
        env::var_os("ADMIN_PASSWORD_FILE"),
    ) {
        (Err(env::VarError::NotPresent), Err(env::VarError::NotPresent), None) => return Ok(()),
        (Ok(username), Ok(password), None) => (username, password),
        (Ok(username), Err(env::VarError::NotPresent), Some(path)) => {
            (username, password_from_file(Path::new(&path))?)
        }
        _ => {
            return Err(io::Error::other(
                "请同时配置 ADMIN_USERNAME 和 ADMIN_PASSWORD 或 ADMIN_PASSWORD_FILE，密码来源只能选一个",
            ));
        }
    };
    configure_admin(db, &username, &password).await
}

async fn initialize_schema(db: &SqlitePool) -> io::Result<()> {
    for statement in [
        "CREATE TABLE IF NOT EXISTS users(id INTEGER PRIMARY KEY,username TEXT NOT NULL UNIQUE,password_hash TEXT NOT NULL,role TEXT NOT NULL DEFAULT 'user')",
        "CREATE TABLE IF NOT EXISTS desktop_sessions(token_hash TEXT PRIMARY KEY,user_id INTEGER NOT NULL,expires INTEGER NOT NULL)",
        "CREATE TABLE IF NOT EXISTS desktop_auth_attempts(username TEXT PRIMARY KEY,attempts INTEGER NOT NULL,reset_at INTEGER NOT NULL)",
        "CREATE TABLE IF NOT EXISTS desktop_identity_audit(execution_id TEXT PRIMARY KEY,user_id INTEGER NOT NULL,action TEXT NOT NULL,created INTEGER NOT NULL)",
        "DELETE FROM desktop_sessions WHERE expires<=unixepoch()",
    ] {
        sqlx::query(statement)
            .execute(db)
            .await
            .map_err(io::Error::other)?;
    }
    // Older user databases predate roles. Existing users stay unprivileged.
    let has_role: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('users') WHERE name='role')",
    )
    .fetch_one(db)
    .await
    .map_err(io::Error::other)?;
    if !has_role {
        sqlx::query("ALTER TABLE users ADD COLUMN role TEXT NOT NULL DEFAULT 'user'")
            .execute(db)
            .await
            .map_err(io::Error::other)?;
    }
    Ok(())
}

fn matches_password(password: &str, hash: &str) -> bool {
    PasswordHash::new(hash).is_ok_and(|parsed| {
        Argon2::default()
            .verify_password(password.as_bytes(), &parsed)
            .is_ok()
    })
}

async fn configure_admin(db: &SqlitePool, username: &str, password: &str) -> io::Result<()> {
    let username = username.trim().to_lowercase();
    if !(3..=40).contains(&username.len())
        || !username
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        || !(12..=256).contains(&password.len())
    {
        return Err(io::Error::other(
            "管理员用户名须为 3–40 位字母、数字、下划线或连字符，密码须为 12–256 字节",
        ));
    }
    let existing = sqlx::query_as::<_, (String, String)>(
        "SELECT role,password_hash FROM users WHERE username=?",
    )
    .bind(&username)
    .fetch_optional(db)
    .await
    .map_err(io::Error::other)?;
    if let Some((role, hash)) = existing {
        if role != "admin" {
            return Err(io::Error::other(
                "ADMIN_USERNAME 已被普通账号使用，请更换管理员用户名",
            ));
        }
        if matches_password(password, &hash) {
            return Ok(());
        }
    }
    let salt = SaltString::generate(&mut rand::thread_rng());
    let hash = Argon2::default()
        .hash_password(password.as_bytes(), &salt)
        .map_err(|_| io::Error::other("管理员密码哈希失败"))?
        .to_string();
    let mut tx = db.begin().await.map_err(io::Error::other)?;
    let id: i64 = sqlx::query_scalar(
        "INSERT INTO users(username,password_hash,role) VALUES(?,?,'admin')
         ON CONFLICT(username) DO UPDATE SET password_hash=excluded.password_hash
         WHERE users.role='admin' RETURNING id",
    )
    .bind(username)
    .bind(hash)
    .fetch_one(&mut *tx)
    .await
    .map_err(io::Error::other)?;
    sqlx::query("DELETE FROM desktop_sessions WHERE user_id=?")
        .bind(id)
        .execute(&mut *tx)
        .await
        .map_err(io::Error::other)?;
    tx.commit().await.map_err(io::Error::other)
}

async fn audit(db: &mut SqliteConnection, id: i64, action: &str) -> io::Result<()> {
    sqlx::query("INSERT INTO desktop_identity_audit VALUES(?,?,?,unixepoch())")
        .bind(super::random_id())
        .bind(id)
        .bind(action)
        .execute(db)
        .await
        .map_err(io::Error::other)?;
    Ok(())
}

async fn login(db: &SqlitePool, username: String, password: String) -> io::Result<Value> {
    let username = username.trim().to_lowercase();
    if username.len() > 40 || password.len() > 256 {
        return Err(denied());
    }
    let configured: bool =
        sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM users WHERE role='admin')")
            .fetch_one(db)
            .await
            .map_err(io::Error::other)?;
    if !configured {
        return Err(io::Error::other("服务端尚未配置管理员账号"));
    }
    // Reserve each attempt before hashing, including concurrent requests.
    sqlx::query("DELETE FROM desktop_auth_attempts WHERE reset_at<=unixepoch()")
        .execute(db)
        .await
        .map_err(io::Error::other)?;
    let attempt = sqlx::query(
        "INSERT INTO desktop_auth_attempts(username,attempts,reset_at) VALUES(?,1,unixepoch()+300)
         ON CONFLICT(username) DO UPDATE SET attempts=attempts+1 WHERE attempts<5",
    )
    .bind(&username)
    .execute(db)
    .await
    .map_err(io::Error::other)?;
    if attempt.rows_affected() == 0 {
        return Err(io::Error::other("认证尝试过多，请五分钟后重试"));
    }
    let hash: Option<String> =
        sqlx::query_scalar("SELECT password_hash FROM users WHERE username=? AND role='admin'")
            .bind(&username)
            .fetch_optional(db)
            .await
            .map_err(io::Error::other)?;
    // Keep the same verification cost for unknown and ordinary accounts.
    const DUMMY_HASH: &str = "$argon2id$v=19$m=19456,t=2,p=1$+wQ/yI8a/O3Bog859L3Mng$WUs4UGYfLbu6DavJvqiXJy0ywlevQco2ajHFQ3PbTe4";
    static HASH_SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);
    let slot = HASH_SLOTS.acquire().await.map_err(io::Error::other)?;
    let verified = tokio::task::spawn_blocking(move || {
        let _slot = slot;
        if matches_password(&password, hash.as_deref().unwrap_or(DUMMY_HASH)) {
            hash
        } else {
            None
        }
    })
    .await
    .map_err(io::Error::other)?
    .ok_or_else(denied)?;

    let token = super::random_id();
    let mut tx = db.begin().await.map_err(io::Error::other)?;
    sqlx::query("DELETE FROM desktop_sessions WHERE expires<=unixepoch()")
        .execute(&mut *tx)
        .await
        .map_err(io::Error::other)?;
    // Recheck the password hash and role after the blocking verification.
    let id: i64 = sqlx::query_scalar(
        "INSERT INTO desktop_sessions(token_hash,user_id,expires)
         SELECT ?,id,unixepoch()+? FROM users WHERE username=? AND password_hash=? AND role='admin'
         RETURNING user_id",
    )
    .bind(digest(&token))
    .bind(SESSION_SECONDS)
    .bind(&username)
    .bind(verified)
    .fetch_optional(&mut *tx)
    .await
    .map_err(io::Error::other)?
    .ok_or_else(denied)?;
    sqlx::query("DELETE FROM desktop_auth_attempts WHERE username=?")
        .bind(&username)
        .execute(&mut *tx)
        .await
        .map_err(io::Error::other)?;
    audit(&mut tx, id, "login").await?;
    tx.commit().await.map_err(io::Error::other)?;
    Ok(json!({"session":token,"username":username,"role":"admin","expires_in":SESSION_SECONDS}))
}

async fn identity(db: &SqlitePool, token: &str) -> io::Result<(i64, String, i64)> {
    sqlx::query_as(
        "SELECT u.id,u.username,s.expires-unixepoch() FROM desktop_sessions s
         JOIN users u ON u.id=s.user_id WHERE s.token_hash=? AND s.expires>unixepoch() AND u.role='admin'",
    ).bind(digest(token)).fetch_optional(db).await.map_err(io::Error::other)?.ok_or_else(denied)
}

pub async fn handle(db: &SqlitePool, request: Request) -> io::Result<Value> {
    match request {
        Request::Login { username, password } => login(db, username, password).await,
        Request::Session { session } => {
            let (_, username, remaining) = identity(db, &session).await?;
            Ok(json!({"username":username,"role":"admin","expires_in":remaining}))
        }
        Request::Logout { session } => {
            let mut tx = db.begin().await.map_err(io::Error::other)?;
            let id: Option<i64> = sqlx::query_scalar(
                "DELETE FROM desktop_sessions WHERE token_hash=? RETURNING user_id",
            )
            .bind(digest(&session))
            .fetch_optional(&mut *tx)
            .await
            .map_err(io::Error::other)?;
            if let Some(id) = id {
                audit(&mut tx, id, "logout").await?;
            }
            tx.commit().await.map_err(io::Error::other)?;
            Ok(json!(true))
        }
        Request::Executions { session } => {
            let (id, _, _) = identity(db, &session).await?;
            let rows = sqlx::query_as::<_, (String, String, i64)>(
                "SELECT execution_id,action,created FROM desktop_identity_audit
                 WHERE user_id=? ORDER BY created DESC,rowid DESC LIMIT 100",
            )
            .bind(id)
            .fetch_all(db)
            .await
            .map_err(io::Error::other)?;
            Ok(json!(
                rows.into_iter()
                    .map(|(execution_id, action, created)| {
                        json!({"execution_id":execution_id,"action":action,"created":created,
                       "operation_hash":digest(&action),"status":"completed"})
                    })
                    .collect::<Vec<_>>()
            ))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn database() -> SqlitePool {
        sqlx::sqlite::SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap()
    }

    async fn call(db: &SqlitePool, request: Value) -> io::Result<Value> {
        let envelope = json!({"op":"admin", "request":request});
        let crate::Operation::Admin { request } = serde_json::from_value(envelope).unwrap() else {
            panic!("wrong API operation")
        };
        handle(db, request).await
    }

    #[tokio::test]
    async fn login_logout_and_password_rotation_invalidate_sessions() {
        let db = database().await;
        initialize_schema(&db).await.unwrap();
        let password = "desktop-test-password";
        let login = json!({"action":"login","username":" Alice ","password":password});
        assert!(call(&db, login.clone()).await.is_err());
        configure_admin(&db, "alice", password).await.unwrap();
        assert!(
            call(
                &db,
                json!({"action":"login","username":"alice","password":"incorrect"})
            )
            .await
            .is_err()
        );

        let result = call(&db, login.clone()).await.unwrap();
        assert_eq!(result["role"], "admin");
        assert_eq!(result["username"], "alice");
        assert_eq!(result["expires_in"], SESSION_SECONDS);
        let session = result["session"].as_str().unwrap();
        let session_hash: String = sqlx::query_scalar("SELECT token_hash FROM desktop_sessions")
            .fetch_one(&db)
            .await
            .unwrap();
        assert_eq!(session_hash, digest(session));
        let check = json!({"action":"session","session":session});
        let records = json!({"action":"executions","session":session});
        assert_eq!(call(&db, check.clone()).await.unwrap()["role"], "admin");
        assert_eq!(
            call(&db, records.clone()).await.unwrap()[0]["action"],
            "login"
        );

        let logout = json!({"action":"logout","session":session});
        assert_eq!(call(&db, logout.clone()).await.unwrap(), true);
        assert_eq!(call(&db, logout).await.unwrap(), true);
        assert!(call(&db, check).await.is_err());
        assert!(call(&db, records).await.is_err());

        let next = call(&db, login).await.unwrap();
        let history = json!({"action":"executions","session":next["session"]});
        let records = call(&db, history.clone()).await.unwrap();
        assert_eq!(records.as_array().unwrap().len(), 3);
        assert_eq!(records[1]["action"], "logout");
        assert!(!records.to_string().contains(session));
        assert!(!records.to_string().contains(password));
        configure_admin(&db, "alice", "replacement-test-password")
            .await
            .unwrap();
        assert!(call(&db, history).await.is_err());
    }

    #[tokio::test]
    async fn migration_does_not_promote_users_or_trust_expired_or_demoted_sessions() {
        let db = database().await;
        sqlx::query(
            "CREATE TABLE users(id INTEGER PRIMARY KEY, username TEXT UNIQUE, password_hash TEXT)",
        )
        .execute(&db)
        .await
        .unwrap();
        sqlx::query("INSERT INTO users VALUES(1,'ordinary','old')")
            .execute(&db)
            .await
            .unwrap();
        initialize_schema(&db).await.unwrap();
        assert!(
            configure_admin(&db, "ordinary", "new-test-password")
                .await
                .is_err()
        );
        let account: (String, String) =
            sqlx::query_as("SELECT role,password_hash FROM users WHERE id=1")
                .fetch_one(&db)
                .await
                .unwrap();
        assert_eq!(account, ("user".into(), "old".into()));
        sqlx::query("INSERT INTO desktop_sessions VALUES(?,1,unixepoch()+3600)")
            .bind(digest("test-session"))
            .execute(&db)
            .await
            .unwrap();
        let records = json!({"action":"executions","session":"test-session"});
        assert!(call(&db, records.clone()).await.is_err());
        sqlx::query("UPDATE users SET role='admin'")
            .execute(&db)
            .await
            .unwrap();
        assert!(call(&db, records.clone()).await.is_ok());
        sqlx::query("UPDATE desktop_sessions SET expires=unixepoch()")
            .execute(&db)
            .await
            .unwrap();
        assert!(call(&db, records).await.is_err());
        assert!(
            call(&db, json!({"action":"session","session":"test-session"}))
                .await
                .is_err()
        );
        sqlx::query("INSERT INTO desktop_auth_attempts VALUES('ordinary',5,unixepoch()+300)")
            .execute(&db)
            .await
            .unwrap();
        let blocked = call(
            &db,
            json!({"action":"login","username":"ORDINARY","password":"test"}),
        )
        .await
        .unwrap_err();
        assert!(blocked.to_string().contains("五分钟"));
    }
}
