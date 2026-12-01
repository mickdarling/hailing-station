"""Exercise the haild send command with a synthetic Herdr server on a private Unix socket."""

import json
import os
import pty
import select
import socket
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


REPO = Path(__file__).resolve().parents[2]
HAILD = REPO / ".build" / "debug" / "haild"
TMUX = Path(__file__).parent / "fixtures" / "tmux"
TARGET = "herdr:w1:p2"
PROMPT = "synthetic read-back sample"
AGENT = {"pane_id": "w1:p2", "terminal_id": "term_1", "agent": "synthetic-agent", "agent_status": "idle"}
RESULTS = {
    "agent.list": {"type": "agent_list", "agents": [AGENT]},
    "agent.get": {"type": "agent_info", "agent": AGENT},
    "agent.prompt": {"type": "agent_prompted", "agent": AGENT},
}


class HerdrSendCLITests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="hs-h-")
        self.addCleanup(scratch.cleanup)
        directory = Path(scratch.name).resolve()
        path = directory / "rpc.sock"
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(self.listener.close)
        self.listener.bind(str(path))
        path.chmod(0o600)
        self.listener.listen()
        self.listener.settimeout(15)
        self.executor = ThreadPoolExecutor(max_workers=1)
        self.addCleanup(self.executor.shutdown)
        self.environment = {
            **os.environ,
            "HAIL_CONFIG_DIR": str(directory / "policy"),
            "HAIL_HERDR": "1",
            "HAIL_HERDR_SOCKET": str(path),
            "HAIL_TMUX": str(TMUX),
        }
        self.environment.pop("HAIL_REPLY_BRIDGE_TARGETS", None)

    def serve(self, count):
        requests = []
        for _ in range(count):
            peer, _ = self.listener.accept()
            with peer, peer.makefile("rb") as incoming:
                peer.settimeout(5)
                request = json.loads(incoming.readline(16384))
                requests.append(request)
                reply = {"id": request["id"], "result": RESULTS[request["method"]]}
                peer.sendall((json.dumps(reply) + "\n").encode())
        return requests

    def haild(self, *arguments, methods, stdin=subprocess.DEVNULL, stderr=subprocess.PIPE):
        responses = self.executor.submit(self.serve, len(methods))
        result = subprocess.run(
            [str(HAILD), *arguments], cwd=REPO, env=self.environment, stdin=stdin,
            stdout=subprocess.PIPE, stderr=stderr, text=True, timeout=20, check=False,
        )
        requests = responses.result(timeout=16)
        self.assertEqual([request["method"] for request in requests], methods)
        self.assertFalse(select.select([self.listener], [], [], 0)[0], "unexpected Herdr connection")
        return result, requests

    def allow(self, tier):
        result, _ = self.haild("targets", "allow", TARGET, "--tier", tier, methods=["agent.list"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_open_target_delivers_the_prompt(self):
        self.allow("open")
        result, requests = self.haild(
            "send", TARGET, PROMPT, methods=["agent.list", "agent.get", "agent.prompt", "agent.get"],
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"sent 1 line to {TARGET}\n")
        self.assertEqual(requests[2]["params"], {"target": "w1:p2", "text": PROMPT})

    def test_readback_stays_private_when_either_stream_is_noninteractive(self):
        self.allow("confirm")
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        os.write(master, b"cancel\n")
        for stdin in [subprocess.DEVNULL, slave]:
            with self.subTest(stdin_is_tty=stdin == slave):
                result, _ = self.haild("send", TARGET, PROMPT, methods=["agent.list"], stdin=stdin)
                self.assertEqual(result.returncode, 8, result.stderr)
                self.assertIn("confirmation needed", result.stderr)
                self.assertNotIn(PROMPT, result.stderr)
                self.assertEqual(result.stdout, "")

    def test_readback_stays_private_with_non_tty_stdin_and_terminal_stderr(self):
        self.allow("confirm")
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        result, _ = self.haild("send", TARGET, PROMPT, methods=["agent.list"], stdin=subprocess.DEVNULL, stderr=slave)
        self.assertTrue(select.select([master], [], [], 1)[0], "missing stderr output on PTY")
        stderr = os.read(master, 4096).decode()
        self.assertEqual(result.returncode, 8, stderr)
        self.assertIn("confirmation needed", stderr)
        self.assertNotIn(PROMPT, stderr)
        self.assertEqual(result.stdout, "")
