"""Loopback SQLite transfer journal using the same PSK envelope as the Rust API."""
import base64
import json
import os
import secrets
import sqlite3
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

secret = bytes.fromhex(Path(os.environ["KEY_FILE"]).read_text().strip())
pending = {}
db = sqlite3.connect(os.environ["HISTORY_DB"])
db.execute("""CREATE TABLE IF NOT EXISTS transfers (
    rid TEXT PRIMARY KEY, direction TEXT, path TEXT, name TEXT, total INTEGER,
    offset INTEGER, state TEXT, id TEXT, updated INTEGER)""")
db.row_factory = sqlite3.Row


def cipher(challenge, direction):
    key = HKDF(algorithm=hashes.SHA256(), length=32, salt=challenge.encode(),
               info=b"api-ssh/v1/" + direction).derive(secret)
    return AESGCM(key)


def execute(op):
    if op["op"] == "list":
        return [dict(row) for row in db.execute("SELECT * FROM transfers ORDER BY updated DESC")]
    row = op["record"]
    limit = 2**63 - 1 if row["direction"] == "上传" else 10 * 1024**3
    if (op["op"] != "save" or row["direction"] not in ("上传", "下载")
            or not 0 <= row["offset"] <= row["total"] <= limit
            or row["state"] not in ("传输中", "已完成", "待续传")):
        raise ValueError("无效传输记录")
    db.execute("""INSERT INTO transfers VALUES(:rid,:direction,:path,:name,:total,:offset,:state,:id,:updated)
        ON CONFLICT(rid) DO UPDATE SET offset=excluded.offset,state=excluded.state,updated=excluded.updated""",
               {**row, "updated": time.time_ns() // 1000000})
    db.commit()
    return True


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path == "/v1/challenge":
            now = time.monotonic()
            for token in list(pending):
                if pending[token] < now:
                    del pending[token]
            if len(pending) >= 4096:
                return self.send_error(429)
            token = secrets.token_hex(32)
            pending[token] = now + 60
            return self.reply({"challenge": token})
        if self.path != "/v1/call":
            return self.send_error(404)
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= 65536:
                return self.send_error(413)
            msg = json.loads(self.rfile.read(length))
            token = msg["challenge"]
            if pending.pop(token, 0) < time.monotonic():
                return self.send_error(401)
            op = json.loads(cipher(token, b"request").decrypt(
                base64.b64decode(msg["iv"]), base64.b64decode(msg["data"]), None))
        except Exception:
            return self.send_error(401)
        try:
            result = {"ok": execute(op)}
        except (KeyError, TypeError, ValueError, sqlite3.Error):
            result = {"error": "读写传输记录失败"}
        iv = os.urandom(12)
        data = cipher(token, b"response").encrypt(iv, json.dumps(result).encode(), None)
        self.reply({"challenge": token, "iv": base64.b64encode(iv).decode(),
                    "data": base64.b64encode(data).decode()})

    def reply(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


HTTPServer(("127.0.0.1", 18012), Handler).serve_forever()
