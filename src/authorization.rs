//! Desktop authentication and immutable, single-use approvals.
use argon2::{Argon2, PasswordHash, PasswordVerifier};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::SqlitePool;
use std::io;

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum Request {
    Login {
        username: String,
        password: String,
    },
    Session {
        session: String,
    },
    Logout {
        session: String,
    },
    Approve {
        session: String,
        password: String,
        operation: Value,
    },
    Consume {
        session: String,
        approval: String,
        operation: Value,
    },
    Executions {
        session: String,
    },
}

fn digest(value: &str) -> String {
    hex::encode(Sha256::digest(value.as_bytes()))
}

fn denied() -> io::Error {
    io::Error::other("认证或授权无效，请重新登录并确认操作")
}

pub async fn require_administrator(db: &SqlitePool, session: &str) -> io::Result<()> {
    let (_, _, role, _) = identity(db, session).await?;
    if role != "admin" {
        return Err(denied());
    }
    Ok(())
}

pub async fn initialize(db: &SqlitePool) -> io::Result<()> {
    for statement in [
        "CREATE TABLE IF NOT EXISTS desktop_host_tickets(approval_hash TEXT PRIMARY KEY,ticket TEXT NOT NULL)",
        "CREATE TABLE IF NOT EXISTS desktop_sessions(token_hash TEXT PRIMARY KEY,user_id INTEGER NOT NULL,expires INTEGER NOT NULL)",
        "CREATE TABLE IF NOT EXISTS desktop_auth_attempts(username TEXT PRIMARY KEY,attempts INTEGER NOT NULL,reset_at INTEGER NOT NULL)",
        "CREATE TABLE IF NOT EXISTS desktop_approvals(token_hash TEXT PRIMARY KEY,session_hash TEXT NOT NULL,operation TEXT NOT NULL,expires INTEGER NOT NULL,execution_id TEXT)",
        "CREATE TABLE IF NOT EXISTS desktop_approval_audit(execution_id TEXT PRIMARY KEY,user_id INTEGER NOT NULL,operation_hash TEXT NOT NULL,created INTEGER NOT NULL,status TEXT NOT NULL)",
    ] {
        sqlx::query(statement)
            .execute(db)
            .await
            .map_err(io::Error::other)?;
    }
    sqlx::query("UPDATE desktop_approval_audit SET status='unknown' WHERE status='executing'")
        .execute(db)
        .await
        .map_err(io::Error::other)?;
    sqlx::query("DELETE FROM desktop_sessions WHERE expires<=unixepoch()")
        .execute(db)
        .await
        .map_err(io::Error::other)?;
    sqlx::query("DELETE FROM desktop_host_tickets WHERE approval_hash IN (SELECT token_hash FROM desktop_approvals WHERE expires<=unixepoch())")
        .execute(db).await.map_err(io::Error::other)?;
    sqlx::query("DELETE FROM desktop_approvals WHERE expires<=unixepoch()")
        .execute(db)
        .await
        .map_err(io::Error::other)?;
    Ok(())
}

async fn identity(db: &SqlitePool, token: &str) -> io::Result<(i64, String, String, String)> {
    sqlx::query_as::<_, (i64, String, String, String)>(
        "SELECT users.id,username,role,password_hash FROM desktop_sessions JOIN users ON users.id=user_id WHERE token_hash=? AND expires>unixepoch()",
    ).bind(digest(token)).fetch_optional(db).await.map_err(io::Error::other)?.ok_or_else(denied)
}

async fn verify(db: &SqlitePool, username: &str, password: String, hash: String) -> io::Result<()> {
    sqlx::query("DELETE FROM desktop_auth_attempts WHERE reset_at<=unixepoch()")
        .execute(db)
        .await
        .map_err(io::Error::other)?;
    // Reserve the attempt before hashing so concurrent requests share the limit.
    let allowed = sqlx::query_scalar::<_, i64>(
        "INSERT INTO desktop_auth_attempts(username,attempts,reset_at) VALUES(?,1,unixepoch()+300)
         ON CONFLICT(username) DO UPDATE SET
         attempts=CASE WHEN reset_at<=unixepoch() THEN 1 ELSE attempts+1 END,
         reset_at=CASE WHEN reset_at<=unixepoch() THEN unixepoch()+300 ELSE reset_at END
         WHERE attempts<5 OR reset_at<=unixepoch() RETURNING attempts",
    )
    .bind(username)
    .fetch_optional(db)
    .await
    .map_err(io::Error::other)?;
    if allowed.is_none() {
        return Err(io::Error::other("认证尝试过多，请五分钟后重试"));
    }
    let valid = tokio::task::spawn_blocking(move || {
        PasswordHash::new(&hash).is_ok_and(|parsed| {
            Argon2::default()
                .verify_password(password.as_bytes(), &parsed)
                .is_ok()
        })
    })
    .await
    .map_err(io::Error::other)?;
    if !valid {
        return Err(denied());
    }
    sqlx::query("DELETE FROM desktop_auth_attempts WHERE username=?")
        .bind(username)
        .execute(db)
        .await
        .map_err(io::Error::other)?;
    Ok(())
}

