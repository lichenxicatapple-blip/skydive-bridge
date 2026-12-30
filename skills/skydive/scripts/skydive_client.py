#!/usr/bin/env python3
"""Zero-dependency Python SDK for controlling OpenAI Skydive on macOS."""

from __future__ import annotations

__version__ = "0.1.0"
__all__ = [
    "BridgeTransport",
    "PermissionNotGrantedError",
    "ScreenLockedError",
    "Skydive",
    "SkydiveError",
    "SkydiveResult",
    "SkydiveSessionState",
    "default_socket_path",
    "format_compact_tree",
    "walk_ax_tree",
]

import dataclasses
import json
import os
import pathlib
import shutil
import socket
import subprocess
import threading
import time
import uuid
from typing import Any, Callable, Dict, List, Optional, Tuple

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
SKILL_DIR = SCRIPT_DIR.parent
APP_SUPPORT_DIR = pathlib.Path("~/Library/Application Support/SkydiveBridge").expanduser()
TRUSTED_BUNDLE_RECORD = APP_SUPPORT_DIR / "trusted_bundle_path.txt"
SETUP_SCRIPT = SCRIPT_DIR / "setup.sh"
DEFAULT_PROFILE_PATH = SKILL_DIR / "config" / "profile.json"
DEFAULT_SPOOL_DIR = pathlib.Path("~/Documents/Skydive").expanduser()


def resolve_bridge_app_bundle() -> pathlib.Path:
    env_app = os.environ.get("SKYDIVE_BRIDGE_APP")
    if env_app and pathlib.Path(env_app).exists():
        return pathlib.Path(env_app)
    if TRUSTED_BUNDLE_RECORD.exists():
        recorded = pathlib.Path(TRUSTED_BUNDLE_RECORD.read_text(encoding="utf-8").strip())
        if (recorded / "Contents" / "MacOS" / "SkydiveBridge").exists():
            return recorded
    installed_app = APP_SUPPORT_DIR / "SkydiveBridge.app"
    if not (installed_app / "Contents" / "MacOS" / "SkydiveBridge").exists() and SETUP_SCRIPT.exists():
        subprocess.run([str(SETUP_SCRIPT)], check=True)
    return installed_app


def resolve_sink_binary() -> pathlib.Path:
    installed_sink = APP_SUPPORT_DIR / "SkydiveSink.app" / "Contents" / "MacOS" / "SkydiveSink"
    if not installed_sink.exists() and SETUP_SCRIPT.exists():
        subprocess.run([str(SETUP_SCRIPT), "--sink-only"], check=True)
    return installed_sink

SAFE_SCALAR_ATTRS = (
    "AXRole",
    "AXSubrole",
    "AXRoleDescription",
    "AXIdentifier",
    "AXTitle",
    "AXDescription",
    "AXPlaceholderValue",
    "AXValue",
    "AXHelp",
    "AXEnabled",
    "AXFocused",
)


