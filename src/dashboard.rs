use super::{MAX_TOTAL, validate_path};
use cap_std::fs::{Dir, OpenOptions};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    fs, io,
    path::Path,
    process::{Command, Stdio},
};

fn output(command: &mut Command) -> io::Result<String> {
    let out = command.output()?;
    if !out.status.success() {
        return Err(io::Error::other(
            String::from_utf8_lossy(&out.stderr).trim().to_owned(),
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

pub fn status() -> io::Result<Value> {
    let read = |path| fs::read_to_string(path).map(|v| v.trim().to_owned());
    let mem = read("/proc/meminfo")?;
    let bytes = |key: &str| {
        mem.lines()
            .find_map(|l| l.strip_prefix(key))
            .and_then(|v| v.split_whitespace().next()?.parse::<u64>().ok())
            .map(|kb| kb * 1024)
    };
    let disk = output(Command::new("df").args(["-Pk", "/"]))?;
    let disk_fields: Vec<_> = disk
        .lines()
        .last()
        .unwrap_or("")
        .split_whitespace()
        .collect();
    let disk_bytes = |i: usize| disk_fields.get(i)?.parse::<u64>().ok()?.checked_mul(1024);
    Ok(
        json!({"serverVersion":env!("CARGO_PKG_VERSION"), "host":read("/proc/sys/kernel/hostname")?, "kernel":read("/proc/sys/kernel/osrelease")?,
        "uptime":read("/proc/uptime")?.split_whitespace().next().unwrap_or("0"),
        "load":read("/proc/loadavg")?.split_whitespace().take(3).collect::<Vec<_>>(),
        "memory":bytes("MemTotal:"),"available":bytes("MemAvailable:"),
        "disk":disk_bytes(1),"diskUsed":disk_bytes(2)}),
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Action {
    Containers,
    Images,
    Start,
    Stop,
    Restart,
    Remove,
    RemoveImage,
    Load,
    Save,
}

pub fn docker(root: &Dir, action: &Action, id: &str, path: &str) -> io::Result<Value> {
    use Action::*;
    let mut command = Command::new("docker");
    if matches!(action, Containers | Images) {
        let args = if matches!(action, Containers) {
            ["container", "ls", "-a"]
        } else {
            ["image", "ls", "-a"]
        };
        let lines = output(
            command
                .args(args)
                .args(["--no-trunc", "--format", "{{json .}}"]),
        )?;
        let rows = lines
            .lines()
            .map(serde_json::from_str)
            .collect::<Result<Vec<Value>, _>>()?;
        return Ok(Value::Array(rows));
    }
    if !matches!(action, Load) {
        let hex = id.strip_prefix("sha256:").unwrap_or(id);
        if hex.len() != 64 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(io::Error::other("无效的 Docker ID"));
        }
    }
    if matches!(action, Load | Save) {
        let file = Path::new(path.trim_start_matches('/'));
        validate_path(file)?;
        if matches!(action, Load) {
            let meta = root.symlink_metadata(file)?;
            if !meta.is_file() || meta.len() > MAX_TOTAL {
                return Err(io::Error::other("请选择 10 GiB 以内的普通文件"));
            }
            command
                .args(["image", "load"])
                .stdin(Stdio::from(root.open(file)?.into_std()));
        } else {
            let writer = root.open_with(file, OpenOptions::new().write(true).create_new(true))?;
            command
                .args(["image", "save", id])
                .stdout(Stdio::from(writer.into_std()))
                .stderr(Stdio::piped());
            let result = command.spawn().and_then(|p| p.wait_with_output());
            match result {
                Ok(out) if out.status.success() => return Ok(json!(true)),
                other => {
                    let _ = root.remove_file(file);
                    return Err(match other {
                        Ok(out) => {
                            io::Error::other(String::from_utf8_lossy(&out.stderr).into_owned())
                        }
                        Err(e) => e,
                    });
                }
            }
        }
    } else {
        let args = match action {
            Start => ["container", "start"],
            Stop => ["container", "stop"],
            Restart => ["container", "restart"],
            Remove => ["container", "rm"],
            RemoveImage => ["image", "rm"],
            _ => unreachable!(),
        };
        command.args(args).arg(id);
    }
    Ok(json!(output(&mut command)?.trim()))
}
