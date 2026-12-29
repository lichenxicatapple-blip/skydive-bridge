# skydive-bridge

[English](README.md) | [简体中文](README.zh-CN.md)

Turn OpenAI **Skydive** (the real-time WebRTC desktop agent bundled with ChatGPT for macOS) into a programmable CLI, zero-dependency Python SDK, and universal Agent Skill.

## Why

Turn-based `computer_use` loops (`screenshot → inference → click`) take seconds per click. Skydive streams desktop frames over WebRTC and drives native macOS apps at interactive speed, but ships strictly as a manual GUI overlay:

- No CLI flags, URL schemes, AppleScript dictionary (`sdef`), or public RPC.
- Non-activating `NSPanel` composer that ignores synthetic `AXConfirm` / PID-targeted `Enter` events and requires HID-level keystrokes.
- Transient visual/voice replies with no persistent response text in the Accessibility tree.

`skydive-bridge` closes all three gaps using public macOS APIs only—no binary patching, private SQLite polling, or fragile screen OCR.

## Architecture

1. **`SkydiveBridge.app`** (`LSUIElement` Swift daemon) — Owns a single isolated macOS **Accessibility** grant and listens on an owner-only (`0600`) Unix socket at `~/Library/Application Support/SkydiveBridge/bridge.sock`. Hard-allowlisted to `com.openai.sky.dive` and `com.openai.codex`.
2. **Zero-Process Cold Boot** — If neither Skydive nor ChatGPT is running, wakes `ChatGPT.app`, activates Chromium's DOM Accessibility tree, triggers `Open Skydive`, expands the collapsed text composer (`⌘D`), and mutes the mic.
3. **`SkydiveSink.app`** (Self-closing 3-state receiver card) — Because Skydive is a pure GUI agent with no background file API, asking it to save files forces it to launch `TextEdit.app`. Instead, `skydive-bridge` displays a compact floating inbox (`Skydive 结果回传框`) with clipboard paste (`⌘V`) and three outcome buttons (**Success** / **Blocked** / **Failed**). The moment Skydive submits, the payload is captured byte-exact and the card terminates.

## Requirements

- macOS 26+ with **ChatGPT Desktop** signed in and **Skydive** enabled.
- Python 3.9+ and `/usr/bin/swiftc` (Xcode Command Line Tools).

## Install

### As an Agent Skill (Claude Code, Codex, Cursor, Antigravity)

```bash
npx skills add lichenxicatapple-blip/skydive-bridge -g -y
```

### Standalone Clone

```bash
git clone https://github.com/lichenxicatapple-blip/skydive-bridge.git
cd skydive-bridge
./bin/skydive auth
```

On first run, `setup.sh` compiles `SkydiveBridge.app` and `SkydiveSink.app` locally into `~/Library/Application Support/SkydiveBridge/` (avoiding Gatekeeper quarantine on unsigned downloads and preserving Accessibility trust across `npx skills update`). Enable **SkydiveBridge** once in **System Settings → Privacy & Security → Accessibility**.

## Usage

### CLI

```bash
# Check bridge trust and live Skydive session state
./bin/skydive status

# Run a GUI workflow and parse structured JSON output
./bin/skydive run --expect-json --json --timeout 90 \
  'Open macOS Clock, read all cities and times under World Clock, quit Clock (Cmd+Q), and return {"clocks": [{"city": "...", "time": "..."}]}'

# Run a GUI action with closed-loop status reporting (success / blocked / failed)
./bin/skydive run --json "Switch Finder to ~/Downloads and report the current view"

# Relocate the floating receiver card if bottom-right is needed by the target app
./bin/skydive run --corner bottom-left "Click the bottom-right export button in the active window"

# Interrupt an active Skydive session
./bin/skydive stop
```

#### Exit Codes

| Code | Meaning |
| :--- | :--- |
| `0` | `task_status == "success"` |
| `2` | Execution timed out (`Skydive` stopped automatically unless `--no-stop-on-timeout`) |
| `3` | Accessibility permission not yet granted to `SkydiveBridge.app` |
| `4` | macOS screen is locked (`com.apple.loginwindow`) |
| `5` | `task_status == "blocked"` (missing window, login wall, or ambiguity reported by Skydive) |
| `6` | `task_status == "failed"` or session ended without submitting |

### Python SDK

```python
from skydive_client import Skydive

client = Skydive()

res = client.run(
    'Open macOS Calculator, click buttons for (512 + 488) * 27, quit Calculator, and return {"result": "..."}',
    expect_json=True,
    timeout_sec=90,
)
if res.ok:
    print(res.data)          # {'result': '27,000'}
else:
    print(res.task_status, res.reply)
```

## Safety & Operational Notes

- **Security dialog circuit breaker**: `SkydiveBridge.app` blocks HID key injection only when a macOS security/authorization dialog is frontmost (`SecurityAgent`, `CoreServicesUIAgent`, `UserNotificationCenter`, or `universalAccessAuthWarn`), and blocks `click_element_center` only when such a window sits directly over the click point (`423`). Background dialogs do not block normal runs; `status` reports any visible security windows under `securityBlockWindows`.
- **Physical mouse pause**: Moving the physical mouse pauses Skydive by design. Hands off the mouse during execution.
- **Sleep prevention**: Active runs hold a `caffeinate -diu` assertion so idle screen lock does not freeze the GUI mid-task.

## License

[MIT](LICENSE)
