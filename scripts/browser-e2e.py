#!/usr/bin/env python3
"""End-to-end check of the browser tools against local pages in headless Chrome for Testing.

A second browser session adds a noisy extension that puts its own frames into pages. Uses a temporary HOME and user data dir, so it never touches the user's Chrome. Branded Google
Chrome ignores --load-extension, so pass a Chrome for Testing binary:

    npx @puppeteer/browsers install chrome@stable --path /tmp/friday-cft
    swift build -c release
    CHROME_BIN="/tmp/friday-cft/.../Google Chrome for Testing" python3 scripts/browser-e2e.py
"""

from __future__ import annotations

import base64
import contextlib
import json
import os
import re
import select
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Tests/Protocol"))
sys.dont_write_bytecode = True
os.environ.setdefault("FRIDAY_BIN", str(ROOT / ".build/release/friday"))
from test_protocol import MCPClient, find_binary, read_frame, write_frame  # noqa: E402

EXTENSION_ORIGIN = "chrome-extension://odfbmmpdheldghgcliddkdlbiiadaafb/"

FORM = """<!doctype html><title>Form</title>
<h1>Signup fixture</h1>
<form id=f>
  <label>Email <input id=email type=email></label>
  <label>Password <input type=password value="s3cret-pass"></label>
  <label>Shown <input autocomplete=current-password value="s3cret-shown"></label>
  <label>Note <textarea id=note></textarea></label>
  <div contenteditable id=rich aria-label="Rich">old</div>
  <label>Plan <select id=plan><option>Free</option><option>Pro</option></select></label>
  <button>Send</button>
</form>
<button id=greet>Greet</button> <button disabled>Disabled</button>
<button onmouseenter="location.hash='hover'">Moves on hover</button>
<div style="position:relative"><button>Covered</button>
  <div style="position:absolute;inset:0;background:white"></div></div>
<button onclick="out('confirm=' + confirm('Sure?'))">Ask</button>
<a href="/popup" target="_blank">Open popup</a> <a href="/redirect">Leave</a>
<a href="/popup?noise=start">Noisy link</a>
<a href="/popup?noise=start&p=1" target="_blank">Noisy popup</a>
<p id=tally>clicks=0</p>
<a href="/popup?quiet" target="_blank" rel="noopener noreferrer" onmousedown="tally.click()"
  onclick="event.stopPropagation(); out('link trusted=' + event.isTrusted)">Quiet popup</a>
<a href="/popup?cancel" target="_blank" onclick="event.preventDefault()">Canceled popup</a>
<span id=wrap><a href="/popup?capture" target="_blank">Capture popup</a></span>
<a href="http://127.0.0.1:9/denied" target="_blank" onclick="out('link ran')">Denied popup</a>
<a href="/popup" target="_blank" onclick="event.preventDefault(); location.href='/popup?router'">Router</a>
<!-- Fields that hand focus to a password field, later or at once. -->
<input id=trap type=password aria-label="Trap">
<input aria-label="Slippery input" onfocus="setTimeout(() => trap.focus())">
<textarea aria-label="Slippery area" onfocus="setTimeout(() => trap.focus())"></textarea>
<div contenteditable aria-label="Slippery rich" onfocus="setTimeout(() => trap.focus())">x</div>
<input aria-label="Jumpy" onfocus="trap.focus()">
<button onclick="window.open('/popup?script', '_blank', 'noopener')">Open by script</button>
<button onclick="location.reload()">Reload</button>
<button onclick="window.open('/popup?sized', 'x', 'width=300,height=200')">Sized popup</button>
<div id=host></div>
<iframe srcdoc="<p>iframe-secret</p>"></iframe>
<p id=status>idle</p>
<div style="height:3000px"></div><p>Bottom marker</p>
<script>
  const out = (text) => (document.getElementById("status").textContent = text);
  wrap.addEventListener("click", e => e.stopPropagation(), true);
  const report = () => [email.value, note.value, rich.innerText.trim(), plan.value].join("|");
  let clicks = 0;
  greet.addEventListener("click", () => (tally.textContent = "clicks=" + ++clicks));
  greet.addEventListener("click", (e) =>
    out(`greeted trusted=${e.isTrusted} meta=${e.metaKey} trap=${trap.value.length} ${report()}`));
  f.addEventListener("submit", (e) => { e.preventDefault(); out("submitted " + email.value); });
  const shadow = host.attachShadow({ mode: "open" });
  shadow.innerHTML = "<button>Shadow button</button>";
  shadow.querySelector("button").onclick = () => out("shadow clicked");
  // Page tampering that the isolated world must not see.
  Element.prototype.getClientRects = () => { throw new Error("tampered"); };
  Element.prototype.checkVisibility = () => false;
  document.elementFromPoint = () => null;
  Object.defineProperty(HTMLInputElement.prototype, "type", { get: () => "text" });
</script>
"""
POPUP = """<!doctype html><title>Popup</title><p>popup page</p>
<button onclick="window.close()">Close me</button>
"""
SECRET = "<!doctype html><title>SECRET-TITLE</title><p>SECRET-CONTENT</p>"


# Another extension that puts its own frames into pages, when and how ?noise= says.
NOISY = """
const mode = new URLSearchParams(location.search).get("noise");
const frame = () => {
  const f = document.createElement("iframe");
  f.src = chrome.runtime.getURL("f.html");
  return f;
};
const add = () => document.documentElement.append(frame());
const missing = () => !document.querySelector("iframe[src^=chrome]");
const later = (ms, run) => addEventListener("load", () => setTimeout(run, ms));
const host = () => document.documentElement.appendChild(document.createElement("div"));
if (mode === "start") add();
if (mode === "late") later(1000, add);
// A closed shadow root that is filled after its host is in the page,
if (mode === "shadow") {
  later(300, () => {
    const root = host().attachShadow({ mode: "closed" });
    setTimeout(() => root.append(frame()), 300);
  });
}
// and one attached only after the host was already there.
if (mode === "lateshadow") {
  later(300, () => {
    const h = host();
    setTimeout(() => h.attachShadow({ mode: "closed" }).append(frame()), 300);
  });
}
if (mode === "fight") {
  const keep = () => missing() && add();
  new MutationObserver(keep).observe(document, { childList: true, subtree: true });
  keep();
}
if (mode === "nag") setInterval(() => missing() && add(), 200);
if (mode === "press") addEventListener("mousedown", add, { capture: true, once: true });
if (mode === "focus") addEventListener("focusin", add, { capture: true, once: true });
"""
FRAMED = """<!doctype html><title>Framed</title>
<iframe src="/popup?noise=start"></iframe>
<button onclick="this.textContent='Pressed'">Press</button>
"""


def write_noisy_extension(directory: Path) -> None:
    directory.mkdir()
    manifest = {
        "manifest_version": 3,
        "name": "noisy",
        "version": "1",
        "content_scripts": [
            {"matches": ["<all_urls>"], "js": ["c.js"], "run_at": "document_start", "all_frames": True}
        ],
        "web_accessible_resources": [{"resources": ["f.html"], "matches": ["<all_urls>"]}],
    }
    (directory / "manifest.json").write_text(json.dumps(manifest))
    (directory / "c.js").write_text(NOISY)
    (directory / "f.html").write_text("<p>noisy frame</p>")