class SkydiveError(RuntimeError):
    """Base error raised by Skydive client operations."""

    def __init__(self, message: str, code: int = -1, details: Optional[Dict[str, Any]] = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


class PermissionNotGrantedError(SkydiveError):
    """Raised when SkydiveBridge.app lacks macOS Accessibility permission."""


class ScreenLockedError(SkydiveError):
    """Raised when macOS screen is locked (loginwindow), preventing GUI interaction."""


@dataclasses.dataclass
class SkydiveSessionState:
    composer_open: bool
    voice_active: bool
    busy: bool
    paused: bool
    usage_text: Optional[str]
    composer_menu_title: Optional[str]
    voice_menu_title: Optional[str]
    input_path: Optional[str]
    input_value: Optional[str]

    def to_dict(self) -> Dict[str, Any]:
        return dataclasses.asdict(self)


@dataclasses.dataclass
class SkydiveResult:
    ok: bool
    task_status: str
    status: str
    prompt: str
    reply: str
    data: Any = None
    output_file: Optional[str] = None
    elapsed_sec: float = 0.0
    diagnostics: Dict[str, Any] = dataclasses.field(default_factory=dict)

    def to_dict(self) -> Dict[str, Any]:
        return dataclasses.asdict(self)


def default_socket_path() -> str:
    env_sock = os.environ.get("SKYDIVE_BRIDGE_SOCK")
    if env_sock:
        return env_sock
    candidate = os.path.expanduser("~/Library/Application Support/SkydiveBridge/bridge.sock")
    if len(candidate.encode("utf-8")) <= 96:
        return candidate
    return f"/tmp/skydivebridge-{os.getuid()}/bridge.sock"


def _parse_array_len(val: Any) -> int:
    if isinstance(val, str) and val.startswith("<array:") and val.endswith(">"):
        try:
            return int(val[7:-1])
        except ValueError:
            return 0
    return 0


class BridgeTransport:
    """Persistent Unix Domain Socket JSON-RPC client for SkydiveBridge.app."""

    def __init__(
        self,
        socket_path: Optional[str] = None,
        app_bundle: Optional[pathlib.Path] = None,
        auto_launch: bool = True,
    ) -> None:
        self.socket_path = socket_path or default_socket_path()
        self.app_bundle = pathlib.Path(app_bundle) if app_bundle is not None else None
        self.auto_launch = auto_launch
        self._lock = threading.RLock()
        self._sock: Optional[socket.socket] = None
        self._rfile: Any = None

    def close(self) -> None:
        with self._lock:
            if self._rfile is not None:
                try:
                    self._rfile.close()
                except Exception:
                    pass
                self._rfile = None
            if self._sock is not None:
                try:
                    self._sock.close()
                except Exception:
                    pass
                self._sock = None

    def _connect_locked(self, timeout_sec: float = 15.0) -> None:
        if self._sock is not None:
            self._sock.settimeout(timeout_sec)
            return
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout_sec)
        sock.connect(self.socket_path)
        self._sock = sock
        self._rfile = sock.makefile("rb")

    def ensure_running(self, timeout_sec: float = 5.0) -> None:
        if self._can_ping():
            return
        self.close()
        if not self.auto_launch:
            raise SkydiveError(f"SkydiveBridge is not running at {self.socket_path}")
        bundle = self.app_bundle or resolve_bridge_app_bundle()
        if not bundle.exists():
            raise SkydiveError(f"SkydiveBridge.app not found at {bundle}. Run scripts/setup.sh first.")

        subprocess.run(
            ["/usr/bin/open", "-g", "-a", str(bundle)],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        deadline = time.monotonic() + timeout_sec
        while time.monotonic() < deadline:
            if self._can_ping():
                return
            time.sleep(0.1)
        raise SkydiveError(f"Timed out waiting for SkydiveBridge socket at {self.socket_path}")

    def _can_ping(self) -> bool:
        if not os.path.exists(self.socket_path):
            return False
        try:
            resp = self._send_once("ping", {}, timeout_sec=1.5)
            return bool(resp.get("ok"))
        except Exception:
            self.close()
            return False

    def _send_once(self, method: str, params: Dict[str, Any], timeout_sec: float = 15.0) -> Dict[str, Any]:
        payload = (json.dumps({"method": method, "params": params}, ensure_ascii=False) + "\n").encode("utf-8")
        with self._lock:
            self._connect_locked(timeout_sec=timeout_sec)
            assert self._sock is not None and self._rfile is not None
            self._sock.sendall(payload)
            line = self._rfile.readline()
            if not line:
                self.close()
                raise SkydiveError(f"Connection closed by SkydiveBridge during '{method}'")
            return json.loads(line.decode("utf-8"))

    def call(
        self,
        method: str,
        params: Optional[Dict[str, Any]] = None,
        timeout_sec: float = 15.0,
    ) -> Dict[str, Any]:
        self.ensure_running()
        try:
            resp = self._send_once(method, params or {}, timeout_sec=timeout_sec)
        except Exception:
            self.close()
            self.ensure_running()
            resp = self._send_once(method, params or {}, timeout_sec=timeout_sec)

        if not resp.get("ok"):
            err = resp.get("error") or {}
            code = int(err.get("code", -1))
            msg = str(err.get("message", "Unknown bridge error"))
            if code == 401:
                raise PermissionNotGrantedError(msg, code=code, details=err)
            raise SkydiveError(msg, code=code, details=err)
        return resp.get("result") or {}

    def get_attr(
        self,
        path: str,
        attribute: str,
        bundle_id: str = "com.openai.sky.dive",
    ) -> Tuple[bool, Any]:
        """Fast attribute lookup returning (exists, value) without raising on missing paths/attrs."""
        self.ensure_running()
        try:
            resp = self._send_once(
                "get_attribute",
                {"bundleId": bundle_id, "path": path, "attribute": attribute},
                timeout_sec=5.0,
            )
        except Exception:
            self.close()
            return False, None
        if not resp.get("ok"):
            err = resp.get("error") or {}
            if int(err.get("code", -1)) == 401:
                raise PermissionNotGrantedError(str(err.get("message", "Accessibility permission not granted")), code=401)
            return False, None
        return True, (resp.get("result") or {}).get("value")


def walk_ax_tree(node: Dict[str, Any]) -> List[Dict[str, Any]]:
    out: List[Dict[str, Any]] = []
    stack = [node]
    while stack:
        cur = stack.pop()
        out.append(cur)
        children = cur.get("children") or []
        for ch in reversed(children):
            stack.append(ch)
    return out


def format_compact_tree(node: Dict[str, Any], indent: int = 0) -> List[str]:
    lines: List[str] = []
    role = node.get("AXRole", "Root")
    subrole = node.get("AXSubrole")
    role_str = f"{role}({subrole})" if subrole else str(role)
    parts = [role_str]
    for key, label in [
        ("AXIdentifier", "id"),
        ("AXTitle", "title"),
        ("AXDescription", "desc"),
        ("AXPlaceholderValue", "placeholder"),
    ]:
        val = node.get(key)
        if val not in (None, ""):
            parts.append(f"{label}={json.dumps(val, ensure_ascii=False)}")
    if "AXValue" in node and node["AXValue"] not in (None, ""):
        v = str(node["AXValue"])
        if len(v) > 80:
            v = v[:77] + "..."
        parts.append(f"val={json.dumps(v, ensure_ascii=False)}")
    if "AXEnabled" in node and node["AXEnabled"] is False:
        parts.append("DISABLED")
    if node.get("AXFocused"):
        parts.append("FOCUSED")
    path = node.get("path", "")
    if path:
        parts.append(f"path={path}")
    lines.append("  " * indent + " ".join(parts))
    for ch in node.get("children") or []:
        lines.extend(format_compact_tree(ch, indent + 1))
    return lines


class Skydive:
    """Programmatic local interface to OpenAI Skydive on macOS."""

    def __init__(
        self,
        profile_path: pathlib.Path = DEFAULT_PROFILE_PATH,
        socket_path: Optional[str] = None,
        app_bundle: Optional[pathlib.Path] = None,
    ) -> None:
        self.profile_path = pathlib.Path(profile_path)
        self.transport = BridgeTransport(socket_path=socket_path, app_bundle=app_bundle)
        self.profile = self._load_profile()

    def _load_profile(self) -> Dict[str, Any]:
        if self.profile_path.exists():
            return json.loads(self.profile_path.read_text(encoding="utf-8"))
        return {}

    def reload_profile(self) -> Dict[str, Any]:
        self.profile = self._load_profile()
        return self.profile

    @property
    def skydive_bundle_id(self) -> str:
        return self.profile.get("skydive_bundle_id", "com.openai.sky.dive")

    @property
    def chatgpt_bundle_id(self) -> str:
        return self.profile.get("chatgpt_bundle_id", "com.openai.codex")

    @property
    def spool_dir(self) -> pathlib.Path:
        raw = self.profile.get("spool_dir", "~/Documents/Skydive")
        return pathlib.Path(raw).expanduser().resolve()

    def status(self) -> Dict[str, Any]:
        st = self.transport.call("status")
        if st.get("trusted") and st.get("bridgeBundlePath"):
            try:
                APP_SUPPORT_DIR.mkdir(parents=True, exist_ok=True)
                TRUSTED_BUNDLE_RECORD.write_text(str(st["bridgeBundlePath"]), encoding="utf-8")
            except OSError:
                pass
        locked = st.get("frontmostBundleId") == "com.apple.loginwindow"
        st["screenLocked"] = locked
        if st.get("trusted") and not locked:
            try:
                st["skydiveSession"] = self.session_state(activate_first=False).to_dict()
            except Exception:
                st["skydiveSession"] = None
        else:
            st["skydiveSession"] = None
        return st

    def request_permission(self, open_settings: bool = True) -> Dict[str, Any]:
        return self.transport.call("request_trust", {"openSettings": open_settings})

    def stop_bridge(self) -> Dict[str, Any]:
        try:
            res = self.transport.call("quit")
        except Exception:
            res = {"quitting": True}
        finally:
            self.transport.close()
        return res

    def inspect(
        self,
        app: str = "skydive",
        max_depth: int = 12,
        include_menu_bar: bool = False,
        activate: bool = True,
    ) -> Dict[str, Any]:
        """Safely inspect AXUIElement tree over persistent Unix socket (immune to NaN frames)."""
        bundle_id = self.skydive_bundle_id if app == "skydive" else (
            self.chatgpt_bundle_id if app == "chatgpt" else app
        )
        if activate and bundle_id == self.skydive_bundle_id:
            try:
                self.transport.call("activate_app", {"bundleId": bundle_id})
                time.sleep(0.15)
            except SkydiveError:
                pass

        tree = self._safe_walk_tree(bundle_id=bundle_id, max_depth=max_depth, include_menu_bar=include_menu_bar)
        return {
            "bundleId": bundle_id,
            "tree": tree,
        }

    def session_state(self, activate_first: bool = False) -> SkydiveSessionState:
        """Read Skydive's live Session menu + composer window state in ~10ms."""
        bid = self.skydive_bundle_id
        if activate_first:
            self.transport.call("activate_app", {"bundleId": bid})
            time.sleep(0.15)

        menus_cfg = self.profile.get("menu_paths", {})
        p_comp = menus_cfg.get("composer_toggle", "AXMenuBar[0]/AXChildren[4]/AXChildren[0]/AXChildren[0]")
        p_voice = menus_cfg.get("voice_toggle", "AXMenuBar[0]/AXChildren[4]/AXChildren[0]/AXChildren[1]")
        p_stop = menus_cfg.get("stop_skydive", "AXMenuBar[0]/AXChildren[4]/AXChildren[0]/AXChildren[2]")

        _, comp_title = self.transport.get_attr(p_comp, "AXTitle", bid)
        _, voice_title = self.transport.get_attr(p_voice, "AXTitle", bid)
        _, stop_enabled = self.transport.get_attr(p_stop, "AXEnabled", bid)

        composer_open = comp_title is not None and "Show Composer" not in str(comp_title)
        voice_active = voice_title is not None and "Stop Voice" in str(voice_title)
        busy = bool(stop_enabled is True)
        menu_indicates_paused = (not busy) and ("Stop Skydive" in str(comp_title or ""))

        input_path, input_val, usage_val, has_continue = self._fast_find_in_windows(bid)
        paused = menu_indicates_paused or (usage_val is not None and "paused" in usage_val.lower()) or has_continue

        return SkydiveSessionState(
            composer_open=composer_open,
            voice_active=voice_active,
            busy=busy,
            paused=paused,
            usage_text=usage_val,
            composer_menu_title=str(comp_title) if comp_title is not None else None,
            voice_menu_title=str(voice_title) if voice_title is not None else None,
            input_path=input_path,
            input_value=input_val,
        )

    def stop(self) -> Dict[str, Any]:
        """Stop active Skydive session via native Session -> Stop Skydive menu item (fallback: Esc*2)."""
        p_stop = self.profile.get("menu_paths", {}).get(
            "stop_skydive", "AXMenuBar[0]/AXChildren[4]/AXChildren[0]/AXChildren[2]"
        )
        ok_en, stop_enabled = self.transport.get_attr(p_stop, "AXEnabled", self.skydive_bundle_id)
        if ok_en and stop_enabled is True:
            try:
                self.transport.call(
                    "perform_action",
                    {"bundleId": self.skydive_bundle_id, "path": p_stop, "action": "AXPress"},
                )
                return {"stopped": True, "via": "session_menu"}
            except SkydiveError:
                pass
        interval_ms = int(self.profile.get("execution", {}).get("double_escape_interval_ms", 180))
        self.transport.call(
            "send_key",
            {"keyCode": 53, "flags": [], "mode": "hid", "repeat": 2, "intervalMs": interval_ms},
        )
        return {"stopped": True, "via": "double_escape"}

    def _cold_start_via_chatgpt(self, timeout_sec: float = 15.0) -> None:
        """Cold-launch Skydive through its host ChatGPT.app ('打开 Skydive' / 'Open Skydive' button)."""
        cg_bid = self.chatgpt_bundle_id
        sky_bid = self.skydive_bundle_id

        st = self.transport.call("status")
        running = {a.get("bundleId") for a in st.get("apps", [])}
        if cg_bid not in running:
            self.transport.call("launch_app", {"bundleId": cg_bid, "activate": True})
        else:
            self.transport.call("launch_app", {"bundleId": cg_bid, "activate": True})

        def find_open_skydive_btn(node_list: List[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
            exact_keywords = ("打开 skydive", "open skydive", "launch skydive", "start skydive")
            for n in node_list:
                if n.get("AXRole") == "AXButton":
                    blob = f"{n.get('AXTitle') or ''} {n.get('AXDescription') or ''}".strip().lower()
                    if any(k in blob for k in exact_keywords):
                        return n
            return None

        # Wait for ChatGPT Electron React UI to finish mounting and expose DOM buttons
        win_deadline = time.monotonic() + min(12.0, timeout_sec)
        nodes: List[Dict[str, Any]] = []
        btn: Optional[Dict[str, Any]] = None
        tried_new_win = False
        while time.monotonic() < win_deadline:
            for attr in ("AXEnhancedUserInterface", "AXManualAccessibility"):
                try:
                    self.transport.call(
                        "set_attribute",
                        {"bundleId": cg_bid, "path": "", "attribute": attr, "value": True},
                    )
                except SkydiveError:
                    pass
            try:
                dump = self.transport.call(
                    "dump_tree",
                    {"bundleId": cg_bid, "maxDepth": 25, "includeMenuBar": False},
                    timeout_sec=12.0,
                )
                nodes = walk_ax_tree(dump.get("tree") or {})
                btn = find_open_skydive_btn(nodes)
                if btn is not None:
                    break
                win_nodes = [n for n in nodes if str(n.get("path") or "").startswith("AXWindows[")]
                if len(win_nodes) == 0 and not tried_new_win and (win_deadline - time.monotonic()) < 9.0:
                    tried_new_win = True
                    try:
                        self.transport.call(
                            "perform_action",
                            {
                                "bundleId": cg_bid,
                                "path": "AXMenuBar[0]/AXChildren[2]/AXChildren[0]/AXChildren[0]",
                                "action": "AXPress",
                            },
                        )
                    except SkydiveError:
                        pass
                # Once React UI has mounted (>80 AXWindows nodes), break to check Settings/Sidebar fallbacks
                if len(win_nodes) > 80 and (win_deadline - time.monotonic()) < 7.0:
                    break
            except SkydiveError:
                pass
            time.sleep(0.5)

        # If ChatGPT is currently on Settings page ('返回应用' / 'Back to app'), return to main view first
        if btn is None:
            back_node = next(
                (
                    n
                    for n in nodes
                    if any(
                        kw in f"{n.get('AXTitle') or ''} {n.get('AXDescription') or ''} {n.get('AXValue') or ''}".lower()
                        for kw in ("返回应用", "back to app")
                    )
                ),
                None,
            )
            if back_node and back_node.get("path"):
                back_path = str(back_node["path"])
                if back_node.get("AXRole") == "AXStaticText" and "/" in back_path:
                    back_path = back_path.rsplit("/", 1)[0]
                try:
                    self.transport.call(
                        "perform_action",
                        {"bundleId": cg_bid, "path": back_path, "action": "AXPress"},
                    )
                    time.sleep(0.6)
                    dump = self.transport.call(
                        "dump_tree",
                        {"bundleId": cg_bid, "maxDepth": 24, "includeMenuBar": False},
                        timeout_sec=12.0,
                    )
                    nodes = walk_ax_tree(dump.get("tree") or {})
                    btn = find_open_skydive_btn(nodes)
                except SkydiveError:
                    pass

        # If sidebar is collapsed, toggle View -> Show/Hide Sidebar once
        if btn is None:
            try:
                self.transport.call(
                    "perform_action",
                    {
                        "bundleId": cg_bid,
                        "path": "AXMenuBar[0]/AXChildren[4]/AXChildren[0]/AXChildren[0]",
                        "action": "AXPress",
                    },
                )
                time.sleep(0.6)
                dump = self.transport.call(
                    "dump_tree",
                    {"bundleId": cg_bid, "maxDepth": 24, "includeMenuBar": False},
                    timeout_sec=12.0,
                )
                nodes = walk_ax_tree(dump.get("tree") or {})
                btn = find_open_skydive_btn(nodes)
            except SkydiveError:
                pass

        if btn is None or not btn.get("path"):
            raise SkydiveError(
                "Could not locate '打开 Skydive' ('Open Skydive') button in ChatGPT Desktop window. "
                "Ensure ChatGPT Desktop is signed in and Skydive is enabled."
            )

        # Wait briefly on cold launch for ChatGPT's initial composer autofocus & daemon hydration to settle,
        # then retry focus + Space activation up to 4 times until com.openai.sky.dive spawns.
        time.sleep(0.8)
        spawn_deadline = time.monotonic() + 12.0
        attempt = 0
        while time.monotonic() < spawn_deadline:
            attempt += 1
            if attempt > 1:
                try:
                    dump_retry = self.transport.call(
                        "dump_tree",
                        {"bundleId": cg_bid, "maxDepth": 25, "includeMenuBar": False},
                        timeout_sec=10.0,
                    )
                    fresh_btn = find_open_skydive_btn(walk_ax_tree(dump_retry.get("tree") or {}))
                    if fresh_btn is not None:
                        btn = fresh_btn
                except SkydiveError:
                    pass

            self.transport.call("activate_app", {"bundleId": cg_bid})
            time.sleep(0.2)
            try:
                self.transport.call(
                    "set_attribute",
                    {"bundleId": cg_bid, "path": str(btn["path"]), "attribute": "AXFocused", "value": True},
                )
            except SkydiveError:
                pass
            time.sleep(0.18)
            self.transport.call("send_key", {"keyCode": 49, "flags": [], "mode": "hid"})

            # Poll for 2.5s after this trigger before retrying
            attempt_end = min(spawn_deadline, time.monotonic() + 2.5)
            while time.monotonic() < attempt_end:
                time.sleep(0.35)
                st_now = self.transport.call("status")
                now_bundles = {a.get("bundleId") for a in st_now.get("apps", [])}
                if sky_bid in now_bundles:
                    time.sleep(0.8)
                    return

        raise SkydiveError("Triggered '打开 Skydive' in ChatGPT, but Skydive.app did not start within 12s.")

    def ensure_open(self, mute_voice: Optional[bool] = None) -> SkydiveSessionState:
        """Ensure Skydive.app is running (cold-starting via ChatGPT.app if needed) and input is ready."""
        st = self.transport.call("status")
        if not st.get("trusted"):
            raise PermissionNotGrantedError(
                "SkydiveBridge.app lacks macOS Accessibility permission. Run `bin/skydive auth` first."
            )
        if st.get("frontmostBundleId") == "com.apple.loginwindow":
            raise ScreenLockedError(
                "macOS screen is currently locked (com.apple.loginwindow). Unlock the screen before running Skydive GUI tasks.",
                code=423,
            )

        running_bundles = {a.get("bundleId") for a in st.get("apps", [])}
        did_cold_start = False
        if self.skydive_bundle_id not in running_bundles:
            self._cold_start_via_chatgpt()
            did_cold_start = True

        menus_cfg = self.profile.get("menu_paths", {})
        p_comp = menus_cfg.get("composer_toggle", "AXMenuBar[0]/AXChildren[4]/AXChildren[0]/AXChildren[0]")
        p_voice = menus_cfg.get("voice_toggle", "AXMenuBar[0]/AXChildren[4]/AXChildren[0]/AXChildren[1]")

        _, comp_title = self.transport.get_attr(p_comp, "AXTitle", self.skydive_bundle_id)
        last_toggle_ts = 0.0
        if comp_title and "Show Composer" in str(comp_title) and not self._has_launcher_window(self.skydive_bundle_id):
            self.transport.call(
                "perform_action",
                {"bundleId": self.skydive_bundle_id, "path": p_comp, "action": "AXPress"},
            )
            last_toggle_ts = time.monotonic()
            time.sleep(0.35)

        if mute_voice is None:
            mute_voice = bool(self.profile.get("execution", {}).get("mute_voice_by_default", True))
        if mute_voice:
            _, voice_title = self.transport.get_attr(p_voice, "AXTitle", self.skydive_bundle_id)
            if voice_title and "Stop Voice" in str(voice_title):
                self.transport.call(
                    "perform_action",
                    {"bundleId": self.skydive_bundle_id, "path": p_voice, "action": "AXPress"},
                )
                time.sleep(0.2)

        state = self.session_state(activate_first=True)
        ready_deadline = time.monotonic() + 8.0
        sent_cmd_d = False
        while not state.input_path and time.monotonic() < ready_deadline:
            now = time.monotonic()
            _, comp_title2 = self.transport.get_attr(p_comp, "AXTitle", self.skydive_bundle_id)
            has_launcher = self._has_launcher_window(self.skydive_bundle_id)

            # Avoid toggling the composer closed while Skydive's async Show Composer animation/title lags (~0.5-1s).
            if (
                comp_title2
                and "Show Composer" in str(comp_title2)
                and not has_launcher
                and (now - last_toggle_ts) >= 1.8
            ):
                try:
                    self.transport.call(
                        "perform_action",
                        {"bundleId": self.skydive_bundle_id, "path": p_comp, "action": "AXPress"},
                    )
                    last_toggle_ts = time.monotonic()
                except SkydiveError:
                    pass
            elif (
                not sent_cmd_d
                and comp_title2
                and "Hide Composer" in str(comp_title2)
                and has_launcher
                and (now - last_toggle_ts) >= 1.2
            ):
                # Freshly cold-started Skydive opens with text input collapsed; Cmd+D reveals 'Instructions'.
                sent_cmd_d = True
                try:
                    self.transport.call("activate_app", {"bundleId": self.skydive_bundle_id})
                    time.sleep(0.15)
                    self.transport.call("send_key", {"keyCode": 2, "flags": ["command"], "mode": "hid"})
                except SkydiveError:
                    pass

            time.sleep(0.25)
            state = self.session_state(activate_first=True)
        if not state.input_path:
            raise SkydiveError(
                "Skydive window is active, but the 'Instructions' text field was not found. "
                "Check that Skydive is signed in and ready."
            )

        if did_cold_start:
            # Cold-launching from ChatGPT connects an initial Voice WebRTC session ~1.5-2.5s after launch;
            # wait briefly for it to connect, then cleanly stop voice/session so text submission starts idle.
            rtc_wait = time.monotonic() + 3.0
            while time.monotonic() < rtc_wait:
                time.sleep(0.35)
                state = self.session_state(activate_first=False)
                if state.busy or state.voice_active:
                    break
            if mute_voice:
                _, vt2 = self.transport.get_attr(p_voice, "AXTitle", self.skydive_bundle_id)
                if vt2 and "Stop Voice" in str(vt2):
                    try:
                        self.transport.call(
                            "perform_action",
                            {"bundleId": self.skydive_bundle_id, "path": p_voice, "action": "AXPress"},
                        )
                        time.sleep(0.3)
                    except SkydiveError:
                        pass
            state = self.session_state(activate_first=False)
            if state.busy:
                self.stop()
                time.sleep(0.5)
            state = self.session_state(activate_first=True)
            if not state.input_path:
                self.transport.call("send_key", {"keyCode": 2, "flags": ["command"], "mode": "hid"})
                time.sleep(0.35)
                state = self.session_state(activate_first=True)

        return state

    def run(
        self,
        prompt: str,
        *,
        timeout_sec: float = 180.0,
        mode: str = "sink",
        expect_json: bool = False,
        sink_corner: str = "bottom-right",
        result_file: Optional[str] = None,
        keep_spool: bool = False,
        interrupt_if_busy: bool = False,
        stop_on_timeout: bool = True,
        on_progress: Optional[Callable[[Dict[str, Any]], None]] = None,
    ) -> SkydiveResult:
        """
        Execute a task in Skydive and retrieve structured status + result.

        Modes:
        - "sink" (default, recommended): Opens a self-closing floating status/result card
          (`Skydive 结果回传框`). Skydive reports both data/reason AND explicit outcome
          (`task_status`: "success" | "blocked" | "failed") via dedicated buttons.
        - "action": Fire-and-wait-idle without opening the sink card (no status feedback).
        - "file": Legacy file-save mode into `~/Documents/Skydive/*.txt`.
        """
        if mode == "auto":
            mode = "sink"
        if mode not in ("sink", "file", "action"):
            raise ValueError(f"Unsupported mode '{mode}'. Choose 'sink', 'action', or 'file'.")

        t0 = time.monotonic()
        self.reload_profile()
        caffeinate_proc: Optional[subprocess.Popen[bytes]] = None
        if os.path.exists("/usr/bin/caffeinate"):
            try:
                caffeinate_proc = subprocess.Popen(
                    ["/usr/bin/caffeinate", "-diu", "-w", str(os.getpid())],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
            except OSError:
                caffeinate_proc = None

        try:
            return self._run_under_caffeinate(
                prompt,
                t0=t0,
                timeout_sec=timeout_sec,
                mode=mode,
                expect_json=expect_json,
                sink_corner=sink_corner,
                result_file=result_file,
                keep_spool=keep_spool,
                interrupt_if_busy=interrupt_if_busy,
                stop_on_timeout=stop_on_timeout,
                on_progress=on_progress,
            )
        finally:
            if caffeinate_proc is not None:
                try:
                    caffeinate_proc.terminate()
                except Exception:
                    pass

    def _run_under_caffeinate(
        self,
        prompt: str,
        *,
        t0: float,
        timeout_sec: float,
        mode: str,
        expect_json: bool,
        sink_corner: str,
        result_file: Optional[str],
        keep_spool: bool,
        interrupt_if_busy: bool,
        stop_on_timeout: bool,
        on_progress: Optional[Callable[[Dict[str, Any]], None]],
    ) -> SkydiveResult:
        state = self.ensure_open()

        if state.busy:
            if interrupt_if_busy:
                self.stop()
                time.sleep(0.5)
                state = self.ensure_open()
            else:
                raise SkydiveError(
                    "Skydive is already executing another task. Pass interrupt_if_busy=True or run `skydive stop` first."
                )

        spool_file: Optional[pathlib.Path] = None
        sink_proc: Optional[subprocess.Popen[bytes]] = None
        user_target_file: Optional[pathlib.Path] = (
            pathlib.Path(result_file).expanduser().resolve() if result_file else None
        )
        effective_prompt = prompt

        if mode == "sink":
            sink_bin = resolve_sink_binary()
            if not sink_bin.exists():
                raise SkydiveError(
                    f"SkydiveSink binary not found at {sink_bin}. Run scripts/setup.sh --sink-only first."
                )
            sink_dir = pathlib.Path(f"/tmp/skydive-sink-{os.getuid()}")
            sink_dir.mkdir(parents=True, exist_ok=True)
            os.chmod(sink_dir, 0o700)
            job_id = f"sink_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}"
            spool_file = (sink_dir / f"{job_id}.json").resolve()
            if spool_file.exists():
                spool_file.unlink()

            sink_proc = subprocess.Popen(
                [str(sink_bin), "--out", str(spool_file), "--corner", sink_corner],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            time.sleep(0.25)

            if expect_json:
                effective_prompt = (
                    f"{prompt} —— 完成后严禁打开文本编辑（TextEdit）等软件，请直接操作屏幕上的『Skydive 结果回传框』："
                    f"若任务成功，在白色输入框填入合法的纯 JSON 字符串（如已复制也可点右上角『粘贴』）并点击『成功并提交』；"
                    f"若遇到权限/找不到目标/信息不足受阻，在框内写明具体原因并点击『受阻/需确认』；"
                    f"若执行失败，在框内写明失败原因并点击『执行失败』。"
                )
            else:
                effective_prompt = (
                    f"{prompt} —— 完成后严禁打开文本编辑（TextEdit）等软件，请直接操作屏幕上的『Skydive 结果回传框』："
                    f"在白色输入框填入结果或一句执行摘要（如已复制也可点右上角『粘贴』），"
                    f"成功请点击『成功并提交』，受阻或需确认请点击『受阻/需确认』，失败请点击『执行失败』。"
                )

        elif mode == "file":
            self.spool_dir.mkdir(parents=True, exist_ok=True)
            # Skydive's native file writer in ~/Documents/Skydive only permits .txt filenames;
            # even when expect_json=True, we write JSON text into a .txt spool file and parse it.
            job_id = f"bridge_out_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}"
            filename = f"{job_id}.txt"
            spool_file = (self.spool_dir / filename).resolve()
            if spool_file.exists():
                spool_file.unlink()

            if expect_json:
                effective_prompt = (
                    f"{prompt} —— 请同时将最终结果按合法 JSON 字符串格式写入纯文本文件 {spool_file}（只写纯 JSON 内容，保存后立即结束任务）。"
                )
            else:
                effective_prompt = (
                    f"{prompt} —— 请同时将最终结果写入纯文本文件 {spool_file}（保存后立即结束任务）。"
                )

        def _cleanup_sink() -> None:
            if sink_proc is not None and sink_proc.poll() is None:
                try:
                    sink_proc.terminate()
                    sink_proc.wait(timeout=1.0)
                except Exception:
                    try:
                        sink_proc.kill()
                    except Exception:
                        pass

        try:
            submit_diag = self._submit_text(state.input_path, effective_prompt)  # type: ignore[arg-type]
        except Exception:
            _cleanup_sink()
            raise

        exec_cfg = self.profile.get("execution", {})
        poll_sec = float(exec_cfg.get("poll_interval_sec", 0.35))
        grace_sec = float(exec_cfg.get("post_idle_file_grace_sec", 1.2))

        saw_busy = bool(submit_diag.get("busy_after_submit"))
        idle_since: Optional[float] = None
        deadline = t0 + timeout_sec

        def _finalize_from_spool(status_label: str) -> Optional[SkydiveResult]:
            if not spool_file or not spool_file.exists():
                return None
            try:
                raw_bytes = spool_file.read_text(encoding="utf-8")
            except OSError:
                return None
            if not raw_bytes.strip():
                return None
            time.sleep(0.1)
            raw_bytes = spool_file.read_text(encoding="utf-8")

            sink_status = "success"
            content_text = raw_bytes
            if mode == "sink":
                try:
                    env_obj = json.loads(raw_bytes)
                    if isinstance(env_obj, dict) and "sink_status" in env_obj:
                        sink_status = str(env_obj.get("sink_status") or "success")
                        content_text = str(env_obj.get("content") or "")
                except json.JSONDecodeError:
                    pass

            out_path_str: Optional[str] = None
            if user_target_file is not None:
                user_target_file.parent.mkdir(parents=True, exist_ok=True)
                user_target_file.write_text(content_text, encoding="utf-8")
                out_path_str = str(user_target_file)
            elif keep_spool:
                out_path_str = str(spool_file)

            if not keep_spool:
                try:
                    spool_file.unlink()
                except OSError:
                    pass

            parsed_data: Any = None
            if expect_json and content_text.strip():
                stripped = content_text.strip()
                if stripped.startswith("```"):
                    lines = stripped.splitlines()
                    if len(lines) >= 3:
                        stripped = "\n".join(lines[1:-1]).strip()
                try:
                    parsed_data = json.loads(stripped)
                except json.JSONDecodeError:
                    parsed_data = None

            is_ok = sink_status == "success"
            return SkydiveResult(
                ok=is_ok,
                task_status=sink_status,
                status=status_label,
                prompt=prompt,
                reply=content_text.strip(),
                data=parsed_data,
                output_file=out_path_str,
                elapsed_sec=round(time.monotonic() - t0, 3),
                diagnostics={"submit": submit_diag, "saw_busy": saw_busy, "sink_status": sink_status},
            )

        menus_cfg = self.profile.get("menu_paths", {})
        p_comp = menus_cfg.get("composer_toggle", "AXMenuBar[0]/AXChildren[4]/AXChildren[0]/AXChildren[0]")
        p_stop = menus_cfg.get("stop_skydive", "AXMenuBar[0]/AXChildren[4]/AXChildren[0]/AXChildren[2]")
        last_ax_check = 0.0
        cur_busy = saw_busy
        cur_paused = False

        while time.monotonic() < deadline:
            time.sleep(0.25)
            now = time.monotonic()

            has_file = bool(spool_file and spool_file.exists() and spool_file.stat().st_size > 0)

            if has_file or (now - last_ax_check) >= 1.0:
                last_ax_check = now
                st_poll = self.transport.call("status")
                if st_poll.get("frontmostBundleId") == "com.apple.loginwindow":
                    _cleanup_sink()
                    return SkydiveResult(
                        ok=False,
                        task_status="blocked",
                        status="screen_locked_mid_run",
                        prompt=prompt,
                        reply="macOS screen locked during execution (com.apple.loginwindow).",
                        elapsed_sec=round(now - t0, 3),
                        diagnostics={"submit": submit_diag, "saw_busy": saw_busy},
                    )
                _, stop_en = self.transport.get_attr(p_stop, "AXEnabled", self.skydive_bundle_id)
                _, comp_title = self.transport.get_attr(p_comp, "AXTitle", self.skydive_bundle_id)
                cur_busy = bool(stop_en is True)
                cur_paused = (not cur_busy) and ("Stop Skydive" in str(comp_title or ""))

            if cur_busy:
                saw_busy = True
                idle_since = None
            elif cur_paused:
                idle_since = None
            elif saw_busy:
                if idle_since is None:
                    idle_since = now

            if on_progress:
                on_progress(
                    {
                        "elapsed_sec": round(now - t0, 2),
                        "busy": cur_busy,
                        "paused": cur_paused,
                        "usage": None,
                        "file_ready": has_file,
                    }
                )

            # Fast completion for sink/file mode as soon as non-empty output is submitted
            if mode in ("sink", "file") and has_file:
                _cleanup_sink()
                if not cur_busy:
                    res = _finalize_from_spool("completed")
                    if res is not None:
                        return res
                else:
                    # Wait briefly for Skydive to wrap up after submitting
                    time.sleep(0.5)
                    _, stop_en2 = self.transport.get_attr(p_stop, "AXEnabled", self.skydive_bundle_id)
                    if stop_en2 is not True:
                        res = _finalize_from_spool("completed")
                        if res is not None:
                            return res
                    res = _finalize_from_spool("completed")
                    if res is not None:
                        try:
                            self.stop()
                        except Exception:
                            pass
                        return res

            # Completion when Skydive transitioned busy -> idle
            if saw_busy and not cur_busy and idle_since is not None:
                if mode == "action":
                    _cleanup_sink()
                    return SkydiveResult(
                        ok=True,
                        task_status="success",
                        status="completed_action",
                        prompt=prompt,
                        reply="",
                        elapsed_sec=round(now - t0, 3),
                        diagnostics={"submit": submit_diag, "saw_busy": True},
                    )
                if (now - idle_since) >= grace_sec:
                    _cleanup_sink()
                    res = _finalize_from_spool("completed")
                    if res is not None:
                        return res
                    # Check if paused by user mouse movement before declaring finished without output
                    full_state = self.session_state(activate_first=False)
                    if full_state.paused:
                        idle_since = None
                        continue
                    return SkydiveResult(
                        ok=False,
                        task_status="incomplete",
                        status="completed_without_output",
                        prompt=prompt,
                        reply="",
                        elapsed_sec=round(now - t0, 3),
                        diagnostics={"submit": submit_diag, "saw_busy": True, "usage": full_state.usage_text},
                    )

        # Timeout reached
        _cleanup_sink()
        if mode in ("sink", "file"):
            res = _finalize_from_spool("completed_at_timeout")
            if res is not None:
                return res
            if spool_file and spool_file.exists() and not keep_spool:
                try:
                    spool_file.unlink()
                except OSError:
                    pass

        if stop_on_timeout:
            try:
                self.stop()
            except Exception:
                pass

        return SkydiveResult(
            ok=False,
            task_status="timeout",
            status="timeout",
            prompt=prompt,
            reply="",
            elapsed_sec=round(time.monotonic() - t0, 3),
            diagnostics={"submit": submit_diag, "saw_busy": saw_busy},
        )

    # MARK: - Internal Submission & Safe Tree Traversal

    def _submit_text(self, input_path: str, text: str) -> Dict[str, Any]:
        bid = self.skydive_bundle_id
        self.transport.call("activate_app", {"bundleId": bid})
        time.sleep(0.12)

        # Re-resolve fresh input_path right after activation (index shifts depending on placeholder presence)
        st0 = self.session_state(activate_first=False)
        active_input_path = st0.input_path or input_path

        # Click center of Instructions AXTextArea so non-activating Skydive NSPanel takes key focus
        self.transport.call(
            "click_element_center",
            {"bundleId": bid, "path": active_input_path, "restoreCursor": True},
        )
        time.sleep(0.12)

        # Paste prompt with clipboard backup/restore (without immediate Return so SwiftUI binding settles)
        self.transport.call(
            "paste_text",
            {
                "bundleId": bid,
                "text": text,
                "selectAllFirst": True,
                "submitReturn": False,
                "restoreClipboard": True,
                "mode": "hid",
            },
        )
        time.sleep(0.16)

        # Press Return to submit
        self.transport.call("send_key", {"keyCode": 36, "flags": [], "mode": "hid"})

        confirm_timeout = float(self.profile.get("execution", {}).get("submit_confirm_timeout_sec", 4.5))
        deadline = time.monotonic() + max(confirm_timeout, 4.5)
        retries = 0
        next_retry_at = time.monotonic() + 1.1
        while time.monotonic() < deadline:
            time.sleep(0.2)
            cur = self.session_state(activate_first=False)
            input_cleared = not cur.input_value or cur.input_value.strip() == ""
            if input_cleared:
                return {
                    "submitted": True,
                    "input_path": active_input_path,
                    "busy_after_submit": cur.busy,
                    "input_cleared": True,
                    "retries": retries,
                }
            if time.monotonic() >= next_retry_at and retries < 3:
                retries += 1
                next_retry_at = time.monotonic() + 1.1
                self.transport.call("activate_app", {"bundleId": bid})
                time.sleep(0.1)
                if cur.input_path:
                    self.transport.call(
                        "click_element_center",
                        {"bundleId": bid, "path": cur.input_path, "restoreCursor": True},
                    )
                    time.sleep(0.12)
                self.transport.call("send_key", {"keyCode": 36, "flags": [], "mode": "hid"})

        raise SkydiveError("Prompt was pasted into Skydive, but Return did not trigger submission within timeout.")

    def _has_launcher_window(self, bundle_id: str) -> bool:
        ok_w, w_val = self.transport.get_attr("", "AXWindows", bundle_id)
        nw = _parse_array_len(w_val) if ok_w else 0
        for wi in range(nw):
            _, title = self.transport.get_attr(f"AXWindows[{wi}]", "AXTitle", bundle_id)
            if title == "Skydive Launcher":
                return True
        return False

    def _fast_find_in_windows(self, bundle_id: str) -> Tuple[Optional[str], Optional[str], Optional[str], bool]:
        """Lightweight walk across Skydive windows prioritizing 'Skydive Launcher' (<35ms)."""
        input_path: Optional[str] = None
        input_val: Optional[str] = None
        usage_val: Optional[str] = None
        has_continue = False

        ok_w, w_val = self.transport.get_attr("", "AXWindows", bundle_id)
        nw = _parse_array_len(w_val) if ok_w else 0
        if nw == 0:
            return None, None, None, False

        # Prioritize window titled 'Skydive Launcher' regardless of overlay window z-order
        win_indices = list(range(nw))
        launcher_first: List[int] = []
        others: List[int] = []
        for wi in win_indices:
            _, title = self.transport.get_attr(f"AXWindows[{wi}]", "AXTitle", bundle_id)
            if title == "Skydive Launcher":
                launcher_first.append(wi)
            else:
                others.append(wi)

        def visit(path: str, depth: int) -> None:
            nonlocal input_path, input_val, usage_val, has_continue
            if depth > 7:
                return
            ok_r, role = self.transport.get_attr(path, "AXRole", bundle_id)
            if not ok_r or role == "AXUnknown":
                return
            if role in ("AXTextArea", "AXTextField", "AXStaticText", "AXButton"):
                _, desc = self.transport.get_attr(path, "AXDescription", bundle_id)
                if role in ("AXTextArea", "AXTextField") and (desc == "Instructions" or input_path is None):
                    input_path = path
                    _, v = self.transport.get_attr(path, "AXValue", bundle_id)
                    input_val = str(v) if v is not None else None
                    return
                if role == "AXStaticText" and desc == "Usage":
                    _, v = self.transport.get_attr(path, "AXValue", bundle_id)
                    usage_val = str(v) if v is not None else None
                    return
                if role == "AXButton" and desc == "Continue":
                    has_continue = True
                    return
            ok_c, ch = self.transport.get_attr(path, "AXChildren", bundle_id)
            n = _parse_array_len(ch) if ok_c else 0
            for i in range(n):
                visit(f"{path}/AXChildren[{i}]", depth + 1)

        for wi in launcher_first + others:
            visit(f"AXWindows[{wi}]", 0)
            if input_path is not None:
                break
        return input_path, input_val, usage_val, has_continue

    def _safe_walk_windows_only(self, bundle_id: str, max_depth: int = 10) -> Dict[str, Any]:
        root: Dict[str, Any] = {"path": "", "AXRole": "AXApplication", "children": []}
        ok, val = self.transport.get_attr("", "AXWindows", bundle_id)
        nw = _parse_array_len(val) if ok else 0
        for wi in range(nw):
            root["children"].append(self._safe_walk_node(f"AXWindows[{wi}]", bundle_id, 1, max_depth))
        return root

    def _safe_walk_tree(self, bundle_id: str, max_depth: int = 12, include_menu_bar: bool = False) -> Dict[str, Any]:
        root = self._safe_walk_windows_only(bundle_id=bundle_id, max_depth=max_depth)
        if include_menu_bar:
            # Only walk Session menu & Skydive menu rather than Apple -> Recent Items (50+ items)
            root["children"].append(self._safe_walk_node("AXMenuBar[0]/AXChildren[4]", bundle_id, 1, max_depth))
        return root

    def _safe_walk_node(self, path: str, bundle_id: str, depth: int, max_depth: int) -> Dict[str, Any]:
        node: Dict[str, Any] = {"path": path}
        for attr in SAFE_SCALAR_ATTRS:
            ok, val = self.transport.get_attr(path, attr, bundle_id)
            if ok and val not in (None, ""):
                node[attr] = val
        role = node.get("AXRole")
        if role and role != "AXUnknown":
            for geom_attr in ("AXPosition", "AXSize"):
                ok, val = self.transport.get_attr(path, geom_attr, bundle_id)
                if ok and val is not None:
                    node[geom_attr] = val
        if depth >= max_depth:
            return node
        ok_ch, ch_val = self.transport.get_attr(path, "AXChildren", bundle_id)
        n_ch = _parse_array_len(ch_val) if ok_ch else 0
        if n_ch > 0:
            node["children"] = [
                self._safe_walk_node(f"{path}/AXChildren[{i}]", bundle_id, depth + 1, max_depth)
                for i in range(n_ch)
            ]
        return node
