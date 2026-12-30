from __future__ import annotations

from enum import Enum
import logging
import os
import shutil
import subprocess
import threading
import time
from typing import Callable

from .models import PasteShortcut

logger = logging.getLogger(__name__)

# Linux evdev input-event-codes.h keycodes (used by xdg-desktop-portal RemoteDesktop & ydotool)
KEY_LEFTCTRL = 29
KEY_LEFTSHIFT = 42
KEY_V = 47
KEY_INSERT = 110


class AutoPasteResult(str, Enum):
    PASTED = "pasted"
    PERMISSION_REQUIRED = "permission_required"
    FAILED = "failed"


class _RemoteDesktopPortalSession:
    """Persistent xdg-desktop-portal RemoteDesktop keyboard session for GNOME/KDE Wayland.

    Uses `persist_mode=2` + `restore_token` so the user approves keyboard injection ONCE
    and never sees a permission dialog again across restarts.
    """

    PORTAL_BUS = "org.freedesktop.portal.Desktop"
    PORTAL_PATH = "/org/freedesktop/portal/desktop"
    PORTAL_IFACE = "org.freedesktop.portal.RemoteDesktop"
    REQUEST_IFACE = "org.freedesktop.portal.Request"

    def __init__(
        self,
        get_restore_token: Callable[[], str | None],
        set_restore_token: Callable[[str], None],
    ) -> None:
        self._get_restore_token = get_restore_token
        self._set_restore_token = set_restore_token
        self._lock = threading.Lock()
        self._session_handle: str | None = None
        self._bus = None

    def is_ready(self) -> bool:
        with self._lock:
            return self._session_handle is not None

    def has_saved_token(self) -> bool:
        return bool(self._get_restore_token())

    def ensure_session(self, interactive: bool) -> bool:
        with self._lock:
            if self._session_handle is not None:
                return True
            if not interactive and not self._get_restore_token():
                return False

        try:
            from gi.repository import Gio, GLib
        except Exception as exc:
            logger.debug("Gio/GLib unavailable for RemoteDesktop portal: %s", exc)
            return False

        try:
            bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
            sender_unique = bus.get_unique_name()
            if not sender_unique:
                return False
            sender_sanitized = sender_unique.lstrip(":").replace(".", "_")

            # 1. CreateSession
            req_token = f"fw_create_{int(time.time() * 1000)}"
            sess_token = f"fw_sess_{int(time.time() * 1000)}"
            ok, results = self._portal_call(
                bus,
                sender_sanitized,
                req_token,
                "CreateSession",
                GLib.Variant(
                    "(a{sv})",
                    (
                        {
                            "handle_token": GLib.Variant("s", req_token),
                            "session_handle_token": GLib.Variant("s", sess_token),
                        },
                    ),
                ),
            )
            if not ok:
                return False
            session_handle = results.get("session_handle")
            if not session_handle:
                return False

            # 2. SelectDevices (types=1 -> KEYBOARD, persist_mode=2 -> persist until revoked)
            sel_token = f"fw_select_{int(time.time() * 1000)}"
            select_opts: dict[str, object] = {
                "handle_token": GLib.Variant("s", sel_token),
                "types": GLib.Variant("u", 1),
                "persist_mode": GLib.Variant("u", 2),
            }
            saved = self._get_restore_token()
            if saved:
                select_opts["restore_token"] = GLib.Variant("s", saved)

            ok, _ = self._portal_call(
                bus,
                sender_sanitized,
                sel_token,
                "SelectDevices",
                GLib.Variant("(oa{sv})", (session_handle, select_opts)),
            )
            if not ok:
                return False

            # 3. Start
            start_token = f"fw_start_{int(time.time() * 1000)}"
            ok, start_res = self._portal_call(
                bus,
                sender_sanitized,
                start_token,
                "Start",
                GLib.Variant(
                    "(osa{sv})",
                    (
                        session_handle,
                        "",
                        {"handle_token": GLib.Variant("s", start_token)},
                    ),
                ),
                timeout_sec=30.0 if interactive else 5.0,
            )
            if not ok:
                return False

            new_token = start_res.get("restore_token")
            if isinstance(new_token, str) and new_token:
                self._set_restore_token(new_token)

            with self._lock:
                self._bus = bus
                self._session_handle = session_handle
            logger.info("RemoteDesktop portal session ready: %s", session_handle)
            return True
        except Exception as exc:
            logger.warning("RemoteDesktop portal session setup failed: %s", exc)
            return False

    def send_shortcut(self, shortcut: PasteShortcut) -> bool:
        with self._lock:
            bus = self._bus
            session = self._session_handle
        if bus is None or not session:
            return False

        from gi.repository import Gio, GLib

        if shortcut is PasteShortcut.SHIFT_INSERT:
            mods, key = [KEY_LEFTSHIFT], KEY_INSERT
        elif shortcut is PasteShortcut.CTRL_SHIFT_V:
            mods, key = [KEY_LEFTCTRL, KEY_LEFTSHIFT], KEY_V
        else:
            mods, key = [KEY_LEFTCTRL], KEY_V

        def _emit(keycode: int, state: int) -> None:
            bus.call_sync(
                self.PORTAL_BUS,
                self.PORTAL_PATH,
                self.PORTAL_IFACE,
                "NotifyKeyboardKeycode",
                GLib.Variant("(oa{sv}iu)", (session, {}, keycode, state)),
                None,
                Gio.DBusCallFlags.NONE,
                2000,
                None,
            )

        try:
            for mod in mods:
                _emit(mod, 1)
            time.sleep(0.012)
            _emit(key, 1)
            time.sleep(0.015)
            _emit(key, 0)
            time.sleep(0.010)
            for mod in reversed(mods):
                _emit(mod, 0)
            return True
        except Exception as exc:
            logger.warning("RemoteDesktop key injection failed (session may have closed): %s", exc)
            with self._lock:
                self._session_handle = None
            return False

    def _portal_call(
        self,
        bus,
        sender_sanitized: str,
        req_token: str,
        method: str,
        params,
        timeout_sec: float = 10.0,
    ) -> tuple[bool, dict]:
        from gi.repository import Gio

        expected_path = f"/org/freedesktop/portal/desktop/request/{sender_sanitized}/{req_token}"
        done = threading.Event()
        outcome: dict[str, object] = {"code": -1, "results": {}}

        def _on_response(_conn, _sender, _path, _iface, _signal, parameters) -> None:
            code, res_dict = parameters.unpack()
            outcome["code"] = code
            outcome["results"] = res_dict or {}
            done.set()

        sub_id = bus.signal_subscribe(
            self.PORTAL_BUS,
            self.REQUEST_IFACE,
            "Response",
            expected_path,
            None,
            Gio.DBusSignalFlags.NONE,
            _on_response,
        )
        try:
            bus.call_sync(
                self.PORTAL_BUS,
                self.PORTAL_PATH,
                self.PORTAL_IFACE,
                method,
                params,
                None,
                Gio.DBusCallFlags.NONE,
                5000,
                None,
            )
            if not done.wait(timeout=timeout_sec):
                return False, {}
            return outcome["code"] == 0, dict(outcome["results"])  # type: ignore[arg-type]
        finally:
            bus.signal_unsubscribe(sub_id)


