---
name: skydive
description: >-
  Drive macOS desktop GUI applications at real-time speed through OpenAI Skydive
  and retrieve structured status or JSON output. Use when the user asks to invoke
  Skydive, automate a native macOS GUI app that has no CLI or API, or visually
  inspect live desktop windows.
---

# Skydive Desktop GUI Automation

Control OpenAI's local **Skydive** real-time WebRTC desktop agent (`~/.codex/skydive/Skydive.app`) programmatically via `./scripts/skydive`.

Resolve `<SKILL_DIR>` to the directory containing this `SKILL.md` file and invoke `<SKILL_DIR>/scripts/skydive`.

## Workflow

### 1. Preflight Check

Run:

```bash
<SKILL_DIR>/scripts/skydive status --json
```

First run on a machine automatically compiles `SkydiveBridge.app` and `SkydiveSink.app` into `~/Library/Application Support/SkydiveBridge/`.

Verify all three gates before dispatching a task:

- **`trusted: true`** — If `false`, run `<SKILL_DIR>/scripts/skydive auth`, ask the user to enable **SkydiveBridge** in **macOS System Settings → Privacy & Security → Accessibility**, and wait for confirmation.
- **`screenLocked: false`** — If `true`, stop and ask the user to unlock the macOS screen.
- **`skydiveSession.busy: false`** — If `true`, wait for the active session to finish or confirm with the user before passing `--interrupt`.

### 2. Dispatch Task

Run `<SKILL_DIR>/scripts/skydive run` asynchronously (or with a shell timeout exceeding `--timeout`) because live GUI workflows typically take 15–90 seconds:

```bash
# Structured JSON extraction + 3-state status closure
<SKILL_DIR>/scripts/skydive run --expect-json --json --verbose --timeout 120 \
  "打开 macOS 时钟应用，切到世界时钟读取所有城市与时间，完成后按 Cmd+Q 退出时钟，返回 {\"clocks\": [{\"city\": \"...\", \"time\": \"...\"}]}"

# Pure GUI workflow with closed-loop status summary (default --mode sink)
<SKILL_DIR>/scripts/skydive run --json --verbose --timeout 120 \
  "打开访达并将当前窗口切换到下载目录，汇报最终路径"
```

#### Prompt & Option Rules

- **State target cleanup explicitly**: Specify whether Skydive should quit (`Cmd+Q`) or leave open any app it launches so windows do not accumulate.
- **Keep `mode="sink"` (default) even for action tasks**: `SkydiveSink.app` opens a self-closing floating card (`Skydive 结果回传框`) with three buttons (**成功并提交** / **受阻/需确认** / **执行失败**) and clipboard paste support (`⌘V` / **粘贴**), returning deterministic status without touching `TextEdit` or disk files.
- **Dodge occluded corners**: Pass `--corner bottom-left`, `top-right`, or `top-left` when the target application has interactive controls in the bottom-right corner.
- **Respect physical mouse pause**: Moving the physical mouse pauses Skydive (`skydiveSession.paused: true`). Warn the user not to move the mouse during execution.

### 3. Interpret Outcome

Parse the JSON envelope `{ ok, task_status, reply, data, elapsed_sec }` and CLI exit code:

| `task_status` | Exit Code | Action |
| :--- | :--- | :--- |
| `success` | `0` | Task succeeded. Read structured payload from `data` (with `--expect-json`) or summary from `reply`. |
| `blocked` | `5` | Skydive hit a missing window, login gate, permission dialog, or ambiguity. Report `reply` to the user rather than blind-retrying. |
| `failed` / `incomplete` | `6` | UI action failed or session ended early. Surface `reply` and `diagnostics`. |
| `timeout` | `2` | Execution exceeded `--timeout` (Skydive is automatically stopped unless `--no-stop-on-timeout` is set). |

## Auxiliary Commands

```bash
# Emergency stop an active Skydive session
<SKILL_DIR>/scripts/skydive stop

# Inspect Skydive's live AXUIElement hierarchy
<SKILL_DIR>/scripts/skydive inspect --menu --compact
```

For Python integration (`from skydive_client import Skydive`), import `<SKILL_DIR>/scripts/skydive_client.py`.
