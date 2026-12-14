#!/usr/bin/env python3
"""Host management endpoint restricted to a configured Unix peer UID."""
import argparse
import base64
import hashlib
import hmac
import secrets
import time
import threading
import json
import os
import pathlib
import socket
import socketserver
import struct
import re
import itertools
from stat import filemode, S_ISREG
import subprocess

APPROVALS = {}
READ_SESSIONS = {}
UPLOADS = {}
ATTEMPTS = []
LOCK = threading.Lock()

UNITS = ("ssh.socket", "sshd.socket", "ssh.service", "sshd.service")


def run(args):
    result = subprocess.run(args, capture_output=True, text=True, timeout=35,
                            env={"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C"})
    if result.returncode:
        raise ValueError(result.stderr.strip() or result.stdout.strip() or "Command failed")
    return result.stdout


def nginx_file(root, name):
    if not isinstance(name, str) or not name.endswith(".conf") or pathlib.Path(name).name != name:
        raise ValueError("Invalid configuration name")
    path = root / name
    if path.is_symlink():
        raise ValueError("Symbolic links are not managed")
    return path



def nginx_targets():
    targets = [{"id":"host","label":"宿主机 Nginx"}]
    for line in run(["docker","container","ls","--no-trunc","--format","{{json .}}"]).splitlines():
        item=json.loads(line)
        if "nginx" in (item.get("Image","")+" "+item.get("Names","")).lower():
            targets.append({"id":item["ID"],"label":"容器 "+item["Names"]})
    return targets


def check_nginx(operation):
    target=operation["target"]
    prefix=["nginx"] if target=="host" else ["docker","exec",target,"nginx"]
    message=run(prefix+["-t"])
    if operation.get("reload"):
        if target=="host":
            message+=run(["systemctl","reload","nginx"])
        else:
            message+=run(prefix+["-s","reload"])
    return {"message":message or "nginx configuration test successful"}

def nginx_inventory(config):
    found = {}
    roots = [pathlib.Path("/etc/nginx"), pathlib.Path(config["nginx_directory"])]
    for root in roots:
        if not root.is_dir():
            continue
        for path in root.rglob("*"):
            if path.is_file() and (".conf" in path.name or path.suffix == ".template" or path.name == "mime.types"
                                   or "sites-enabled" in path.parts or "sites-available" in path.parts):
                found[str(path)] = {"path":str(path),"name":path.name,"directory":str(path.parent),"source":"host"}
    containers = [
        json.loads(line) for line in run(["docker","container","ls","--no-trunc","--format","{{json .}}"]).splitlines()
    ]
    for container in containers:
        if "nginx" not in (container.get("Image","")+" "+container.get("Names","")).lower():
            continue
        identifier = container["ID"]
        try:
            details = json.loads(run(["docker", "inspect", identifier]))[0]
            for mount in details.get("Mounts", []):
                if not mount["Destination"].startswith("/etc/nginx"):
                    continue
                source = pathlib.Path(mount["Source"])
                candidates = source.rglob("*") if source.is_dir() else [source]
                for path in candidates:
                    if path.is_file() and (".conf" in path.name or path.suffix == ".template"):
                        found[str(path)] = {
                            "path":str(path), "name":path.name,
                            "directory":container["Names"]+" [host]:"+str(path.parent),
                            "source":"host",
                        }
        except Exception:
            pass
        try:
            output = run(["docker","exec",identifier,"nginx","-T"])
        except Exception:
            continue
        for location in re.findall(r"^# configuration file (.+):$", output, re.M):
            if not location.startswith("/"):
                continue
            key = "docker:"+identifier+":"+location
            found[key]={"path":key,"name":pathlib.PurePosixPath(location).name,
                        "directory":container["Names"]+":"+str(pathlib.PurePosixPath(location).parent),
                        "source":"docker"}
    return list(found.values())

