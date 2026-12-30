#!/usr/bin/env bash
set -euo pipefail

DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/flockerwhisper"
BIN_DIR="$HOME/.local/bin"
APP_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
AUTOSTART_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"
SYSTEMD_USER_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

echo "==> Stopping Flockerwhisper..."
"${BIN_DIR}/flockerwhisper" quit 2>/dev/null || true
systemctl --user disable --now flockerwhisper.service 2>/dev/null || true

rm -f \
    "${BIN_DIR}/flockerwhisper" \
    "${APP_DIR}/flockerwhisper.desktop" \
    "${AUTOSTART_DIR}/flockerwhisper.desktop" \
    "${SYSTEMD_USER_DIR}/flockerwhisper.service"

rm -rf "${DATA_DIR}/venv" "${DATA_DIR}/icons"
systemctl --user daemon-reload 2>/dev/null || true

echo "Flockerwhisper removed (saved models and transcript history in ${DATA_DIR} were preserved)."
