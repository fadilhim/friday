#!/usr/bin/env python3
"""Stdlib integration tests for the friday MCP server and setup CLI."""

from __future__ import annotations

import itertools
import json
import os
import select
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WRITE_FLAGS = ["--write", "--allow-bundle", "com.example.fixture"]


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
        command = [str(find_binary()), "mcp"] + (arguments or [])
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
        """Ends the session. The returned stdout includes output that was read but not consumed."""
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
        unread, self.buffer = self.buffer + (stdout or b""), b""
        return self.process.returncode, unread, stderr or b""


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
            },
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

        # The notification alone does not stand in for an initialize request.
        client.notify("notifications/initialized")
        response = client.request(9, "tools/list")
        self.assertEqual(response["error"]["code"], -32002)
        client.initialize()
        self.assertIn("tools", client.request(10, "tools/list")["result"])
        client.close()

    def test_app_tool_schemas(self) -> None:
        client = self.make_client()
        client.initialize()
        tools = {tool["name"]: tool for tool in client.request(2, "tools/list")["result"]["tools"]}

        apps_schema = tools["friday_apps"]["inputSchema"]
        self.assertEqual(apps_schema["type"], "object")
        self.assertIs(apps_schema["additionalProperties"], False)

        for name in ("friday_inspect", "friday_act", "friday_batch", "friday_scroll", "friday_screenshot"):
            schema = tools[name]["inputSchema"]
            self.assertEqual(schema["type"], "object", name)
            self.assertEqual(schema["properties"]["pid"]["type"], "integer", name)
            self.assertEqual(schema["properties"]["window"]["type"], "string", name)

        screenshot_properties = tools["friday_screenshot"]["inputSchema"]["properties"]
        self.assertEqual(set(screenshot_properties), {"pid", "window"})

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

        invalid_calls = [
            ("friday_nope", {}),
            ("friday_screenshot", {"pid": 1, "window": "x", "path": "/tmp/x.png"}),
            ("friday_inspect", {"pid": 0, "window": ""}),
            ("friday_act", {"pid": 1, "window": "missing", "step": {"op": "press", "role": "button"}}),
        ]
        for pid in (9223372036854775808, 1e300, 2147483648, 1.5):
            invalid_calls.append(("friday_inspect", {"pid": pid, "window": "x"}))
        for request_id, (name, arguments) in enumerate(invalid_calls, start=2):
            with self.subTest(name=name, arguments=arguments):
                response = client.request(request_id, "tools/call", {"name": name, "arguments": arguments})
                self.assertEqual(response["error"]["code"], -32602)
        self.assertEqual(client.request("alive", "ping")["result"], {})
        client.close()

    def test_numbers_are_not_booleans_and_pages_are_limited_to_20(self) -> None:
        client = self.make_client()
        client.initialize()
        target = {"pid": 2147483646, "window": "x"}
        expect = {"op": "expect", "role": "checkbox", "label": "Go"}
        ids = itertools.count(2)

        def call(name: str, **arguments: object) -> dict:
            params = {"name": name, "arguments": {**target, **arguments}}
            return client.request(next(ids), "tools/call", params)

        for step in (
            {**expect, "checked": 1},
            {**expect, "enabled": 0},
            {"op": "scroll", "pages": 20.5},
        ):
            with self.subTest(step=step):
                self.assertEqual(call("friday_act", step=step)["error"]["code"], -32602)
                self.assertEqual(call("friday_batch", steps=[step])["error"]["code"], -32602)
        self.assertEqual(call("friday_scroll", pages=20.5)["error"]["code"], -32602)

        # Valid values get past validation, to the read-only policy.
        for response in (
            call("friday_act", step={**expect, "checked": True, "enabled": False}),
            call("friday_act", step={"op": "scroll", "pages": 20}),
            call("friday_scroll", pages=20),
        ):
            self.assertTrue(response["result"]["isError"])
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
        self.assertEqual(client.buffer + client.process.stdout.read(), b"")
        if client.process.stderr:
            client.process.stderr.close()


