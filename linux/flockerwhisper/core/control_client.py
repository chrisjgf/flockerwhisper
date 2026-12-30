from __future__ import annotations

from dataclasses import dataclass
import glob
import json
import os
from pathlib import Path
import socket
import threading
from typing import Any, Protocol

from .models import ControlPaneSource, ControlPaneStatus, ControlPaneTarget
from .voice_commands import FlockWorkspaceAction


@dataclass(frozen=True)
class ControlDiscoveryResult:
    focused_pane_id: str | None
    panes: list[ControlPaneTarget]
    flock_connected: bool
    herdr_connected: bool


@dataclass(frozen=True)
class ControlPaneStatusSnapshot:
    alive: bool
    pane: ControlPaneTarget | None


class ControlTransportError(RuntimeError):
    """Raised on Unix socket JSON-RPC failure."""


class ControlPaneTransport(Protocol):
    def list_panes(self) -> ControlDiscoveryResult: ...

    def pane_status(self, target: ControlPaneTarget) -> ControlPaneStatusSnapshot: ...

    def send_prompt(self, text: str, target: ControlPaneTarget) -> None: ...

    def interrupt(self, target: ControlPaneTarget, hard: bool = False) -> None: ...

    def focus(self, target: ControlPaneTarget) -> None: ...

    def perform_flock_action(self, action: FlockWorkspaceAction) -> str | None: ...


