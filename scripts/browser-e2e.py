#!/usr/bin/env python3
"""End-to-end check of the browser tools against local pages in headless Chrome for Testing.

Uses a temporary HOME and user data dir, so it never touches the user's Chrome. Branded Google
Chrome ignores --load-extension, so pass a Chrome for Testing binary:

    npx @puppeteer/browsers install chrome@stable --path /tmp/friday-cft
    swift build -c release
    CHROME_BIN="/tmp/friday-cft/.../Google Chrome for Testing" python3 scripts/browser-e2e.py
"""

from __future__ import annotations

import base64
import json
import os
import re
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
os.environ.setdefault("FRIDAY_BIN", str(ROOT / ".build/release/F.R.I.D.A.Y"))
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
<div style="position:relative"><button>Covered</button>
  <div style="position:absolute;inset:0;background:white"></div></div>
<button onclick="out('confirm=' + confirm('Sure?'))">Ask</button>
<a href="/popup" target="_blank">Open popup</a> <a href="/redirect">Leave</a>
<a href="/popup?quiet" target="_blank" rel="noopener noreferrer"
  onclick="event.stopPropagation()">Quiet popup</a>
<!-- Fields that hand focus to a password field, later or at once. -->
<input id=trap type=password aria-label="Trap">
<input aria-label="Slippery input" onfocus="setTimeout(() => trap.focus())">
<textarea aria-label="Slippery area" onfocus="setTimeout(() => trap.focus())"></textarea>
<div contenteditable aria-label="Slippery rich" onfocus="setTimeout(() => trap.focus())">x</div>
<input aria-label="Jumpy" onfocus="trap.focus()">
<button onclick="window.open('/popup?script', '_blank', 'noopener')">Open by script</button>
<button onclick="location.reload()">Reload</button>
<div id=host></div>
<iframe srcdoc="<p>iframe-secret</p>"></iframe>
<p id=status>idle</p>
<div style="height:3000px"></div><p>Bottom marker</p>
<script>
  const out = (text) => (document.getElementById("status").textContent = text);
  const report = () => [email.value, note.value, rich.innerText.trim(), plan.value].join("|");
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
POPUP = "<!doctype html><title>Popup</title><p>popup page</p>"
SECRET = "<!doctype html><title>SECRET-TITLE</title><p>SECRET-CONTENT</p>"


def serve(routes: dict[str, str], redirects: dict[str, str]) -> str:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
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

    def __init__(self, binary: str, profile: Path, environment: dict[str, str]):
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
                f"--load-extension={ROOT / 'extension'}",
                "--remote-debugging-pipe",
                "--use-mock-keychain",
                "--password-store=basic",
                "--no-first-run",
                "--no-default-browser-check",
                "--disable-background-networking",
                "--disable-component-update",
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
        while True:
            while b"\0" not in self.buffer:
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

    def in_extension(self, expression: str) -> object:
        """Evaluates in the service worker, to look at tabs the way Chrome sees them."""
        target = self.worker()
        assert target, "extension service worker is not running"
        session = self.call(
            "Target.attachToTarget", {"targetId": target["targetId"], "flatten": True}
        )["sessionId"]
        reply = self.call(
            "Runtime.evaluate",
            {"expression": expression, "awaitPromise": True, "returnByValue": True},
            session,
        )
        self.call("Target.detachFromTarget", {"sessionId": session})
        assert "exceptionDetails" not in reply, reply
        return reply["result"].get("value")

    def active_tab(self) -> int:
        return self.in_extension("chrome.tabs.query({active: true}).then((tabs) => tabs[0].id)")

    def close(self) -> None:
        """Stops Chrome and everything it started, including the host."""
        try:
            os.killpg(self.process.pid, signal.SIGTERM)
            self.process.wait(timeout=10)
        except ProcessLookupError:
            pass
        except subprocess.TimeoutExpired:
            os.killpg(self.process.pid, signal.SIGKILL)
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


