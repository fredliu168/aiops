"""One JSON operation per SSH exec channel. Runs as the login user."""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys

ROOT = Path("/")
CHUNK = 4 * 1024 * 1024


def path(value):
    relative = Path(value)
    if relative.is_absolute() or ".." in relative.parts:
        raise ValueError("Invalid workspace path")
    return ROOT / relative


def status():
    disk = shutil.disk_usage(ROOT)
    info = dict(host=os.uname().nodename, kernel=os.uname().release,
                disk=disk.total, diskUsed=disk.used,
                load=[str(v) for v in os.getloadavg()])
    if Path("/proc/meminfo").exists():
        mem = {line.split(":")[0]: int(line.split()[1]) * 1024
               for line in Path("/proc/meminfo").read_text().splitlines()
               if line.startswith(("MemTotal:", "MemAvailable:"))}
        info.update(memory=mem.get("MemTotal"), available=mem.get("MemAvailable"),
                    uptime=Path("/proc/uptime").read_text().split()[0])
    return info


def listing(p, req):
    after = req.get("after") or ""
    names = sorted(n for n in os.listdir(p) if n > after and
                   not (req.get("hide_hidden") and n.startswith(".")))
    entries = []
    for name in names[:500]:
        try:
            s = (p / name).lstat()
        except FileNotFoundError:
            continue
        kind = "dir" if stat.S_ISDIR(s.st_mode) else (
            "file" if stat.S_ISREG(s.st_mode) else "other")
        entries.append(dict(name=name, kind=kind, bytes=s.st_size,
                            permissions=stat.filemode(s.st_mode), modified=int(s.st_mtime)))
    return dict(entries=entries, next=names[499] if len(names) > 500 else None,
                workspace="", home_label="/", home_preview=True)


# Non-interactive SSH commands often have a shorter PATH than login shells.
def executable(name):
    paths = [os.environ.get("PATH") or os.defpath, "/usr/local/bin", "/usr/local/sbin",
             "/usr/bin", "/usr/sbin", "/snap/bin", "/opt/homebrew/bin"]
    return shutil.which(name, path=os.pathsep.join(paths))


# Pair alternate configuration directories with their own nginx binary.
NGINX_LOCATIONS = (
    ("etc/nginx", None),
    ("usr/local/nginx/conf", "usr/local/nginx/sbin/nginx"),
    ("www/server/nginx/conf", "www/server/nginx/sbin/nginx"),
    ("usr/local/openresty/nginx/conf", "usr/local/openresty/nginx/sbin/nginx"),
    ("opt/homebrew/etc/nginx", "opt/homebrew/bin/nginx"),
    ("usr/local/etc/nginx", "usr/local/bin/nginx"),
)


def nginx_location():
    # Prefer a main configuration over an empty leftover package directory.
    fallback = None
    for directory, binary in NGINX_LOCATIONS:
        root = path(directory)
        try:
            if not stat.S_ISDIR(root.stat().st_mode):
                continue
            fallback = fallback or (directory, binary)
            if stat.S_ISREG((root / "nginx.conf").stat().st_mode):
                break
        except FileNotFoundError:
            continue
    else:
        if not fallback:
            return dict(issue="nginx_config" if executable("nginx") else "nginx_missing")
        directory, binary = fallback
        root = path(directory)
    if not os.access(root, os.R_OK | os.X_OK):
        return dict(issue="nginx_permission", detail=str(root))
    dirs = [directory]
    for sub in ("conf.d", "sites-available"):
        if (root / sub).is_dir():
            dirs.append(directory + "/" + sub)
    nginx = executable("nginx") if binary is None else shutil.which(str(path(binary)))
    return dict(dirs=dirs, executable=nginx, main=(root / "nginx.conf").is_file())


def command(args, *, listing=False):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=30 if listing else 600, stdin=subprocess.DEVNULL)
    text = result.stdout.decode(errors="replace")
    errors = result.stderr.decode(errors="replace")
    if result.returncode:
        raise RuntimeError(errors or text or "Command failed")
    return text if listing else text or errors


def docker(req):
    action = req["action"]
    cli = executable("docker")
    if action in ("containers", "images"):
        if not cli:
            return dict(issue="docker_missing")
        args = ["ps", "-a"] if action == "containers" else ["images"]
        try:
            rows = command([cli] + args + ["--format", "{{json .}}"], listing=True)
        except subprocess.TimeoutExpired:
            return dict(issue="docker_timeout")
        except (RuntimeError, PermissionError) as exc:
            detail = str(exc).strip()
            message = detail.lower()
            if "permission denied" in message:
                return dict(issue="docker_permission", detail=detail)
            if "cannot connect" in message or "failed to connect" in message:
                return dict(issue="docker_daemon", detail=detail)
            raise
        return [json.loads(row) for row in rows.splitlines() if row.strip()]
    if not cli:
        raise FileNotFoundError("Docker CLI not found")
    if action == "load":
        return command([cli, "load", "-i", str(path(req["path"]))])
    ident = req["id"]
    if not re.fullmatch(r"(?:sha256:)?[a-fA-F0-9]{12,64}", ident):
        raise ValueError("Invalid Docker ID")
    if action == "save":
        with path(req["path"]).open("xb") as output:
            subprocess.run([cli, "save", ident], stdout=output, check=True)
        return "OK"
    verb = {"start": "start", "stop": "stop", "restart": "restart",
            "remove": "rm", "remove_image": "rmi"}[action]
    return command([cli, verb, ident])