def operate(request, config):
    action = request.get("action")
    if action == "authorize":
        now = time.monotonic()
        ATTEMPTS[:] = [attempt for attempt in ATTEMPTS if now - attempt < 300]
        if len(ATTEMPTS) >= 5:
            raise ValueError("Too many authentication attempts")
        password = request.get("password", "")
        if not isinstance(password, str) or len(password) > 256:
            raise ValueError("Authentication failed")
        secret = config.get("admin_password", {})
        actual = hashlib.scrypt(password.encode(), salt=bytes.fromhex(secret.get("salt", "")),
                                n=16384, r=8, p=1).hex()
        if not secret or not hmac.compare_digest(actual, secret["hash"]):
            ATTEMPTS.append(now)
            raise ValueError("Authentication failed")
        ATTEMPTS.clear()
        operation = request["operation"]
        validate_write(operation, config)
        ticket = secrets.token_hex(32)
        with LOCK:
            now = time.monotonic()
            for expired in [key for key, value in APPROVALS.items() if value[0] <= now]:
                del APPROVALS[expired]
            if len(APPROVALS) >= 256:
                raise ValueError("Too many pending approvals")
            APPROVALS[ticket] = (now + 60, operation)
        return {"ticket": ticket}
    if action == "session_close":
        READ_SESSIONS.pop(request.get("token", ""), None)
        return True
    if action == "session_read":
        expires = READ_SESSIONS.get(request.get("token", ""), 0)
        if expires <= time.monotonic():
            raise ValueError("Administrator browsing session expired; sign in again")
        operation = request["operation"]
        if operation.get("action") == "upload_chunk":
            with LOCK:
                upload = UPLOADS.get(operation.get("upload"))
                if not upload or upload["expires"] < time.monotonic():
                    raise ValueError("Upload expired; authorize again")
                data = base64.b64decode(operation.get("data", ""), validate=True)
                if len(data) > 512 * 1024 or operation.get("offset") != upload["offset"]:
                    raise ValueError("Invalid upload chunk or offset")
                if upload["offset"] + len(data) > upload["total"]:
                    raise ValueError("Upload exceeds approved size")
                with upload["temporary"].open("ab") as stream:
                    stream.write(data)
                upload["hash"].update(data)
                upload["offset"] += len(data)
                upload["expires"] = time.monotonic() + 3600
                if upload["offset"] == upload["total"]:
                    if upload["hash"].hexdigest() != upload["sha256"]:
                        upload["temporary"].unlink(missing_ok=True)
                        del UPLOADS[operation["upload"]]
                        raise ValueError("Upload checksum mismatch")
                    validate_write({"action":"file_read","path":str(upload["path"])}, config)
                    if upload["path"].exists():
                        raise ValueError("Destination already exists")
                    with upload["temporary"].open("r+b") as stream:
                        os.fsync(stream.fileno())
                    os.link(upload["temporary"], upload["path"])
                    upload["temporary"].unlink()
                    del UPLOADS[operation["upload"]]
                return {"offset": upload["offset"]}
        if operation.get("action") in ("nginx_inventory", "nginx_read_path", "nginx_targets"):
            return operate(operation, config)
        if operation.get("action") == "file_page":
            path = pathlib.Path(operation["path"])
            validate_write({"action":"file_list","path":str(path)}, config)
            children = sorted(path.iterdir(), key=lambda item:item.name)
            after = operation.get("after")
            children = [child for child in children if (not after or child.name > after) and
                        (not operation.get("hide_hidden") or not child.name.startswith("."))]
            page = children[:1000]
            entries = []
            for child in page:
                try:
                    stat = child.stat()
                    entries.append({"name":child.name, "kind":"dir" if child.is_dir() else "file",
                                    "bytes":stat.st_size if child.is_file() else None,
                                    "modified":int(stat.st_mtime),
                                    "permissions":filemode(stat.st_mode)[1:]})
                except OSError:
                    continue
            return {"entries":entries,"next":page[-1].name if len(children)>1000 else None,
                    "home_label":"/","workspace":""}
        if operation.get("action") == "file_range":
            path=pathlib.Path(operation["path"])
            validate_write({"action":"file_read","path":str(path)}, config)
            offset=operation.get("offset",0)
            if not isinstance(offset,int) or offset<0:
                raise ValueError("Invalid file offset")
            descriptor=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
            with os.fdopen(descriptor,"rb") as stream:
                metadata=os.fstat(stream.fileno())
                if not S_ISREG(metadata.st_mode):
                    raise ValueError("Not a regular file")
                version=f"{metadata.st_ino}:{metadata.st_mtime_ns}:{metadata.st_size}"
                if operation.get("version") not in (None,version):
                    raise ValueError("File changed during download; reopen the file")
                if offset>metadata.st_size:
                    raise ValueError("Invalid file offset")
                stream.seek(offset)
                content=b"" if operation.get("probe") else stream.read(512*1024)
                after=os.fstat(stream.fileno())
                if (after.st_size,after.st_mtime_ns)!=(metadata.st_size,metadata.st_mtime_ns):
                    raise ValueError("File changed during download; reopen the file")
            return {"data":base64.b64encode(content).decode(),"total":metadata.st_size,"version":version}
        if operation.get("action") == "file_bytes":
            path = pathlib.Path(operation["path"])
            validate_write({"action":"file_read","path":str(path)}, config)
            if path.stat().st_size>1024*1024:
                raise ValueError("Use the privileged file editor for large files")
            return {"data":base64.b64encode(path.read_bytes()).decode()}
        raise ValueError("Read-only session does not allow this operation")
    if action == "execute":
        with LOCK:
            approval = APPROVALS.pop(request.get("ticket", ""), None)
        if not approval or approval[0] <= time.monotonic() or approval[1] != request.get("operation"):
            raise ValueError("Approval expired or invalid")
        try:
            result = execute_write(approval[1], config)
        except Exception:
            print(json.dumps({"event":"execution","action":approval[1].get("action"),"status":"failed"}), flush=True)
            raise
        print(json.dumps({"event":"execution","action":approval[1].get("action"),"status":"completed"}), flush=True)
        return result
    root = pathlib.Path(config["nginx_directory"])
    if action == "nginx_targets":
        return nginx_targets()
    if action == "nginx_inventory":
        return nginx_inventory(config)
    if action == "nginx_read_path":
        path = request.get("path")
        entries = {entry["path"]:entry for entry in nginx_inventory(config)}
        if path not in entries:
            raise ValueError("Configuration is outside discovered Nginx sources")
        if path.startswith("docker:"):
            _, identifier, location = path.split(":",2)
            content = run(["docker","exec",identifier,"cat",location])
        else:
            target=pathlib.Path(path)
            if target.stat().st_size>1024*1024:
                raise ValueError("Configuration too large")
            content=target.read_bytes().decode()
        return {"text":content,"version":hashlib.sha256(content.encode()).hexdigest(),
                "write_path":None if path.startswith("docker:") else str(pathlib.Path(path).resolve())}
    if action == "status":
        units = {}
        for unit in UNITS:
            result = subprocess.run(["systemctl", "show", unit, "-p", "Id", "-p", "LoadState",
                                     "-p", "ActiveState", "-p", "UnitFileState"],
                                    capture_output=True, text=True, timeout=5)
            units[unit] = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
        return {"ssh": units, "listeners": run(["ss", "-lntup"]), "scope": "host"}
    if action in ("docker_containers", "docker_images"):
        args = ["docker", "container" if action.endswith("containers") else "image",
                "ls", "-a", "--no-trunc", "--format", "{{json .}}"]
        return [json.loads(line) for line in run(args).splitlines()]
    if action == "nginx_list":
        return sorted(p.name for p in root.glob("*.conf") if p.is_file() and not p.is_symlink())
    if action == "nginx_read":
        path = nginx_file(root, request.get("name"))
        if path.stat().st_size > 1024 * 1024:
            raise ValueError("Configuration too large")
        content = path.read_bytes().decode()
        return {"text": content, "version": hashlib.sha256(content.encode()).hexdigest()}
    raise ValueError("Operation is not enabled")


