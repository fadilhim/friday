#!/usr/bin/env python3
"""Stdlib integration tests for the friday MCP server, browser host and setup CLI."""

from __future__ import annotations

import json
import os
import select
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXTENSION_ORIGIN = "chrome-extension://odfbmmpdheldghgcliddkdlbiiadaafb/"
SITE = "https://example.com"
BROWSER_TOOLS = {
    f"friday_browser_{name}"
    for name in ("tabs", "navigate", "read", "click", "type", "scroll", "screenshot", "close")
}


def find_binary() -> Path:
    configured = os.environ.get("FRIDAY_BIN")
    if configured:
        path = Path(configured)
        if path.is_file():
            return path.resolve()
        raise RuntimeError(f"FRIDAY_BIN does not exist: {configured}")
    for relative in (".build/debug/friday", ".build/release/friday"):
        path = ROOT / relative
        if path.is_file():
            return path.resolve()
    raise RuntimeError("build friday first or set FRIDAY_BIN")


class MCPClient:
    def __init__(self, arguments: list[str] | None = None, environment: dict[str, str] | None = None):
        self.binary = find_binary()
        command = [str(self.binary), "mcp"] + (arguments or [])
        self.process = subprocess.Popen(
            command,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=environment,
        )
        self.buffer = b""

    def send_raw(self, data: bytes) -> None:
        assert self.process.stdin is not None
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def send(self, message: object) -> None:
        self.send_raw(json.dumps(message).encode("utf-8") + b"\n")

    def read_line(self, timeout: float = 5.0) -> bytes:
        deadline = time.monotonic() + timeout
        assert self.process.stdout is not None
        fd = self.process.stdout.fileno()
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("timed out waiting for MCP output")
            ready, _, _ = select.select([fd], [], [], remaining)
            if not ready:
                raise TimeoutError("timed out waiting for MCP output")
            chunk = os.read(fd, 65536)
            if not chunk:
                if self.buffer:
                    line, self.buffer = self.buffer, b""
                    return line
                raise EOFError("MCP server closed stdout")
            self.buffer += chunk
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line

    def read_message(self, timeout: float = 5.0) -> dict:
        line = self.read_line(timeout)
        parsed = json.loads(line)
        if not isinstance(parsed, dict):
            raise AssertionError(f"expected JSON-RPC object, got {parsed!r}")
        return parsed

    def request(self, request_id: object, method: str, params: object | None = None) -> dict:
        message = {"jsonrpc": "2.0", "id": request_id, "method": method}
        if params is not None:
            message["params"] = params
        self.send(message)
        response = self.read_message()
        if response.get("id") != request_id:
            raise AssertionError(f"unexpected response id: {response!r}")
        return response

    def notify(self, method: str, params: object | None = None) -> None:
        message = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            message["params"] = params
        self.send(message)

    def initialize(self, version: str = "2025-06-18") -> dict:
        response = self.request(
            1,
            "initialize",
            {
                "protocolVersion": version,
                "capabilities": {},
                "clientInfo": {"name": "protocol-test", "version": "1.0"},
            },
        )
        self.notify("notifications/initialized")
        return response

    def close(self) -> tuple[int, bytes, bytes]:
        assert self.process.stdin is not None
        try:
            self.process.stdin.close()
        except BrokenPipeError:
            pass
        try:
            stdout, stderr = self.process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            stdout, stderr = self.process.communicate(timeout=5)
            raise
        return self.process.returncode, stdout or b"", stderr or b""


