---
name: friday
description: Drive one macOS app window through the F.R.I.D.A.Y CLI or its MCP server (apps, inspect, act, batch, scroll, screenshot, setup). Use when a task asks to click, type, scroll or read controls in a specific macOS app window, or to test this driver against a disposable fixture.
---

# F.R.I.D.A.Y

Window-scoped macOS accessibility driver. One SwiftPM executable, no daemon, no model.

Build the release binary before use:

```sh
swift build -c release
.build/release/F.R.I.D.A.Y --help
```

## Workflow

1. `apps` lists processes with accessibility windows (`pid`, `name`, window titles).
2. `inspect --pid <pid> --window "<exact title>"` returns a compact JSON tree. Check `value` on checkboxes and text fields; secure field values are never read.
3. Drive with `batch` (several steps, one launch) or `act` (one step). Both accept the same step JSON.
4. Re-inspect and confirm state through the app or a test fixture. A zero exit code only means the accessibility action was accepted, not that the app did what you wanted.

```sh
F.R.I.D.A.Y batch --pid 123 --window "Local signup fixture" --steps '[
  {"op":"set","role":"textfield","label":"Email","value":"case@example.invalid"},
  {"op":"press","role":"checkbox","label":"Subscribe to offers"},
  {"op":"press","role":"button","label":"Continue"},
  {"op":"press","role":"button","label":"Create account"}
]'
```

`--steps-file <path>` or `--steps -` (stdin) avoids shell quoting. `act --step '<json>'` runs one step.

Steps:

- `press` — role + label, for buttons, checkboxes, radio buttons, links, menu items.
- `set` — role + label + value, for text fields. Uses AXValue when the app applies it; otherwise it verifies focus and a full-field selection, then uses AXSelectedText or key events posted to the target pid only. The written value is read back before success is reported, and it fails closed if a fallback cannot be verified.
- `focus` — role + label.
- `scroll` — `direction` up/down, `pages`, optional `label` when a window has several scroll areas.
- `expect` — role + label, plus optional `value`, `checked` or `enabled` assertions. Polls up to `timeoutMs` (default 2000, max 10000), then fails.
- `select` — role + label + value, chooses one option in a pop-up button (not combo boxes) and reads it back. Fails closed unless exactly one option matches.

Other commands:

```sh
F.R.I.D.A.Y scroll --pid 123 --window "Exact title" --direction down --pages 2
F.R.I.D.A.Y screenshot --pid 123 --window "Exact title" --out /tmp/window.png
```

`scroll` reports the scrollbar before/after and exits nonzero when nothing moved. `screenshot` captures only the named window with CoreGraphics; there is no full-screen option and no screenshot is taken unless this command runs.

## MCP server

`F.R.I.D.A.Y mcp` speaks newline-delimited JSON-RPC over stdio (MCP). stdout carries protocol messages only. It exposes:

- `friday_apps` — list processes with accessibility windows.
- `friday_inspect` — accessibility tree for one exact window.
- `friday_act` — one step in one exact window.
- `friday_batch` — several steps, stopping at the first failure.
- `friday_scroll` — scroll and report the observed position.
- `friday_screenshot` — capture only the named window and return a base64 PNG. The server writes to a private temporary directory and deletes it immediately; callers cannot pass a path.

Server policy is read-only by default. Pass explicit opt-ins after `mcp`:

```sh
F.R.I.D.A.Y mcp --allow-bundle com.example.fixture --write --max-actions 20 --audit /tmp/friday-audit.jsonl
F.R.I.D.A.Y mcp --allow-screenshot
```

All six tools are listed regardless of policy; a disallowed call returns an error result. `--write` requires at least one `--allow-bundle <bundle id>`; `--read-only` is the default; `--allow-screenshot` enables capture; `--dry-run` reports actions without applying them; `--max-actions N` caps each call, not the session (default 20), and is checked before any step runs; `--audit <path>` records operation, pid, outcome and error category, never window titles, labels, values or paths.

## Setup

Setup only edits local client configuration; it never copies the binary or modifies the checkout.

```sh
F.R.I.D.A.Y setup claude [--dry-run] [policy options]
F.R.I.D.A.Y setup codex  [--dry-run] [policy options]
F.R.I.D.A.Y setup cursor [--dry-run] [policy options]
F.R.I.D.A.Y setup t3     [policy options]        # prints a t3_mcp_server_update payload
F.R.I.D.A.Y setup skill  [--claude] [--dry-run]
F.R.I.D.A.Y setup remove <claude|codex|cursor|skill> [--claude] [--dry-run]
F.R.I.D.A.Y setup doctor
```

Registrations use the binary's stable absolute path, are idempotent, preserve unrelated config, refuse conflicting entries unless `--force` is passed, and keep the read-only default unless policy opt-ins are supplied. `doctor` reports Accessibility and Screen Recording permission status without prompting.

## Safety rules

- Always pass both `--pid` and the exact `--window` title. There is no frontmost-window fallback.
- Exactly one window title and exactly one role+label must match. Missing, duplicate, renamed or replaced targets fail closed. Do not work around an ambiguity error by guessing; inspect first.
- Each step re-resolves the window and element. A window that closes or changes during a batch stops the batch.
- Stop at the first failed step. Never resend a submission because a call timed out.
- Only operate on disposable test fixtures or a window the user explicitly named. Do not screenshot personal windows.
- Accessibility or Screen Recording permission is required for the process running the CLI. `setup doctor` reports which one is missing.
- Do not register the MCP server in a live client config unless the user asked. Test setup with `--dry-run` or an isolated HOME.

## Limits

- One window at a time; no app menus outside the window, no system dialogs, no canvas or image understanding, no persistence between calls.
- `set` on a secure text field cannot be verified from accessibility and is not supported.
- WebKit exposes its tree lazily; the CLI retries an unfound target for about one second before failing. Inspect again after navigation.
- Screenshot uses the deprecated `CGWindowListCreateImage`. It still works on macOS 26 but may need replacement if removed.
