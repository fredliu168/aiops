//! Bounded JSON requests to the local host management service.
use serde_json::Value;
use std::{
    io::{self, BufRead, BufReader, Read, Write},
    os::unix::net::UnixStream,
    time::Duration,
};

pub fn request(operation: &Value) -> io::Result<Value> {
    let path = std::env::var("HOST_AGENT_SOCKET")
        .map_err(|_| io::Error::other("宿主机管理服务尚未配置"))?;
    let mut socket = UnixStream::connect(path)?;
    socket.set_read_timeout(Some(Duration::from_secs(45)))?;
    socket.set_write_timeout(Some(Duration::from_secs(10)))?;
    socket.write_all(operation.to_string().as_bytes())?;
    socket.write_all(b"\n")?;
    let mut reader = BufReader::new(socket).take(8 * 1024 * 1024);
    let mut line = String::new();
    reader.read_line(&mut line)?;
    let reply: Value = serde_json::from_str(&line)?;
    if let Some(error) = reply.get("error").and_then(Value::as_str) {
        return Err(io::Error::other(error.to_owned()));
    }
    reply
        .get("ok")
        .cloned()
        .ok_or_else(|| io::Error::other("宿主机响应无效"))
}