class MCPTests(unittest.TestCase):
    def make_client(self, arguments: list[str] | None = None) -> MCPClient:
        client = MCPClient(arguments)
        self.addCleanup(self._cleanup_client, client)
        return client

    @staticmethod
    def _cleanup_client(client: MCPClient) -> None:
        if client.process.poll() is None:
            try:
                client.process.stdin.close()
            except Exception:
                pass
            try:
                client.process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                client.process.kill()
                client.process.wait(timeout=2)
        for pipe in (client.process.stdin, client.process.stdout, client.process.stderr):
            if pipe and not pipe.closed:
                pipe.close()

    def test_initialize_negotiates_supported_version_and_notifications_are_silent(self) -> None:
        client = self.make_client()
        response = client.initialize("2024-11-05")
        self.assertEqual(response["jsonrpc"], "2.0")
        result = response["result"]
        self.assertEqual(result["protocolVersion"], "2024-11-05")
        self.assertIn("tools", result["capabilities"])
        self.assertEqual(result["serverInfo"]["name"], "friday")

        client.notify("notifications/cancelled", {"requestId": 99})
        ping = client.request("ping-id", "ping")
        self.assertEqual(ping["result"], {})

        listed = client.request(2, "tools/list")
        names = {tool["name"] for tool in listed["result"]["tools"]}
        self.assertEqual(
            names,
            {
                "friday_apps",
                "friday_inspect",
                "friday_act",
                "friday_batch",
                "friday_scroll",
                "friday_screenshot",
            }
            | BROWSER_TOOLS,
        )
        code, stdout, _ = client.close()
        self.assertEqual(code, 0)
        self.assertEqual(stdout, b"")

    def test_initialize_returns_preferred_version_for_unknown_requested_version(self) -> None:
        client = self.make_client()
        response = client.initialize("1999-01-01")
        self.assertEqual(response["result"]["protocolVersion"], "2025-06-18")
        client.close()

    def test_request_before_initialize_is_rejected(self) -> None:
        client = self.make_client()
        response = client.request(7, "tools/list")
        self.assertEqual(response["error"]["code"], -32002)
        ping = client.request(8, "ping")
        self.assertEqual(ping["result"], {})
        client.close()

    def test_tools_list_schemas_are_typed_and_screenshot_has_no_path(self) -> None:
        client = self.make_client()
        client.initialize()
        tools = {tool["name"]: tool for tool in client.request(2, "tools/list")["result"]["tools"]}

        apps_schema = tools["friday_apps"]["inputSchema"]
        self.assertEqual(apps_schema["type"], "object")
        self.assertIs(apps_schema["additionalProperties"], False)

        for name in ("friday_inspect", "friday_act", "friday_batch", "friday_scroll", "friday_screenshot"):
            schema = tools[name]["inputSchema"]
            self.assertEqual(schema["type"], "object", name)
            self.assertIn("pid", schema["properties"], name)
            self.assertIn("window", schema["properties"], name)
            self.assertEqual(schema["properties"]["pid"]["type"], "integer", name)
            self.assertEqual(schema["properties"]["window"]["type"], "string", name)

        screenshot_properties = tools["friday_screenshot"]["inputSchema"]["properties"]
        self.assertEqual(set(screenshot_properties), {"pid", "window"})
        self.assertNotIn("path", screenshot_properties)
        self.assertNotIn("out", screenshot_properties)

        step_schema = tools["friday_act"]["inputSchema"]["properties"]["step"]
        ops = {branch["properties"]["op"]["const"] for branch in step_schema["oneOf"]}
        self.assertEqual(ops, {"press", "focus", "set", "scroll", "expect", "select"})

        batch_steps = tools["friday_batch"]["inputSchema"]["properties"]["steps"]
        self.assertEqual(batch_steps["type"], "array")
        self.assertEqual(batch_steps["minItems"], 1)
        self.assertEqual(batch_steps["items"]["oneOf"], step_schema["oneOf"])

        scroll_props = tools["friday_scroll"]["inputSchema"]["properties"]
        self.assertEqual(scroll_props["direction"]["enum"], ["up", "down"])
        self.assertEqual(scroll_props["pages"]["type"], "number")
        self.assertEqual(scroll_props["pages"]["exclusiveMinimum"], 0)
        client.close()

    def test_foreground_is_a_boolean_on_act_and_batch_only(self) -> None:
        client = self.make_client()
        client.initialize()
        tools = {tool["name"]: tool for tool in client.request(2, "tools/list")["result"]["tools"]}
        for name, tool in tools.items():
            schema = tool["inputSchema"]
            if name in ("friday_act", "friday_batch"):
                self.assertEqual(schema["properties"]["foreground"]["type"], "boolean", name)
                self.assertIn("Ask the user", schema["properties"]["foreground"]["description"])
                self.assertNotIn("foreground", schema["required"])
            else:
                self.assertNotIn("foreground", schema["properties"], name)

        target = {"pid": 2147483646, "window": "x"}
        press = {"op": "press", "role": "button", "label": "Go"}
        for request_id, (name, extra) in enumerate(
            [
                ("friday_act", {"step": press, "foreground": 1}),
                ("friday_batch", {"steps": [press], "foreground": "true"}),
                ("friday_scroll", {"foreground": True}),
            ],
            start=3,
        ):
            response = client.request(
                request_id, "tools/call", {"name": name, "arguments": {**target, **extra}}
            )
            self.assertEqual(response["error"]["code"], -32602, name)

        # It reaches the engine, and does not get past the read-only default.
        denied = client.request(
            9,
            "tools/call",
            {"name": "friday_act", "arguments": {**target, "step": press, "foreground": True}},
        )["result"]
        self.assertTrue(denied["isError"])
        self.assertIn("read-only", denied["content"][0]["text"])
        client.close()

    def test_cli_refuses_select_without_foreground(self) -> None:
        step = {"op": "select", "role": "popupbutton", "label": "Plan", "value": "Pro"}
        command = [
            str(find_binary()), "act", "--pid", "2147483646", "--window", "x",
            "--step", json.dumps(step), "--dry-run",
        ]
        refused = subprocess.run(command, capture_output=True, text=True, timeout=20)
        self.assertEqual(refused.returncode, 1)
        self.assertIn("could interrupt the user", refused.stdout)
        allowed = subprocess.run(
            [*command, "--foreground"], capture_output=True, text=True, timeout=20
        )
        self.assertEqual(allowed.returncode, 0, allowed.stdout)

    def test_parse_error_and_invalid_requests_survive(self) -> None:
        client = self.make_client()
        client.send_raw(b"{not json\n")
        parse_error = client.read_message()
        self.assertEqual(parse_error["id"], None)
        self.assertEqual(parse_error["error"]["code"], -32700)

        client.send({"jsonrpc": "2.0", "id": 1, "method": "ping", "params": [1, 2]})
        invalid_params = client.read_message()
        self.assertEqual(invalid_params["error"]["code"], -32602)

        client.send({"jsonrpc": "1.0", "id": 2, "method": "ping"})
        invalid_request = client.read_message()
        self.assertEqual(invalid_request["error"]["code"], -32600)

        unknown = client.request(3, "does/not/exist")
        self.assertEqual(unknown["error"]["code"], -32601)

        self.assertIn("result", client.initialize())
        client.close()

    def test_invalid_tools_call_arguments_are_protocol_errors(self) -> None:
        client = self.make_client()
        client.initialize()

        unknown_tool = client.request(
            2, "tools/call", {"name": "friday_nope", "arguments": {}}
        )
        self.assertEqual(unknown_tool["error"]["code"], -32602)

        unknown_arg = client.request(
            3,
            "tools/call",
            {"name": "friday_screenshot", "arguments": {"pid": 1, "window": "x", "path": "/tmp/x.png"}},
        )
        self.assertEqual(unknown_arg["error"]["code"], -32602)

        missing = client.request(
            4, "tools/call", {"name": "friday_inspect", "arguments": {"pid": 0, "window": ""}}
        )
        self.assertEqual(missing["error"]["code"], -32602)

        bad_step = client.request(
            5,
            "tools/call",
            {
                "name": "friday_act",
                "arguments": {
                    "pid": 1,
                    "window": "missing",
                    "step": {"op": "press", "role": "button"},
                },
            },
        )
        self.assertEqual(bad_step["error"]["code"], -32602)
        client.close()

    def test_execution_failure_is_a_tool_error_and_server_survives(self) -> None:
        client = self.make_client()
        client.initialize()
        response = client.request(
            2,
            "tools/call",
            {
                "name": "friday_inspect",
                "arguments": {"pid": 2147483646, "window": "no such window"},
            },
        )
        result = response["result"]
        self.assertEqual(result["content"][0]["type"], "text")
        self.assertTrue(result.get("isError"))

        ping = client.request(3, "ping")
        self.assertEqual(ping["result"], {})
        code, stdout, _ = client.close()
        self.assertEqual(code, 0)
        self.assertEqual(stdout, b"")

    def test_out_of_range_pid_is_rejected_and_server_survives(self) -> None:
        client = self.make_client()
        client.initialize()
        for request_id, pid in enumerate((9223372036854775808, 1e300, 2147483648, 1.5), start=2):
            response = client.request(
                request_id,
                "tools/call",
                {"name": "friday_inspect", "arguments": {"pid": pid, "window": "x"}},
            )
            self.assertEqual(response["error"]["code"], -32602, pid)
        self.assertEqual(client.request("alive", "ping")["result"], {})
        client.close()

    def test_oversized_input_is_bounded_and_recovers(self) -> None:
        client = self.make_client()
        client.send_raw(b"x" * (1_100_000) + b"\n")
        error = client.read_message(timeout=5.0)
        self.assertEqual(error["error"]["code"], -32600)
        self.assertIn("size", error["error"]["message"].lower())

        self.assertIn("result", client.initialize())
        client.close()

    def test_trailing_message_without_newline_and_eof_exits_cleanly(self) -> None:
        client = self.make_client()
        initialize = {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}},
        }
        client.send_raw(json.dumps(initialize).encode("utf-8"))
        client.process.stdin.close()
        response = client.read_message()
        self.assertEqual(response["id"], 1)
        code = client.process.wait(timeout=5)
        self.assertEqual(code, 0)
        rest = client.process.stdout.read() if client.process.stdout else b""
        self.assertEqual(rest, b"")
        if client.process.stderr:
            client.process.stderr.close()


