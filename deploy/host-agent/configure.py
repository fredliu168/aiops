#!/usr/bin/env python3
"""Configure the host approval password and explicitly managed resources."""
import argparse
import getpass
import hashlib
import json
import os
import pathlib
import secrets

parser = argparse.ArgumentParser()
parser.add_argument("--config", default="/etc/xingxun-host-agent.json")
parser.add_argument("--container", action="append", default=[])
parser.add_argument("--nginx-file", action="append", default=[])
parser.add_argument("--file", action="append", default=[])
args = parser.parse_args()
if os.geteuid() != 0:
    raise SystemExit("Run as root")
password = getpass.getpass("Star巡 administrator approval password (at least 12 characters): ")
if len(password) < 12 or password != getpass.getpass("Repeat password: "):
    raise SystemExit("Passwords do not match or are too short")
path = pathlib.Path(args.config)
config = json.loads(path.read_text())
salt = secrets.token_bytes(16)
config["admin_password"] = {
    "salt": salt.hex(),
    "hash": hashlib.scrypt(password.encode(), salt=salt, n=16384, r=8, p=1).hex(),
}
config["managed_containers"] = args.container
config["managed_nginx_files"] = args.nginx_file
config["managed_files"] = args.file
temporary = path.with_suffix(".new")
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
with os.fdopen(fd, "w") as stream:
    json.dump(config, stream)
    stream.flush()
    os.fsync(stream.fileno())
os.replace(temporary, path)
print("Configuration saved. Restart xingxun-host-agent to apply.")
