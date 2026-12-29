# skydive-bridge

[English](README.md) | [简体中文](README.zh-CN.md)

将 macOS 上的 OpenAI **Skydive**（随 ChatGPT 桌面端分发的实时 WebRTC 桌面控制 Agent）封装为可编程 CLI、零依赖 Python SDK 与通用 Agent Skill。

## 背景

传统 `computer_use`（截图 → 推理 → 单步点击）每步都有数秒延迟；Skydive 基于 WebRTC 实时屏幕流，操作原生 GUI 的速度高出一个量级，但官方仅提供纯手动 GUI 浮窗：

- 无 CLI 参数、URL Scheme、AppleScript 字典（`sdef`）或本地 RPC 接口；
- 输入框位于非激活态 `NSPanel`，忽略 `AXConfirm` 与针对 PID 的合成回车，必须经由 HID 事件层提交；
- 无障碍树中不保留回复文本，传统方案只能退而求其次去读私有 SQLite 或做脆弱的截屏 OCR。

`skydive-bridge` 完全基于 macOS 公开 API 解决上述三个问题——不做二进制注入、不碰私有数据库、不依赖截屏 OCR。

## 核心设计

1. **`SkydiveBridge.app`**（`LSUIElement` 原生后台守护进程）— 独立承载 macOS「辅助功能」授权，仅监听当前用户私有的 `0600` Unix Socket（`~/Library/Application Support/SkydiveBridge/bridge.sock`），硬编码白名单仅限访问 `com.openai.sky.dive` 与 `com.openai.codex`。
2. **零进程全自动冷启动** — 即使 `ChatGPT` 与 `Skydive` 均未启动，也会自动拉起 `ChatGPT.app` → 唤醒 Chromium DOM 无障碍树 → 触发左下角 `打开 Skydive` → 发送 `⌘D` 展开输入框并静默关闭麦克风。
3. **`SkydiveSink.app`**（自销毁三态结果回传浮窗）— Skydive 是纯键鼠 GUI Agent，没有后台写文件接口（直接要求它写文件会导致它打开 `TextEdit.app` 并残留窗口）。调用期间屏幕角落会自动弹出紧凑的「Skydive 结果回传框」（支持 `⌘V` / 一键粘贴，关闭智能引号防破坏 JSON），提供 **成功并提交 / 受阻·需确认 / 执行失败** 三态按钮；点击瞬间内存直传结果并毫秒级销毁退出。

## 环境要求

- macOS 26+，已登录 **ChatGPT 桌面端**并启用 **Skydive**
- Python 3.9+ 与 `/usr/bin/swiftc`（Xcode Command Line Tools）

## 安装

### 作为 Agent Skill 全局安装（支持 Claude Code / Codex / Cursor / Antigravity）

```bash
npx skills add lichenxicatapple-blip/skydive-bridge -g -y
```

### 独立克隆使用

```bash
git clone https://github.com/lichenxicatapple-blip/skydive-bridge.git
cd skydive-bridge
./bin/skydive auth
```

首次运行会自动通过 `swiftc` 在本机编译 `SkydiveBridge.app` 与 `SkydiveSink.app` 至 `~/Library/Application Support/SkydiveBridge/`（避免未公证下载包被 Gatekeeper 拦截，且后续 `npx skills update` 更新代码不会覆盖二进制导致辅助功能权限失效）。首次执行后在 **系统设置 → 隐私与安全性 → 辅助功能** 中打开 **SkydiveBridge** 开关即可。

## 使用

### CLI

```bash
# 查看桥接守护进程授权及 Skydive 实时状态
./bin/skydive status

# 执行 GUI 任务并解析返回的结构化 JSON
./bin/skydive run --expect-json --json --timeout 90 \
  '打开 macOS 时钟应用，切换到世界时钟读取所有城市与时间，按 Cmd+Q 退出时钟，返回 {"clocks": [{"city": "...", "time": "..."}]}'

# 纯桌面动作执行（依然通过三态回传框返回 success / blocked / failed 状态与摘要）
./bin/skydive run --json "将访达当前窗口切换到下载目录并汇报结果"

# 当目标软件右下角有需要点击的按钮时，切换回传框停靠角（支持拖拽）
./bin/skydive run --corner bottom-left "点击当前窗口右下角的导出按钮"

# 紧急中断正在运行的任务
./bin/skydive stop
```

#### 退出码

| 退出码 | 含义 |
| :--- | :--- |
| `0` | `task_status == "success"` |
| `2` | 执行超时（默认自动停止当前 Skydive 会话） |
| `3` | `SkydiveBridge.app` 尚未获得 macOS 辅助功能权限 |
| `4` | macOS 当前处于锁屏状态（`com.apple.loginwindow`） |
| `5` | `task_status == "blocked"`（目标窗口不存在、遇到登录墙或指令存在歧义） |
| `6` | `task_status == "failed"` 或会话异常结束未回传 |

### Python SDK

```python
from skydive_client import Skydive

client = Skydive()

res = client.run(
    '打开 macOS 计算器，点击按键计算 (512 + 488) * 27，按 Cmd+Q 退出计算器，返回 {"result": "..."}',
    expect_json=True,
    timeout_sec=90,
)
if res.ok:
    print(res.data)          # {'result': '27,000'}
else:
    print(res.task_status, res.reply)
```

## 安全与运行机制

- **系统弹窗最小保护**：仅在 `SecurityAgent`、`CoreServicesUIAgent`、`UserNotificationCenter`、`universalAccessAuthWarn` 等系统权限弹窗处于前台（`frontmost`）时拦 HID 键入，或在其直接盖住点击坐标时拦点击（返回 `423`）；后台残留窗口不再误拦正常使用，`status` 通过 `securityBlockWindows` 透出命中窗口明细。
- **物理鼠标暂停**：运行期间人工大幅移动物理鼠标会触发 Skydive 官方暂停保护（`paused=True`），执行期间请勿移动鼠标。
- **防息屏保护**：任务执行期间自动持有 `caffeinate -diu` 断言，防止长任务中途触发系统空闲锁屏。

## License

[MIT](LICENSE)