def read_frame(stream) -> dict | None:
    header = stream.read(4)
    if len(header) < 4:
        return None
    return json.loads(stream.read(struct.unpack("=I", header)[0]))


def write_frame(stream, message: dict) -> None:
    data = json.dumps(message).encode("utf-8")
    stream.write(struct.pack("=I", len(data)) + data)
    stream.flush()


def short_home(test: unittest.TestCase) -> Path:
    """A temporary HOME short enough to hold a Unix socket path."""
    directory = tempfile.TemporaryDirectory(dir="/tmp", prefix="friday-")
    test.addCleanup(directory.cleanup)
    return Path(directory.name)


class FakeHost:
    """Stands in for the native host on its socket and records the requests."""

    def __init__(self, home: Path, replies: dict[str, dict]):
        (home / ".friday").mkdir(mode=0o700)
        self.server = socket.socket(socket.AF_UNIX)
        self.server.bind(str(home / ".friday/browser.sock"))
        self.server.listen()
        self.replies = replies
        self.requests: list[dict] = []
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self) -> None:
        while True:
            try:
                connection, _ = self.server.accept()
            except OSError:
                return
            with connection, connection.makefile("rwb") as stream:
                request = read_frame(stream)
                self.requests.append(request)
                write_frame(stream, {"id": request["id"], **self.replies[request["method"]]})