def validate_write(operation, config):
    action = operation.get("action")
    if action == "nginx_check":
        if not config.get("full_host_management", False):
            raise ValueError("Nginx target administration is disabled")
        if operation.get("target") not in {item["id"] for item in nginx_targets()}:
            raise ValueError("Nginx target is no longer available")
        if not isinstance(operation.get("reload"), bool):
            raise ValueError("Invalid reload option")
        return
    if action in ("docker_start", "docker_stop", "docker_restart", "docker_remove", "docker_remove_image"):
        target = operation.get("id")
        if not isinstance(target, str) or (config.get("full_host_management", False) and not re.fullmatch(r"(?:sha256:)?[a-fA-F0-9]{64}", target)):
            raise ValueError("Invalid container ID")
        if not config.get("full_host_management", False) and target not in config.get("managed_containers", []):
            raise ValueError("Container is outside the managed scope")
        return
    if action in ("ssh_start", "ssh_stop"):
        if operation.get("unit") not in UNITS:
            raise ValueError("Invalid SSH unit")
        if action == "ssh_stop" and not config.get("allow_ssh_stop", False):
            raise ValueError("Stopping SSH requires host configuration")
        return
    if action == "host_read_session":
        if not config.get("full_host_management", False):
            raise ValueError("Full host management is disabled")
        return
    if action == "file_list":
        if not config.get("full_host_management", False):
            raise ValueError("Full host management is disabled")
        path = pathlib.Path(operation.get("path", ""))
        if not path.is_absolute() or any(parent.is_symlink() for parent in [path, *path.parents]):
            raise ValueError("Invalid directory")
        if any(path == pathlib.Path(prefix) or pathlib.Path(prefix) in path.parents for prefix in ("/proc", "/sys", "/dev", "/run")):
            raise ValueError("Runtime directories are excluded")
        return
    if action in ("file_save", "file_read"):
        target = operation.get("path")
        if not config.get("full_host_management", False) and target not in config.get("managed_files", []):
            raise ValueError("File is outside the managed scope")
        path = pathlib.Path(target)
        if not path.is_absolute() or any(parent.is_symlink() for parent in [path, *path.parents]):
            raise ValueError("Symbolic links are not managed")
        if any(path == pathlib.Path(prefix) or pathlib.Path(prefix) in path.parents for prefix in ("/proc", "/sys", "/dev", "/run")):
            raise ValueError("Runtime and device files are not editable")
        if not config.get("full_host_management", False) and (path.parent.stat().st_uid != 0 or path.parent.stat().st_mode & 0o022):
            raise ValueError("Managed parent must be controlled by root")
        if action == "file_save":
            if operation.get("upload") is True:
                total = operation.get("total")
                if not isinstance(total, int) or total < 0 or total > 1024**4 or not re.fullmatch(r"[0-9a-f]{64}", operation.get("sha256", "")):
                    raise ValueError("Invalid upload metadata")
                return
            content = base64.b64decode(operation["data"], validate=True) if "data" in operation else operation["text"].encode()
            if len(content) > 1024 * 1024:
                raise ValueError("File too large")
        return
    if action == "nginx_save_reload":
        directory = pathlib.Path(config["nginx_directory"])
        if not config.get("full_host_management", False) and (directory.stat().st_uid != 0 or directory.stat().st_mode & 0o022):
            raise ValueError("Managed configuration directory must be controlled by root")
        if not config.get("full_host_management", False) and operation.get("name") not in config.get("managed_nginx_files", []):
            raise ValueError("Configuration is outside the managed scope")
        nginx_file(pathlib.Path(config["nginx_directory"]), operation["name"])
        content = operation.get("text", "")
        if not isinstance(content, str) or len(content.encode()) > 1024 * 1024:
            raise ValueError("Configuration too large")
        return
    raise ValueError("Unsupported privileged operation")