class AutoPasteService:
    """Synthesizes a paste keystroke on Linux Wayland or X11.

    Backend priority:
    1. Wayland GNOME/KDE: xdg-desktop-portal `RemoteDesktop` (persistent `restore_token`, no root).
    2. Wayland wlroots: `wtype` (if installed).
    3. Universal uinput: `ydotool` (if installed and daemon reachable).
    4. X11: `xdotool` (if installed and DISPLAY active on non-Wayland session).
    """

    def __init__(
        self,
        get_restore_token: Callable[[], str | None] | None = None,
        set_restore_token: Callable[[str], None] | None = None,
        key_poster: Callable[[PasteShortcut], bool] | None = None,
        permission_checker: Callable[[], bool] | None = None,
        permission_requester: Callable[[], bool] | None = None,
    ) -> None:
        self._custom_poster = key_poster
        self._custom_permission_checker = permission_checker
        self._custom_permission_requester = permission_requester
        self._has_prompted = False
        self._portal = _RemoteDesktopPortalSession(
            get_restore_token=get_restore_token or (lambda: None),
            set_restore_token=set_restore_token or (lambda _t: None),
        )

    @staticmethod
    def is_wayland() -> bool:
        return bool(os.environ.get("WAYLAND_DISPLAY")) or (
            os.environ.get("XDG_SESSION_TYPE", "").lower() == "wayland"
        )

    @staticmethod
    def _has_cli_backend() -> str | None:
        if AutoPasteService.is_wayland():
            # wtype only works on wlroots compositors (not GNOME Mutter)
            desktop = os.environ.get("XDG_CURRENT_DESKTOP", "").lower()
            if shutil.which("wtype") and "gnome" not in desktop:
                return "wtype"
            if shutil.which("ydotool") and os.path.exists("/dev/uinput") and os.access("/dev/uinput", os.W_OK):
                return "ydotool"
            return None
        if shutil.which("xdotool"):
            return "xdotool"
        return None

    @property
    def is_authorized(self) -> bool:
        if self._custom_permission_checker is not None:
            return self._custom_permission_checker()
        if self._has_cli_backend() is not None:
            return True
        return self._portal.is_ready() or self._portal.has_saved_token()

    def try_silent_connect(self) -> bool:
        """Silently restores a saved RemoteDesktop portal token at startup (no popup)."""
        if self._custom_permission_checker is not None or self._has_cli_backend() is not None:
            return True
        if self._portal.has_saved_token():
            return self._portal.ensure_session(interactive=False)
        return False

    def request_permission(self) -> bool:
        """Triggers one-time GNOME/KDE RemoteDesktop authorization dialog."""
        self._has_prompted = True
        if self._custom_permission_requester is not None:
            return self._custom_permission_requester()
        if self._has_cli_backend() is not None:
            return True
        return self._portal.ensure_session(interactive=True)

    def paste(
        self,
        shortcut: PasteShortcut = PasteShortcut.SHIFT_INSERT,
        prompt_if_untrusted: bool = False,
        settle_delay_sec: float = 0.08,
    ) -> AutoPasteResult:
        if self._custom_poster is not None:
            if not self.is_authorized:
                if prompt_if_untrusted and not self._has_prompted:
                    if not self.request_permission():
                        return AutoPasteResult.PERMISSION_REQUIRED
                else:
                    return AutoPasteResult.PERMISSION_REQUIRED
            if settle_delay_sec > 0:
                time.sleep(settle_delay_sec)
            return AutoPasteResult.PASTED if self._custom_poster(shortcut) else AutoPasteResult.FAILED

        cli = self._has_cli_backend()
        if cli is not None:
            if settle_delay_sec > 0:
                time.sleep(settle_delay_sec)
            return (
                AutoPasteResult.PASTED
                if self._run_cli_paste(cli, shortcut)
                else AutoPasteResult.FAILED
            )

        if not self._portal.is_ready():
            if self._portal.has_saved_token():
                self._portal.ensure_session(interactive=False)
            elif prompt_if_untrusted and not self._has_prompted:
                self.request_permission()

        if not self._portal.is_ready():
            return AutoPasteResult.PERMISSION_REQUIRED

        if settle_delay_sec > 0:
            time.sleep(settle_delay_sec)

        return (
            AutoPasteResult.PASTED
            if self._portal.send_shortcut(shortcut)
            else AutoPasteResult.FAILED
        )

    @staticmethod
    def _run_cli_paste(backend: str, shortcut: PasteShortcut) -> bool:
        try:
            if backend == "wtype":
                if shortcut is PasteShortcut.SHIFT_INSERT:
                    cmd = ["wtype", "-M", "shift", "-k", "Insert", "-m", "shift"]
                elif shortcut is PasteShortcut.CTRL_SHIFT_V:
                    cmd = ["wtype", "-M", "ctrl", "-M", "shift", "-k", "v", "-m", "shift", "-m", "ctrl"]
                else:
                    cmd = ["wtype", "-M", "ctrl", "-k", "v", "-m", "ctrl"]
            elif backend == "ydotool":
                if shortcut is PasteShortcut.SHIFT_INSERT:
                    cmd = ["ydotool", "key", f"{KEY_LEFTSHIFT}:1", f"{KEY_INSERT}:1", f"{KEY_INSERT}:0", f"{KEY_LEFTSHIFT}:0"]
                elif shortcut is PasteShortcut.CTRL_SHIFT_V:
                    cmd = ["ydotool", "key", f"{KEY_LEFTCTRL}:1", f"{KEY_LEFTSHIFT}:1", f"{KEY_V}:1", f"{KEY_V}:0", f"{KEY_LEFTSHIFT}:0", f"{KEY_LEFTCTRL}:0"]
                else:
                    cmd = ["ydotool", "key", f"{KEY_LEFTCTRL}:1", f"{KEY_V}:1", f"{KEY_V}:0", f"{KEY_LEFTCTRL}:0"]
            else:
                if shortcut is PasteShortcut.SHIFT_INSERT:
                    key_str = "shift+Insert"
                elif shortcut is PasteShortcut.CTRL_SHIFT_V:
                    key_str = "ctrl+shift+v"
                else:
                    key_str = "ctrl+v"
                cmd = ["xdotool", "key", "--clearmodifiers", key_str]

            res = subprocess.run(cmd, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3)
            return res.returncode == 0
        except Exception:
            return False