def run(chrome: Browser, friday: Friday, allowed: str, other: str, context: dict) -> None:
    home: Path = context["home"]
    environment: dict = context["environment"]
    binary = find_binary()

    deadline = time.monotonic() + 30
    while True:
        doctor = json.loads(
            subprocess.check_output([binary, "setup", "doctor"], env=environment)
        )["browser"]
        if doctor["hostReachable"]:
            break
        assert time.monotonic() < deadline, "the extension never reached the host"
        time.sleep(0.5)
    assert doctor["manifestInstalled"]
    socket_path = home / ".friday/browser.sock"
    assert stat.S_IMODE(socket_path.stat().st_mode) == 0o600
    assert stat.S_IMODE(socket_path.parent.stat().st_mode) == 0o700
    passed("Chrome launched the host from the user data dir manifest; socket 0600 in a 0700 dir")

    users_tab = chrome.active_tab()
    assert friday.ok("tabs")["tabs"] == []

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

    for name, path in [("Open popup", "/popup"), ("Quiet popup", "/popup?quiet")]:
        popup = friday.ok("click", tabId=tab, ref=fresh("link", name))["openedTabId"]
        time.sleep(1)
        assert owned() == {tab, popup} and attaches().count(popup) == 1, (owned(), attaches())
        assert chrome.active_tab() == users_tab, f"{name} was activated"
        assert friday.ok("read", tabId=popup)["url"] == f"{allowed}{path}"
        friday.ok("close", tabId=popup)
    passed("target=_blank links, even with stopPropagation and noreferrer, open in the background")

    # A user's page opens windows of its own, and a tab claims a Friday tab as its opener.
    target = chrome.call("Target.createTarget", {"url": f"{allowed}/popup", "background": True})
    session = chrome.call(
        "Target.attachToTarget", {"targetId": target["targetId"], "flatten": True}
    )["sessionId"]
    time.sleep(1)
    before = attaches()
    popup = friday.ok("click", tabId=tab, ref=fresh("button", "Open by script"))["openedTabId"]
    chrome.call(
        "Runtime.evaluate",
        {"expression": "window.open('/popup?users'); 1", "userGesture": True},
        session,
    )
    other_tab = chrome.in_extension(
        f"chrome.tabs.create({{url: '{allowed}/popup', active: false, openerTabId: {tab}}})"
        ".then((t) => t.id)"
    )
    time.sleep(1)
    assert owned() == {tab, popup}, friday.ok("tabs")
    assert attaches()[len(before) :] == [popup], (attaches(), popup, other_tab)
    friday.refused("read", "not a Friday tab", tabId=other_tab)
    friday.refused("close", "not a Friday tab", tabId=users_tab)
    friday.ok("close", tabId=popup)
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
    chrome.call(
        "Runtime.evaluate",
        {"expression": "window.open('/popup?woken'); 1", "userGesture": True},
        session,
    )
    wait_for_tabs(2, 10)
    assert "popup page" in friday.ok("read", tabId=tab)["snapshot"]
    passed("a popup event wakes a stopped service worker and the new tab is still adopted")

    audit = context["audit"].read_text()
    for leak in ("http", "SECRET", "Form", "example.invalid", "ref"):
        assert leak not in audit, leak
    assert "browser_click" in audit and "policy-denied" in audit
    passed("audit log holds operations and outcomes only")


def main() -> None:
    chrome_binary = os.environ.get("CHROME_BIN")
    if not chrome_binary or not Path(chrome_binary).is_file():
        sys.exit("set CHROME_BIN to a Chrome for Testing binary (see the top of this script)")
    # Under /tmp so the socket path stays within the Unix socket limit.
    base = Path(tempfile.mkdtemp(prefix="friday-e2e-", dir="/tmp"))
    home, profile = base / "home", base / "profile"
    home.mkdir()
    environment = {**os.environ, "HOME": str(home)}
    other = serve({"/secret": SECRET}, {})
    allowed = serve({"/form": FORM, "/popup": POPUP}, {"/redirect": f"{other}/secret"})

    # Chrome looks for user-level host manifests inside a custom user data dir.
    subprocess.check_output([find_binary(), "setup", "browser"], env=environment)
    name = "com.padollabs.friday.json"
    (profile / "NativeMessagingHosts").mkdir(parents=True)
    shutil.copy(
        home / "Library/Application Support/Google/Chrome/NativeMessagingHosts" / name,
        profile / "NativeMessagingHosts" / name,
    )

    audit = base / "audit.jsonl"
    chrome = friday = None
    try:
        chrome = Browser(chrome_binary, profile, environment)
        friday = Friday(
            ["--write", "--allow-screenshot", "--allow-site", allowed, "--audit", str(audit)],
            environment,
        )
        context = {"home": home, "environment": environment, "audit": audit}
        run(chrome, friday, allowed, other, context)
        # A normal quit closes the host's stdin; killing the process group would kill the host too.
        chrome.call("Browser.close")
        chrome.process.wait(timeout=10)
        deadline = time.monotonic() + 10
        while (home / ".friday/browser.sock").exists():
            assert time.monotonic() < deadline, "the host did not exit with Chrome"
            time.sleep(0.2)
        passed("the host exits and removes its socket when Chrome quits")
        print("browser e2e passed")
    finally:
        if friday:
            friday.client.close()
        if chrome:
            chrome.close()
        shutil.rmtree(base, ignore_errors=True)


if __name__ == "__main__":
    main()
