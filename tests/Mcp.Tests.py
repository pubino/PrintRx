"""Exercise the packaged plugin through the same stdio command the desktop host launches."""

import hashlib
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from zipfile import ZipFile

BUILD = Path(__file__).resolve().parents[1] / "build"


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
            {"printer_status", "send_test_page", "restart_printing", "compare_cases", "start_capture"},
        )

    def test_status(self):
        """A regular read returns parseable evidence without exposing local queue names."""
        _, result = self.call_server(self.req(2, "tools/call", {"name": "printer_status"}))
        self.assertFalse(result["result"]["isError"])
        status = json.loads(result["result"]["content"][0]["text"])
        self.assertIn("PrintSpooler", status)
        for queue in status["Queues"]:
            self.assertEqual(set(queue), {"QueueKey", "Status", "QueuedJobs", "Driver", "Port"})

    def test_invalid_calls(self):
        """A model cannot turn tool parameters into paths, commands or permission overrides."""
        for name, args in [
            ("exec", {}),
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


if __name__ == "__main__":
    unittest.main(verbosity=2)
