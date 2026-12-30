from __future__ import annotations

import os
from pathlib import Path
import shutil


def autostart_desktop_path() -> Path:
    xdg_config = os.environ.get("XDG_CONFIG_HOME")
    base = Path(xdg_config) if xdg_config else (Path.home() / ".config")
    return base / "autostart" / "flockerwhisper.desktop"


def is_launch_at_login_enabled() -> bool:
    return autostart_desktop_path().exists()


def set_launch_at_login(enabled: bool) -> bool:
    path = autostart_desktop_path()
    try:
        if enabled:
            path.parent.mkdir(parents=True, exist_ok=True)
            exe = shutil.which("flockerwhisper") or str(Path.home() / ".local" / "bin" / "flockerwhisper")
            content = (
                "[Desktop Entry]\n"
                "Type=Application\n"
                "Name=Flockerwhisper\n"
                "Comment=Local Whisper voice dictation & Control Mode\n"
                f"Exec={exe} daemon\n"
                "Icon=flockerwhisper\n"
                "Terminal=false\n"
                "X-GNOME-Autostart-enabled=true\n"
            )
            path.write_text(content, encoding="utf-8")
            return True
        else:
            if path.exists():
                path.unlink()
            return False
    except OSError:
        return path.exists()
