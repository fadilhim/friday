#!/usr/bin/env python3
"""Live fixture checks and latency benchmark.

Launches the disposable fixture app, drives it through the CLI and MCP server, and
judges every step by the state file the fixture writes itself, not by driver exit codes.
Needs Accessibility and Screen Recording permission and an unlocked screen. The fixture
windows come to the front while it runs. Only the fixture process it started is killed.

    swift build -c release && ./scripts/build-fixture.sh && python3 scripts/benchmark.py
"""

from __future__ import annotations

import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BINARY = Path(os.environ.get("FRIDAY_BIN", ROOT / ".build/release/friday"))
APP = ROOT / ".build/fixtures/FixtureApp.app"
BUNDLE = "dev.friday.fixtures"
NATIVE = "F.R.I.D.A.Y Native Fixture"
WEB = "F.R.I.D.A.Y Web Fixture"
SAMPLES = 20

failures: list[str] = []


def check(name: str, passed: bool, detail: object = "") -> None:
    print(f"{'ok  ' if passed else 'FAIL'} {name}" + ("" if passed else f": {detail}"))
    if not passed:
        failures.append(name)


class Fixture:
    def __init__(self, directory: Path):
        self.state_path = directory / "state.json"

    def start(self) -> None:
        subprocess.run(["open", "-n", str(APP), "--args", "--state", str(self.state_path)], check=True)
        if not self.wait(lambda s: s["web"]["loaded"]):
            raise RuntimeError("fixture did not become ready")
        self.pid = self.state()["pid"]

    def stop(self) -> None:
        # The state path is unique to this run, so this works even if the fixture never
        # reported a pid, and cannot match another fixture.
        subprocess.run(["pkill", "-TERM", "-f", re.escape(str(self.state_path))], check=False)

    def state(self) -> dict:
        return json.loads(self.state_path.read_text())

    def wait(self, predicate, timeout: float = 10.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                if predicate(self.state()):
                    return True
            except (OSError, ValueError, KeyError, TypeError):
                pass
            time.sleep(0.05)
        return False


def cli(*arguments: str) -> tuple[int, dict]:
    result = subprocess.run([str(BINARY), *arguments], capture_output=True, text=True, timeout=60)
    return result.returncode, json.loads(result.stdout or "{}")


def batch(fixture: Fixture, window: str, *steps: dict, flags: tuple[str, ...] = ()) -> tuple[int, dict]:
    return cli(
        "batch", "--pid", str(fixture.pid), "--window", window, "--steps", json.dumps(steps), *flags
    )


def shows_fixture(tree: dict, fixture: Fixture, window: str) -> bool:
    """Whether an inspect result really holds this fixture window, password field included.

    Checks that something is absent from a tree need this, since an error has no content.
    """
    found = set()
    pending = list(tree.get("tree", []))
    while pending:
        node = pending.pop()
        found.add((node["role"], node.get("label")))
        pending += node.get("children", [])
    return (
        tree.get("pid") == fixture.pid
        and tree["window"]["title"] == window
        and {("AXButton", "Increment"), ("AXTextField", "Password")} <= found
    )


def step(op: str, role: str, label: str, **extra: object) -> dict:
    return {"op": op, "role": role, "label": label, **extra}


class MCP:
    def __init__(self, *arguments: str):
        self.process = subprocess.Popen(
            [str(BINARY), "mcp", *arguments], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
        )
        self.identifier = 0
        self.request("initialize", {"protocolVersion": "2025-06-18"})
        self.send({"method": "notifications/initialized"})

    def send(self, message: dict) -> None:
        self.process.stdin.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")
        self.process.stdin.flush()

    def request(self, method: str, params: dict) -> dict:
        self.identifier += 1
        self.send({"id": self.identifier, "method": method, "params": params})
        return json.loads(self.process.stdout.readline())

    def call(self, name: str, **arguments: object) -> dict:
        return self.request("tools/call", {"name": name, "arguments": arguments})["result"]

    def close(self) -> None:
        self.process.stdin.close()
        self.process.wait(timeout=10)
        self.process.stdout.close()


def tool_text(result: dict) -> str:
    return result["content"][0].get("text", "")


def tool_json(result: dict) -> dict:
    """The JSON a tool returned, or an empty dict when it returned a plain error message."""
    try:
        return json.loads(tool_text(result))
    except ValueError:
        return {}


def denied_with(result: dict, reason: str) -> bool:
    return result.get("isError") is True and reason in tool_text(result)


def native_checks(fixture: Fixture, directory: Path) -> None:
    before = fixture.state()["native"]
    audit = directory / "audit.jsonl"

    code, out = batch(fixture, NATIVE, step("press", "button", "Increment"), flags=("--dry-run",))
    time.sleep(0.2)
    check("dry run changes nothing", code == 0 and out.get("dryRun") and fixture.state()["native"] == before, out)

    code, out = batch(
        fixture,
        NATIVE,
        step("set", "textfield", "Email", value="case@example.invalid"),
        step("press", "checkbox", "Subscribe to offers"),
        step("expect", "checkbox", "Subscribe to offers", checked=True),
        step("select", "popupbutton", "Plan", value="Pro"),
        step("press", "button", "Increment"),
        # select could interrupt a user, and this fixture is in front.
        flags=("--audit", str(audit), "--foreground"),
    )
    done = fixture.wait(
        lambda s: s["native"]["email"] == "case@example.invalid"
        and s["native"]["checkboxChecked"]
        and s["native"]["popupValue"] == "Pro"
        and s["native"]["incrementCount"] == 1
    )
    check("native set, press, expect, select applied once", code == 0 and done, (out, fixture.state()))
    log = audit.read_text()
    private = ("case@", "Email", "Subscribe", "Increment", "Pro\"", NATIVE)
    check(
        "audit is owner-only, records the press and holds no content",
        audit.stat().st_mode & 0o777 == 0o600
        and any(json.loads(line).get("op") == "press" for line in log.splitlines())
        and not any(text in log for text in private),
        log,
    )

    code, out = batch(fixture, NATIVE, step("press", "button", "Duplicate action"))
    check("duplicate label refused", code == 1 and "ambiguous target" in out["error"], out)
    code, out = batch(fixture, NATIVE, step("set", "textfield", "Password", value="x"))
    check(
        "secure field write refused",
        code == 1
        and "refusing to write a secure text field" in out["error"]
        and fixture.state()["native"]["secureValue"] == "initial-secret",
        out,
    )
    code, tree = cli("inspect", "--pid", str(fixture.pid), "--window", NATIVE)
    check(
        "secure value not observed",
        code == 0 and shows_fixture(tree, fixture, NATIVE) and "initial-secret" not in json.dumps(tree),
        tree,
    )
    check("duplicate presses never fired", fixture.state()["native"]["duplicatePressCount"] == 0)

    code, out = batch(
        fixture,
        NATIVE,
        step("press", "button", "Reveal delayed"),
        step("expect", "statictext", "Delayed ready", timeoutMs=3000),
    )
    check("bounded expect sees delayed element", code == 0, out)
    code, out = batch(fixture, NATIVE, step("expect", "button", "Never there", timeoutMs=200))
    check("expect times out", code == 1 and "timed out" in out["error"], out)

    code, out = batch(fixture, NATIVE, {"op": "scroll", "direction": "down", "label": "Scroll area"})
    check("native scroll moved", code == 0 and fixture.wait(lambda s: s["native"]["scrollY"] > 0), out)

    code, out = batch(
        fixture,
        NATIVE,
        step("press", "button", "Replace window"),
        step("press", "button", "Increment"),
    )
    time.sleep(0.3)
    state = fixture.state()["native"]
    check(
        "replaced window stops the batch",
        code == 1 and "replaced" in out["error"] and state["generation"] == 1 and state["incrementCount"] == 1,
        (out, state),
    )

    image = directory / "native.png"
    code, out = cli(
        "screenshot", "--pid", str(fixture.pid), "--window", NATIVE, "--out", str(image)
    )
    check("window screenshot", code == 0 and image.stat().st_size > 0, out)


def web_checks(fixture: Fixture) -> None:
    # WebKit builds its tree on first access, so ask until the DOM shows up.
    target = ("inspect", "--pid", str(fixture.pid), "--window", WEB)
    for _ in range(20):
        code, tree = cli(*target)
        ready = code == 0 and shows_fixture(tree, fixture, WEB)
        if ready:
            break
        time.sleep(0.25)
    check("web secure value not observed", ready and "initial-secret" not in json.dumps(tree), tree)

    code, out = batch(
        fixture,
        WEB,
        step("set", "textfield", "Email", value="web@example.invalid"),
        step("press", "checkbox", "Subscribe to offers"),
        step("press", "button", "Increment"),
        flags=("--foreground",),
    )
    done = fixture.wait(
        lambda s: s["web"]["email"] == "web@example.invalid"
        and s["web"]["subscribe"]
        and s["web"]["incrementCount"] == 1
    )
    check("web set and press applied once", code == 0 and done, (out, fixture.state()["web"]))

    code, out = batch(fixture, WEB, step("select", "popupbutton", "Country", value="Japan"), flags=("--foreground",))
    check("web select verified", code == 0 and fixture.wait(lambda s: s["web"]["country"] == "Japan"), out)

    code, out = batch(fixture, WEB, step("press", "button", "Duplicate action"))
    check(
        "web duplicate refused",
        code == 1
        and "ambiguous target" in out["error"]
        and fixture.state()["web"]["duplicatePressCount"] == 0,
        out,
    )

    code, out = cli("scroll", "--pid", str(fixture.pid), "--window", WEB, "--direction", "down")
    check("web scroll moved", code == 0 and fixture.wait(lambda s: s["web"]["scrollY"] > 0), out)


def mcp_checks(fixture: Fixture) -> None:
    target = {"pid": fixture.pid, "window": NATIVE}
    increment = step("press", "button", "Increment")
    count = lambda: fixture.state()["native"]["incrementCount"]

    reader = MCP()
    start = count()
    denied = reader.call("friday_act", **target, step=increment)
    shot = reader.call("friday_screenshot", **target)
    check(
        "mcp defaults deny writes and screenshots",
        denied_with(denied, "policy denies write actions (read-only)")
        and denied_with(shot, "policy denies screenshots")
        and count() == start,
        (denied, shot),
    )
    reader.close()

    other = MCP("--write", "--allow-bundle", "com.example.other")
    denied = other.call("friday_act", **target, step=increment)
    check(
        "mcp bundle allowlist enforced",
        denied_with(denied, f"policy denies write actions for bundle {BUNDLE}") and count() == start,
        denied,
    )
    other.close()

    writer = MCP("--write", "--allow-bundle", BUNDLE, "--allow-screenshot", "--max-actions", "1")
    over = writer.call("friday_batch", **target, steps=[increment, increment])
    check("mcp budget rejects before acting", denied_with(over, "action budget exceeded") and count() == start, over)
    applied = writer.call("friday_act", **target, step=increment)
    check(
        "mcp allowed write applies once",
        not applied.get("isError") and fixture.wait(lambda s: s["native"]["incrementCount"] == start + 1),
        applied,
    )
    shot = writer.call("friday_screenshot", **target)
    check("mcp screenshot returns an image", shot["content"][0]["type"] == "image", shot)
    apps = writer.call("friday_apps")
    check(
        "mcp lists the fixture",
        any(
            app["pid"] == fixture.pid and app.get("bundleId") == BUNDLE
            for app in tool_json(apps).get("apps", [])
        ),
        apps,
    )
    writer.close()


def scroll_limit_checks(fixture: Fixture) -> None:
    target = {"pid": fixture.pid, "window": NATIVE, "label": "Scroll area"}
    position = lambda: fixture.state()["native"]["scrollY"]

    server = MCP("--write", "--allow-bundle", BUNDLE)
    for direction in ("down", "up"):
        start = position()
        # Five pages span the whole scrollbar, so one call reaches the limit.
        moved = server.call("friday_scroll", **target, direction=direction, pages=5)
        arrived = fixture.wait(lambda s: s["native"]["scrollY"] != start)
        time.sleep(0.3)
        limit = position()
        refused = server.call("friday_scroll", **target, direction=direction)
        time.sleep(0.3)
        check(
            f"mcp scroll {direction} at limit changes nothing",
            not moved.get("isError")
            and arrived
            and refused.get("isError")
            and tool_json(refused).get("changed") is False
            and position() == limit,
            (moved, refused, limit, position()),
        )
    server.close()


def benchmark(fixture: Fixture) -> None:
    def median(inspect) -> float:
        times = []
        for _ in range(SAMPLES):
            start = time.perf_counter()
            result = inspect()
            elapsed = (time.perf_counter() - start) * 1000
            # A failed inspect returns at a different speed, so it must not become a sample.
            if not shows_fixture(result, fixture, NATIVE):
                raise RuntimeError(f"benchmark inspect failed: {result}")
            times.append(elapsed)
        return statistics.median(times)

    server = MCP()
    target = {"pid": fixture.pid, "window": NATIVE}
    cold = median(lambda: cli("inspect", "--pid", str(fixture.pid), "--window", NATIVE)[1])
    warm = median(lambda: tool_json(server.call("friday_inspect", **target)))
    server.close()
    print(f"\ninspect median of {SAMPLES}: cli {cold:.1f} ms, persistent mcp {warm:.1f} ms")


def main() -> int:
    for path in (BINARY, APP):
        if not path.exists():
            print(f"missing {path}; see the module docstring", file=sys.stderr)
            return 2
    _, doctor = cli("setup", "doctor")
    if not (doctor["accessibility"] and doctor["screenRecording"]):
        print(f"permissions missing: {doctor}", file=sys.stderr)
        return 3
    with tempfile.TemporaryDirectory(prefix="friday-bench-") as temporary:
        directory = Path(temporary)
        fixture = Fixture(directory)
        try:
            fixture.start()
            native_checks(fixture, directory)
            web_checks(fixture)
            mcp_checks(fixture)
            scroll_limit_checks(fixture)
            benchmark(fixture)
        finally:
            fixture.stop()
    print(f"\n{len(failures)} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
