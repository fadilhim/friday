<img src="assets/icon.svg" width="64" height="64" alt="">

# friday

A window-scoped accessibility driver for macOS 13+, built for agents. One Swift executable that is both a CLI and an MCP server, with no daemon and no model. A small Chrome extension adds [browser tools](#browser).

## Install from source

Use Swift 6 and the macOS SDK. This is an [MIT](LICENSE) source release, not a notarized binary.

```sh
git clone https://github.com/fadilhim/friday.git
cd friday
swift build -c release
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/friday "$HOME/.local/bin/friday"
export PATH="$HOME/.local/bin:$PATH"
friday setup doctor
friday apps
```

Keep that directory on your PATH in new shells. Replace the example PID and title with a disposable test window. The batch modifies that window.

```sh
friday inspect --pid 123 --window "Example signup"
friday batch --pid 123 --window "Example signup" --steps '[
  {"op":"set","role":"textfield","label":"Email","value":"case@example.invalid"},
  {"op":"press","role":"button","label":"Continue"},
  {"op":"expect","role":"statictext","label":"Done","timeoutMs":3000}
]'
```

The process running it needs Accessibility permission, plus Screen Recording for screenshots. `setup doctor` reports both.

## Behaviour

- Every target is a pid, an exact window title and exactly one role+label. Missing, duplicated or replaced targets fail, as does a tree too large to search completely.
- A press is sent once and never retried. A batch stops at the first failed step.
- `set` reads the value back before reporting success. Secure fields are never read or written.
- Steps are `press`, `set`, `focus`, `select` (pop-up buttons), `expect` and `scroll`.
- Background is the default, so you can keep working. `select` and a `press` on a pop-up or menu button are refused, and so are `focus` and the typing fallback of `set` while the target app is frontmost. `--foreground` on `act` and `batch` (`foreground: true` in MCP) allows them; agents are told to ask first. It does not widen policy.
- In background mode a batch or scroll stops if the target app comes to the front. Friday does not switch you back.
- Exit codes: 0 success, 1 failure, 2 usage or invalid input, 3 missing permission.

## MCP

```sh
friday setup claude          # or codex, cursor, t3 (prints the payload only), skill
friday setup claude --write --allow-bundle com.example.app --force
friday setup remove claude
```

`--force` replaces a different `friday` entry. Cursor keeps the entry's other settings. Claude and Codex would drop them, so setup refuses if the entry has any, such as env or tool approvals: edit it by hand, or remove it first. Claude and Codex entries are user-level; project entries are left alone.

`friday mcp` serves `friday_apps`, `friday_inspect`, `friday_act`, `friday_batch`, `friday_scroll` and `friday_screenshot` over stdio. It is read-only until told otherwise:

| Flag | Effect |
| --- | --- |
| `--write --allow-bundle <id>` | Allow actions on that app only (repeatable) |
| `--allow-site <origin>` | Allow the browser tools on that exact origin (repeatable). `--write` also enables browser click and type |
| `--allow-all-sites` | Allow the browser tools on any http or https site |
| `--block-site <domain>` | Block that host and its subdomains in the browser tools (repeatable). Always wins |
| `--allow-screenshot` | Allow `friday_screenshot` |
| `--max-actions <n>` | Cap steps per call, checked before the first one (default 20). Not a session total |
| `--dry-run` | Validate and report without acting |
| `--audit <path>` | Owner-only JSONL log of operation, pid, outcome and error category. If it cannot be written, the call fails |

The same flags restrict CLI commands, which are otherwise unrestricted. The audit log never records window titles, roles, labels, values, paths or error text.

Read [Security](SECURITY.md) before connecting an agent. Even read-only access can expose window contents.

## Browser

The MCP server can open tabs in your normal, signed-in Chrome (125+) and read, click, type, scroll and screenshot them in the background.

```sh
friday setup browser       # native messaging manifest; says which folder to load
friday setup claude --write --allow-site https://example.com --allow-screenshot --force
```

Then open `chrome://extensions`, turn on Developer mode, click Load unpacked and choose the `extension` folder. Setup prints its path when it is next to the executable or in the checkout that built it. After the source install above, it is `extension` in your clone; keep the clone. `setup doctor` reports whether the manifest is installed and the extension is reachable. After updating friday, reload the extension in `chrome://extensions`: an older one refuses everything once `--allow-all-sites` or `--block-site` is used. `setup remove browser` removes the manifest.

The tools are `friday_browser_tabs`, `_navigate`, `_read`, `_click`, `_type`, `_scroll`, `_screenshot` and `_close`.

- Friday touches only tabs it opened and tabs those open. Your other tabs are never listed or read.
- Friday's tabs sit in a purple tab group named "Friday", one per window. The group is only a label: a tab of yours that ends up in it stays off limits.
- Without `--allow-site` or `--allow-all-sites` every browser tool is denied. An origin is an exact scheme, host and port, with no wildcards; `https://www.example.com` is a different site from `https://example.com`. A tab that leaves the allowed sites can only be listed (without URL or title) and closed.
- `--allow-all-sites` allows every http and https site, including plain http pages and sites on your local network. A malicious page can then try to steer the agent to any site where you are signed in, so block your sensitive sites: `--allow-all-sites --block-site paypal.com --block-site mybank.example`.
- `--block-site` takes a bare host name or IP address. `paypal.com` also blocks `www.paypal.com`, on any scheme and port, but not `notpaypal.com`. An IP address matches only itself. A value Friday cannot read stops the server from starting. A tab on a blocked site can only be listed (without URL or title) and closed.
- A block limits what Friday reads and does, not what Chrome requests: a redirect, link or form can still send a request to a blocked site, and frames from it inside an allowed page show in screenshots and can receive clicks on the frame. It matches names, so another domain or the IP address of the same server is not covered.
- Click and type need `--write`. Navigate, scroll and close do not, and opening a URL can itself change things on a badly built site.
- Refs from `read` are good until the next read or navigation. Password fields are never read or filled. JavaScript dialogs are dismissed, never accepted.
- Chrome shows its "started debugging this browser" banner while tabs are in use. Cancel on it releases them.
- Page content is untrusted input to your agent.

Chrome stops an extension from debugging a page that contains another extension's frame, which password managers, translators and similar extensions insert. Friday removes those frames, in its own tabs only, and attaches again. That is why it asks for the `scripting` permission and access to `http` and `https` sites. In those tabs the other extension's popup or menu will not appear; reload the tab yourself if you take it over after cancelling Friday.

How it works: the extension starts the same executable as its native messaging host, which listens on `~/.friday/browser.sock` (owner only). The policy limits MCP clients, not other programs running as you, which can also reach that socket.

## Limits

- One window at a time. No menu bar or system dialogs, and nothing drawn on a canvas.
- WebKit builds its tree on first use and only for a window that has been shown. A freshly opened or never-visible web view can look empty; inspect again.
- Typing into a web field may make that window the app's main window.
- `select` opens the pop-up's menu briefly. Combo boxes are not supported.
- Background mode cannot stop an app from activating itself; it notices afterwards. A window that is hidden or on another Space may not be found, and Friday can only suggest another Space with Screen Recording permission. A locked screen is reported when a window lookup fails.
- Screenshots use `CGWindowListCreateImage`, which Apple has deprecated.
- Browser: Google Chrome and one profile at a time. Iframe content is not read or clickable, though screenshots show it. No file uploads, and downloads a click starts are not controlled.
- Browser: when another extension inserts its frame just as Friday clicks or types, the call reports that the action may have happened and is not repeated. An extension that does so on every focus or mouse press makes `type` report this each time, and `submit` or the click may not go through. Turn that extension off for the site. A page dialog that opens in the moment Friday is detached is not dismissed or reported by Friday.
- Browser: Friday sends a Command-click on `target=_blank` links, then opens the allowed URL in an inactive tab unless the page cancels the click. Chrome can still come forward if a page stops the click before Friday's listener sees it (for example with `stopImmediatePropagation()`), calls `window.open`, submits a targeted form or opens a named link target. Friday still adopts those tabs.

## Development

```sh
scripts/check.sh            # lint, release build, tests, fixture build
python3 scripts/benchmark.py  # live checks and latency; needs both permissions
CHROME_BIN=<Chrome for Testing binary> python3 scripts/browser-e2e.py  # headless browser tools
```

`scripts/release.sh` signs and notarizes a universal binary and `scripts/homebrew-formula.sh` writes its formula. Both are run by hand and publish nothing.

See `.agents/skills/friday/SKILL.md` for the agent workflow.