pub async fn handle(db: &SqlitePool, request: Request) -> io::Result<Value> {
    match request {
        Request::Executions { session } => {
            let (user_id, _, role, _) = identity(db, &session).await?;
            if role != "admin" {
                return Err(denied());
            }
            let rows = sqlx::query_as::<_, (String, String, i64, String)>(
                "SELECT execution_id,operation_hash,created,status FROM desktop_approval_audit WHERE user_id=? ORDER BY created DESC LIMIT 100",
            ).bind(user_id).fetch_all(db).await.map_err(io::Error::other)?;
            Ok(json!(rows.into_iter().map(|(id, operation, created, status)| {
                json!({"execution_id":id,"operation_hash":operation,"created":created,"status":status})
            }).collect::<Vec<_>>()))
        }
        Request::Login { username, password } => {
            let username = username.trim().to_lowercase();
            if username.len() > 40 || password.len() > 256 {
                return Err(denied());
            }
            let user = sqlx::query_as::<_, (i64, String, String)>(
                "SELECT id,password_hash,role FROM users WHERE username=?",
            )
            .bind(&username)
            .fetch_optional(db)
            .await
            .map_err(io::Error::other)?;
            let hash = user.as_ref().map(|u| u.1.clone()).unwrap_or_else(||
                "$argon2id$v=19$m=19456,t=2,p=1$+wQ/yI8a/O3Bog859L3Mng$WUs4UGYfLbu6DavJvqiXJy0ywlevQco2ajHFQ3PbTe4".into());
            verify(db, &username, password, hash).await?;
            let (id, _, role) = user.ok_or_else(denied)?;
            let token = super::random_id();
            sqlx::query("INSERT INTO desktop_sessions VALUES(?,?,unixepoch()+3600)")
                .bind(digest(&token))
                .bind(id)
                .execute(db)
                .await
                .map_err(io::Error::other)?;
            Ok(json!({"session":token,"username":username,"role":role,"expires_in":3600}))
        }
        Request::Session { session } => {
            let (_, username, role, _) = identity(db, &session).await?;
            Ok(json!({"username":username,"role":role}))
        }
        Request::Logout { session } => {
            sqlx::query("DELETE FROM desktop_sessions WHERE token_hash=?")
                .bind(digest(&session))
                .execute(db)
                .await
                .map_err(io::Error::other)?;
            Ok(json!(true))
        }
        Request::Approve {
            session,
            password,
            operation,
        } => {
            let (_, username, role, hash) = identity(db, &session).await?;
            if role != "admin" || password.len() > 256 {
                return Err(denied());
            }
            // Only structured operations supported by the future host executor.
            let action = operation
                .get("action")
                .and_then(Value::as_str)
                .unwrap_or("");
            if ![
                "nginx_save_reload",
                "nginx_check",
                "docker_start",
                "docker_stop",
                "docker_restart",
                "docker_remove",
                "docker_remove_image",
                "ssh_start",
                "ssh_stop",
                "file_save",
                "file_read",
                "file_list",
                "host_read_session",
            ]
            .contains(&action)
                || operation.to_string().len() > 1024 * 1024
            {
                return Err(io::Error::other("不支持的授权操作"));
            }
            verify(db, &username, password.clone(), hash).await?;
            let host_ticket = if std::env::var_os("HOST_AGENT_SOCKET").is_some() {
                let request =
                    json!({"action":"authorize","password":password,"operation":operation});
                Some(
                    tokio::task::spawn_blocking(move || super::host_agent::request(&request))
                        .await
                        .map_err(io::Error::other)??,
                )
            } else {
                None
            };
            let token = super::random_id();
            sqlx::query("INSERT INTO desktop_approvals VALUES(?,?,?,unixepoch()+60,NULL)")
                .bind(digest(&token))
                .bind(digest(&session))
                .bind(operation.to_string())
                .execute(db)
                .await
                .map_err(io::Error::other)?;
            if let Some(ticket) = host_ticket {
                sqlx::query("INSERT INTO desktop_host_tickets VALUES(?,?)")
                    .bind(digest(&token))
                    .bind(ticket["ticket"].as_str().ok_or_else(denied)?)
                    .execute(db)
                    .await
                    .map_err(io::Error::other)?;
            }
            // A logout during password verification must invalidate the result.
            identity(db, &session).await?;
            Ok(json!({"approval":token,"expires_in":60,"operation":operation}))
        }
        Request::Consume {
            session,
            approval,
            operation,
        } => {
            let (user_id, _, role, _) = identity(db, &session).await?;
            if role != "admin" {
                return Err(denied());
            }
            let operation = operation.to_string();
            let execution = super::random_id();
            let mut transaction = db.begin().await.map_err(io::Error::other)?;
            let row = sqlx::query_scalar::<_, String>(
                "UPDATE desktop_approvals SET execution_id=? WHERE token_hash=? AND session_hash=? AND operation=? AND expires>unixepoch() AND execution_id IS NULL
                 AND EXISTS(SELECT 1 FROM desktop_sessions WHERE token_hash=? AND expires>unixepoch())
                 RETURNING execution_id",
            ).bind(&execution).bind(digest(&approval)).bind(digest(&session)).bind(&operation).bind(digest(&session))
                .fetch_optional(&mut *transaction).await.map_err(io::Error::other)?;
            if row.is_none() {
                return Err(denied());
            }
            sqlx::query("INSERT INTO desktop_approval_audit VALUES(?,?,?,unixepoch(),'approved')")
                .bind(&execution)
                .bind(user_id)
                .bind(digest(&operation))
                .execute(&mut *transaction)
                .await
                .map_err(io::Error::other)?;
            let ticket = sqlx::query_scalar::<_, String>(
                "SELECT ticket FROM desktop_host_tickets WHERE approval_hash=?",
            )
            .bind(digest(&approval))
            .fetch_optional(&mut *transaction)
            .await
            .map_err(io::Error::other)?;
            transaction.commit().await.map_err(io::Error::other)?;
            if let Some(ticket) = ticket {
                sqlx::query(
                    "UPDATE desktop_approval_audit SET status='executing' WHERE execution_id=?",
                )
                .bind(&execution)
                .execute(db)
                .await
                .map_err(io::Error::other)?;
                let operation: Value = serde_json::from_str(&operation)?;
                let request = json!({"action":"execute","ticket":ticket,"operation":operation});
                let result =
                    tokio::task::spawn_blocking(move || super::host_agent::request(&request))
                        .await
                        .map_err(io::Error::other)?;
                let status = match &result {
                    Ok(_) => "completed",
                    Err(error) if error.kind() == io::ErrorKind::Other => "failed",
                    Err(_) => "unknown",
                };
                sqlx::query("UPDATE desktop_approval_audit SET status=? WHERE execution_id=?")
                    .bind(status)
                    .bind(&execution)
                    .execute(db)
                    .await
                    .map_err(io::Error::other)?;
                return result.map(|result| json!({"execution_id":execution,"status":status,"executed":true,"result":result}));
            }
            Ok(json!({"execution_id":execution,"status":"approved","executed":false}))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use argon2::{PasswordHasher, password_hash::SaltString};

    #[tokio::test]
    async fn approvals_reject_tampering_replay_and_revoked_sessions() {
        let db = SqlitePool::connect("sqlite::memory:").await.unwrap();
        sqlx::query(
            "CREATE TABLE users(id INTEGER PRIMARY KEY,username TEXT,role TEXT,password_hash TEXT)",
        )
        .execute(&db)
        .await
        .unwrap();
        initialize(&db).await.unwrap();
        let hash = Argon2::default()
            .hash_password(
                b"test-password",
                &SaltString::encode_b64(b"0123456789abcdef").unwrap(),
            )
            .unwrap()
            .to_string();
        sqlx::query("INSERT INTO users VALUES(1,'admin','admin',?)")
            .bind(hash)
            .execute(&db)
            .await
            .unwrap();
        let login = handle(
            &db,
            Request::Login {
                username: "admin".into(),
                password: "test-password".into(),
            },
        )
        .await
        .unwrap();
        let session = login["session"].as_str().unwrap().to_owned();
        let operation = json!({"action":"docker_restart","id":"test-container"});
        let approved = handle(
            &db,
            Request::Approve {
                session: session.clone(),
                password: "test-password".into(),
                operation: operation.clone(),
            },
        )
        .await
        .unwrap();
        let token = approved["approval"].as_str().unwrap().to_owned();
        assert!(
            handle(
                &db,
                Request::Consume {
                    session: session.clone(),
                    approval: token.clone(),
                    operation: json!({"action":"docker_remove","id":"test-container"})
                }
            )
            .await
            .is_err()
        );
        let result = handle(
            &db,
            Request::Consume {
                session: session.clone(),
                approval: token.clone(),
                operation: operation.clone(),
            },
        )
        .await
        .unwrap();
        assert_eq!(result["executed"], false);
        assert!(
            handle(
                &db,
                Request::Consume {
                    session: session.clone(),
                    approval: token,
                    operation: operation.clone()
                }
            )
            .await
            .is_err()
        );
        let approved = handle(
            &db,
            Request::Approve {
                session: session.clone(),
                password: "test-password".into(),
                operation: operation.clone(),
            },
        )
        .await
        .unwrap();
        handle(
            &db,
            Request::Logout {
                session: session.clone(),
            },
        )
        .await
        .unwrap();
        assert!(
            handle(
                &db,
                Request::Consume {
                    session,
                    approval: approved["approval"].as_str().unwrap().into(),
                    operation
                }
            )
            .await
            .is_err()
        );
    }

    #[tokio::test]
    async fn expired_and_concurrent_approvals_are_rejected() {
        let db = sqlx::sqlite::SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        sqlx::query(
            "CREATE TABLE users(id INTEGER PRIMARY KEY,username TEXT,role TEXT,password_hash TEXT)",
        )
        .execute(&db)
        .await
        .unwrap();
        initialize(&db).await.unwrap();
        sqlx::query("INSERT INTO users VALUES(1,'admin','admin','')")
            .execute(&db)
            .await
            .unwrap();
        sqlx::query("INSERT INTO desktop_sessions VALUES(?,1,unixepoch()+3600)")
            .bind(digest("session"))
            .execute(&db)
            .await
            .unwrap();
        let operation = json!({"action":"docker_restart","id":"test"});
        sqlx::query("INSERT INTO desktop_approvals VALUES(?,?,?,unixepoch()-1,NULL)")
            .bind(digest("approval"))
            .bind(digest("session"))
            .bind(operation.to_string())
            .execute(&db)
            .await
            .unwrap();
        let request = || Request::Consume {
            session: "session".into(),
            approval: "approval".into(),
            operation: operation.clone(),
        };
        assert!(handle(&db, request()).await.is_err());
        sqlx::query("UPDATE desktop_approvals SET expires=unixepoch()+60")
            .execute(&db)
            .await
            .unwrap();
        let (first, second) = tokio::join!(handle(&db, request()), handle(&db, request()));
        assert_eq!(usize::from(first.is_ok()) + usize::from(second.is_ok()), 1);
        let count: i64 = sqlx::query_scalar("SELECT count(*) FROM desktop_approval_audit")
            .fetch_one(&db)
            .await
            .unwrap();
        assert_eq!(count, 1);
        sqlx::query("UPDATE users SET role='user'")
            .execute(&db)
            .await
            .unwrap();
        assert!(
            handle(
                &db,
                Request::Approve {
                    session: "session".into(),
                    password: "anything".into(),
                    operation: operation.clone(),
                }
            )
            .await
            .is_err()
        );
        sqlx::query("UPDATE desktop_sessions SET expires=unixepoch()-1")
            .execute(&db)
            .await
            .unwrap();
        assert!(
            handle(
                &db,
                Request::Session {
                    session: "session".into()
                }
            )
            .await
            .is_err()
        );
    }

    #[tokio::test]
    async fn unknown_accounts_share_the_password_attempt_limit() {
        let db = SqlitePool::connect("sqlite::memory:").await.unwrap();
        sqlx::query(
            "CREATE TABLE users(id INTEGER PRIMARY KEY,username TEXT,role TEXT,password_hash TEXT)",
        )
        .execute(&db)
        .await
        .unwrap();
        initialize(&db).await.unwrap();
        for _ in 0..5 {
            assert!(
                handle(
                    &db,
                    Request::Login {
                        username: "missing".into(),
                        password: "incorrect".into(),
                    }
                )
                .await
                .is_err()
            );
        }
        let error = handle(
            &db,
            Request::Login {
                username: "missing".into(),
                password: "incorrect".into(),
            },
        )
        .await
        .unwrap_err();
        assert!(error.to_string().contains("五分钟"));
    }
}
