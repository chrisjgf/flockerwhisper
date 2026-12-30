from __future__ import annotations

import json
import logging
import os
from pathlib import Path
import socket
import threading
from typing import Any, Callable

logger = logging.getLogger(__name__)


def default_ipc_socket_path() -> str:
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    if runtime and os.path.isdir(runtime):
        return str(Path(runtime) / "flockerwhisper.sock")
    return f"/tmp/flockerwhisper-{os.getuid()}.sock"


class IPCServer:
    """Fast local Unix socket server so global hotkeys & CLI commands toggle the daemon in <10 ms."""

    def __init__(
        self,
        handler: Callable[[str, dict[str, Any]], dict[str, Any]],
        socket_path: str | None = None,
    ) -> None:
        self.socket_path = socket_path or default_ipc_socket_path()
        self._handler = handler
        self._sock: socket.socket | None = None
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def start(self) -> None:
        path = Path(self.socket_path)
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.exists():
            try:
                path.unlink()
            except OSError:
                pass

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(self.socket_path)
        os.chmod(self.socket_path, 0o600)
        sock.listen(16)
        sock.settimeout(0.5)
        self._sock = sock
        self._stop.clear()
        self._thread = threading.Thread(target=self._serve_loop, name="flockerwhisper-ipc", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
        try:
            if os.path.exists(self.socket_path):
                os.unlink(self.socket_path)
        except OSError:
            pass

    def _serve_loop(self) -> None:
        while not self._stop.is_set() and self._sock is not None:
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(
                target=self._handle_conn,
                args=(conn,),
                daemon=True,
            ).start()

    def _handle_conn(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(2.0)
            raw = b""
            while b"\n" not in raw:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                raw += chunk
            line = raw.split(b"\n", 1)[0].decode("utf-8", errors="replace").strip()
            if not line:
                return
            req = json.loads(line)
            cmd = str(req.get("command") or "")
            params = req.get("params") if isinstance(req.get("params"), dict) else {}
            resp = self._handler(cmd, params)
            conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
        except Exception as exc:
            try:
                conn.sendall((json.dumps({"ok": False, "error": str(exc)}) + "\n").encode("utf-8"))
            except OSError:
                pass
        finally:
            try:
                conn.close()
            except OSError:
                pass


def send_ipc_command(
    command: str,
    params: dict[str, Any] | None = None,
    socket_path: str | None = None,
    timeout_sec: float = 2.0,
) -> dict[str, Any] | None:
    path = socket_path or default_ipc_socket_path()
    if not os.path.exists(path):
        return None
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout_sec)
    try:
        sock.connect(path)
        payload = json.dumps({"command": command, "params": params or {}}) + "\n"
        sock.sendall(payload.encode("utf-8"))
        raw = b""
        while b"\n" not in raw:
            chunk = sock.recv(8192)
            if not chunk:
                break
            raw += chunk
        if not raw:
            return None
        return json.loads(raw.split(b"\n", 1)[0].decode("utf-8"))
    except OSError:
        return None
    finally:
        try:
            sock.close()
        except OSError:
            pass
