<img src="assets/icon.svg" width="64" height="64" alt="">

# F.R.I.D.A.Y

A window-scoped accessibility driver for macOS 13+, built for agents. One Swift executable that is both a CLI and an MCP server, with no daemon and no model.

## Install from source

Use Swift 6 and the macOS SDK. This is an [MIT](LICENSE) source release, not a notarized binary.

```sh
git clone https://github.com/fadilhim/friday.git
cd friday
swift build -c release
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/F.R.I.D.A.Y "$HOME/.local/bin/friday"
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
- Exit codes: 0 success, 1 failure, 2 usage or invalid input, 3 missing permission.

## MCP

```sh
friday setup claude          # or codex, cursor, t3 (prints the payload only), skill
friday setup claude --write --allow-bundle com.example.app --force
friday setup remove claude
```

`friday mcp` serves `friday_apps`, `friday_inspect`, `friday_act`, `friday_batch`, `friday_scroll` and `friday_screenshot` over stdio. It is read-only until told otherwise:

| Flag | Effect |
| --- | --- |
| `--write --allow-bundle <id>` | Allow actions on that app only (repeatable) |
| `--allow-screenshot` | Allow `friday_screenshot` |
| `--max-actions <n>` | Cap steps per call, checked before the first one (default 20). Not a session total |
| `--dry-run` | Validate and report without acting |
| `--audit <path>` | Owner-only JSONL log of operation, pid, outcome and error category. If it cannot be written, the call fails |

The same flags restrict CLI commands, which are otherwise unrestricted. The audit log never records window titles, roles, labels, values, paths or error text.

Read [Security](SECURITY.md) before connecting an agent. Even read-only access can expose window contents.

## Limits

- One window at a time. No menu bar or system dialogs, and nothing drawn on a canvas.
- WebKit builds its tree on first use and only for a window that has been shown. A freshly opened or never-visible web view can look empty; inspect again.
- Typing into a web field may make that window the app's main window.
- `select` opens the pop-up's menu briefly. Combo boxes are not supported.
- Screenshots use `CGWindowListCreateImage`, which Apple has deprecated.

## Development

```sh
scripts/check.sh            # lint, release build, tests, fixture build
python3 scripts/benchmark.py  # live checks and latency; needs both permissions
```

`scripts/release.sh` signs and notarizes a universal binary and `scripts/homebrew-formula.sh` writes its formula. Both are run by hand and publish nothing.

See `.agents/skills/friday/SKILL.md` for the agent workflow.
