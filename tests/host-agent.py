import hashlib
import base64
import importlib.util
import pathlib
import unittest
import tempfile
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "host_agent", pathlib.Path(__file__).resolve().parents[1] / "deploy/host-agent/agent.py")
agent = importlib.util.module_from_spec(spec)
spec.loader.exec_module(agent)


class ApprovalTests(unittest.TestCase):
    def test_stream_upload_and_large_metadata(self):
        with tempfile.TemporaryDirectory() as folder:
            config = {"full_host_management":True}
            path = pathlib.Path(folder, "large.bin")
            content = b"binary\x00payload"
            operation = {"action":"file_save", "path":str(path), "upload":True,
                         "total":11*1024**3, "sha256":hashlib.sha256(content).hexdigest()}
            agent.validate_write(operation, config)
            operation["total"] = len(content)
            token = agent.execute_write(operation, config)["upload"]
            agent.READ_SESSIONS["test"] = agent.time.monotonic()+60
            request = {"action":"session_read", "token":"test", "operation":{
                "action":"upload_chunk", "upload":token, "offset":1, "data":base64.b64encode(content).decode()}}
            with self.assertRaises(ValueError):
                agent.operate(request, config)
            self.assertFalse(path.exists())
            request["operation"]["offset"] = 0
            self.assertEqual(agent.operate(request, config)["offset"], len(content))
            self.assertEqual(path.read_bytes(), content)
            with self.assertRaises(ValueError):
                agent.operate(request, config)

    def setUp(self):
        agent.APPROVALS.clear()
        agent.READ_SESSIONS.clear()
        agent.ATTEMPTS.clear()
        salt = bytes.fromhex("12" * 16)
        self.config = {
            "admin_password": {
                "salt": salt.hex(),
                "hash": hashlib.scrypt(b"test-password", salt=salt, n=16384, r=8, p=1).hex(),
            },
            "managed_containers": ["managed"],
        }
        self.operation = {"action": "docker_restart", "id": "managed"}

    def approve(self, password="test-password", operation=None):
        return agent.operate({
            "action": "authorize", "password": password,
            "operation": operation or self.operation,
        }, self.config)["ticket"]

    def test_password_and_scope_are_checked_on_host(self):
        with self.assertRaises(ValueError):
            self.approve(password="incorrect")
        with self.assertRaises(ValueError):
            self.approve(operation={"action": "docker_restart", "id": "production"})

    def test_full_host_mode_allows_valid_container_ids(self):
        operation = {"action": "docker_restart", "id": "a" * 64}
        with self.assertRaises(ValueError):
            agent.validate_write(operation, self.config)
        self.config["full_host_management"] = True
        agent.validate_write(operation, self.config)
        with self.assertRaises(ValueError):
            agent.validate_write({"action": "docker_restart", "id": "--privileged"}, self.config)
        with self.assertRaises(ValueError):
            agent.validate_write({"action": "file_read", "path": "/proc/1/mem"}, self.config)

    def test_nginx_container_check_precedes_reload(self):
        operation = {"action":"nginx_check","target":"a"*64,"reload":True}
        with patch.object(agent, "run", return_value="OK") as command:
            agent.check_nginx(operation)
            self.assertEqual(command.call_args_list[0].args[0],
                             ["docker","exec","a"*64,"nginx","-t"])
            self.assertEqual(command.call_args_list[1].args[0],
                             ["docker","exec","a"*64,"nginx","-s","reload"])
        with patch.object(agent, "run", side_effect=ValueError("syntax error")) as command:
            with self.assertRaises(ValueError):
                agent.check_nginx(operation)
            command.assert_called_once()

    @patch.object(agent.os, "O_NOFOLLOW", getattr(agent.os, "O_NOFOLLOW", 0), create=True)
    @patch.object(agent.os, "O_NONBLOCK", getattr(agent.os, "O_NONBLOCK", 0), create=True)
    def test_browsing_session_pages_and_revokes_without_allowing_writes(self):
        self.config["full_host_management"] = True
        token = agent.execute_write({"action":"host_read_session"}, self.config)["token"]
        with tempfile.TemporaryDirectory() as directory:
            pathlib.Path(directory, "example.txt").write_text("example")
            result = agent.operate({
                "action":"session_read","token":token,
                "operation":{"action":"file_page","path":directory},
            }, self.config)
            self.assertEqual(result["entries"][0]["name"], "example.txt")
            self.assertEqual(result["entries"][0]["bytes"], 7)
            self.assertEqual(len(result["entries"][0]["permissions"]), 9)
            import base64
            path=str(pathlib.Path(directory,"example.txt"))
            chunk=agent.operate({
                "action":"session_read","token":token,
                "operation":{"action":"file_range","path":path,"offset":0},
            },self.config)
            self.assertEqual(base64.b64decode(chunk["data"]),b"example")
            pathlib.Path(path).write_text("changed content")
            with self.assertRaises(ValueError):
                agent.operate({
                    "action":"session_read","token":token,
                    "operation":{"action":"file_range","path":path,"offset":0,"version":chunk["version"]},
                },self.config)
            with self.assertRaises(ValueError):
                agent.operate({
                    "action":"session_read","token":token,
                    "operation":{"action":"file_save","path":str(pathlib.Path(directory,"example.txt"))},
                }, self.config)
            agent.operate({"action":"session_close","token":token}, self.config)
            with self.assertRaises(ValueError):
                agent.operate({
                    "action":"session_read","token":token,
                    "operation":{"action":"file_page","path":directory},
                }, self.config)

    def test_ticket_executes_once(self):
        ticket = self.approve()
        request = {"action": "execute", "ticket": ticket, "operation": self.operation}
        with patch.object(agent, "execute_write", return_value={"message": "done"}) as execute:
            agent.operate(request, self.config)
            with self.assertRaises(ValueError):
                agent.operate(request, self.config)
            execute.assert_called_once()

    def test_tampered_and_expired_tickets_do_not_execute(self):
        ticket = self.approve()
        with patch.object(agent, "execute_write") as execute:
            with self.assertRaises(ValueError):
                agent.operate({
                    "action": "execute", "ticket": ticket,
                    "operation": {"action": "docker_remove", "id": "managed"},
                }, self.config)
            ticket = self.approve()
            agent.APPROVALS[ticket] = (0, self.operation)
            with self.assertRaises(ValueError):
                agent.operate({
                    "action": "execute", "ticket": ticket, "operation": self.operation,
                }, self.config)
            execute.assert_not_called()


if __name__ == "__main__":
    unittest.main()