def encode(data):
    return base64.b64encode(data).decode("ascii")


def transfer(p, req):
    offset = req["offset"]
    if req["direction"] == "download":
        with p.open("rb") as f:
            s = os.fstat(f.fileno())
            f.seek(offset)
            return dict(total=s.st_size, version="%s-%s" % (s.st_ino, s.st_mtime_ns),
                        data="" if req["probe"] else encode(f.read(CHUNK)))
    # Stage privately beside the destination, then publish without overwriting.
    total = req["total"]
    tag = hashlib.sha256((p.name + req["id"]).encode()).hexdigest()
    stage = p.with_name(".xingxun-" + tag + ".part")
    if os.path.lexists(p):
        raise FileExistsError(str(p))
    fd = os.open(stage, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    with os.fdopen(fd, "r+b") as f:
        import fcntl
        fcntl.flock(fd, fcntl.LOCK_EX)
        s = os.fstat(fd)
        if not stat.S_ISREG(s.st_mode) or s.st_uid != os.geteuid() or s.st_nlink != 1:
            raise ValueError("Invalid partial upload")
        pos = f.seek(0, 2)
        if "data" in req:
            data = base64.b64decode(req["data"], validate=True)
            if pos != offset or pos + len(data) > total:
                raise ValueError("Upload offset mismatch")
            f.write(data)
            f.flush()
            pos = f.tell()
            # A probe only reports the offset. Even a zero-length file
            # is published by the final data request.
            if pos == total:
                os.link(stage, p)
                stage.unlink()
        return dict(offset=pos)


def handle(req):
    op = req["op"]
    if op == "serverstatus":
        return status()
    if op == "shell":
        r = subprocess.run(["/bin/sh", "-c", req["command"]], cwd=req.get("cwd"),
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           stdin=subprocess.DEVNULL, timeout=30)
        return dict(stdout=r.stdout.decode(errors="replace"),
                    stderr=r.stderr.decode(errors="replace"), code=r.returncode)
    if op == "nginxinfo":
        try:
            return nginx_location()
        except PermissionError as exc:
            return dict(issue="nginx_permission", detail=exc.filename)
    if op == "nginxcheck":
        root = req.get("root", "etc/nginx")
        if root == "etc/nginx":
            args = [executable("nginx") or "/usr/sbin/nginx"]
        else:
            info = nginx_location()
            if not info.get("executable") or info["dirs"][0] != root:
                raise RuntimeError("Nginx location changed or unavailable. Refresh and retry.")
            args = [info["executable"], "-c", str(path(root) / "nginx.conf")]
        msg = command(args + ["-t"])
        if req.get("reload"):
            msg += command(args + ["-s", "reload"])
        return dict(message=msg)
    if op == "docker":
        return docker(req)
    p = path(req["path"])
    if op in ("home", "page"):
        return listing(p, req)
    if p == ROOT:
        raise ValueError("Invalid file path")
    if op == "mkdir":
        p.mkdir()
    elif op == "delete":
        if req.get("recursive"):
            shutil.rmtree(p)
        else:
            p.unlink()
    elif op in ("move", "rename"):
        dest = path(req["target"]) / p.name if op == "move" else p.with_name(req["name"])
        if os.path.lexists(dest):
            raise FileExistsError(str(dest))
        p.rename(dest)
    elif op == "range":
        return transfer(p, dict(req, direction="download", probe=False))
    elif op == "chunk":
        return transfer(p, req)
    elif op == "upload":
        with p.open("xb") as f:
            f.write(base64.b64decode(req["data"], validate=True))
    elif op in ("read", "edit", "save"):
        if not p.is_file() or p.is_symlink() or p.stat().st_size > 64 * 1024 * 1024:
            raise ValueError("Expected a regular file up to 64 MiB")
        with p.open("rb" if op == "read" else "r+b") as f:
            limit = req.get("max_bytes")
            old = f.read() if limit is None else f.read(limit + 1)
            if limit is not None and len(old) > limit:
                raise ValueError("File too large")
            if op == "read":
                return dict(data=encode(old))
            if hashlib.sha256(old).hexdigest() != req["original"]:
                raise ValueError("文件已被修改，请重新打开")
            data = req["text"].encode() if op == "edit" else base64.b64decode(req["data"])
            if not req.get("append"):
                f.seek(0)
            f.write(data)
            f.truncate()
    else:
        raise ValueError("Unsupported SSH operation: " + op)
    return {}


if __name__ == "__main__":
    try:
        print(json.dumps(handle(json.loads(sys.stdin.buffer.readline().decode("utf8")))))
    except Exception as exc:
        sys.exit(str(exc))
