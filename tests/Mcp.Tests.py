"""Exercise the packaged plugin through the same stdio command the desktop host launches."""

import hashlib
import json
import os
import queue
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path
from zipfile import ZipFile

BUILD = Path(__file__).resolve().parents[1] / "build"
INITIALIZE = {
    "jsonrpc": "2.0",
    "id": 1,
    "method": "initialize",
    "params": {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "qa", "version": "1"}},
}
INITIALIZED = {"jsonrpc": "2.0", "method": "notifications/initialized"}


class Session:
    """A live stdio connection that keeps stdin open, like a desktop host waiting on a tool."""

    def __init__(self, plugin, timeout_seconds=None):
        config = json.loads((plugin / "mcp.json").read_bytes())["mcpServers"]["printrx"]
        env = dict(os.environ)
        if timeout_seconds is not None:
            env["PRINTRX_MCP_TIMEOUT_SECONDS"] = str(timeout_seconds)
        self.proc = subprocess.Popen(
            [str(plugin / config["command"]), *config["args"]],
            cwd=plugin,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
        )
        self.messages = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:
            self.messages.put((time.monotonic(), json.loads(line)))
        self.messages.put((time.monotonic(), None))

    def send(self, *messages):
        for message in messages:
            self.proc.stdin.write(json.dumps(message) + "\n")
        self.proc.stdin.flush()

    def until(self, predicate, seconds):
        """Collect (arrival time, message) pairs until predicate matches one or time runs out."""
        seen, deadline = [], time.monotonic() + seconds
        while time.monotonic() < deadline:
            try:
                item = self.messages.get(timeout=max(0.05, deadline - time.monotonic()))
            except queue.Empty:
                break
            seen.append(item)
            if item[1] is None or predicate(item[1]):
                break
        return seen

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
            try:
                self.proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        self.proc.stdout.close()
        self.proc.stderr.close()


def response(seen, request_id):
    return next((m for _, m in seen if m and m.get("id") == request_id and "method" not in m), None)


class PluginTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temp.cleanup)
        root = Path(cls.temp.name)
        source = BUILD.parent / "plugin"
        metadata = {p.relative_to(source).as_posix(): p for p in source.rglob("*") if p.is_file()}
        with ZipFile(BUILD / "PrintRx-plugin.zip") as archive:
            expected = set(metadata) | {"plugins/printrx/PrintRx.exe"}
            if sorted(archive.namelist()) != sorted(expected):
                raise ValueError("Unexpected package contents")
            for name, path in metadata.items():
                if archive.read(name).splitlines() != path.read_bytes().splitlines():
                    raise ValueError("Plugin metadata differs from source: " + name)
            if archive.read("plugins/printrx/PrintRx.exe") != (BUILD / "PrintRx.exe").read_bytes():
                raise ValueError("Packaged executable differs from standalone build")
            archive.extractall(root)
        catalog = json.loads((root / ".agents/plugins/marketplace.json").read_bytes())
        cls.plugin = root / catalog["plugins"][0]["source"]["path"]
        cls.exe = cls.plugin / "PrintRx.exe"

    def call_server(self, *requests, initialized=True):
        config = json.loads((self.plugin / "mcp.json").read_bytes())["mcpServers"]["printrx"]
        packet = []
        if initialized:
            packet.extend(
                [
                    self.req(
                        1,
                        "initialize",
                        {
                            "protocolVersion": "2025-11-25",
                            "capabilities": {},
                            "clientInfo": {"name": "qa", "version": "1"},
                        },
                    ),
                    {"jsonrpc": "2.0", "method": "notifications/initialized"},
                ]
            )
        packet.extend(requests)
        # The desktop host accepts a bundled command only as a contained ./ path.
        self.assertEqual(config["command"], "./PrintRx.exe")
        command = str(self.plugin / config["command"])
        proc = subprocess.run(
            [command, *config["args"]],
            cwd=self.plugin,
            input="".join(json.dumps(p) + "\n" for p in packet),
            text=True,
            encoding="utf-8",
            capture_output=True,
            timeout=35,
            check=True,
        )
        return [json.loads(line) for line in proc.stdout.splitlines()]

    @staticmethod
    def req(seq, method, params=None):
        return {"jsonrpc": "2.0", "id": seq, "method": method, "params": params or {}}

    def test_package(self):
        """Prevent shipping a plugin that points to a missing or different signed binary."""
        self.assertEqual(
            hashlib.sha256(self.exe.read_bytes()).digest(),
            hashlib.sha256((BUILD / "PrintRx.exe").read_bytes()).digest(),
        )
        self.assertTrue((self.plugin / "skills/printer-help/SKILL.md").is_file())

    def test_negotiation_and_catalog(self):
        hello, catalog = self.call_server(self.req(2, "tools/list"))
        self.assertEqual(hello["result"]["protocolVersion"], "2025-11-25")
        self.assertEqual(
            hello["result"]["serverInfo"]["version"], json.loads((self.plugin / "plugin.json").read_bytes())["version"]
        )
        self.assertEqual(
            {t["name"] for t in catalog["result"]["tools"]},
            {
                "printer_status",
                "export_staff_report",
                "send_test_page",
                "restart_printing",
                "compare_cases",
                "start_capture",
            },
        )

    def test_status(self):
        """A one-shot client closes stdin before the bounded, redacted status response arrives."""
        _, result = self.call_server(self.req(2, "tools/call", {"name": "printer_status"}))
        self.assertFalse(result["result"]["isError"])
        status = json.loads(result["result"]["content"][0]["text"])
        self.assertIn("PrintSpooler", status)
        for printer in status["Queues"]:
            self.assertEqual(set(printer), {"QueueKey", "Status", "QueuedJobs", "Driver", "Port"})

    def test_invalid_calls(self):
        """A model cannot turn tool parameters into paths, commands or permission overrides."""
        for name, args in [
            ("exec", {}),
            ("export_staff_report", {"path": "secret.json"}),
            ("send_test_page", {"queue_key": "../printer"}),
            ("restart_printing", {"confirm": True}),
            ("compare_cases", {"path": "secret"}),
            ("start_capture", {"kind": "cmd"}),
        ]:
            with self.subTest(name=name):
                _, reply = self.call_server(self.req(9, "tools/call", {"name": name, "arguments": args}))
                self.assertEqual(reply["error"]["code"], -32602)

    def test_stale_target(self):
        _, result = self.call_server(
            self.req(2, "tools/call", {"name": "send_test_page", "arguments": {"queue_key": "0" * 20}})
        )
        self.assertTrue(result["result"]["isError"])

    def test_lifecycle(self):
        (result,) = self.call_server(self.req(3, "tools/list"), initialized=False)
        self.assertEqual(result["error"]["code"], -32002)
        _, invalid, ping = self.call_server(self.req(4, "missing"), self.req(5, "ping"))
        self.assertEqual(invalid["error"]["code"], -32601)
        self.assertEqual(ping["result"], {})

    def start(self, timeout_seconds):
        session = Session(self.plugin, timeout_seconds)
        self.addCleanup(session.close)
        session.send(INITIALIZE, INITIALIZED)
        self.assertIsNotNone(response(session.until(lambda m: m.get("id") == 1, 20), 1))
        return session

    def test_invalid_timeout_configuration(self):
        """A malformed setting stops the server at startup instead of using a surprise default."""
        for value in ("abc", "0", "100000"):
            with self.subTest(value=value):
                config = json.loads((self.plugin / "mcp.json").read_bytes())["mcpServers"]["printrx"]
                proc = subprocess.run(
                    [str(self.plugin / config["command"]), *config["args"]],
                    cwd=self.plugin,
                    env={**os.environ, "PRINTRX_MCP_TIMEOUT_SECONDS": value},
                    input=json.dumps(INITIALIZE) + "\n",
                    text=True,
                    encoding="utf-8",
                    capture_output=True,
                    timeout=35,
                )
                self.assertNotEqual(proc.returncode, 0)
                self.assertEqual(proc.stdout, "")
                self.assertIn("PRINTRX_MCP_TIMEOUT_SECONDS", proc.stderr)

    def test_report_requires_local_file_choice(self):
        """An unattended chat cannot write to a model-selected destination."""
        session = self.start(5)
        session.send(self.req(2, "tools/call", {"name": "export_staff_report", "arguments": {}}))
        result = response(session.until(lambda m: m.get("id") == 2, 12), 2)
        self.assertTrue(result["result"]["isError"])
        self.assertNotIn(".json", result["result"]["content"][0]["text"])

    def test_prompt_deadline_keeps_server_responsive(self):
        """An unanswered Windows prompt used to block every request and outlive the host's tool timeout.

        The server must keep answering pings, report progress, and end the call with an error
        before its configured deadline so the chat never reports a result Windows did not produce.
        """
        session = self.start(6)
        started = time.monotonic()
        session.send(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": "compare_cases", "arguments": {}, "_meta": {"progressToken": "qa-progress"}},
            }
        )
        time.sleep(1)
        pinged = time.monotonic()
        session.send(self.req(3, "ping"))
        seen = session.until(lambda m: m.get("id") == 2 and "method" not in m, 25)
        ping_at = next((t for t, m in seen if m and m.get("id") == 3), None)
        done_at = next((t for t, m in seen if m and m.get("id") == 2 and "method" not in m), None)
        self.assertIsNotNone(ping_at, "No ping response while a prompt was open")
        self.assertLess(ping_at - pinged, 3)
        self.assertIsNotNone(done_at, "The unanswered prompt never ended")
        self.assertLess(done_at - started, 6 + 4)
        result = response(seen, 2)["result"]
        self.assertTrue(result["isError"])
        self.assertIn("No answer", result["content"][0]["text"])
        progress = [m for _, m in seen if m and m.get("method") == "notifications/progress"]
        self.assertTrue(progress and all(m["params"]["progressToken"] == "qa-progress" for m in progress))
        values = [m["params"]["progress"] for m in progress]
        self.assertEqual(values, sorted(set(values)))

    def test_cancel_and_busy(self):
        """A second call is refused while one waits, and cancellation closes the prompt without a response."""
        session = self.start(30)
        session.send(self.req(2, "tools/call", {"name": "compare_cases", "arguments": {}}))
        time.sleep(1)
        session.send(self.req(3, "tools/call", {"name": "compare_cases", "arguments": {}}))
        busy = response(session.until(lambda m: m.get("id") == 3, 5), 3)
        self.assertIsNotNone(busy, "The second call waited behind the first")
        self.assertTrue(busy["result"]["isError"])
        self.assertIn("already waiting", busy["result"]["content"][0]["text"])
        session.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 2}})
        time.sleep(2)
        session.send(self.req(4, "tools/list"))
        seen = session.until(lambda m: m.get("id") == 4, 10)
        self.assertIsNotNone(response(seen, 4), "The server did not recover after cancellation")
        self.assertIsNone(response(seen, 2), "A cancelled request must not receive a response")
        # The cancelled prompt takes a moment to close. Until it does, new calls are refused as busy,
        # so retry until one is accepted (it then waits silently for the person at the PC).
        accepted = None
        for request_id in range(5, 25):
            session.send(self.req(request_id, "tools/call", {"name": "compare_cases", "arguments": {}}))
            seen = session.until(lambda m, i=request_id: m.get("id") == i, 1.5)
            self.assertIsNone(response(seen, 2), "A cancelled request must not receive a response")
            answer = response(seen, request_id)
            if answer is None:
                accepted = request_id
                break
            self.assertIn("already waiting", answer["result"]["content"][0]["text"])
            time.sleep(0.5)
        self.assertIsNotNone(accepted, "The cancelled call never released the server")
        session.send(self.req(99, "tools/call", {"name": "compare_cases", "arguments": {}}))
        busy = response(session.until(lambda m: m.get("id") == 99, 5), 99)
        self.assertIsNotNone(busy, "No answer to a second call after cancellation")
        self.assertIn("already waiting", busy["result"]["content"][0]["text"])

    def test_end_of_input_closes_prompt(self):
        """When the host disconnects, an open prompt closes and the process exits."""
        session = self.start(60)
        session.send(self.req(2, "tools/call", {"name": "compare_cases", "arguments": {}}))
        time.sleep(1)
        session.proc.stdin.close()
        seen = session.until(lambda m: False, 15)
        self.assertEqual(session.proc.wait(timeout=5), 0)
        result = response(seen, 2)
        self.assertIsNotNone(result, "The interrupted call was not answered before exit")
        self.assertTrue(result["result"]["isError"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
