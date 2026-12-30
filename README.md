# Flockerwhisper

A lightweight, 100% local voice dictation and hands-free agent voice controller for **macOS** and **Linux**.

## Repository Layout

- **[`mac/`](mac/README.md)** — Native SwiftUI / AppKit macOS menu bar app powered by Apple Silicon Core ML (`WhisperKit`).
- **[`linux/`](linux/README.md)** — Native GTK4 + Cairo Linux desktop app powered by local `whisper.cpp` (`pywhispercpp` GGML), PipeWire audio capture, StatusNotifierItem top-bar tray icon, and Wayland/X11 Auto-Paste.

## Features (macOS & Linux)

- **Global hotkey (`⌥ Space` on macOS / `Alt+Space` on Linux)**: Opens a dark floating HUD with a live 64-bar dot waveform and starts recording immediately. Press again to stop, transcribe locally, copy to clipboard, and auto-paste into your focused input. Press `Esc` to cancel.
- **Compact Pill Mode**: Collapse the HUD into a slim floating pill anytime.
- **Hands-free Control Mode**: Shrinks into a compact bar paired with a live **Flock** or **Herdr** pane (local or remote over Flock's SSH tunnel), running continuous local VAD, FIFO utterance queueing, explicit voice cancel/interrupt, and instant native Flock voice commands (`split screen`, `go to <pane>`, `next tab`, etc.).
- **Local History & Models**: Searchable transcript history, click-to-copy, independent Dictation and Control Mode local models (up to 2 warm models kept in memory), Auto-Paste toggle, and Launch at Login.
- **100% Local & Private**: No telemetry, cloud APIs, or accounts. Audio stays in memory only and is discarded immediately after transcription.

## Quick Install

### macOS
```sh
cd mac
./scripts/install.sh
```

### Linux
```sh
cd linux
./scripts/install.sh
```
