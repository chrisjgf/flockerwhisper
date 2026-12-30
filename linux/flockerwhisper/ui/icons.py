from __future__ import annotations

import math
import os
from pathlib import Path

import cairo


def icons_dir() -> Path:
    xdg_data = os.environ.get("XDG_DATA_HOME")
    base = Path(xdg_data) if xdg_data else (Path.home() / ".local" / "share")
    return base / "flockerwhisper" / "icons"


def hicolor_app_icon_path() -> Path:
    xdg_data = os.environ.get("XDG_DATA_HOME")
    base = Path(xdg_data) if xdg_data else (Path.home() / ".local" / "share")
    return base / "icons" / "hicolor" / "256x256" / "apps" / "flockerwhisper.png"


def _rounded_rect(ctx: cairo.Context, x: float, y: float, w: float, h: float, r: float) -> None:
    r = min(r, w / 2.0, h / 2.0)
    ctx.new_sub_path()
    ctx.arc(x + w - r, y + r, r, -math.pi / 2.0, 0.0)
    ctx.arc(x + w - r, y + h - r, r, 0.0, math.pi / 2.0)
    ctx.arc(x + r, y + h - r, r, math.pi / 2.0, math.pi)
    ctx.arc(x + r, y + r, r, math.pi, 3.0 * math.pi / 2.0)
    ctx.close_path()


def _draw_waveform_bars(
    ctx: cairo.Context,
    size: int,
    rgba: tuple[float, float, float, float],
    heights: tuple[float, ...],
    bar_width_ratio: float = 0.095,
    padding_ratio: float = 0.14,
) -> None:
    n = len(heights)
    bar_w = max(2.0, size * bar_width_ratio)
    pad = size * padding_ratio
    usable_w = size - 2.0 * pad
    step = (usable_w - bar_w) / max(1, n - 1)
    max_bar_h = size * 0.68
    center_y = size / 2.0

    ctx.set_source_rgba(*rgba)
    for idx, frac in enumerate(heights):
        h = max(bar_w, max_bar_h * frac)
        x = pad + idx * step
        y = center_y - h / 2.0
        _rounded_rect(ctx, x, y, bar_w, h, bar_w / 2.0)
        ctx.fill()


def render_tray_icon_surface(state: str, size: int = 32) -> cairo.ImageSurface:
    surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, size, size)
    ctx = cairo.Context(surface)
    ctx.set_operator(cairo.OPERATOR_SOURCE)
    ctx.set_source_rgba(0, 0, 0, 0)
    ctx.paint()
    ctx.set_operator(cairo.OPERATOR_OVER)

    if state == "recording":
        _draw_waveform_bars(ctx, size, (1.0, 0.38, 0.38, 1.0), (0.35, 0.80, 1.0, 0.72, 0.42))
    elif state == "processing":
        _draw_waveform_bars(ctx, size, (1.0, 0.72, 0.25, 1.0), (0.45, 0.65, 0.85, 0.65, 0.45))
    elif state == "control":
        _draw_waveform_bars(ctx, size, (0.42, 0.82, 1.0, 1.0), (0.32, 0.72, 1.0, 0.72, 0.32))
    else:
        _draw_waveform_bars(ctx, size, (0.94, 0.94, 0.96, 0.95), (0.28, 0.62, 0.95, 0.56, 0.30))

    surface.flush()
    return surface


def tray_icon_argb_bytes(state: str, size: int = 32) -> tuple[int, int, bytes]:
    """Returns (width, height, network-byte-order ARGB32 bytes) for StatusNotifierItem IconPixmap."""
    surface = render_tray_icon_surface(state, size=size)
    raw = bytes(surface.get_data())
    # Cairo ARGB32 on little-endian stores BGRA per pixel; SNI expects big-endian ARGB.
    out = bytearray(len(raw))
    for i in range(0, len(raw), 4):
        b, g, r, a = raw[i], raw[i + 1], raw[i + 2], raw[i + 3]
        out[i] = a
        out[i + 1] = r
        out[i + 2] = g
        out[i + 3] = b
    return size, size, bytes(out)


def ensure_generated_icons() -> Path:
    """Generates launcher and tray PNG icons into XDG data directories."""
    target_dir = icons_dir()
    target_dir.mkdir(parents=True, exist_ok=True)

    for state in ("idle", "recording", "processing", "control"):
        out_path = target_dir / f"flockerwhisper-{state}.png"
        if not out_path.exists():
            surf = render_tray_icon_surface(state, size=64)
            surf.write_to_png(str(out_path))

    app_icon = hicolor_app_icon_path()
    app_icon.parent.mkdir(parents=True, exist_ok=True)
    if not app_icon.exists():
        size = 256
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, size, size)
        ctx = cairo.Context(surf)
        # Dark rounded squircle background
        _rounded_rect(ctx, 12, 12, size - 24, size - 24, 56)
        grad = cairo.LinearGradient(0, 12, 0, size - 12)
        grad.add_color_stop_rgba(0.0, 0.14, 0.14, 0.16, 1.0)
        grad.add_color_stop_rgba(1.0, 0.08, 0.08, 0.09, 1.0)
        ctx.set_source(grad)
        ctx.fill_preserve()
        ctx.set_source_rgba(1.0, 1.0, 1.0, 0.14)
        ctx.set_line_width(3.0)
        ctx.stroke()

        _draw_waveform_bars(
            ctx,
            size,
            (0.96, 0.96, 0.98, 0.95),
            (0.24, 0.54, 0.88, 0.50, 0.28),
            bar_width_ratio=0.078,
            padding_ratio=0.22,
        )
        surf.write_to_png(str(app_icon))

    return target_dir