class UnixSocketControlTransport:
    """Unix domain socket JSON-RPC client for Control Mode.

    Connects to:
    1. Flock local control bridge (`~/.config/flock/control.sock`) if available.
    2. Direct local Herdr daemon (`$HERDR_SOCKET_PATH` or `~/.config/herdr/herdr.sock`).
    3. Flock Linux's live SSH-tunneled remote Herdr sockets (`/tmp/flock-gh-<uid>/h-*.s`).
    """

    def __init__(
        self,
        flock_socket_path: str | None = None,
        herdr_socket_path: str | None = None,
        flock_tunnel_dir: str | None = None,
    ) -> None:
        self.flock_socket_path = flock_socket_path or self.default_flock_socket_path()
        self.herdr_socket_path = herdr_socket_path or self.default_herdr_socket_path()
        self.flock_tunnel_dir = flock_tunnel_dir or self.default_flock_tunnel_dir()
        self._counter_lock = threading.Lock()
        self._request_counter = 0

    @staticmethod
    def default_flock_socket_path() -> str:
        return str(Path.home() / ".config" / "flock" / "control.sock")

    @staticmethod
    def default_herdr_socket_path() -> str:
        env_path = os.environ.get("HERDR_SOCKET_PATH", "").strip()
        if env_path:
            return env_path
        return str(Path.home() / ".config" / "herdr" / "herdr.sock")

    @staticmethod
    def default_flock_tunnel_dir() -> str:
        return f"/tmp/flock-gh-{os.getuid()}"

    def list_panes(self) -> ControlDiscoveryResult:
        panes: list[ControlPaneTarget] = []
        focused_id: str | None = None
        flock_connected = False
        herdr_connected = False

        # 1. Flock control bridge (if present)
        if os.path.exists(self.flock_socket_path):
            try:
                flock_result = self._call_json(self.flock_socket_path, "panes.list", {})
                flock_connected = True
                raw_focused = flock_result.get("focusedPaneId")
                if isinstance(raw_focused, str) and raw_focused:
                    focused_id = self.namespaced_flock_id(raw_focused)
                raw_panes = flock_result.get("panes")
                if isinstance(raw_panes, list):
                    for item in raw_panes:
                        if isinstance(item, dict):
                            parsed = self.parse_flock_pane(item, socket_path=self.flock_socket_path)
                            if parsed is not None:
                                panes.append(parsed)
            except Exception:
                pass

        # 2. Direct local Herdr daemon
        if os.path.exists(self.herdr_socket_path):
            try:
                herdr_result = self._call_json(self.herdr_socket_path, "session.snapshot", {})
                herdr_connected = True
                herdr_focused, herdr_panes = self.parse_direct_herdr_snapshot(
                    herdr_result,
                    socket_path=self.herdr_socket_path,
                    host_label=None,
                )
                if focused_id is None and herdr_focused is not None:
                    focused_id = herdr_focused
                panes.extend(herdr_panes)
            except Exception:
                pass

        # 3. Flock Linux tunneled remote Herdr sockets (only if Flock bridge wasn't already serving them)
        if not flock_connected and self.flock_tunnel_dir and os.path.isdir(self.flock_tunnel_dir):
            for host_name, sock_path in self._discover_flock_tunnel_sockets():
                try:
                    tunnel_result = self._call_json(sock_path, "session.snapshot", {}, timeout_sec=2.0)
                    herdr_connected = True
                    t_focused, t_panes = self.parse_direct_herdr_snapshot(
                        tunnel_result,
                        socket_path=sock_path,
                        host_label=host_name,
                    )
                    if focused_id is None and t_focused is not None:
                        focused_id = t_focused
                    panes.extend(t_panes)
                except Exception:
                    continue

        return ControlDiscoveryResult(
            focused_pane_id=focused_id,
            panes=panes,
            flock_connected=flock_connected,
            herdr_connected=herdr_connected,
        )

    def _discover_flock_tunnel_sockets(self) -> list[tuple[str, str]]:
        """Discover newest live Flock SSH-tunneled Herdr socket per remote host."""
        pattern = os.path.join(self.flock_tunnel_dir, "h-*.s")
        candidates = glob.glob(pattern)
        # Sort newest first so if multiple tunnels exist for one host we pick the live newest one.
        candidates.sort(key=lambda p: os.path.getmtime(p) if os.path.exists(p) else 0.0, reverse=True)
        by_host: dict[str, str] = {}
        for path in candidates:
            base = os.path.basename(path)
            # Format: h-<host>-<hex>.s
            if not (base.startswith("h-") and base.endswith(".s")):
                continue
            body = base[2:-2]
            parts = body.rsplit("-", 1)
            host = parts[0] if len(parts) == 2 and parts[0] else body
            if host not in by_host:
                by_host[host] = path
        return list(by_host.items())

    def pane_status(self, target: ControlPaneTarget) -> ControlPaneStatusSnapshot:
        if target.source in (ControlPaneSource.FLOCK_LOCAL, ControlPaneSource.FLOCK_REMOTE) and not target.socket_path:
            sock = self.flock_socket_path
            try:
                res = self._call_json(sock, "pane.status", {"paneId": target.backend_pane_id})
                alive = bool(res.get("alive"))
                pane_dict = res.get("pane")
                if alive and isinstance(pane_dict, dict):
                    parsed = self.parse_flock_pane(pane_dict, socket_path=sock)
                    if parsed is not None:
                        return ControlPaneStatusSnapshot(alive=True, pane=parsed)
                return ControlPaneStatusSnapshot(alive=False, pane=None)
            except Exception:
                return ControlPaneStatusSnapshot(alive=False, pane=None)

        # Direct Herdr or Flock tunneled Herdr socket
        sock = target.socket_path or self.herdr_socket_path
        host_label = self._extract_host_label(target)
        try:
            res = self._call_json(sock, "session.snapshot", {}, timeout_sec=2.0)
            _, panes = self.parse_direct_herdr_snapshot(res, socket_path=sock, host_label=host_label)
            for pane in panes:
                if pane.id == target.id:
                    return ControlPaneStatusSnapshot(alive=True, pane=pane)
            return ControlPaneStatusSnapshot(alive=False, pane=None)
        except Exception:
            return ControlPaneStatusSnapshot(alive=False, pane=None)

    def send_prompt(self, text: str, target: ControlPaneTarget) -> None:
        trimmed = text.strip()
        if not trimmed:
            return

        if target.source in (ControlPaneSource.FLOCK_LOCAL, ControlPaneSource.FLOCK_REMOTE) and (
            target.socket_path == self.flock_socket_path or target.socket_path is None
        ):
            self._call_json(
                self.flock_socket_path,
                "pane.prompt",
                {"paneId": target.backend_pane_id, "text": trimmed},
                timeout_sec=10.0,
            )
            return

        sock = target.socket_path or self.herdr_socket_path
        if target.is_agent and target.status is not ControlPaneStatus.BLOCKED:
            try:
                self._call_json(
                    sock,
                    "agent.prompt",
                    {"target": target.backend_pane_id, "text": trimmed},
                    timeout_sec=10.0,
                )
                return
            except Exception:
                pass

        self._call_json(
            sock,
            "pane.send_input",
            {"pane_id": target.backend_pane_id, "text": trimmed, "keys": ["enter"]},
            timeout_sec=10.0,
        )

    def interrupt(self, target: ControlPaneTarget, hard: bool = False) -> None:
        if target.source in (ControlPaneSource.FLOCK_LOCAL, ControlPaneSource.FLOCK_REMOTE) and (
            target.socket_path == self.flock_socket_path or target.socket_path is None
        ):
            self._call_json(
                self.flock_socket_path,
                "pane.interrupt",
                {"paneId": target.backend_pane_id, "hard": hard},
            )
            return

        sock = target.socket_path or self.herdr_socket_path
        keys = ["esc"] if (target.is_agent and not hard) else ["ctrl+c"]
        if target.is_agent:
            try:
                self._call_json(
                    sock,
                    "agent.send_keys",
                    {"target": target.backend_pane_id, "keys": keys},
                )
                return
            except Exception:
                pass
        self._call_json(
            sock,
            "pane.send_keys",
            {"pane_id": target.backend_pane_id, "keys": keys},
        )

    def focus(self, target: ControlPaneTarget) -> None:
        if target.source in (ControlPaneSource.FLOCK_LOCAL, ControlPaneSource.FLOCK_REMOTE) and (
            target.socket_path == self.flock_socket_path or target.socket_path is None
        ):
            self._call_json(
                self.flock_socket_path,
                "pane.focus",
                {"paneId": target.backend_pane_id},
            )
            return

        sock = target.socket_path or self.herdr_socket_path
        self._call_json(
            sock,
            "pane.focus",
            {"pane_id": target.backend_pane_id},
        )

    def perform_flock_action(self, action: FlockWorkspaceAction) -> str | None:
        if not os.path.exists(self.flock_socket_path):
            raise ControlTransportError("Flock control socket is not running")
        result = self._call_json(
            self.flock_socket_path,
            "flock.action",
            {"action": action.value, "activate": True},
            timeout_sec=5.0,
        )
        raw_focused = result.get("focusedPaneId")
        if isinstance(raw_focused, str) and raw_focused:
            return self.namespaced_flock_id(raw_focused)
        return None

    # MARK: - Parsing Helpers

    @staticmethod
    def namespaced_flock_id(backend_id: str) -> str:
        return f"flock::{backend_id}"

    @staticmethod
    def namespaced_herdr_id(pane_id: str, host_label: str | None = None) -> str:
        if host_label:
            return f"herdr::{host_label}::{pane_id}"
        return f"herdr::{pane_id}"

    @staticmethod
    def _extract_host_label(target: ControlPaneTarget) -> str | None:
        parts = target.id.split("::")
        if len(parts) == 3 and parts[0] == "herdr":
            return parts[1]
        return None

    @classmethod
    def parse_flock_pane(
        cls,
        raw: dict[str, Any],
        socket_path: str | None = None,
    ) -> ControlPaneTarget | None:
        backend_id = raw.get("id")
        if not isinstance(backend_id, str) or not backend_id:
            return None
        raw_source = str(raw.get("source") or "flock-local")
        is_local_flag = raw.get("isLocal")
        try:
            source = ControlPaneSource(raw_source)
        except ValueError:
            source = (
                ControlPaneSource.FLOCK_LOCAL
                if is_local_flag is True
                else ControlPaneSource.FLOCK_REMOTE
            )
        title = str(raw.get("title") or backend_id)
        subtitle = str(raw.get("subtitle") or source.badge_label)
        agent_kind = str(raw.get("agentKind") or "shell")
        status = ControlPaneStatus.from_raw(raw.get("status"))
        is_focused = bool(raw.get("isFocused", False))
        is_local = bool(is_local_flag) if isinstance(is_local_flag, bool) else (source is ControlPaneSource.FLOCK_LOCAL)
        cwd = raw.get("cwd") if isinstance(raw.get("cwd"), str) else None
        fingerprint = raw.get("outputFingerprint") if isinstance(raw.get("outputFingerprint"), str) else None
        last_line = raw.get("lastLine") if isinstance(raw.get("lastLine"), str) else None

        return ControlPaneTarget(
            id=cls.namespaced_flock_id(backend_id),
            backend_pane_id=backend_id,
            source=source,
            title=title,
            subtitle=subtitle,
            agent_kind=agent_kind,
            status=status,
            is_focused=is_focused,
            is_local=is_local,
            cwd=cwd,
            output_fingerprint=fingerprint,
            last_line=last_line,
            socket_path=socket_path,
        )

    @classmethod
    def parse_direct_herdr_snapshot(
        cls,
        result: dict[str, Any],
        socket_path: str | None = None,
        host_label: str | None = None,
    ) -> tuple[str | None, list[ControlPaneTarget]]:
        snapshot = result.get("snapshot")
        if not isinstance(snapshot, dict):
            return None, []

        focused_raw = snapshot.get("focused_pane_id")
        workspaces_raw = snapshot.get("workspaces") or []
        tabs_raw = snapshot.get("tabs") or []
        panes_raw = snapshot.get("panes") or []
        agents_raw = snapshot.get("agents") or []

        workspace_labels: dict[str, str] = {}
        for ws in workspaces_raw:
            if isinstance(ws, dict) and isinstance(ws.get("workspace_id"), str):
                workspace_labels[ws["workspace_id"]] = str(ws.get("label") or ws["workspace_id"])

        tab_labels: dict[str, str] = {}
        for tab in tabs_raw:
            if isinstance(tab, dict) and isinstance(tab.get("tab_id"), str):
                tab_labels[tab["tab_id"]] = str(tab.get("label") or tab["tab_id"])

        agents_by_pane: dict[str, dict[str, Any]] = {}
        for agent in agents_raw:
            if isinstance(agent, dict) and isinstance(agent.get("pane_id"), str):
                agents_by_pane[agent["pane_id"]] = agent

        parsed: list[ControlPaneTarget] = []
        source = ControlPaneSource.FLOCK_REMOTE if host_label else ControlPaneSource.DIRECT_HERDR
        is_local = host_label is None

        for pane in panes_raw:
            if not isinstance(pane, dict):
                continue
            pane_id = pane.get("pane_id")
            if not isinstance(pane_id, str) or not pane_id:
                continue

            tab_id = str(pane.get("tab_id") or "")
            ws_id = str(pane.get("workspace_id") or "")
            agent = agents_by_pane.get(pane_id)

            candidates = [
                (agent.get("name") if isinstance(agent, dict) else None),
                pane.get("label"),
                tab_labels.get(tab_id),
                pane_id,
            ]
            title = pane_id
            for cand in candidates:
                if isinstance(cand, str) and cand.strip():
                    title = cand.strip()
                    break

            ws_label = workspace_labels.get(ws_id, ws_id)
            if host_label:
                subtitle = f"{host_label} · {ws_label}" if ws_label else host_label
            else:
                subtitle = f"Herdr · {ws_label}" if ws_label else "Local Herdr"

            agent_kind = str(
                (agent.get("agent") if isinstance(agent, dict) else None)
                or pane.get("agent")
                or "shell"
            ).lower()
            raw_status = (
                (agent.get("agent_status") if isinstance(agent, dict) else None)
                or pane.get("agent_status")
            )
            status = ControlPaneStatus.from_raw(raw_status if isinstance(raw_status, str) else None)
            is_focused = (focused_raw == pane_id) or bool(pane.get("focused", False))
            cwd = pane.get("foreground_cwd") or pane.get("cwd")
            term_title = (
                (agent.get("terminal_title") if isinstance(agent, dict) else None)
                or pane.get("terminal_title")
            )

            parsed.append(
                ControlPaneTarget(
                    id=cls.namespaced_herdr_id(pane_id, host_label=host_label),
                    backend_pane_id=pane_id,
                    source=source,
                    title=title,
                    subtitle=subtitle,
                    agent_kind=agent_kind,
                    status=status,
                    is_focused=is_focused,
                    is_local=is_local,
                    cwd=cwd if isinstance(cwd, str) else None,
                    output_fingerprint=term_title if isinstance(term_title, str) else None,
                    last_line=None,
                    socket_path=socket_path,
                )
            )

        focused_namespaced = (
            cls.namespaced_herdr_id(focused_raw, host_label=host_label)
            if isinstance(focused_raw, str) and focused_raw
            else None
        )
        return focused_namespaced, parsed

    # MARK: - Low-level JSON-RPC

    def _next_request_id(self) -> str:
        with self._counter_lock:
            self._request_counter += 1
            return f"flockerwhisper:{self._request_counter}"

    def _call_json(
        self,
        socket_path: str,
        method: str,
        params: dict[str, Any],
        timeout_sec: float = 3.0,
    ) -> dict[str, Any]:
        payload = {
            "id": self._next_request_id(),
            "method": method,
            "params": params,
        }
        encoded = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout_sec)
        try:
            sock.connect(socket_path)
            sock.sendall(encoded)
            buf = bytearray()
            while True:
                chunk = sock.recv(16384)
                if not chunk:
                    break
                buf.extend(chunk)
                nl = buf.find(b"\n")
                if nl != -1:
                    line = bytes(buf[:nl])
                    break
            else:
                line = bytes(buf)

            if not line:
                raise ControlTransportError("Empty response from control bridge")

            obj = json.loads(line.decode("utf-8"))
            if not isinstance(obj, dict):
                raise ControlTransportError("Top-level response was not a JSON object")
            if isinstance(obj.get("error"), dict):
                msg = str(obj["error"].get("message") or "Unknown control RPC error")
                raise ControlTransportError(msg)
            result = obj.get("result")
            return result if isinstance(result, dict) else {}
        except socket.timeout as exc:
            raise ControlTransportError("Control bridge request timed out") from exc
        except OSError as exc:
            raise ControlTransportError(f"Could not connect to {socket_path}: {exc}") from exc
        finally:
            try:
                sock.close()
            except OSError:
                pass
