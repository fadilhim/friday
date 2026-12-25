#!/usr/bin/env python3
"""Stdlib integration tests for the F.R.I.D.A.Y MCP server and setup CLI."""

from __future__ import annotations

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


def find_binary() -> Path:
    configured = os.environ.get("FRIDAY_BIN")
    if configured:
        path = Path(configured)
        if path.is_file():
            return path.resolve()
        raise RuntimeError(f"FRIDAY_BIN does not exist: {configured}")
    for relative in (".build/debug/F.R.I.D.A.Y", ".build/release/F.R.I.D.A.Y"):
        path = ROOT / relative
        if path.is_file():
            return path.resolve()
    raise RuntimeError("build F.R.I.D.A.Y first or set FRIDAY_BIN")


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
        self.assertEqual(result.stderr, "")


if __name__ == "__main__":
    unittest.main(verbosity=2)