# Stands in for `claude` and `codex`, on the config files the real ones keep under HOME, or under
# CLAUDE_CONFIG_DIR and CODEX_HOME when set.
# FRIDAY_STUB_REJECT makes `mcp add` fail when that argument is present.
STUB_CLI = r"""
import json, os, sys
from pathlib import Path

cli, args = Path(sys.argv[0]).name, sys.argv[1:]
with open(os.environ["FRIDAY_STUB_LOG"], "a", encoding="utf-8") as log:
    log.write(json.dumps([cli] + args) + "\n")
home = Path(os.environ["HOME"])
if cli == "claude":
    config = Path(os.environ.get("CLAUDE_CONFIG_DIR", home)) / ".claude.json"
else:
    config = Path(os.environ.get("CODEX_HOME", home / ".codex")) / "config.toml"
text = config.read_text() if config.exists() else ""

def fail(message, code=1):
    sys.exit(print(message, file=sys.stderr) or code)

def save(entry):
    if cli == "claude":
        root = json.loads(text or "{}")
        servers = root.setdefault("mcpServers", {})
        servers.pop("friday", None)
        if entry:
            servers["friday"] = {"type": "stdio", **entry, "env": {}}
        config.write_text(json.dumps(root))
    else:
        config.parent.mkdir(exist_ok=True)
        lines = [f"{key} = {json.dumps(value)}" for key, value in (entry or {}).items()]
        config.write_text("\n".join(["[mcp_servers.friday]", *lines, ""]) if entry else "")

if cli == "claude":
    current = json.loads(text or "{}").get("mcpServers", {}).get("friday")
    scope = ["--scope", "user"]
else:
    pairs = [line.split(" = ", 1) for line in text.splitlines() if " = " in line]
    current = {key: json.loads(value) for key, value in pairs}
    scope = []
add = ["mcp", "add", *scope, "friday", "--"]

if cli == "codex" and args == ["mcp", "get", "--json", "friday"]:
    if not current:
        fail("Error: No MCP server named 'friday' found.")
    transport = {"type": "stdio", "command": current["command"], "args": current["args"]}
    print(json.dumps({"name": "friday", "transport": transport}))
elif args[: len(add)] == add:
    # Codex replaces an existing entry; Claude refuses.
    if cli == "claude" and current:
        fail("MCP server friday already exists in user config")
    if os.environ.get("FRIDAY_STUB_REJECT") in args:
        fail("rejected by the stub")
    command, *arguments = args[len(add) :]
    save({"command": command, "args": arguments})
elif args == ["mcp", "remove", *scope, "friday"]:
    if not current:
        fail("No MCP server found")
    save(None)
else:
    fail("unexpected stub call", 2)
"""


class SetupTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.tempdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tempdir.cleanup)
        base = Path(self.tempdir.name)
        self.home = base / "home"
        self.home.mkdir()
        self.bin_dir = base / "bin"
        self.bin_dir.mkdir()
        self.stub_log = base / "stub-log.jsonl"
        self.stub_log.write_text("", encoding="utf-8")
        for name in ("claude", "codex"):
            stub = self.bin_dir / name
            stub.write_text(f"#!{sys.executable}\n{STUB_CLI}", encoding="utf-8")
            stub.chmod(0o755)
        self.binary = find_binary()
        self.env = {
            **os.environ,
            "HOME": str(self.home),
            "PATH": f"{self.bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin",
            "FRIDAY_STUB_LOG": str(self.stub_log),
        }
        # Either would point setup at the developer's real config instead of HOME.
        for name in ("CLAUDE_CONFIG_DIR", "CODEX_HOME"):
            self.env.pop(name, None)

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

    def registered(self, client: str) -> dict | None:
        """The friday entry in one client's config file."""
        if client == "codex":
            directory = Path(self.env.get("CODEX_HOME", self.home / ".codex"))
            lines = (directory / "config.toml").read_text(encoding="utf-8").splitlines()
            pairs = [line.split(" = ", 1) for line in lines if " = " in line]
            return {key: json.loads(value) for key, value in pairs} or None
        path = self.home / ".cursor/mcp.json"
        if client == "claude":
            path = Path(self.env.get("CLAUDE_CONFIG_DIR", self.home)) / ".claude.json"
        return json.loads(path.read_text(encoding="utf-8"))["mcpServers"].get("friday")

    def assert_binary(self, command: str) -> None:
        # Foundation may spell /private/tmp as /tmp.
        self.assertTrue(Path(command).is_absolute())
        self.assertEqual(Path(command).resolve(), self.binary)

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
        self.assert_binary(friday["command"])
        self.assertEqual(friday["args"], ["mcp"])

        snapshot = config_path.read_text()
        again = self.run_setup("cursor", check=True)
        self.assertEqual(self.json_lines(again)[0]["action"], "unchanged")
        self.assertEqual(config_path.read_text(), snapshot)

        conflict = self.run_setup("cursor", "--write", "--allow-bundle", "com.example.fixture")
        self.assertNotEqual(conflict.returncode, 0)
        self.assertEqual(config_path.read_text(), snapshot)

        forced = self.run_setup(
            "cursor", *WRITE_FLAGS, "--force", check=True
        )
        self.assertEqual(self.json_lines(forced)[0]["action"], "updated")
        updated = json.loads(config_path.read_text())
        self.assertEqual(
            updated["mcpServers"]["friday"]["args"],
            ["mcp", *WRITE_FLAGS],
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

    def test_cursor_non_object_entry_is_a_conflict_not_a_crash(self) -> None:
        config_path = self.home / ".cursor" / "mcp.json"
        config_path.parent.mkdir(parents=True)
        for entry in ("text", 1, True, None):
            with self.subTest(entry=entry):
                original = json.dumps({"mcpServers": {"friday": entry}})
                config_path.write_text(original, encoding="utf-8")
                conflict = self.run_setup("cursor")
                # A negative code means a signal, such as an uncaught Objective-C exception.
                self.assertGreater(conflict.returncode, 0, conflict.stderr)
                self.assertIn("--force", conflict.stdout + conflict.stderr)
                self.assertEqual(config_path.read_text(), original)

                self.run_setup("cursor", "--force", check=True)
                friday = json.loads(config_path.read_text())["mcpServers"]["friday"]
                self.assert_binary(friday["command"])
                self.assertEqual(friday["args"], ["mcp"])

    def test_remove_refuses_directories_and_keeps_their_contents(self) -> None:
        skill = self.home / ".agents/skills/friday/SKILL.md"
        skill.mkdir(parents=True)
        kept = skill / "keep.txt"
        kept.write_text("mine", encoding="utf-8")
        self.assertGreater(self.run_setup("remove", "skill", "--force").returncode, 0)
        self.assertEqual(kept.read_text(encoding="utf-8"), "mine")

    def test_skill_remove_keeps_other_files_in_its_folder(self) -> None:
        self.run_setup("skill", check=True)
        folder = self.home / ".agents/skills/friday"
        kept = folder / "notes.md"
        kept.write_text("mine", encoding="utf-8")
        self.run_setup("remove", "skill", check=True)
        self.assertEqual(list(folder.iterdir()), [kept])

    def test_claude_setup_uses_cli_idempotently_and_removes(self) -> None:
        dry = self.run_setup("claude", "--dry-run", check=True)
        self.assertEqual(self.json_lines(dry)[0]["action"], "would-add")
        should_have_no_add = [call for call in self.stub_calls() if call[:3] == ["claude", "mcp", "add"]]
        self.assertEqual(should_have_no_add, [])

        added = self.run_setup("claude", check=True)
        self.assertEqual(self.json_lines(added)[0]["action"], "added")
        add_calls = [call for call in self.stub_calls() if call[:3] == ["claude", "mcp", "add"]]
        self.assertEqual(len(add_calls), 1)
        self.assertEqual(add_calls[0][:7], ["claude", "mcp", "add", "--scope", "user", "friday", "--"])
        self.assert_binary(add_calls[0][7])
        self.assertEqual(add_calls[0][8:], ["mcp"])

        again = self.run_setup("claude", check=True)
        self.assertEqual(self.json_lines(again)[0]["action"], "unchanged")
        add_calls_after = [call for call in self.stub_calls() if call[:3] == ["claude", "mcp", "add"]]
        self.assertEqual(len(add_calls_after), len(add_calls))

        conflict = self.run_setup("claude", "--allow-screenshot")
        self.assertNotEqual(conflict.returncode, 0)

        forced = self.run_setup("claude", "--allow-screenshot", *WRITE_FLAGS, "--force", check=True)
        self.assertEqual(self.json_lines(forced)[0]["action"], "updated")
        self.assertEqual(
            self.registered("claude")["args"], ["mcp", "--allow-screenshot", *WRITE_FLAGS]
        )

        removed = self.run_setup("remove", "claude", check=True)
        self.assertEqual(self.json_lines(removed)[0]["action"], "removed")
        self.assertIsNone(self.registered("claude"))

        absent = self.run_setup("remove", "claude", check=True)
        self.assertEqual(self.json_lines(absent)[0]["action"], "absent")

    def test_codex_setup_preserves_policy_and_removes(self) -> None:
        flags = [*WRITE_FLAGS, "--allow-bundle", "com.example.app"]
        added = self.run_setup("codex", *flags, check=True)
        self.assertEqual(self.json_lines(added)[0]["action"], "added")
        add_calls = [call for call in self.stub_calls() if call[:3] == ["codex", "mcp", "add"]]
        self.assertEqual(len(add_calls), 1)
        self.assertEqual(add_calls[0][:5], ["codex", "mcp", "add", "friday", "--"])
        self.assert_binary(add_calls[0][5])
        self.assertEqual(add_calls[0][6:], ["mcp", *flags])

        again = self.run_setup("codex", *flags, check=True)
        self.assertEqual(self.json_lines(again)[0]["action"], "unchanged")

        removed = self.run_setup("remove", "codex", check=True)
        self.assertEqual(self.json_lines(removed)[0]["action"], "removed")
        self.assertIsNone(self.registered("codex"))
        self.assertIn(["codex", "mcp", "get", "--json", "friday"], self.stub_calls())

    def test_codex_force_replaces_in_one_write(self) -> None:
        self.run_setup("codex", check=True)
        self.assertNotEqual(self.run_setup("codex", "--allow-screenshot").returncode, 0)
        self.assertEqual(self.registered("codex")["args"], ["mcp"])

        forced = self.run_setup("codex", "--allow-screenshot", "--force", check=True)
        self.assertEqual(self.json_lines(forced)[0]["action"], "updated")
        self.assertEqual(self.registered("codex")["args"], ["mcp", "--allow-screenshot"])
        self.assertNotIn(["codex", "mcp", "remove", "friday"], self.stub_calls())

    def test_claude_failed_replacement_restores_the_previous_entry(self) -> None:
        self.run_setup("claude", "--audit", "/tmp/my audit.jsonl", check=True)
        before = self.registered("claude")
        self.env["FRIDAY_STUB_REJECT"] = "--allow-screenshot"
        failed = self.run_setup("claude", "--allow-screenshot", "--force")
        self.assertGreater(failed.returncode, 0)
        self.assertIn("restored", failed.stdout + failed.stderr)
        self.assertIn(["claude", "mcp", "remove", "--scope", "user", "friday"], self.stub_calls())
        self.assertEqual(self.registered("claude"), before)

    def test_force_refuses_to_drop_other_client_settings(self) -> None:
        self.run_setup("claude", check=True)
        self.run_setup("codex", check=True)
        claude = self.home / ".claude.json"
        root = json.loads(claude.read_text())
        root["mcpServers"]["friday"]["env"] = {"KEY": "value"}
        claude.write_text(json.dumps(root))
        codex = self.home / ".codex/config.toml"
        codex.write_text(codex.read_text() + "startup_timeout_sec = 20\n")
        for target, path, setting in [
            ("claude", claude, "env"),
            ("codex", codex, "startup_timeout_sec"),
        ]:
            with self.subTest(target=target):
                before = path.read_text()
                refused = self.run_setup(target, "--allow-screenshot", "--force")
                self.assertGreater(refused.returncode, 0)
                self.assertIn(setting, refused.stdout + refused.stderr)
                self.assertEqual(path.read_text(), before)

    def test_client_arguments_with_spaces_are_recognized(self) -> None:
        for target in ("claude", "codex"):
            with self.subTest(target=target):
                flags = ("--audit", "/tmp/my audit.jsonl")
                self.run_setup(target, *flags, check=True)
                self.assertEqual(self.registered(target)["args"], ["mcp", *flags])
                again = self.run_setup(target, *flags, check=True)
                self.assertEqual(self.json_lines(again)[0]["action"], "unchanged")

    def test_client_config_directory_overrides_are_respected(self) -> None:
        for target, variable in [("claude", "CLAUDE_CONFIG_DIR"), ("codex", "CODEX_HOME")]:
            with self.subTest(target=target):
                self.run_setup(target, check=True)
                directory = self.home / f"other {target}"
                directory.mkdir()
                self.env[variable] = str(directory)
                # The default location already has an entry, so only the override reads as absent.
                for flags, expected in [
                    ((), "added"),
                    ((), "unchanged"),
                    (("--allow-screenshot", "--force"), "updated"),
                ]:
                    result = self.run_setup(target, *flags, check=True)
                    self.assertEqual(self.json_lines(result)[0]["action"], expected)
                self.assertEqual(self.registered(target)["args"], ["mcp", "--allow-screenshot"])

    def test_claude_setup_ignores_entries_in_other_scopes(self) -> None:
        local = {"/some/project": {"mcpServers": {"friday": {"command": "/other", "args": []}}}}
        claude = self.home / ".claude.json"
        claude.write_text(json.dumps({"projects": local}))
        added = self.run_setup("claude", check=True)
        self.assertEqual(self.json_lines(added)[0]["action"], "added")
        self.assertEqual(json.loads(claude.read_text())["projects"], local)

    def test_t3_emits_only_tool_payload(self) -> None:
        added = self.run_setup("t3", check=True)
        self.assertEqual(len(added.stdout.splitlines()), 1)
        payload = json.loads(added.stdout)
        self.assertEqual(set(payload), {"name", "server"})
        self.assertEqual(payload["name"], "friday")
        self.assert_binary(payload["server"]["command"])
        self.assertEqual(payload["server"]["args"], ["mcp"])

        with_policy = self.run_setup("t3", "--allow-screenshot", check=True)
        payload = json.loads(with_policy.stdout)
        self.assertEqual(payload["server"]["args"], ["mcp", "--allow-screenshot"])

        removed = self.run_setup("t3", "--remove", check=True)
        self.assertEqual(json.loads(removed.stdout), {"name": "friday", "server": None})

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
        self.assertFalse(target.parent.exists())
        self.assertFalse(claude_target.parent.exists())

        absent = self.run_setup("remove", "skill", check=True)
        self.assertEqual(self.json_lines(absent)[0]["action"], "absent")

    def test_doctor_reports_nonprompting_permission_status(self) -> None:
        result = self.run_setup("doctor", check=True)
        data = json.loads(result.stdout)
        self.assertIsInstance(data["accessibility"], bool)
        self.assertIsInstance(data["screenRecording"], bool)
        self.assert_binary(data["binary"])
        self.assertIn("clients", data)
        self.assertIn("skills", data)
        self.assertEqual(result.stderr, "")


if __name__ == "__main__":
    unittest.main(verbosity=2)
