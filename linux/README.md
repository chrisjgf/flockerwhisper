# Flockerwhisper for Linux

A lightweight, 100% local Linux voice dictation and hands-free agent control utility powered by `whisper.cpp` (`pywhispercpp` GGML), GTK4 + Cairo, PipeWire, and StatusNotifierItem.

## What it does

- **Global hotkey (`Alt+Space`)**: Press `Alt+Space` anywhere to open the dark floating HUD with a live 64-bar dot waveform and start recording immediately. Press `Alt+Space` again to stop, transcribe locally via `whisper.cpp`, copy to your clipboard (both `CLIPBOARD` and `PRIMARY`), and auto-paste into your focused input. Press `Esc` to cancel.
- **Compact Pill Mode**: Click the top-right collapse button to toggle a slim 54 px pill overlay.
- **Hands-free Control Mode**: Click **Control** in the floating HUD (or top-bar menu) to switch into a compact Control Bar paired with a live **Flock** or **Herdr** pane:
  - Connects to `~/.config/flock/control.sock` (Flock bridge), `~/.config/herdr/herdr.sock` (local Herdr), or `/tmp/flock-gh-<uid>/h-*.s` (Flock Linux's live SSH-tunneled remote Herdr panes).
  - Continuous local VAD, strict FIFO utterance queueing, explicit voice cancel/interrupt (`"stop"`, `"cancel"`), and native Flock voice commands (`"split screen"`, `"go to Security"`, `"next tab"`, etc.).
- **Top-Bar Tray & History Window**: Click the waveform icon in your top bar (GNOME AppIndicator, KDE Plasma, Waybar) to search past transcripts, click any item to copy, switch local Dictation & Control Mode Whisper models, choose Auto-Paste shortcut (`Shift+Insert`, `Ctrl+Shift+V`, `Ctrl+V`), or toggle Launch at Login.

## Auto-Paste on Wayland & X11

- **GNOME / KDE Wayland**: Uses the standard `xdg-desktop-portal` `RemoteDesktop` interface with `persist_mode=2` (`restore_token`). Click **Enable Auto-Paste** once in the HUD or History window to authorize; subsequent restarts work silently with zero root privileges or udev rules.
- **Default paste shortcut (`Shift+Insert`)**: Pastes cleanly into both terminals (Ghostty, Flock, GNOME Terminal, Kitty, Alacritty) and GUI apps (Firefox, Chrome, VS Code, Slack). Switchable anytime to `Ctrl+Shift+V` or `Ctrl+V`.
- **wlroots / X11**: Automatically uses `wtype`, `ydotool`, or `xdotool` when available.

## Local Models

Downloaded once from Hugging Face (`ggerganov/whisper.cpp`) into `~/.local/share/flockerwhisper/models/`. Up to 2 models stay warm in memory (LRU) so switching between Dictation and Control Mode is instant:

- **Small (English · Default)** (`small.en-q5_1`, default Dictation) — ~190 MB, ~1.5s on laptop CPU
- **Base (English · Fast)** (`base.en`, default Control Mode) — ~148 MB, ~0.4s on laptop CPU
- **Tiny (English · Fastest)** (`tiny.en`) — ~78 MB
- **Large v3 Turbo (Q5 · High Accuracy)** (`large-v3-turbo-q5_0`) — ~574 MB, multilingual
- **Large v3 Turbo (Q8 · Max Accuracy)** (`large-v3-turbo-q8_0`) — ~874 MB, multilingual

## Requirements

- Linux (Wayland or X11) with Python 3.11+
- GTK4 + PyGObject + Cairo (`python-gobject python-cairo gtk4` on Arch/CachyOS; `python3-gi python3-gi-cairo gir1.2-gtk-4.0` on Ubuntu/Debian)
- PipeWire (`pw-record`) or PulseAudio (`parecord`)
- On GNOME: AppIndicator extension (`appindicatorsupport@rgcjonas.gmail.com`) for the top-bar tray icon

## Install

```sh
cd linux
./scripts/install.sh
```

This creates an isolated virtualenv at `~/.local/share/flockerwhisper/venv`, installs `~/.local/bin/flockerwhisper`, registers the GNOME `Alt+Space` global shortcut, pre-downloads the default models, enables Launch at Login, and starts the daemon.

## CLI Commands

```sh
flockerwhisper toggle     # Start/stop dictation (bind this to your WM hotkey)
flockerwhisper control    # Toggle hands-free Control Mode
flockerwhisper history    # Open transcript history & settings window
flockerwhisper status     # Print JSON daemon status
flockerwhisper cancel     # Cancel active dictation / exit Control Mode
flockerwhisper quit       # Stop background daemon
```

## Tests

```sh
cd linux
python3 -m unittest discover -s tests -v
```
