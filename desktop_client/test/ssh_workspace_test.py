import base64
import hashlib
import importlib.util
import os
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import call, patch

spec = importlib.util.spec_from_file_location(
    "workspace", Path(__file__).resolve().parents[1] / "assets/ssh/workspace.py")
ws = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ws)


class WorkspaceTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = patch.object(ws, "ROOT", Path(folder.name))
        root.start()
        self.addCleanup(root.stop)

    def test_edit_conflict_and_paths(self):
        name = "含 空格 ' $(echo hello).conf"
        ws.handle(dict(op="upload", path=name, data=ws.encode(b"old")))
        page = ws.handle(dict(op="home", path="."))
        self.assertEqual(page["entries"][0]["name"], name)
        change = dict(op="edit", path=name, text="new",
                      original=hashlib.sha256(b"old").hexdigest())
        ws.handle(change)
        with self.assertRaises(ValueError):
            ws.handle(dict(change, text="overwrite"))
        self.assertEqual(ws.handle(dict(op="read", path=name))["data"], ws.encode(b"new"))
        for invalid in ("../escape", "/", "."):
            with self.assertRaises(ValueError):
                ws.handle(dict(op="delete", path=invalid, recursive=True))

    def test_bounded_file_read_rejects_truncation(self):
        (ws.ROOT / "fixture").write_bytes(b"hello")
        request = dict(op="read", path="fixture")
        with self.assertRaisesRegex(ValueError, "File too large"):
            ws.handle(dict(request, max_bytes=4))
        self.assertEqual(ws.handle(dict(request, max_bytes=5)), ws.handle(request))

    def test_empty_upload_is_published_on_data_not_probe(self):
        upload = dict(op="chunk", path="empty", id="zero", direction="upload", total=0, offset=0)
        self.assertEqual(ws.handle(upload), {"offset": 0})
        self.assertFalse((ws.ROOT / "empty").exists())
        self.assertEqual(ws.handle(dict(upload, data="")), {"offset": 0})
        self.assertEqual((ws.ROOT / "empty").read_bytes(), b"")
        with self.assertRaises(FileExistsError):
            ws.handle(dict(upload, data=""))

    def test_binary_round_trip_across_chunk_boundary(self):
        data = bytes(range(256)) * (ws.CHUNK // 256) + b"end"
        upload = dict(op="chunk", path="样例 file.bin", id="binary", direction="upload", total=len(data))
        for offset in range(0, len(data), ws.CHUNK):
            part = data[offset:offset + ws.CHUNK]
            reply = ws.handle(dict(upload, offset=offset, data=ws.encode(part)))
            self.assertEqual(reply["offset"], offset + len(part))
        download = dict(op="chunk", path=upload["path"], direction="download")
        meta = ws.handle(dict(download, probe=True, offset=0))
        self.assertEqual(meta["total"], len(data))
        self.assertEqual(meta["data"], "")
        received = bytearray()
        for offset in range(0, len(data), ws.CHUNK):
            reply = ws.handle(dict(download, offset=offset, probe=False))
            self.assertEqual(reply["version"], meta["version"])
            received.extend(base64.b64decode(reply["data"]))
        self.assertEqual(received, data)

    def test_chunk_resume_and_no_clobber(self):
        upload = dict(op="chunk", path="a", id="abc", direction="upload", total=6, offset=0)
        ws.handle(dict(upload, data=ws.encode(b"foo")))
        self.assertFalse((ws.ROOT / "a").exists())
        self.assertEqual(ws.handle(upload)["offset"], 3)
        ws.handle(dict(upload, offset=3, data=ws.encode(b"bar")))
        result = ws.handle(dict(upload, direction="download", probe=False))
        self.assertEqual(base64.b64decode(result["data"]), b"foobar")
        with self.assertRaises(FileExistsError):
            ws.handle(upload)

    @patch.object(ws.shutil, "which", return_value="/usr/sbin/nginx")
    @patch.object(ws, "command")
    def test_nginx_reload(self, command, which):
        req = dict(op="nginxcheck", reload=True)
        command.side_effect = RuntimeError("invalid config")
        with self.assertRaises(RuntimeError):
            ws.handle(req)
        command.assert_called_once_with(["/usr/sbin/nginx", "-t"])
        command.reset_mock()
        command.side_effect = ["ok", "done"]
        ws.handle(req)
        self.assertEqual(command.call_args_list, [
            call(["/usr/sbin/nginx", "-t"]), call(["/usr/sbin/nginx", "-s", "reload"])])

    @patch.object(ws, "executable", return_value="/snap/bin/docker")
    @patch.object(ws, "command")
    def test_docker(self, command, executable):
        command.return_value = '{"ID":"123456abcdef","State":"running"}\n'
        row = ws.handle(dict(op="docker", action="containers"))[0]
        self.assertEqual(row["State"], "running")
        ws.handle(dict(op="docker", action="restart", id=row["ID"]))
        command.assert_called_with(["/snap/bin/docker", "restart", row["ID"]])
        with self.assertRaises(ValueError):
            ws.handle(dict(op="docker", action="stop", id="--all"))

    @patch.object(ws, "executable", return_value=None)
    def test_missing_programs_are_not_empty_lists(self, executable):
        self.assertEqual(ws.handle(dict(op="nginxinfo")), dict(issue="nginx_missing"))
        for action in ("containers", "images"):
            self.assertEqual(ws.handle(dict(op="docker", action=action)),
                             dict(issue="docker_missing"))
        executable.return_value = "/usr/sbin/nginx"
        self.assertEqual(ws.handle(dict(op="nginxinfo")), dict(issue="nginx_config"))

    def test_nginx_optional_directories_and_alternate_install(self):
        default = ws.ROOT / "etc/nginx"
        default.mkdir(parents=True)
        directory = "usr/local/nginx/conf"
        root = ws.ROOT / directory
        (root / "conf.d").mkdir(parents=True)
        (root / "nginx.conf").touch()
        result = ws.handle(dict(op="nginxinfo"))
        self.assertEqual(result["dirs"], [directory, directory + "/conf.d"])
        self.assertIsNone(result["executable"])
        (default / "nginx.conf").touch()
        self.assertEqual(ws.handle(dict(op="nginxinfo"))["dirs"], ["etc/nginx"])
        with patch.object(ws.os, "access", return_value=False):
            self.assertEqual(ws.handle(dict(op="nginxinfo"))["issue"], "nginx_permission")

    @patch.dict(os.environ, PATH="/usr/bin")
    @patch.object(ws.shutil, "which", return_value=None)
    def test_non_interactive_path(self, which):
        ws.handle(dict(op="docker", action="images"))
        paths = which.call_args.kwargs["path"].split(os.pathsep)
        self.assertIn("/usr/local/bin", paths)
        self.assertIn("/snap/bin", paths)

    @patch.object(ws, "executable", return_value="/usr/bin/docker")
    @patch.object(ws, "command")
    def test_docker_failure_types(self, command, executable):
        for error, issue in [
            (RuntimeError("permission denied while trying to connect to docker.sock"), "docker_permission"),
            (RuntimeError("Cannot connect to the Docker daemon"), "docker_daemon"),
            (subprocess.TimeoutExpired("docker", 30), "docker_timeout"),
        ]:
            command.side_effect = error
            self.assertEqual(ws.handle(dict(op="docker", action="images"))["issue"], issue)

    @patch.object(ws, "executable", return_value="/usr/bin/docker")
    @patch.object(ws.subprocess, "run")
    def test_empty_docker_list_ignores_cli_warnings(self, run, executable):
        run.return_value = subprocess.CompletedProcess([], 0, b"", b"warning")
        self.assertEqual(ws.handle(dict(op="docker", action="images")), [])

    def test_monitor(self):
        self.assertGreater(ws.handle(dict(op="serverstatus"))["disk"], 0)
        result = ws.handle(dict(op="shell", command="printf sample"))
        self.assertEqual(result["stdout"], "sample")


if __name__ == "__main__":
    unittest.main()