class BrowserTests(unittest.TestCase):
    def client(self, home: Path, *arguments: str) -> MCPClient:
        client = MCPClient(list(arguments), {**os.environ, "HOME": str(home)})
        self.addCleanup(MCPTests._cleanup_client, client)
        client.initialize()
        return client

    def call(self, client: MCPClient, tool: str, **arguments: object) -> dict:
        return client.request(
            2, "tools/call", {"name": f"friday_browser_{tool}", "arguments": arguments}
        )

    def test_schemas_are_strict_and_bad_arguments_are_protocol_errors(self) -> None:
        client = self.client(short_home(self), "--allow-site", SITE, "--write")
        for tool in client.request(2, "tools/list")["result"]["tools"]:
            if tool["name"] in BROWSER_TOOLS:
                self.assertIs(tool["inputSchema"]["additionalProperties"], False)
                self.assertIn("untrusted", tool["description"])
        for tool, arguments in [
            ("tabs", {"tabId": 1}),
            ("navigate", {}),
            ("read", {"tabId": 0}),
            ("click", {"tabId": 1}),
            ("type", {"tabId": 1, "ref": "a-0", "text": "x", "submit": 1}),
            ("scroll", {"tabId": 1, "direction": "left"}),
            ("screenshot", {"tabId": 1, "path": "/tmp/x.png"}),
        ]:
            response = self.call(client, tool, **arguments)
            self.assertEqual(response["error"]["code"], -32602, tool)

    def test_policy_denials_never_reach_the_host(self) -> None:
        home = short_home(self)
        host = FakeHost(home, {})
        cases = [
            ([], "tabs", {}, "--allow-site"),
            ([], "close", {"tabId": 1}, "--allow-site"),
            (["--allow-site", SITE], "click", {"tabId": 1, "ref": "a-0"}, "read-only"),
            (["--allow-site", SITE], "screenshot", {"tabId": 1}, "--allow-screenshot"),
            (["--allow-site", SITE], "navigate", {"url": "file:///etc/passwd"}, "http"),
            (["--allow-site", SITE, "--max-actions", "0"], "close", {"tabId": 1}, "budget"),
        ]
        for flags, tool, arguments, reason in cases:
            result = self.call(self.client(home, *flags), tool, **arguments)["result"]
            self.assertTrue(result["isError"], tool)
            self.assertIn(reason, result["content"][0]["text"], tool)

        dry = self.client(home, "--allow-site", SITE, "--dry-run")
        result = self.call(dry, "navigate", url=f"{SITE}/a")["result"]
        self.assertTrue(json.loads(result["content"][0]["text"])["dryRun"])
        self.assertEqual(host.requests, [])

    def test_missing_host_says_how_to_connect(self) -> None:
        client = self.client(short_home(self), "--allow-site", SITE)
        result = self.call(client, "tabs")["result"]
        self.assertTrue(result["isError"])
        self.assertIn("setup browser", result["content"][0]["text"])

    def test_requests_carry_the_allowed_sites_and_replies_are_passed_through(self) -> None:
        home = short_home(self)
        host = FakeHost(
            home,
            {
                "type": {"ok": True, "result": {"typed": True}},
                "screenshot": {"ok": True, "result": {"data": "aGk="}},
                "read": {"ok": False, "error": "stale ref: read the page again"},
            },
        )
        audit = home / "audit.jsonl"
        client = self.client(
            home, "--write", "--allow-screenshot", "--audit", str(audit),
            "--allow-site", "HTTPS://Example.com:443/", "--allow-site", "http://localhost:3000",
        )
        typed = self.call(client, "type", tabId=7, ref="ab-1", text="hello", submit=True)
        self.assertEqual(json.loads(typed["result"]["content"][0]["text"]), {"typed": True})
        request = host.requests[0]
        self.assertEqual(request["method"], "type")
        self.assertEqual(request["sites"], ["http://localhost:3000", SITE])
        self.assertEqual(
            request["params"], {"tabId": 7, "ref": "ab-1", "text": "hello", "submit": True}
        )
        self.assertGreater(request["deadline"], time.time() * 1000)

        image = self.call(client, "screenshot", tabId=7)["result"]["content"][0]
        self.assertEqual(image, {"type": "image", "data": "aGk=", "mimeType": "image/png"})

        failed = self.call(client, "read", tabId=7)["result"]
        self.assertTrue(failed["isError"])
        self.assertIn("read the page again", failed["content"][0]["text"])

        log = audit.read_text()
        self.assertIn("browser_type", log)
        for leak in ("hello", "ab-1", "example", "stale"):
            self.assertNotIn(leak, log)

    def test_all_sites_and_blocks_travel_where_an_old_extension_cannot_misread_them(self) -> None:
        home = short_home(self)
        host = FakeHost(home, {"tabs": {"ok": True, "result": {"tabs": []}}})
        for flags, rules in [
            (["--allow-all-sites"], {"allSites": True, "sites": [], "blocked": []}),
            (
                ["--allow-site", SITE, "--block-site", "PayPal.com."],
                {"allSites": False, "sites": [SITE], "blocked": ["paypal.com"]},
            ),
        ]:
            self.call(self.client(home, *flags), "tabs")
            self.assertEqual(host.requests[-1]["rules"], rules)
            # An extension without `rules` sees no allowed site.
            self.assertEqual(host.requests[-1]["sites"], [])

        blocks_only = self.client(home, "--block-site", "paypal.com")
        result = self.call(blocks_only, "tabs")["result"]
        self.assertTrue(result["isError"])
        self.assertIn("--allow-all-sites", result["content"][0]["text"])
        self.assertEqual(len(host.requests), 2)

        broken = MCPClient(["--allow-all-sites", "--block-site", "https://paypal.com"])
        code, stdout, _ = broken.close()
        self.assertEqual(code, 2)
        self.assertIn(b"--block-site requires a bare host name", stdout)

    def test_native_host_relays_between_the_socket_and_chrome(self) -> None:
        home = short_home(self)
        host = subprocess.Popen(
            [str(find_binary()), EXTENSION_ORIGIN],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            env={**os.environ, "HOME": str(home)},
        )
        self.addCleanup(host.stdout.close)
        self.addCleanup(host.kill)
        path = home / ".friday/browser.sock"
        deadline = time.monotonic() + 5
        while not path.exists():
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.02)

        client = self.client(home, "--allow-site", SITE)
        client.send(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": "friday_browser_tabs", "arguments": {}},
            }
        )
        # This test plays Chrome on the host's stdio.
        forwarded = read_frame(host.stdout)
        self.assertEqual(forwarded["method"], "tabs")
        write_frame(host.stdin, {"id": forwarded["id"], "ok": True, "result": {"tabs": []}})
        result = client.read_message()["result"]
        self.assertEqual(json.loads(result["content"][0]["text"]), {"tabs": []})

        host.stdin.close()
        self.assertEqual(host.wait(timeout=5), 0)
        self.assertFalse(path.exists())


class SetupTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.tempdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tempdir.cleanup)
        base = Path(self.tempdir.name)
        self.home = base / "home"
        self.home.mkdir()
        self.bin_dir = base / "bin"
        self.bin_dir.mkdir()
        self.stub_state = base / "stub-state.json"
        self.stub_log = base / "stub-log.jsonl"
        self.stub_state.write_text("{}", encoding="utf-8")
        self.stub_log.write_text("", encoding="utf-8")
        self.write_stub_cli("claude")
        self.write_stub_cli("codex")
        self.binary = find_binary()
        self.env = {
            **os.environ,
            "HOME": str(self.home),
            "PATH": f"{self.bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin",
            "FRIDAY_STUB_STATE": str(self.stub_state),
            "FRIDAY_STUB_LOG": str(self.stub_log),
        }

    def write_stub_cli(self, name: str) -> None:
        script = f"""#!{sys.executable}
import json, os, sys
from pathlib import Path
cli = Path(sys.argv[0]).name
args = sys.argv[1:]
log = Path(os.environ["FRIDAY_STUB_LOG"])
with log.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps([cli] + args) + "\\n")
state_path = Path(os.environ["FRIDAY_STUB_STATE"])
state = json.loads(state_path.read_text() or "{{}}")
def save():
    state_path.write_text(json.dumps(state))
if args[:2] == ["mcp", "get"]:
    name = args[-1]
    if name not in state:
        sys.stderr.write("No MCP server found\\n")
        sys.exit(1)
    entry = state[name]
    if "--json" in args:
        print(json.dumps({{"name": name, "transport": {{"type": "stdio", "command": entry["command"], "args": entry["args"]}}}}))
    else:
        print(f"{{name}}:\\n  Scope: User config\\n  Type: stdio\\n  Command: {{entry['command']}}\\n  Args: {{' '.join(entry['args'])}}")
    sys.exit(0)
if args[:2] == ["mcp", "add"]:
    rest = args[2:]
    i = 0
    if rest[:1] == ["--scope"]:
        i = 2
    name = rest[i]
    if rest[i + 1] != "--":
        sys.stderr.write("missing --\\n")
        sys.exit(2)
    command = rest[i + 2]
    command_args = rest[i + 3:]
    if name in state:
        sys.stderr.write("already exists\\n")
        sys.exit(1)
    state[name] = {{"command": command, "args": command_args}}
    save()
    print("added")
    sys.exit(0)
if args[:2] == ["mcp", "remove"]:
    rest = args[2:]
    if rest[:1] == ["--scope"]:
        rest = rest[2:]
    name = rest[0]
    if name not in state:
        sys.stderr.write("No MCP server found\\n")
        sys.exit(1)
    del state[name]
    save()
    print("removed")
    sys.exit(0)
sys.stderr.write("unexpected stub call\\n")
sys.exit(2)
"""
        path = self.bin_dir / name
        path.write_text(script, encoding="utf-8")
        path.chmod(0o755)

    def run_setup(self, *args: str, cwd: Path | None = None, check: bool = False) -> subprocess.CompletedProcess:
        result = subprocess.run(
            [str(self.binary), "setup", *args],
            cwd=str(cwd or self.tempdir.name),
            env=self.env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        if check:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def json_lines(self, result: subprocess.CompletedProcess) -> list[dict]:
        return [json.loads(line) for line in result.stdout.splitlines() if line.strip()]

    def stub_calls(self) -> list[list[str]]:
        lines = self.stub_log.read_text(encoding="utf-8").splitlines()
        return [json.loads(line) for line in lines if line.strip()]

    def stub_state_data(self) -> dict:
        return json.loads(self.stub_state.read_text(encoding="utf-8"))

    def test_cursor_merge_preserves_other_config_idempotent_conflict_remove(self) -> None:
        config_path = self.home / ".cursor" / "mcp.json"
        config_path.parent.mkdir(parents=True)
        original = {
            "theme": "dark",
            "mcpServers": {"other": {"command": "/usr/bin/other", "args": ["serve"]}},
        }
        config_path.write_text(json.dumps(original), encoding="utf-8")

        dry = self.run_setup("cursor", "--dry-run", check=True)
        self.assertEqual(self.json_lines(dry)[0]["action"], "would-add")
        self.assertEqual(json.loads(config_path.read_text()), original)

        added = self.run_setup("cursor", check=True)
        self.assertEqual(self.json_lines(added)[0]["action"], "added")
        self.assertEqual(config_path.stat().st_mode & 0o777, 0o600)
        merged = json.loads(config_path.read_text())
        self.assertEqual(merged["theme"], "dark")
        self.assertEqual(merged["mcpServers"]["other"], original["mcpServers"]["other"])
        friday = merged["mcpServers"]["friday"]
        self.assertEqual(friday["command"], str(self.binary))
        self.assertTrue(os.path.isabs(friday["command"]))
        self.assertEqual(friday["args"], ["mcp"])

        snapshot = config_path.read_text()
        again = self.run_setup("cursor", check=True)
        self.assertEqual(self.json_lines(again)[0]["action"], "unchanged")
        self.assertEqual(config_path.read_text(), snapshot)

        conflict = self.run_setup("cursor", "--write", "--allow-bundle", "com.example.fixture")
        self.assertNotEqual(conflict.returncode, 0)
        self.assertEqual(config_path.read_text(), snapshot)

        forced = self.run_setup(
            "cursor", "--write", "--allow-bundle", "com.example.fixture", "--force", check=True
        )
        self.assertEqual(self.json_lines(forced)[0]["action"], "updated")
        updated = json.loads(config_path.read_text())
        self.assertEqual(
            updated["mcpServers"]["friday"]["args"],
            ["mcp", "--write", "--allow-bundle", "com.example.fixture"],
        )
        self.assertEqual(updated["mcpServers"]["other"], original["mcpServers"]["other"])

        removed = self.run_setup("remove", "cursor", check=True)
        self.assertEqual(self.json_lines(removed)[0]["action"], "removed")
        after_remove = json.loads(config_path.read_text())
        self.assertEqual(after_remove["theme"], "dark")
        self.assertNotIn("friday", after_remove["mcpServers"])
        self.assertEqual(after_remove["mcpServers"]["other"], original["mcpServers"]["other"])

        absent = self.run_setup("cursor", "--remove", check=True)
        self.assertEqual(self.json_lines(absent)[0]["action"], "absent")

    def test_cursor_invalid_json_is_not_overwritten(self) -> None:
        config_path = self.home / ".cursor" / "mcp.json"
        config_path.parent.mkdir(parents=True)
        config_path.write_text("{broken", encoding="utf-8")
        result = self.run_setup("cursor")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(config_path.read_text(), "{broken")

    def test_claude_setup_uses_cli_idempotently_and_removes(self) -> None:
        dry = self.run_setup("claude", "--dry-run", check=True)
        self.assertEqual(self.json_lines(dry)[0]["action"], "would-add")
        should_have_no_add = [call for call in self.stub_calls() if call[:3] == ["claude", "mcp", "add"]]
        self.assertEqual(should_have_no_add, [])

        added = self.run_setup("claude", check=True)
        self.assertEqual(self.json_lines(added)[0]["action"], "added")
        state = self.stub_state_data()
        self.assertEqual(state["friday"]["command"], str(self.binary))
        self.assertEqual(state["friday"]["args"], ["mcp"])
        add_calls = [call for call in self.stub_calls() if call[:3] == ["claude", "mcp", "add"]]
        self.assertEqual(
            add_calls[-1],
            ["claude", "mcp", "add", "--scope", "user", "friday", "--", str(self.binary), "mcp"],
        )

        again = self.run_setup("claude", check=True)
        self.assertEqual(self.json_lines(again)[0]["action"], "unchanged")
        add_calls_after = [call for call in self.stub_calls() if call[:3] == ["claude", "mcp", "add"]]
        self.assertEqual(len(add_calls_after), len(add_calls))

        conflict = self.run_setup("claude", "--allow-screenshot")
        self.assertNotEqual(conflict.returncode, 0)

        forced = self.run_setup("claude", "--allow-screenshot", "--force", check=True)
        self.assertEqual(self.json_lines(forced)[0]["action"], "updated")
        state = self.stub_state_data()
        self.assertEqual(state["friday"]["args"], ["mcp", "--allow-screenshot"])

        removed = self.run_setup("remove", "claude", check=True)
        self.assertEqual(self.json_lines(removed)[0]["action"], "removed")
        self.assertNotIn("friday", self.stub_state_data())

        absent = self.run_setup("remove", "claude", check=True)
        self.assertEqual(self.json_lines(absent)[0]["action"], "absent")

    def test_codex_setup_uses_json_probe_and_keeps_args(self) -> None:
        added = self.run_setup("codex", "--write", "--allow-bundle", "com.example.app", check=True)
        self.assertEqual(self.json_lines(added)[0]["action"], "added")
        state = self.stub_state_data()
        self.assertEqual(state["friday"]["command"], str(self.binary))
        self.assertEqual(
            state["friday"]["args"], ["mcp", "--write", "--allow-bundle", "com.example.app"]
        )
        add_calls = [call for call in self.stub_calls() if call[:3] == ["codex", "mcp", "add"]]
        self.assertEqual(
            add_calls[-1][:6],
            ["codex", "mcp", "add", "friday", "--", str(self.binary)],
        )

        again = self.run_setup("codex", "--write", "--allow-bundle", "com.example.app", check=True)
        self.assertEqual(self.json_lines(again)[0]["action"], "unchanged")

        removed = self.run_setup("remove", "codex", check=True)
        self.assertEqual(self.json_lines(removed)[0]["action"], "removed")
        self.assertNotIn("friday", self.stub_state_data())

    def test_t3_emits_only_tool_payload(self) -> None:
        added = self.run_setup("t3", check=True)
        self.assertEqual(len(added.stdout.splitlines()), 1)
        payload = json.loads(added.stdout)
        self.assertEqual(set(payload), {"name", "server"})
        self.assertEqual(payload["name"], "friday")
        self.assertEqual(payload["server"]["command"], str(self.binary))
        self.assertTrue(os.path.isabs(payload["server"]["command"]))
        self.assertEqual(payload["server"]["args"], ["mcp"])

        with_policy = self.run_setup("t3", "--allow-screenshot", check=True)
        payload = json.loads(with_policy.stdout)
        self.assertEqual(payload["server"]["args"], ["mcp", "--allow-screenshot"])

        removed = self.run_setup("t3", "--remove", check=True)
        self.assertEqual(json.loads(removed.stdout), {"name": "friday", "server": None})

    def test_browser_manifest_is_idempotent_guards_conflicts_and_is_removed(self) -> None:
        manifest = (
            self.home / "Library/Application Support/Google/Chrome/NativeMessagingHosts"
            / "com.padollabs.friday.json"
        )
        dry = self.run_setup("browser", "--dry-run", check=True)
        self.assertEqual(self.json_lines(dry)[0]["action"], "would-add")
        self.assertFalse(manifest.exists())

        added = self.json_lines(self.run_setup("browser", check=True))[0]
        self.assertEqual(added["action"], "added")
        self.assertIn(str(ROOT / "extension"), added["detail"])
        self.assertEqual(manifest.stat().st_mode & 0o777, 0o600)
        data = json.loads(manifest.read_text())
        self.assertEqual(data["path"], str(self.binary))
        self.assertEqual(data["allowed_origins"], [EXTENSION_ORIGIN])
        again = self.run_setup("browser", check=True)
        self.assertEqual(self.json_lines(again)[0]["action"], "unchanged")

        manifest.write_text("{}")
        self.assertNotEqual(self.run_setup("browser").returncode, 0)
        self.assertEqual(manifest.read_text(), "{}")
        forced = self.run_setup("browser", "--force", check=True)
        self.assertEqual(self.json_lines(forced)[0]["action"], "updated")

        removed = self.run_setup("remove", "browser", check=True)
        self.assertEqual(self.json_lines(removed)[0]["action"], "removed")
        self.assertFalse(manifest.exists())

    def test_allow_site_is_passed_to_clients(self) -> None:
        result = self.run_setup("t3", "--write", "--allow-site", SITE, check=True)
        self.assertEqual(
            json.loads(result.stdout)["server"]["args"],
            ["mcp", "--write", "--allow-site", SITE],
        )
        self.assertNotEqual(self.run_setup("t3", "--allow-site", "*.example.com").returncode, 0)

    def test_all_sites_and_block_flags_are_passed_to_clients(self) -> None:
        flags = ["--write", "--allow-all-sites", "--block-site", "paypal.com"]
        for target in ("claude", "codex", "cursor"):
            self.run_setup(target, *flags, "--force", check=True)
            if target == "cursor":
                config = json.loads((self.home / ".cursor/mcp.json").read_text())
                args = config["mcpServers"]["friday"]["args"]
            else:
                args = self.stub_state_data()["friday"]["args"]
            self.assertEqual(args, ["mcp", *flags], target)
        payload = json.loads(self.run_setup("t3", *flags, check=True).stdout)
        self.assertEqual(payload["server"]["args"], ["mcp", *flags])
        self.assertNotEqual(self.run_setup("t3", "--block-site", "a.com/x").returncode, 0)

    def test_policy_requires_bundle_for_write(self) -> None:
        result = self.run_setup("t3", "--write")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("allow-bundle", (result.stdout + result.stderr).lower())

    def test_skill_installs_standalone_from_other_cwd_and_handles_conflict(self) -> None:
        other_cwd = Path(self.tempdir.name) / "elsewhere"
        other_cwd.mkdir()
        expected = (ROOT / ".agents/skills/friday/SKILL.md").read_text(encoding="utf-8")

        dry = self.run_setup("skill", "--dry-run", cwd=other_cwd, check=True)
        self.assertEqual(self.json_lines(dry)[0]["action"], "would-add")
        target = self.home / ".agents/skills/friday/SKILL.md"
        self.assertFalse(target.exists())

        added = self.run_setup("skill", cwd=other_cwd, check=True)
        self.assertEqual(self.json_lines(added)[0]["action"], "added")
        self.assertEqual(target.read_text(encoding="utf-8"), expected)

        again = self.run_setup("skill", cwd=other_cwd, check=True)
        self.assertEqual(self.json_lines(again)[0]["action"], "unchanged")

        target.write_text("custom content\n", encoding="utf-8")
        conflict = self.run_setup("skill", cwd=other_cwd)
        self.assertNotEqual(conflict.returncode, 0)
        self.assertEqual(target.read_text(encoding="utf-8"), "custom content\n")

        forced = self.run_setup("skill", "--force", cwd=other_cwd, check=True)
        self.assertEqual(self.json_lines(forced)[0]["action"], "updated")
        self.assertEqual(target.read_text(encoding="utf-8"), expected)

        claude_target = self.home / ".claude/skills/friday/SKILL.md"
        both = self.run_setup("skill", "--claude", cwd=other_cwd, check=True)
        self.assertEqual(
            [line["action"] for line in self.json_lines(both)], ["unchanged", "added"]
        )
        self.assertEqual(claude_target.read_text(encoding="utf-8"), expected)

        removed = self.run_setup("remove", "skill", "--claude", check=True)
        self.assertEqual(
            [line["action"] for line in self.json_lines(removed)], ["removed", "removed"]
        )
        self.assertFalse(target.exists())
        self.assertFalse(claude_target.exists())

        absent = self.run_setup("remove", "skill", check=True)
        self.assertEqual(self.json_lines(absent)[0]["action"], "absent")

    def test_doctor_reports_nonprompting_permission_status(self) -> None:
        result = self.run_setup("doctor", check=True)
        data = json.loads(result.stdout)
        self.assertIsInstance(data["accessibility"], bool)
        self.assertIsInstance(data["screenRecording"], bool)
        self.assertEqual(data["binary"], str(self.binary))
        self.assertIn("clients", data)
        self.assertIn("skills", data)
        self.assertEqual(data["browser"], {"manifestInstalled": False, "hostReachable": False})
        self.assertEqual(result.stderr, "")


if __name__ == "__main__":
    unittest.main(verbosity=2)