def execute_write(operation, config):
    validate_write(operation, config)
    action = operation["action"]
    if action == "file_save" and operation.get("upload") is True:
        path = pathlib.Path(operation["path"])
        if path.exists():
            raise ValueError("Destination already exists")
        token = secrets.token_hex(32)
        temporary = path.parent / (".xingxun-upload-" + secrets.token_hex(16))
        descriptor = os.open(temporary, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        os.close(descriptor)
        with LOCK:
            for key, old in list(UPLOADS.items()):
                if old["expires"] < time.monotonic():
                    old["temporary"].unlink(missing_ok=True)
                    del UPLOADS[key]
            UPLOADS[token] = {"path":path, "temporary":temporary, "total":operation["total"],
                "offset":0, "hash":hashlib.sha256(), "sha256":operation["sha256"], "expires":time.monotonic()+3600}
        return {"upload":token}
    if action == "nginx_check":
        return check_nginx(operation)
    if action == "host_read_session":
        now = time.monotonic()
        for key in [key for key, expiry in READ_SESSIONS.items() if expiry<=now]:
            del READ_SESSIONS[key]
        if len(READ_SESSIONS)>=256:
            raise ValueError("Too many browsing sessions")
        token=secrets.token_hex(32)
        READ_SESSIONS[token]=now+3600
        return {"token":token}
    if action == "file_list":
        path = pathlib.Path(operation["path"])
        children = list(itertools.islice(path.iterdir(), 1001))
        return {"entries": [
            {"name":child.name, "path":str(child), "directory":child.is_dir() and not child.is_symlink()}
            for child in sorted(children[:1000], key=lambda item:item.name)
        ], "truncated":len(children)>1000}
    if action == "file_read":
        content = pathlib.Path(operation["path"]).read_bytes()
        if len(content) > 1024 * 1024:
            raise ValueError("File too large")
        return {"text":content.decode(), "version":hashlib.sha256(content).hexdigest()}
    if action == "docker_remove_image":
        return {"message": run(["docker", "image", "rm", operation["id"]])}
    if action.startswith("docker_"):
        return {"message": run(["docker", action.removeprefix("docker_").replace("remove", "rm"),
                                operation["id"]])}
    if action.startswith("ssh_"):
        return {"message": run(["systemctl", action.removeprefix("ssh_"), operation["unit"]])}
    if action in ("file_save", "file_read"):
        path = pathlib.Path(operation["path"])
        root = path.parent
    else:
        root = pathlib.Path(config["nginx_directory"])
        path = nginx_file(root, operation["name"])
    original = path.read_bytes() if path.exists() else None
    mode = path.stat().st_mode & 0o777 if original is not None else 0o600
    version = hashlib.sha256(original or b"").hexdigest()
    if operation.get("version") != version:
        raise ValueError("Configuration changed; refresh and approve again")
    if path.exists() and path.stat().st_uid != 0:
        raise ValueError("Managed configuration must be owned by root")
    temporary = root / (".xingxun-" + secrets.token_hex(12))
    def replace(content):
        with temporary.open("xb") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, mode)
        os.replace(temporary, path)
        directory = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    try:
        replace(base64.b64decode(operation["data"], validate=True) if "data" in operation else operation["text"].encode())
        if action == "nginx_save_reload":
            run(config.get("nginx_check", ["nginx", "-t"]))
            run(config.get("nginx_reload", ["systemctl", "reload", "nginx"]))
    except Exception:
        if original is None:
            path.unlink(missing_ok=True)
        else:
            replace(original)
        raise
    finally:
        temporary.unlink(missing_ok=True)
    return {"message": "Saved and verified"}


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        _, uid, _ = struct.unpack("3i", self.request.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        if uid != self.server.config["uid"]:
            return
        self.request.settimeout(10)
        try:
            line = self.rfile.readline(1024 * 1024 + 1)
            if len(line) > 1024 * 1024 or not line.endswith(b"\n"):
                raise ValueError("Request too large")
            result = {"ok": operate(json.loads(line), self.server.config)}
        except Exception as error:
            result = {"error": str(error)}
        self.wfile.write(json.dumps(result).encode() + b"\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True)
    args = parser.parse_args()
    config = json.loads(pathlib.Path(args.config).read_text())
    path = pathlib.Path(config["socket"])
    path.parent.mkdir(mode=0o750, parents=True, exist_ok=True)
    if path.exists():
        path.unlink()
    with socketserver.UnixStreamServer(str(path), Handler) as server:
        server.config = config
        os.chown(path, 0, config["gid"])
        os.chmod(path, 0o660)
        server.serve_forever()


if __name__ == "__main__":
    main()
