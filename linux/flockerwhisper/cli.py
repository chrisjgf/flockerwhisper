from __future__ import annotations

import argparse
import json
import logging
import os
import subprocess
import sys
import time

from .core.ipc import send_ipc_command


def _spawn_daemon_and_wait(action: str | None = None) -> int:
    cmd = [sys.executable, "-m", "flockerwhisper", "daemon"]
    if action:
        cmd.extend(["--initial-action", action])
    subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="flockerwhisper",
        description="Local Whisper voice dictation and hands-free Flock/Herdr controller for Linux",
    )
    parser.add_argument(
        "command",
        nargs="?",
        default="daemon",
        choices=["daemon", "toggle", "control", "cancel", "history", "status", "quit", "download-models"],
        help="Command to run (default: daemon)",
    )
    parser.add_argument(
        "--initial-action",
        choices=["toggle", "control", "history"],
        default=None,
        help=argparse.SUPPRESS,
    )
    parser.add_argument(
        "--verbose",
        action="store_true",
        help="Enable debug logging",
    )
    args = parser.parse_args(argv)

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    )

    if args.command == "download-models":
        from .core.models import WhisperModelOption
        from .core.settings import AppSettings
        from .core.whisper_engine import WhisperEngine

        settings = AppSettings()
        engine = WhisperEngine()
        for opt in (settings.selected_control_model, settings.selected_model):
            print(f"==> Preparing {opt.display_name} ({opt.ggml_filename})...")
            engine.preload(
                opt.value,
                on_status=lambda st, name=opt.display_name: (
                    print(f"    [{name}] {st.short_label}", flush=True)
                    if st.kind.value != "downloading" or int(round(st.progress * 100)) % 10 == 0
                    else None
                ),
            )
        print("All default models ready.")
        return 0

    if args.command in ("toggle", "control", "cancel", "history", "status", "quit"):
        resp = send_ipc_command(args.command)
        if resp is not None:
            if args.command == "status":
                print(json.dumps(resp, indent=2))
            return 0 if resp.get("ok") else 1

        if args.command in ("toggle", "control", "history"):
            # Daemon not running yet: start it with the requested action.
            return _spawn_daemon_and_wait(action=args.command)

        if args.command == "status":
            print(json.dumps({"ok": False, "running": False}, indent=2))
            return 1
        return 0

    # daemon mode: if already running, just open History window
    existing = send_ipc_command("status", timeout_sec=0.5)
    if existing and existing.get("ok"):
        send_ipc_command("history")
        return 0

    from .ui.app import FlockerwhisperApp

    app = FlockerwhisperApp(initial_action=args.initial_action)
    return app.run(None)


if __name__ == "__main__":
    raise SystemExit(main())
