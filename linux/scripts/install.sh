#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LINUX_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/flockerwhisper"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/flockerwhisper"
VENV_DIR="${DATA_DIR}/venv"
BIN_DIR="$HOME/.local/bin"
APP_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
AUTOSTART_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"
SYSTEMD_USER_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

SKIP_SHORTCUT="${FLOCKERWHISPER_SKIP_SHORTCUT:-0}"
SKIP_START="${FLOCKERWHISPER_SKIP_START:-0}"
PREFETCH_MODELS="${FLOCKERWHISPER_PREFETCH_MODELS:-1}"

echo "==> Installing Flockerwhisper for Linux from ${LINUX_DIR}"

if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 is required." >&2
    exit 1
fi

if ! python3 -c "import gi; gi.require_version('Gtk', '4.0'); from gi.repository import Gtk" 2>/dev/null; then
    echo "Error: PyGObject + GTK4 (python-gobject + gtk4) are required." >&2
    echo "  Arch/CachyOS: sudo pacman -S python-gobject python-cairo gtk4" >&2
    echo "  Ubuntu/Debian: sudo apt install python3-gi python3-gi-cairo gir1.2-gtk-4.0" >&2
    exit 1
fi

if ! command -v pw-record >/dev/null 2>&1 && ! command -v parecord >/dev/null 2>&1 && ! command -v arecord >/dev/null 2>&1; then
    echo "Warning: No pw-record/parecord/arecord found. Install pipewire-utils or pulseaudio-utils." >&2
fi

mkdir -p "$DATA_DIR" "$CONFIG_DIR" "$BIN_DIR" "$APP_DIR" "$AUTOSTART_DIR" "$SYSTEMD_USER_DIR"

echo "==> Setting up isolated Python virtualenv (with system GTK4/PyGObject)..."
if [[ ! -d "$VENV_DIR" ]]; then
    python3 -m venv --system-site-packages "$VENV_DIR"
fi

"$VENV_DIR/bin/pip" install --quiet --upgrade pip
"$VENV_DIR/bin/pip" install --quiet --upgrade "${LINUX_DIR}"

cat > "${BIN_DIR}/flockerwhisper" <<EOF
#!/usr/bin/env bash
exec "${VENV_DIR}/bin/flockerwhisper" "\$@"
EOF
chmod +x "${BIN_DIR}/flockerwhisper"

echo "==> Generating icons..."
"$VENV_DIR/bin/python" -c "from flockerwhisper.ui.icons import ensure_generated_icons; ensure_generated_icons()"

echo "==> Installing desktop entry and Launch-at-Login autostart..."
cat > "${APP_DIR}/flockerwhisper.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Flockerwhisper
Comment=Local Whisper voice dictation and hands-free Control Mode
Exec=${BIN_DIR}/flockerwhisper history
Icon=flockerwhisper
Terminal=false
Categories=AudioVideo;Audio;Utility;
StartupWMClass=com.flockerwhisper.app
EOF

cat > "${AUTOSTART_DIR}/flockerwhisper.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Flockerwhisper
Comment=Local Whisper voice dictation and hands-free Control Mode
Exec=${BIN_DIR}/flockerwhisper daemon
Icon=flockerwhisper
Terminal=false
X-GNOME-Autostart-enabled=true
EOF

cat > "${SYSTEMD_USER_DIR}/flockerwhisper.service" <<EOF
[Unit]
Description=Flockerwhisper Local Whisper Dictation Daemon
After=graphical-session.target pipewire.service
PartOf=graphical-session.target

[Service]
Type=simple
ExecStart=${BIN_DIR}/flockerwhisper daemon
Restart=on-failure
RestartSec=2

[Install]
WantedBy=graphical-session.target
EOF

# Configure GNOME Alt+Space global shortcut (matching macOS Option+Space)
if [[ "$SKIP_SHORTCUT" != "1" ]] && command -v gsettings >/dev/null 2>&1; then
    if gsettings list-schemas 2>/dev/null | grep -q "org.gnome.settings-daemon.plugins.media-keys"; then
        echo "==> Configuring GNOME Alt+Space global hotkey..."
        # Free Alt+Space from GNOME's window menu if still set to default
        CUR_WM_MENU="$(gsettings get org.gnome.desktop.wm.keybindings activate-window-menu 2>/dev/null || echo "")"
        if [[ "$CUR_WM_MENU" == *"Alt>space"* ]]; then
            gsettings set org.gnome.desktop.wm.keybindings activate-window-menu "[]" || true
        fi

        BINDING_PATH="/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/flockerwhisper-toggle/"
        CUR_CUSTOM="$(gsettings get org.gnome.settings-daemon.plugins.media-keys custom-keybindings 2>/dev/null || echo "@as []")"
        NEW_CUSTOM="$("$VENV_DIR/bin/python" -c '
import ast, sys
cur = sys.argv[1].strip()
path = sys.argv[2]
if cur.startswith("@as "):
    cur = cur[4:].strip()
try:
    items = list(ast.literal_eval(cur))
except Exception:
    items = []
if path not in items:
    items.append(path)
print("[" + ", ".join(repr(x) for x in items) + "]")
' "$CUR_CUSTOM" "$BINDING_PATH")"

        gsettings set org.gnome.settings-daemon.plugins.media-keys custom-keybindings "$NEW_CUSTOM" || true
        SCHEMA="org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:${BINDING_PATH}"
        gsettings set "$SCHEMA" name "Flockerwhisper Dictate" || true
        gsettings set "$SCHEMA" command "${BIN_DIR}/flockerwhisper toggle" || true
        gsettings set "$SCHEMA" binding "<Alt>space" || true
    fi
fi

if [[ "$PREFETCH_MODELS" == "1" ]]; then
    echo "==> Pre-downloading local Whisper GGML models (Control Mode base.en + Dictation small.en-q5_1)..."
    "${BIN_DIR}/flockerwhisper" download-models
fi

if [[ "$SKIP_START" != "1" ]]; then
    echo "==> Starting Flockerwhisper daemon..."
    "${BIN_DIR}/flockerwhisper" quit 2>/dev/null || true
    sleep 0.3
    if command -v systemctl >/dev/null 2>&1 && systemctl --user is-system-running >/dev/null 2>&1; then
        systemctl --user daemon-reload
        systemctl --user enable flockerwhisper.service >/dev/null 2>&1 || true
        # Only start via systemd if graphical-session environment is imported; otherwise launch directly
        if systemctl --user show-environment 2>/dev/null | grep -qE "^(WAYLAND_DISPLAY|DISPLAY)="; then
            systemctl --user restart flockerwhisper.service
        else
            nohup "${BIN_DIR}/flockerwhisper" daemon >/dev/null 2>&1 &
        fi
    else
        nohup "${BIN_DIR}/flockerwhisper" daemon >/dev/null 2>&1 &
    fi
fi

echo ""
echo "Done! Flockerwhisper is installed."
echo "  Binary:   ${BIN_DIR}/flockerwhisper"
echo "  Hotkey:   Alt+Space (GNOME) or run 'flockerwhisper toggle'"
echo "  History:  Click the waveform icon in your top bar or run 'flockerwhisper history'"
echo "  Control:  Click 'Control' in the HUD or run 'flockerwhisper control'"