def serve(routes: dict[str, str], redirects: dict[str, str], hits: list[str] | None = None) -> str:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            if hits is not None:
                hits.append(self.path)
            if self.path in redirects:
                self.send_response(302)
                self.send_header("Location", redirects[self.path])
                self.end_headers()
                return
            body = routes.get(self.path.split("?")[0], "").encode()
            self.send_response(200 if body else 404)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args: object) -> None:
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{server.server_port}"


class Browser:
    """Headless Chrome plus a DevTools pipe the test uses to play the user and to observe."""

    def __init__(
        self, binary: str, profile: Path, environment: dict[str, str], extensions: tuple = ()
    ):
        to_chrome, self.writer = os.pipe()
        self.reader, from_chrome = os.pipe()

        def wire() -> None:  # Chrome reads DevTools commands on fd 3 and replies on fd 4.
            high_in, high_out = os.dup(to_chrome), os.dup(from_chrome)
            os.dup2(high_in, 3)
            os.dup2(high_out, 4)

        self.process = subprocess.Popen(
            [
                binary,
                "--headless=new",
                f"--user-data-dir={profile}",
                f"--load-extension={','.join(map(str, [ROOT / 'extension', *extensions]))}",
                "--remote-debugging-pipe",
                "--use-mock-keychain",
                "--password-store=basic",
                "--no-first-run",
                "--no-default-browser-check",
                "--disable-background-networking",
                "--disable-component-update",
                # Keep the BFCache restore check independent of host memory pressure.
                "--disable-features=BFCachePerformanceManagerPolicy",
                "--window-size=1000,700",
                # As on a Retina Mac.
                "--force-device-scale-factor=2",
                "about:blank",
            ],
            env=environment,
            preexec_fn=wire,
            close_fds=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        os.close(to_chrome)
        os.close(from_chrome)
        self.buffer = b""
        self.next_id = 0

    def call(self, method: str, params: dict | None = None, session: str | None = None) -> dict:
        self.next_id += 1
        message = {"id": self.next_id, "method": method, "params": params or {}}
        if session:
            message["sessionId"] = session
        os.write(self.writer, json.dumps(message).encode() + b"\0")
        deadline = time.monotonic() + 30
        while True:
            while b"\0" not in self.buffer:
                remaining = max(0, deadline - time.monotonic())
                if not select.select([self.reader], [], [], remaining)[0]:
                    raise TimeoutError(f"Chrome did not answer {method}")
                chunk = os.read(self.reader, 65536)
                if not chunk:
                    raise RuntimeError("Chrome closed the DevTools pipe")
                self.buffer += chunk
            line, self.buffer = self.buffer.split(b"\0", 1)
            reply = json.loads(line)
            if reply.get("id") == self.next_id:
                if "error" in reply:
                    raise RuntimeError(f"{method}: {reply['error']}")
                return reply["result"]

    def worker(self) -> dict | None:
        targets = self.call("Target.getTargets", {"filter": [{}]})["targetInfos"]
        return next(
            (
                t
                for t in targets
                if t["type"] == "service_worker" and t["url"].startswith(EXTENSION_ORIGIN)
            ),
            None,
        )

    def evaluate(self, session: str, expression: str, **options: object) -> object:
        """Fails on a JavaScript exception, which would otherwise read as None."""
        params = {"expression": expression, "awaitPromise": True, "returnByValue": True, **options}
        reply = self.call("Runtime.evaluate", params, session)
        assert "exceptionDetails" not in reply, reply
        return reply["result"].get("value")

    def in_extension(self, expression: str) -> object:
        """Evaluates in the service worker, to look at tabs the way Chrome sees them."""
        target = self.worker()
        assert target, "extension service worker is not running"
        session = self.call(
            "Target.attachToTarget", {"targetId": target["targetId"], "flatten": True}
        )["sessionId"]
        value = self.evaluate(session, expression)
        self.call("Target.detachFromTarget", {"sessionId": session})
        return value

    def intercept_mouse(self, event: str, body: str) -> None:
        """Replace only the next matching dispatch, to force a race around a click."""
        self.in_extension(f"""(() => {{
          const send = chrome.debugger.sendCommand;
          chrome.debugger.sendCommand = async (target, method, params) => {{
            if (params?.type !== '{event}') return send(target, method, params);
            chrome.debugger.sendCommand = send;
            {body}
          }};
          return true;
        }})()""")

    def active_tab(self) -> int:
        return self.in_extension("chrome.tabs.query({active: true}).then((tabs) => tabs[0].id)")

    def close(self) -> None:
        """Stops Chrome and everything it started, including the host."""
        try:
            os.killpg(self.process.pid, signal.SIGTERM)
            self.process.wait(timeout=10)
        except (ProcessLookupError, PermissionError):
            pass  # Already gone; macOS reports a group of exited processes as EPERM.
        except subprocess.TimeoutExpired:
            os.killpg(self.process.pid, signal.SIGKILL)
            self.process.wait(timeout=10)
        finally:
            os.close(self.writer)
            os.close(self.reader)


class Friday:
    def __init__(self, arguments: list[str], environment: dict[str, str]):
        self.client = MCPClient(arguments, environment)
        self.client.initialize()
        self.next_id = 1

    def call(self, tool: str, arguments: dict | None = None) -> tuple[bool, object]:
        self.next_id += 1
        self.client.send(
            {
                "jsonrpc": "2.0",
                "id": self.next_id,
                "method": "tools/call",
                "params": {"name": f"friday_browser_{tool}", "arguments": arguments or {}},
            }
        )
        result = self.client.read_message(timeout=45)["result"]
        content = result["content"][0]
        if content["type"] == "image":
            return True, base64.b64decode(content["data"])
        if result.get("isError"):
            return False, content["text"]
        return True, json.loads(content["text"])

    def ok(self, tool: str, **arguments: object) -> dict:
        success, value = self.call(tool, arguments)
        assert success, f"{tool} {arguments}: {value}"
        return value

    def refused(self, tool: str, because: str, **arguments: object) -> str:
        success, value = self.call(tool, arguments)
        assert not success and because in value, f"{tool} {arguments}: {value}"
        return value


def passed(what: str) -> None:
    print(f"ok  {what}", flush=True)


def ref(snapshot: dict, role: str, name: str) -> str:
    found = re.search(rf'{role} "{re.escape(name)}".*\[ref=([^\]]+)\]', snapshot["snapshot"])
    assert found, f"no {role} {name!r} in:\n{snapshot['snapshot']}"
    return found.group(1)


def raw_request(home: Path, **request: object) -> dict:
    """Speaks to the host socket directly, to send what the MCP server never would."""
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(15)
        connection.connect(str(home / ".friday/browser.sock"))
        with connection.makefile("rwb") as stream:
            write_frame(stream, {"id": 1, **request})
            return read_frame(stream)


def wait_for_host(environment: dict[str, str]) -> dict:
    deadline = time.monotonic() + 30
    while True:
        output = subprocess.check_output(
            [find_binary(), "setup", "doctor"], env=environment, timeout=30
        )
        doctor = json.loads(output)["browser"]
        if doctor["hostReachable"]:
            return doctor
        assert time.monotonic() < deadline, "the extension never reached the host"
        time.sleep(0.5)


def run(chrome: Browser, friday: Friday, allowed: str, other: str, context: dict) -> None:
    home: Path = context["home"]
    environment: dict = context["environment"]
    binary = find_binary()

    assert wait_for_host(environment)["manifestInstalled"]
    socket_path = home / ".friday/browser.sock"
    assert stat.S_IMODE(socket_path.stat().st_mode) == 0o600
    assert stat.S_IMODE(socket_path.parent.stat().st_mode) == 0o700
    passed("Chrome launched the host from the user data dir manifest; socket 0600 in a 0700 dir")

    users_tab = chrome.active_tab()
    assert friday.ok("tabs")["tabs"] == []
    # The user has a group of their own that is also called Friday.
    users_grouped, users_group = chrome.in_extension(
        """chrome.tabs.create({url: 'about:blank', active: false}).then(async (tab) => {
          const group = await chrome.tabs.group({tabIds: tab.id});
          await chrome.tabGroups.update(group, {title: 'Friday'});
          return [tab.id, group];
        })"""
    )

    def tab_info(tab_id: int) -> dict:
        return chrome.in_extension(f"chrome.tabs.get({tab_id})")

    def group_info(group_id: int) -> dict:
        return chrome.in_extension(f"chrome.tabGroups.get({group_id})")

    page = friday.ok("navigate", url=f"{allowed}/form")
    tab = page["tabId"]
    assert page["url"] == f"{allowed}/form" and page["title"] == "Form" and page["loaded"]
    assert tab != users_tab and chrome.active_tab() == users_tab
    passed("navigate opens a loaded, inactive tab")

    snapshot = friday.ok("read", tabId=tab)
    text = snapshot["snapshot"]
    assert not snapshot["truncated"]
    assert "s3cret" not in text and "iframe-secret" not in text, text
    assert "iframe (content omitted)" in text and 'button "Shadow button"' in text
    assert 'password "Password"' in text and 'password "Shown"' in text
    passed("read lists controls and shadow roots, omits iframes and password values")

    def status() -> str:
        found = re.search(r'text "(idle|greeted[^"]*|shadow[^"]*|submitted[^"]*|confirm=[^"]*)"',
                          friday.ok("read", tabId=tab)["snapshot"])
        assert found
        return found.group(1)

    def fresh(role: str, name: str) -> str:
        return ref(friday.ok("read", tabId=tab), role, name)

    snapshot = friday.ok("read", tabId=tab)
    for role, name, value in [
        ("textbox", "Email", "e2e@example.invalid"),
        ("textbox", "Note", "a\nnote"),
        ("textbox", "Rich", "rich\n\ntext"),
        ("select", "Plan", "Pro"),
    ]:
        assert friday.ok("type", tabId=tab, ref=ref(snapshot, role, name), text=value)["typed"]
    for name in ("Password", "Shown"):
        friday.refused("type", "password", tabId=tab, ref=ref(snapshot, "password", name), text="x")
    friday.ok("click", tabId=tab, ref=ref(snapshot, "button", "Greet"))
    report = "greeted trusted=true meta=false trap=0 e2e@example.invalid|"
    assert status() == report + "a note|rich text|Pro", status()
    passed("type replaces and verifies input, textarea, contenteditable and select")
    passed("password refused; a button click is trusted and carries no modifier")

    for name in ("Note", "Rich"):
        friday.ok("type", tabId=tab, ref=fresh("textbox", name), text="")
    friday.ok("click", tabId=tab, ref=fresh("button", "Greet"))
    assert status() == report + "||Pro", status()
    friday.ok("click", tabId=tab, ref=fresh("button", "Shadow button"))
    assert status() == "shadow clicked"
    friday.refused("click", "disabled", tabId=tab, ref=fresh("button", "Disabled"))
    friday.refused("click", "covered", tabId=tab, ref=fresh("button", "Covered"))
    hover = friday.refused("click", "stale ref", tabId=tab, ref=fresh("button", "Moves on hover"))
    assert "may have happened" not in hover, hover
    passed("empty text clears, shadow click works, disabled and covered controls are refused")

    result = friday.ok("click", tabId=tab, ref=fresh("button", "Ask"))
    assert result["dialogs"] == [{"type": "confirm", "message": "Sure?", "dismissed": True}], result
    assert status() == "confirm=false"
    passed("confirm() is dismissed and reported")

    friday.ok("type", tabId=tab, ref=fresh("textbox", "Email"), text="s@example.invalid", submit=True)
    assert status() == "submitted s@example.invalid"
    passed("submit presses Enter")

    for name in ("Slippery input", "Slippery area", "Slippery rich"):
        ref_ = fresh("textbox", name)
        friday.ok("type", tabId=tab, ref=ref_, text="stays here")
        assert re.search(rf'textbox "{name}" value="stays here"',
                         friday.ok("read", tabId=tab)["snapshot"]), name
    friday.refused("type", "not submitted", tabId=tab,
                   ref=fresh("textbox", "Slippery input"), text="again", submit=True)
    friday.refused("type", "cannot focus", tabId=tab, ref=fresh("textbox", "Jumpy"), text="leak")
    friday.ok("click", tabId=tab, ref=fresh("button", "Greet"))
    assert " trap=0 " in status(), status()
    passed("a field that hands focus to a password field never gets text into it or submits")

    old = fresh("button", "Greet")
    new = fresh("button", "Greet")
    friday.refused("click", "read the page again", tabId=tab, ref=old)
    friday.ok("navigate", tabId=tab, url=f"{allowed}/form")
    friday.refused("click", "read the page again", tabId=tab, ref=new)
    snapshot = friday.ok("read", tabId=tab)
    friday.ok("click", tabId=tab, ref=ref(snapshot, "button", "Reload"))
    friday.refused("click", "read the page again", tabId=tab, ref=ref(snapshot, "button", "Greet"))
    passed("refs fail closed after a new read, a navigate and a reload by the page")

    down = friday.ok("scroll", tabId=tab, direction="down", pages=2)
    up = friday.ok("scroll", tabId=tab, direction="up", pages=2)
    assert down["after"] > down["before"] and up["after"] < up["before"], (down, up)
    passed(f"scroll moves the page ({down['before']} -> {down['after']} -> {up['after']})")

    success, image = friday.call("screenshot", {"tabId": tab})
    assert success and image[:8] == b"\x89PNG\r\n\x1a\n", image[:200]
    width, height = struct.unpack(">II", image[16:24])
    assert width <= 1000, "the screenshot is not scaled to CSS pixels"
    passed(f"screenshot of the background tab is a {width}x{height} PNG")

    ours = tab_info(tab)["groupId"]
    group = group_info(ours)
    assert ours not in (-1, users_group) and group["windowId"] == tab_info(tab)["windowId"]
    assert (group["title"], group["color"]) == ("Friday", "purple"), group
    popup = friday.ok("click", tabId=tab, ref=fresh("link", "Quiet popup"))["openedTabId"]
    time.sleep(1)
    assert tab_info(popup)["groupId"] == ours and tab_info(users_grouped)["groupId"] == users_group
    assert chrome.active_tab() == users_tab
    passed("created and adopted tabs share one Friday group, not the user's group of that name")

    # The user drags one of their tabs into Friday's group.
    dragged = chrome.in_extension(
        "chrome.tabs.create({url: 'about:blank', active: false}).then(async (tab) => {"
        f" await chrome.tabs.group({{tabIds: tab.id, groupId: {ours}}}); return tab.id; }})"
    )
    assert {t["tabId"] for t in friday.ok("tabs")["tabs"]} == {tab, popup}
    friday.refused("read", "not a Friday tab", tabId=dragged)
    friday.refused("close", "not a Friday tab", tabId=dragged)
    chrome.in_extension(f"chrome.tabs.remove({dragged}).then(() => true)")
    passed("a user's tab dragged into the group is neither listed nor usable")

    chrome.in_extension(f"chrome.tabGroups.update({ours}, {{collapsed: true}})")
    friday.ok("click", tabId=tab, ref=fresh("button", "Greet"))
    success, image = friday.call("screenshot", {"tabId": tab})
    assert success and image[:4] == b"\x89PNG", image
    chrome.in_extension(f"chrome.tabGroups.update({ours}, {{collapsed: false}})")
    friday.ok("close", tabId=popup)
    passed("read, click and screenshot work in a collapsed group")

    sized = friday.ok("click", tabId=tab, ref=fresh("button", "Sized popup"))["openedTabId"]
    time.sleep(1)
    window = tab_info(sized)["windowId"]
    assert window != tab_info(tab)["windowId"]
    assert chrome.in_extension(f"chrome.windows.get({window})")["type"] == "popup"
    assert tab_info(sized)["groupId"] != ours and tab_info(tab)["groupId"] == ours
    assert "popup page" in friday.ok("read", tabId=sized)["snapshot"]
    friday.ok("close", tabId=sized)

    # A Friday tab the user moved to another window gets a group there, and nothing moves back.
    second = friday.ok("navigate", url=f"{allowed}/form")["tabId"]
    window = chrome.in_extension(f"chrome.windows.create({{tabId: {second}}}).then((w) => w.id)")
    button = ref(friday.ok("read", tabId=second), "link", "Open popup")
    moved = friday.ok("click", tabId=second, ref=button)["openedTabId"]
    time.sleep(1)
    assert tab_info(moved)["windowId"] == window == tab_info(second)["windowId"]
    assert tab_info(moved)["groupId"] not in (-1, ours, users_group)
    assert group_info(tab_info(moved)["groupId"])["windowId"] == window
    assert tab_info(tab)["groupId"] == ours
    for tab_id in (second, moved):
        friday.ok("close", tabId=tab_id)
    # The user files a new Friday tab into their own group before Friday gets to group it.
    chrome.in_extension(
        """(() => {
          const gate = new Promise((open) => (globalThis.openGroupGate = open));
          const real = chrome.storage.session.get.bind(chrome.storage.session);
          chrome.storage.session.get = async (key) => {
            if (key === "groups") await gate.then(() => (chrome.storage.session.get = real));
            return real(key);
          };
          return true;
        })()"""
    )
    filed = friday.ok("navigate", url=f"{allowed}/popup")["tabId"]
    chrome.in_extension(
        f"chrome.tabs.group({{tabIds: {filed}, groupId: {users_group}}})"
        ".then(() => openGroupGate()).then(() => true)"
    )
    time.sleep(1)
    assert tab_info(filed)["groupId"] == users_group, "pulled out of the user's group"
    friday.ok("close", tabId=filed)
    chrome.in_extension(f"chrome.tabs.update({users_tab}, {{active: true}}).then(() => true)")
    passed("one group per window, popup windows included; no tab leaves its window or user group")

    # Records every debugger attach the extension makes from here on.
    chrome.in_extension(
        """(() => {
          globalThis.attached = [];
          const real = chrome.debugger.attach.bind(chrome.debugger);
          chrome.debugger.attach = (target, version) => {
            attached.push(target.tabId);
            return real(target, version);
          };
          return true;
        })()"""
    )

    def attaches() -> list[int]:
        return chrome.in_extension("attached")

    def owned() -> set[int]:
        return {t["tabId"] for t in friday.ok("tabs")["tabs"]}

    # A native Command-click keeps the tab inactive but raises Chrome's window on macOS.
    chrome.in_extension(
        "globalThis.nativePopups = []; chrome.webNavigation.onCreatedNavigationTarget"
        f".addListener(e => {{ if (e.sourceTabId === {tab}) nativePopups.push(e.tabId); }}); true"
    )
    canceled = friday.ok("click", tabId=tab, ref=fresh("link", "Canceled popup"))
    assert "openedTabId" not in canceled and owned() == {tab}, canceled
    denied = friday.refused("click", "policy denies", tabId=tab, ref=fresh("link", "Denied popup"))
    assert "link ran" in friday.ok("read", tabId=tab)["snapshot"] and "may have happened" in denied, denied
    for name, path in [("Open popup", "/popup"), ("Quiet popup", "/popup?quiet"),
                       ("Capture popup", "/popup?capture")]:
        popup = friday.ok("click", tabId=tab, ref=fresh("link", name))["openedTabId"]
        time.sleep(1)
        assert owned() == {tab, popup} and attaches().count(popup) == 1, (owned(), attaches())
        assert chrome.active_tab() == users_tab, f"{name} was activated"
        assert not chrome.in_extension("nativePopups"), "native link navigation raises Chrome"
        page = friday.ok("read", tabId=popup)
        assert page["url"] == f"{allowed}{path}"
        if "quiet" in path:
            assert "link trusted=true" in friday.ok("read", tabId=tab)["snapshot"]
            closed = friday.ok("click", tabId=popup, ref=ref(page, "button", "Close me"))
            assert closed["clicked"] and closed["closed"], closed
        else:
            friday.ok("close", tabId=popup)
    # Let the page's own navigation commit before Friday inspects the click result.
    chrome.intercept_mouse("mouseReleased", """
        const result = await send(target, method, params);
        await new Promise(done => setTimeout(done, 300));
        return result;
    """)
    routed = friday.ok("click", tabId=tab, ref=fresh("link", "Router"))
    assert routed["url"] == f"{allowed}/popup?router" and owned() == {tab}, routed
    friday.ok("navigate", tabId=tab, url=f"{allowed}/form")
    passed("target=_blank links honor cancellation and stay in the background across both event phases")

    # A user's page opens windows of its own, and a tab claims a Friday tab as its opener.
    target = chrome.call("Target.createTarget", {"url": f"{allowed}/popup", "background": True})
    session = chrome.call(
        "Target.attachToTarget", {"targetId": target["targetId"], "flatten": True}
    )["sessionId"]
    time.sleep(1)
    before = attaches()
    popup = friday.ok("click", tabId=tab, ref=fresh("button", "Open by script"))["openedTabId"]
    assert chrome.evaluate(session, "!!window.open('/popup?users')", userGesture=True)
    other_tab = chrome.in_extension(
        f"chrome.tabs.create({{url: '{allowed}/popup', active: false, openerTabId: {tab}}})"
        ".then((t) => t.id)"
    )
    time.sleep(1)
    users_popups = chrome.in_extension(
        "chrome.tabs.query({}).then((tabs) =>"
        " tabs.filter((t) => t.url.endsWith('?users')).map((t) => t.id))"
    )
    assert len(users_popups) == 1, f"the user's page opened {users_popups}"
    assert owned() == {tab, popup}, friday.ok("tabs")
    assert attaches()[len(before) :] == [popup], (attaches(), popup, other_tab)
    for tab_id in (*users_popups, other_tab):
        friday.refused("read", "not a Friday tab", tabId=tab_id)
    friday.refused("close", "not a Friday tab", tabId=users_tab)
    friday.ok("close", tabId=popup)
    # With a Friday tab in front, Chrome itself can put the user's new tab into the group. It is
    # still off limits; the user closes it here, or the group would rightly stay.
    chrome.in_extension(f"chrome.tabs.remove({[*users_popups, other_tab]}).then(() => true)")
    chrome.in_extension(f"chrome.tabs.update({users_tab}, {{active: true}}).then(() => true)")
    passed("a window.open tab is adopted; tabs Friday did not open are never attached or listed")

    expired = raw_request(
        home,
        method="close",
        params={"tabId": tab},
        sites=[allowed],
        deadline=int(time.time() * 1000) - 1000,
    )
    assert not expired["ok"] and "expired" in expired["error"], expired
    assert owned() == {tab}
    passed("an expired close does nothing")

    # The document changes to a disallowed one just before its title is read.
    doomed = friday.ok("navigate", url=f"{allowed}/form")["tabId"]
    button = ref(friday.ok("read", tabId=doomed), "button", "Shadow button")
    chrome.in_extension(
        f"""(() => {{
          const real = chrome.debugger.sendCommand.bind(chrome.debugger);
          chrome.debugger.sendCommand = async (target, method, params) => {{
            if (method === "Page.createIsolatedWorld") {{
              chrome.debugger.sendCommand = real;
              await real(target, "Page.navigate", {{ url: "{other}/secret" }});
              while ((await chrome.tabs.get(target.tabId)).title !== "SECRET-TITLE") {{
                await new Promise((done) => setTimeout(done, 50));
              }}
            }}
            return real(target, method, params);
          }};
          return true;
        }})()"""
    )
    result = friday.ok("click", tabId=doomed, ref=button)
    assert result["leftAllowedSites"], result
    assert "SECRET" not in json.dumps(result) and other not in json.dumps(result), result
    friday.ok("close", tabId=doomed)
    passed("a page that changes while its title is read reveals neither title nor URL")

    friday.refused("navigate", "policy denies", url=f"{other}/secret")
    error = friday.refused("navigate", "policy denies", url=f"{allowed}/redirect")
    assert "SECRET" not in error and other not in error
    assert [t["tabId"] for t in friday.ok("tabs")["tabs"]] == [tab]
    passed("a redirect to another port is refused and its new tab is closed")

    result = friday.ok("click", tabId=tab, ref=fresh("link", "Leave"))
    assert result["leftAllowedSites"] and "url" not in result and "title" not in result, result
    assert friday.ok("tabs")["tabs"] == [{"tabId": tab, "allowed": False}]
    for tool, extra in [("read", {}), ("screenshot", {}), ("scroll", {"direction": "down"})]:
        error = friday.refused(tool, "policy denies", tabId=tab, **extra)
        assert "SECRET" not in error
    friday.refused("navigate", "policy denies", tabId=tab, url=f"{allowed}/form")
    passed("on a disallowed site nothing is read or revealed, only close works")
    friday.ok("close", tabId=tab)
    assert friday.ok("tabs")["tabs"] == []
    groups = chrome.in_extension("chrome.tabGroups.query({title: 'Friday'})")
    assert [g["id"] for g in groups] == [users_group], groups
    passed("Friday's group is gone once its tabs are closed; the user's group remains")

    host = subprocess.run(
        [binary, EXTENSION_ORIGIN],
        env=environment,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        timeout=10,
    )
    message = json.loads(host.stdout[4:])["error"]
    assert host.returncode == 1 and "another Chrome profile" in message, host
    assert friday.ok("tabs")["tabs"] == [] and socket_path.exists()
    passed("a second host fails clearly and leaves the live socket alone")

    control = chrome.call("Target.createTarget", {"url": "about:blank", "background": True})
    control_session = chrome.call(
        "Target.attachToTarget", {"targetId": control["targetId"], "flatten": True}
    )["sessionId"]
    chrome.call("ServiceWorker.enable", {}, control_session)

    def stop_worker() -> None:
        chrome.call("ServiceWorker.stopAllWorkers", {}, control_session)
        deadline = time.monotonic() + 3
        while chrome.worker():
            assert time.monotonic() < deadline, "the service worker did not stop"
            time.sleep(0.05)

    def wait_for_tabs(count: int, seconds: int) -> float:
        started = time.monotonic()
        while True:
            success, value = friday.call("tabs")
            if success and len(value["tabs"]) == count:
                return time.monotonic() - started
            assert time.monotonic() < started + seconds, value
            time.sleep(0.5)

    # Stopping the worker detaches the debugger, and that event brings it straight back.
    tab = friday.ok("navigate", url=f"{allowed}/popup?restart")["tabId"]
    stop_worker()
    wait_for_tabs(1, 45)
    passed("a service worker stopped while attached comes back and keeps ownership")

    # The new worker has attached nothing, so only the alarm can bring it back now.
    stop_worker()
    elapsed = wait_for_tabs(1, 45)
    passed(f"an idle service worker is reconnected by the alarm ({elapsed:.0f}s)")

    # Still nothing attached: the worker stays down until the popup event wakes it.
    target = next(
        t
        for t in chrome.call("Target.getTargets")["targetInfos"]
        if t["url"] == f"{allowed}/popup?restart"
    )
    session = chrome.call(
        "Target.attachToTarget", {"targetId": target["targetId"], "flatten": True}
    )["sessionId"]
    stop_worker()
    time.sleep(2)
    assert not chrome.worker(), "something else woke the service worker"
    assert chrome.evaluate(session, "!!window.open('/popup?woken')", userGesture=True)
    wait_for_tabs(2, 10)
    time.sleep(1)
    ids = {t["tabId"] for t in friday.ok("tabs")["tabs"]}
    groups = {tab_info(t)["groupId"] for t in ids}
    assert len(groups) == 1, "the restarted worker made a second group"
    assert groups.isdisjoint({-1, users_group}), f"not in Friday's own group: {groups}"
    assert "popup page" in friday.ok("read", tabId=tab)["snapshot"]
    passed("a popup event wakes a stopped service worker and the new tab is still adopted")

    audit = context["audit"].read_text()
    for leak in ("http", "SECRET", "Form", "example.invalid", "ref"):
        assert leak not in audit, leak
    assert "browser_click" in audit and "policy-denied" in audit
    passed("audit log holds operations and outcomes only")


# A blocked site's button that tells the page around it about any input it gets.
PAY = """<!doctype html><title>Pay</title><body style="margin:0;height:3000px;background:gold">
<script>
  for (const type of ["mousemove", "mousedown", "wheel"])
    addEventListener(type, () => parent.postMessage(type, "*"));
</script>"""

# A control that holds that button in a closed shadow root, in the middle of a scrolled page.
EMBED = """<!doctype html><title>Embed</title><body style="margin:0">
<p id=touched style="margin:0">untouched</p><div style="height:900px"></div>
<div id=pay role=button aria-label="Pay" style="height:300px"></div>
<div style="height:3000px"></div>
<script>
  const full = location.search === "?full";
  pay.attachShadow({ mode: "closed" }).innerHTML = `<iframe src="PAY_URL" style="border:0;` +
    (full ? "position:fixed;inset:0;width:100vw;height:100vh" : "width:100%;height:300px") +
    `"></iframe>`;
  addEventListener("message", (e) => (touched.textContent = "touched by " + e.data));
</script>"""


def run_rules(friday: Friday, allowed: str, other: str, audit: Path) -> None:
    """--allow-all-sites with --block-site, on *.localhost names that Chrome resolves itself."""
    port = other.rsplit(":", 1)[1]
    blocked = f"http://blocked.localhost:{port}"

    def open_tabs() -> set[int]:
        return {t["tabId"] for t in friday.ok("tabs")["tabs"]}

    before = open_tabs()
    tab = friday.ok("navigate", url=f"{allowed}/links")["tabId"]
    assert friday.ok("navigate", tabId=tab, url=f"{other}/secret")["title"] == "SECRET-TITLE"
    lookalike = f"http://notblocked.localhost:{port}/secret"
    assert friday.ok("navigate", tabId=tab, url=lookalike)["title"] == "SECRET-TITLE"
    passed("all sites: two origins and a lookalike of the blocked host load")

    because = "blocked by --block-site"
    for url in [
        f"{blocked}/secret",
        f"http://sub.blocked.localhost:{port}/secret",
        f"http://BLOCKED.localhost.:{port}/secret",
    ]:
        friday.refused("navigate", because, url=url)
    error = friday.refused("navigate", because, url=f"{allowed}/to-blocked")
    assert "SECRET" not in error and "://" not in error, error
    assert open_tabs() == before | {tab}
    passed("a blocked host and its subdomain are refused, directly and through a redirect")

    def link(name: str) -> str:
        friday.ok("navigate", tabId=tab, url=f"{allowed}/links")
        return ref(friday.ok("read", tabId=tab), "link", name)

    friday.refused("click", because, tabId=tab, ref=link("Blocked popup"))
    time.sleep(1)
    assert open_tabs() == before | {tab}
    passed("a target=_blank link to a blocked subdomain is not opened")

    result = friday.ok("click", tabId=tab, ref=link("Blocked link"))
    assert result["leftAllowedSites"] and result["blocked"], result
    assert "url" not in result and "title" not in result, result
    assert {"tabId": tab, "allowed": False} in friday.ok("tabs")["tabs"]
    for tool, extra in [("read", {}), ("screenshot", {}), ("scroll", {"direction": "down"})]:
        error = friday.refused(tool, because, tabId=tab, **extra)
        assert "SECRET" not in error and "://" not in error, error
    friday.refused("navigate", because, tabId=tab, url=f"{allowed}/links")
    friday.ok("close", tabId=tab)
    assert open_tabs() == before
    log = audit.read_text()
    assert "browser_click" in log and "localhost" not in log and "http" not in log, log
    passed("on a blocked page nothing is read or revealed, only close works")

    tab = friday.ok("navigate", url=f"{allowed}/embed")["tabId"]
    # The refused click scrolls the frame to the center, where the next scroll would hit it.
    pay = ref(friday.ok("read", tabId=tab), "button", "Pay")
    friday.refused("click", "embedded frame", tabId=tab, ref=pay)
    moved = friday.ok("scroll", tabId=tab, direction="down", pages=0.1)
    assert moved["before"] > 0 and moved["after"] > moved["before"], moved
    assert 'text "untouched"' in friday.ok("read", tabId=tab)["snapshot"]
    friday.ok("navigate", tabId=tab, url=f"{allowed}/embed?full")
    friday.refused("scroll", "embedded frame", tabId=tab, direction="down")
    assert 'text "untouched"' in friday.ok("read", tabId=tab)["snapshot"]
    friday.ok("close", tabId=tab)
    passed("clicks and scrolls never reach a blocked site's frame inside an allowed page")


def run_noisy(chrome: Browser, friday: Friday, allowed: str, hits: list[str]) -> None:
    """The same tools while another extension keeps putting its frames into the pages."""
    users_tab = chrome.active_tab()
    # Records where the extension injects scripts and attaches the debugger.
    chrome.in_extension(
        """(() => {
          globalThis.touched = [];
          const inject = chrome.scripting.executeScript.bind(chrome.scripting);
          chrome.scripting.executeScript = (injection) => {
            touched.push(injection.target.tabId);
            return inject(injection);
          };
          const attach = chrome.debugger.attach.bind(chrome.debugger);
          chrome.debugger.attach = (target, version) => {
            touched.push(target.tabId);
            return attach(target, version);
          };
          return true;
        })()"""
    )

    def snapshot(tab: int) -> str:
        return friday.ok("read", tabId=tab)["snapshot"]

    def fresh(tab: int, role: str, name: str) -> str:
        return ref(friday.ok("read", tabId=tab), role, name)

    def clicks(tab: int) -> int:
        return int(re.search(r'text "clicks=(\d+)"', snapshot(tab)).group(1))

    def open_page(noise: str, path: str = "/form") -> int:
        page = friday.ok("navigate", url=f"{allowed}{path}?noise={noise}")
        assert page["loaded"], page
        return page["tabId"]

    def blocked_or_ok(tool: str, **arguments: object) -> bool:
        started = time.monotonic()
        success, value = friday.call(tool, arguments)
        assert time.monotonic() - started < 30, f"{tool} ran past its deadline"
        if not success:
            assert "another extension is blocking" in value and "://" not in value, value
        return success

    # A frame inserted at document_start, on a navigation and the next one.
    tab = open_page("start")
    text = snapshot(tab)
    assert text.count("iframe (content omitted)") == 1, "only the page's own frame may remain"
    friday.ok("type", tabId=tab, ref=ref({"snapshot": text}, "textbox", "Email"), text="a@b.invalid")
    friday.ok("click", tabId=tab, ref=fresh(tab, "button", "Greet"))
    assert clicks(tab) == 1 and "a@b.invalid|" in snapshot(tab)
    success, image = friday.call("screenshot", {"tabId": tab})
    assert success and image[:4] == b"\x89PNG", image
    again = friday.ok("navigate", tabId=tab, url=f"{allowed}/form?noise=start&n=2")
    assert again["loaded"] and again["title"] == "Form", again
    assert hits.count("/form?noise=start&n=2") == 1, "the navigation was repeated"
    friday.ok("click", tabId=tab, ref=fresh(tab, "button", "Greet"))
    assert clicks(tab) == 1
    assert chrome.active_tab() == users_tab
    passed("noisy at document_start: navigate, read, type, click, screenshot, navigate again")

    result = friday.ok("click", tabId=tab, ref=fresh(tab, "link", "Noisy link"))
    assert result["url"] == f"{allowed}/popup?noise=start", result
    assert "popup page" in snapshot(tab)
    friday.ok("navigate", tabId=tab, url=f"{allowed}/form?noise=start")
    popup = friday.ok("click", tabId=tab, ref=fresh(tab, "link", "Noisy popup"))["openedTabId"]
    time.sleep(1)
    assert "popup page" in snapshot(popup)
    friday.ok("close", tabId=popup)
    passed("noisy pages reached by a click, in the same tab and in a new one, work")

    friday.ok("navigate", tabId=tab, url=f"{allowed}/form?noise=late")
    stale = fresh(tab, "button", "Greet")
    time.sleep(2.5)
    friday.refused("click", "read the page again", tabId=tab, ref=stale)
    assert clicks(tab) == 0
    friday.ok("click", tabId=tab, ref=fresh(tab, "button", "Greet"))
    assert clicks(tab) == 1
    passed("a frame inserted after load: the old ref fails closed, the next read and click work")

    for noise in ("shadow", "lateshadow"):
        friday.ok("navigate", tabId=tab, url=f"{allowed}/form?noise={noise}")
        time.sleep(2.5)
        friday.ok("click", tabId=tab, ref=fresh(tab, "button", "Greet"))
        assert clicks(tab) == 1, noise
    passed("frames inside closed shadow roots, attached early or late, are removed")

    framed = open_page("none", "/framed")
    time.sleep(1)
    friday.ok("click", tabId=framed, ref=fresh(framed, "button", "Press"))
    assert 'button "Pressed"' in snapshot(framed)
    friday.ok("close", tabId=framed)
    passed("a frame inserted inside a subframe is removed too")

    # The extension adds its frame just as Friday acts: at most once, never repeated.
    friday.ok("navigate", tabId=tab, url=f"{allowed}/form?noise=press")
    success, value = friday.call("click", {"tabId": tab, "ref": fresh(tab, "button", "Greet")})
    assert success or "may have happened" in value, value
    count = clicks(tab)
    assert count <= 1, count
    friday.ok("click", tabId=tab, ref=fresh(tab, "button", "Greet"))
    assert clicks(tab) == count + 1
    passed(f"a frame on mousedown: click {'succeeded' if success else 'reported as uncertain'}, "
           f"delivered {count} time(s), the next one works")

    friday.ok("navigate", tabId=tab, url=f"{allowed}/form?noise=focus")
    success, value = friday.call(
        "type", {"tabId": tab, "ref": fresh(tab, "textbox", "Email"), "text": "once@b.invalid"}
    )
    assert success or "may have happened" in value, value
    typed = re.search(r'textbox "Email" value="([^"]*)"', snapshot(tab)).group(1)
    assert typed in ("", "once@b.invalid") and (not success or typed), typed
    passed(f"a frame on focus: type {'succeeded' if success else 'reported as uncertain'}, "
           f"field holds {typed!r}")

    # Extensions that put the frame back.
    before = {t["tabId"] for t in friday.ok("tabs")["tabs"]}
    assert not blocked_or_ok("navigate", url=f"{allowed}/form?noise=fight")
    assert {t["tabId"] for t in friday.ok("tabs")["tabs"]} == before
    assert not blocked_or_ok("navigate", tabId=tab, url=f"{allowed}/form?noise=fight&n=2")
    assert not blocked_or_ok("read", tabId=tab)
    friday.ok("close", tabId=tab)
    passed("a frame re-inserted at once: clear bounded failure, and the tab can be closed")

    success, value = friday.call("navigate", {"url": f"{allowed}/form?noise=nag"})
    outcomes = [success]
    if success:
        tab = value["tabId"]
        for _ in range(6):
            time.sleep(0.4)
            outcomes.append(blocked_or_ok("read", tabId=tab))
        friday.ok("close", tabId=tab)
    else:
        assert "another extension is blocking" in value, value
    passed(f"a frame re-inserted on a timer works or fails clearly ({sum(outcomes)}/{len(outcomes)} worked)")

    users = chrome.in_extension(
        f"chrome.tabs.create({{url: '{allowed}/popup?noise=start&users', active: false}})"
        ".then((t) => t.id)"
    )
    time.sleep(1.5)
    target = next(
        t
        for t in chrome.call("Target.getTargets")["targetInfos"]
        if t["url"].endswith("noise=start&users")
    )
    session = chrome.call(
        "Target.attachToTarget", {"targetId": target["targetId"], "flatten": True}
    )["sessionId"]
    frames = chrome.evaluate(session, "document.querySelectorAll('iframe').length")
    assert frames == 1 and users not in chrome.in_extension("touched"), (frames, users)
    passed("the noisy frame in a tab Friday does not own is left alone and nothing runs there")

    # The banner's Cancel, dispatched by the test: headless Chrome has no banner to press.
    def cancel(tab: int) -> str:
        return f"chrome.debugger.onDetach.dispatch({{tabId: {tab}}}, 'canceled_by_user')"

    def session_of(tab: int) -> str:
        return chrome.in_extension(
            f"chrome.debugger.sendCommand({{tabId: {tab}}}, 'Page.getFrameTree')"
            ".then(() => 'attached', () => 'detached')"
        )

    def page_session(url: str) -> str:
        """The test's own view of a tab, which outlives Friday's."""
        targets = chrome.call("Target.getTargets")["targetInfos"]
        target = next(t for t in targets if t["url"] == url)
        return chrome.call(
            "Target.attachToTarget", {"targetId": target["targetId"], "flatten": True}
        )["sessionId"]

    def frames_are_left(session: str) -> bool:
        return chrome.evaluate(
            session,
            "new Promise((done) => { const f = document.createElement('iframe');"
            " f.src = 'chrome-extension://abcdefghijklmnopabcdefghijklmnop/x';"
            " document.body.append(f); setTimeout(() => done(f.isConnected), 300); })",
        )

    def restore(session: str) -> None:
        """Goes back to a page that must come out of the back/forward cache."""
        chrome.evaluate(session, "window.restored = null; history.back(); 1")
        time.sleep(1.5)
        assert chrome.evaluate(session, "window.restored") is True, "not a back/forward cache restore"

    first, away = f"{allowed}/form?noise=none&a", f"{allowed}/popup?noise=none&b"
    tab = friday.ok("navigate", url=first)["tabId"]
    session = page_session(first)
    chrome.evaluate(
        session, "addEventListener('pageshow', (e) => (window.restored = e.persisted)); 1"
    )
    friday.ok("navigate", tabId=tab, url=away)
    restore(session)
    assert not frames_are_left(session), "a restored Friday tab is not guarded"
    friday.ok("navigate", tabId=tab, url=away)
    chrome.in_extension(cancel(tab))
    time.sleep(0.5)
    restore(session)
    assert frames_are_left(session), "a page restored after the cancel still removes frames"
    passed("a back/forward cache restore is guarded for a Friday tab, and not after a cancel")

    # One tab attached, and a popup whose first attach is still pending.
    tab = open_page("none&pending")
    chrome.in_extension(
        """(() => {
          const gate = new Promise((open) => (globalThis.openGate = open));
          const attach = chrome.debugger.attach;
          globalThis.attached = [];
          chrome.debugger.attach = async (target, version) => {
            await gate;
            attached.push(target.tabId);
            return attach(target, version);
          };
          globalThis.commanded = [];
          const send = chrome.debugger.sendCommand.bind(chrome.debugger);
          chrome.debugger.sendCommand = (target, method, params) => {
            commanded.push(target.tabId);
            return send(target, method, params);
          };
          return true;
        })()"""
    )
    popup = friday.ok("click", tabId=tab, ref=fresh(tab, "link", "Open popup"))["openedTabId"]
    # The cancel arrives while a close waits for that attach.
    chrome.in_extension(f"void setTimeout(() => {{ {cancel(tab)}; openGate(); }}, 1500)")
    friday.refused("close", "no longer owns", tabId=popup)
    time.sleep(1)
    assert chrome.in_extension(f"chrome.tabs.get({popup}).then(() => true, () => false)")
    assert popup in chrome.in_extension("attached"), "the popup's attach was never pending"
    assert popup not in chrome.in_extension("commanded"), "a released tab was set up"
    assert session_of(tab) == "detached" and session_of(popup) == "detached"
    assert friday.ok("tabs")["tabs"] == []
    passed("a cancel releases and detaches every tab, including one still being attached")

    chrome.in_extension(
        """(() => {
          const create = chrome.tabs.create;
          chrome.tabs.create = async (options) => {
            chrome.tabs.create = create;
            const tab = await create(options);
            chrome.debugger.onDetach.dispatch({ tabId: tab.id }, "canceled_by_user");
            attached.length = commanded.length = 0;
            return tab;
          };
          return true;
        })()"""
    )
    friday.refused("navigate", "no longer owns", url=f"{allowed}/form?noise=none&creating")
    used = chrome.in_extension("[...attached, ...commanded]")
    assert used == [], "a tab created during a cancel was used"
    assert friday.ok("tabs")["tabs"] == []
    passed("a cancel while navigate creates its tab stops before attaching")

    url = f"{allowed}/form?noise=none&race"
    tab = friday.ok("navigate", url=url)["tabId"]
    # A frame detach and a cancel that arrive together.
    chrome.in_extension(
        f"chrome.debugger.detach({{tabId: {tab}}}).then(() => {{ attached.length = 0;"
        f" chrome.debugger.onDetach.dispatch({{tabId: {tab}}}, 'target_closed');"
        f" {cancel(tab)}; }})"
    )
    time.sleep(1.5)
    assert tab not in chrome.in_extension("attached"), "attached again after a cancel"
    assert session_of(tab) == "detached"
    friday.refused("read", "not a Friday tab", tabId=tab)
    assert frames_are_left(page_session(url)), "frames are still removed after the cancel"
    passed("a cancel that races a frame detach releases the tab, stops the guard, no re-attach")

    # Cancel with link interception armed, then Command-click as the user, not Friday.
    url = f"{allowed}/form?noise=none&before-press"
    tab = friday.ok("navigate", url=url)["tabId"]
    session = page_session(url)
    chrome.intercept_mouse("mousePressed", """
        globalThis.press = params;
        chrome.debugger.onDetach.dispatch(target, 'canceled_by_user');
        throw new Error('debugger is not attached');
    """)
    friday.refused("click", "may have happened", tabId=tab, ref=fresh(tab, "link", "Open popup"))
    press = chrome.in_extension("press")
    chrome.evaluate(session, "addEventListener('click', e => window.userClick = e, true)")
    chrome.call("Input.dispatchMouseEvent", press, session)
    chrome.call("Input.dispatchMouseEvent", {**press, "type": "mouseReleased", "buttons": 0}, session)
    allowed_click = chrome.evaluate(session, "userClick.isTrusted && !userClick.defaultPrevented")
    assert allowed_click, "user click blocked"
    assert not friday.ok("tabs")["tabs"]

    url = f"{allowed}/form?noise=none&late-cancel"
    tab = friday.ok("navigate", url=url)["tabId"]
    button = fresh(tab, "button", "Greet")
    chrome.intercept_mouse("mouseReleased", """
        const result = await send(target, method, params);
        chrome.debugger.onDetach.dispatch(target, 'canceled_by_user');
        return result;
    """)
    error = friday.refused("click", "no longer owns", tabId=tab, ref=button)
    assert "may have happened" in error, error
    tally = chrome.evaluate(page_session(url), "document.getElementById('tally').textContent")
    assert tally == "clicks=1", tally
    passed("a cancel right after the click reports that it may have happened")


def main() -> None:
    chrome_binary = os.environ.get("CHROME_BIN")
    if not chrome_binary or not Path(chrome_binary).is_file():
        sys.exit("set CHROME_BIN to a Chrome for Testing binary (see the top of this script)")
    # Runs every cleanup, newest first, even when setup or another cleanup fails.
    with contextlib.ExitStack() as cleanup:
        # Under /tmp so the socket path stays within the Unix socket limit.
        base = Path(tempfile.mkdtemp(prefix="friday-e2e-", dir="/tmp"))
        cleanup.callback(shutil.rmtree, base, ignore_errors=True)
        run_all(base, chrome_binary, cleanup)
    print("browser e2e passed")


def run_all(base: Path, chrome_binary: str, cleanup: contextlib.ExitStack) -> None:
    home, profile = base / "home", base / "profile"
    home.mkdir()
    environment = {**os.environ, "HOME": str(home)}
    other = serve({"/secret": SECRET, "/pay": PAY}, {})
    hits: list[str] = []
    port = other.rsplit(":", 1)[1]
    links = (
        f'<!doctype html><title>Links</title><a href="http://blocked.localhost:{port}/secret">'
        f'Blocked link</a> <a href="http://sub.blocked.localhost:{port}/secret" target="_blank">'
        "Blocked popup</a>"
    )
    embed = EMBED.replace("PAY_URL", f"http://blocked.localhost:{port}/pay")
    routes = {
        "/form": FORM, "/popup": POPUP, "/framed": FRAMED, "/links": links, "/embed": embed,
    }
    redirects = {
        "/redirect": f"{other}/secret",
        "/to-blocked": f"http://blocked.localhost:{port}/secret",
    }
    allowed = serve(routes, redirects, hits)

    # Chrome looks for user-level host manifests inside a custom user data dir.
    subprocess.check_output([find_binary(), "setup", "browser"], env=environment, timeout=30)
    name = "com.padollabs.friday.json"
    noisy_profile = base / "noisy-profile"
    for directory in (profile, noisy_profile):
        (directory / "NativeMessagingHosts").mkdir(parents=True)
        shutil.copy(
            home / "Library/Application Support/Google/Chrome/NativeMessagingHosts" / name,
            directory / "NativeMessagingHosts" / name,
        )

    audit = base / "audit.jsonl"
    with contextlib.closing(Browser(chrome_binary, profile, environment)) as chrome:
        friday = Friday(
            ["--write", "--allow-screenshot", "--allow-site", allowed, "--audit", str(audit)],
            environment,
        )
        cleanup.callback(friday.client.close)
        context = {"home": home, "environment": environment, "audit": audit}
        run(chrome, friday, allowed, other, context)
        rules_audit = base / "rules-audit.jsonl"
        rules = Friday(
            [
                "--write", "--allow-screenshot", "--allow-all-sites",
                "--block-site", "blocked.localhost",
                # The block wins over an allowed origin.
                "--allow-site", f"http://blocked.localhost:{port}",
                "--audit", str(rules_audit),
            ],
            environment,
        )
        cleanup.callback(rules.client.close)
        run_rules(rules, allowed, other, rules_audit)
        # A normal quit closes the host's stdin; killing the process group would kill the host too.
        chrome.call("Browser.close")
        chrome.process.wait(timeout=10)
        deadline = time.monotonic() + 10
        while (home / ".friday/browser.sock").exists():
            assert time.monotonic() < deadline, "the host did not exit with Chrome"
            time.sleep(0.2)
        passed("the host exits and removes its socket when Chrome quits")

    write_noisy_extension(base / "noisy")
    noisy = Browser(chrome_binary, noisy_profile, environment, (base / "noisy",))
    with contextlib.closing(noisy) as chrome:
        wait_for_host(environment)
        run_noisy(chrome, friday, allowed, hits)


if __name__ == "__main__":
    main()
