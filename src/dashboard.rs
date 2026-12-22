use super::{MAX_TOTAL, validate_path};
use cap_std::fs::{Dir, OpenOptions};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    io,
    path::Path,
    process::{Command, Stdio},
};

pub(crate) fn output(command: &mut Command) -> io::Result<String> {
    let out = command.output()?;
    if !out.status.success() {
        return Err(io::Error::other(
            String::from_utf8_lossy(&out.stderr).trim().to_owned(),
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn disk_usage() -> io::Result<(Option<u64>, Option<u64>)> {
    let disk = output(Command::new("df").args(["-Pk", "/"]))?;
    let fields: Vec<_> = disk
        .lines()
        .last()
        .unwrap_or("")
        .split_whitespace()
        .collect();
    let bytes = |i: usize| fields.get(i)?.parse::<u64>().ok()?.checked_mul(1024);
    Ok((bytes(1), bytes(2)))
}

#[cfg(target_os = "macos")]
pub fn status() -> io::Result<Value> {
    let sysctl = |name: &str| output(Command::new("/usr/sbin/sysctl").args(["-n", name]));
    let boot = sysctl("kern.boottime")?;
    let started = boot
        .split_once('=')
        .and_then(|(_, rest)| rest.split(',').next()?.trim().parse::<u64>().ok())
        .ok_or_else(|| io::Error::other("invalid kern.boottime"))?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(io::Error::other)?
        .as_secs();
    let load = sysctl("vm.loadavg")?;
    let mem = sysctl("hw.memsize")?
        .trim()
        .parse::<u64>()
        .map_err(io::Error::other)?;
    let vm = output(&mut Command::new("/usr/bin/vm_stat"))?;
    let page_size = vm
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().find_map(|s| s.parse::<u64>().ok()));
    // Free and inactive pages approximate the Linux MemAvailable field.
    let pages = |key: &str| {
        vm.lines().find_map(|line| {
            line.strip_prefix(key)?
                .trim()
                .trim_end_matches('.')
                .parse::<u64>()
                .ok()
        })
    };
    let available = pages("Pages free:")
        .zip(pages("Pages inactive:"))
        .zip(page_size)
        .map(|((free, inactive), size)| (free + inactive) * size);
    let (disk, used) = disk_usage()?;
    Ok(json!({
        "platform":"macos", "serverVersion":env!("CARGO_PKG_VERSION"), "host":sysctl("kern.hostname")?.trim(),
        "kernel":sysctl("kern.osrelease")?.trim(), "uptime":now.saturating_sub(started).to_string(),
        "load":load.split_whitespace().filter(|s| s.parse::<f64>().is_ok()).take(3).collect::<Vec<_>>(),
        "memory":mem, "available":available, "disk":disk, "diskUsed":used
    }))
}

#[cfg(all(test, target_os = "macos"))]
#[test]
fn macos_login_status() {
    let status = status().unwrap();
    assert_eq!(status["platform"], "macos");
    assert!(!status["host"].as_str().unwrap().is_empty());
    assert_eq!(status["load"].as_array().unwrap().len(), 3);
    assert!(status["uptime"].as_str().unwrap().parse::<u64>().is_ok());
    assert!(status["memory"].as_u64().unwrap() >= status["available"].as_u64().unwrap());
    assert!(status["disk"].as_u64().unwrap() > 0);
}

#[cfg(not(target_os = "macos"))]
pub fn status() -> io::Result<Value> {
    let read = |path| std::fs::read_to_string(path).map(|v| v.trim().to_owned());
    let mem = read("/proc/meminfo")?;
    let bytes = |key: &str| {
        mem.lines()
            .find_map(|l| l.strip_prefix(key))
            .and_then(|v| v.split_whitespace().next()?.parse::<u64>().ok())
            .map(|kb| kb * 1024)
    };
    let (disk, used) = disk_usage()?;
    #[cfg(target_os = "linux")]
    let native_desktop = crate::linux_desktop::check_session().is_ok();
    #[cfg(not(target_os = "linux"))]
    let native_desktop = false;
    Ok(
        json!({"platform":std::env::consts::OS, "nativeDesktop":native_desktop,
        "serverVersion":env!("CARGO_PKG_VERSION"), "host":read("/proc/sys/kernel/hostname")?, "kernel":read("/proc/sys/kernel/osrelease")?,
        "uptime":read("/proc/uptime")?.split_whitespace().next().unwrap_or("0"),
        "load":read("/proc/loadavg")?.split_whitespace().take(3).collect::<Vec<_>>(),
        "memory":bytes("MemTotal:"),"available":bytes("MemAvailable:"),
        "disk":disk,"diskUsed":used}),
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

/// Container IDs, short IDs, names and image references are all accepted, but
/// never a value that Docker could mistake for a command-line option.
fn valid_reference(id: &str, image: bool) -> io::Result<()> {
    let value = id.strip_prefix("sha256:").unwrap_or(id);
    if value.is_empty() || value.len() > 256 || value.starts_with('-') {
        return Err(io::Error::other("无效的 Docker ID"));
    }
    let hexadecimal = value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit());
    let named = value.bytes().all(|b| {
        b.is_ascii_alphanumeric()
            || matches!(b, b'_' | b'.' | b'-')
            || (image && matches!(b, b'/' | b':' | b'@'))
    });
    if hexadecimal || named {
        Ok(())
    } else {
        Err(io::Error::other("无效的 Docker ID"))
    }
}

/// Start, stop, restart or remove one container. `force` is only meaningful
/// for removal of a running container.
pub fn container(action: &Action, id: &str, force: bool) -> io::Result<Value> {
    use Action::*;
    let image = matches!(action, RemoveImage);
    valid_reference(id, image)?;
    let mut command = Command::new("docker");
    match action {
        Start => command.args(["container", "start"]),
        Stop => command.args(["container", "stop"]),
        Restart => command.args(["container", "restart"]),
        Remove if force => command.args(["container", "rm", "-f"]),
        Remove => command.args(["container", "rm"]),
        RemoveImage => command.args(["image", "rm"]),
        _ => return Err(io::Error::other("不支持的容器操作")),
    };
    Ok(json!(output(command.arg(id))?.trim()))
}

/// Return the most recent log lines of a container.
pub fn logs(id: &str, tail: u64) -> io::Result<Value> {
    valid_reference(id, false)?;
    let tail = tail.clamp(1, 2000).to_string();
    let mut command = Command::new("docker");
    Ok(json!(
        output(command.args(["logs", "--tail", &tail]).arg(id))?.trim()
    ))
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
        valid_reference(id, matches!(action, Save | RemoveImage))?;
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
        return container(action, id, false);
    }
    Ok(json!(output(&mut command)?.trim()))
}
