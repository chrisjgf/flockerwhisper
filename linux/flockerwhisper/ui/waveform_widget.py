from __future__ import annotations

import math
import time
from typing import Callable, Sequence

import cairo
import gi

gi.require_version("Gtk", "4.0")
from gi.repository import Gtk  # noqa: E402


class WaveformDotsWidget(Gtk.DrawingArea):
    """Smooth 60 FPS dot-to-bar Cairo waveform matching macOS Flockerwhisper's calm feel."""

    def __init__(
        self,
        bar_count: int = 64,
        max_height: int = 46,
        tint: tuple[float, float, float] = (1.0, 1.0, 1.0),
    ) -> None:
        super().__init__()
        self._bar_count = max(8, bar_count)
        self._max_height = max_height
        self._tint = tint
        self._target_levels: list[float] = [0.0] * self._bar_count
        self._rendered_levels: list[float] = [0.0] * self._bar_count
        self._tick_id: int | None = None
        self._last_tick_us: int | None = None

        self.set_content_height(max_height)
        self.set_hexpand(True)
        self.set_draw_func(self._on_draw, None)
        self.connect("map", lambda _w: self._ensure_tick())
        self.connect("unmap", self._on_unmap)

    def reset(self) -> None:
        self._target_levels = [0.0] * self._bar_count
        self._rendered_levels = [0.0] * self._bar_count
        self._stop_tick()
        self.queue_draw()

    def set_levels(
        self,
        levels: Sequence[float],
        tint: tuple[float, float, float] | None = None,
    ) -> None:
        if tint is not None:
            self._tint = tint
        if len(levels) >= self._bar_count:
            self._target_levels = [max(0.0, min(1.0, float(v))) for v in levels[-self._bar_count :]]
        else:
            pad = [0.0] * (self._bar_count - len(levels))
            self._target_levels = pad + [max(0.0, min(1.0, float(v))) for v in levels]
        self._ensure_tick()
        self.queue_draw()

    def set_tint(self, tint: tuple[float, float, float]) -> None:
        if tint != self._tint:
            self._tint = tint
            self.queue_draw()

    def _on_unmap(self, _widget) -> None:
        self._stop_tick()

    def _ensure_tick(self) -> None:
        if self._tick_id is None:
            self._last_tick_us = None
            self._tick_id = self.add_tick_callback(self._on_tick)

    def _stop_tick(self) -> None:
        if self._tick_id is not None:
            self.remove_tick_callback(self._tick_id)
            self._tick_id = None
            self._last_tick_us = None

    def _on_tick(self, _widget, frame_clock) -> bool:
        now_us = frame_clock.get_frame_time()
        if self._last_tick_us is None:
            dt = 1.0 / 60.0
        else:
            dt = max(0.004, min(0.05, (now_us - self._last_tick_us) / 1_000_000.0))
        self._last_tick_us = now_us

        # Time-constant exponential smoothing: snappy yet gentle glide (~65ms rise, ~95ms settle)
        rise_alpha = 1.0 - math.exp(-dt / 0.060)
        fall_alpha = 1.0 - math.exp(-dt / 0.090)

        max_delta = 0.0
        for i in range(self._bar_count):
            cur = self._rendered_levels[i]
            tgt = self._target_levels[i]
            diff = tgt - cur
            if abs(diff) < 0.0015:
                self._rendered_levels[i] = tgt
            else:
                alpha = rise_alpha if diff > 0.0 else fall_alpha
                nxt = cur + diff * alpha
                self._rendered_levels[i] = nxt
                max_delta = max(max_delta, abs(tgt - nxt))

        self.queue_draw()
        if max_delta < 0.0015:
            self._tick_id = None
            self._last_tick_us = None
            return False
        return True

    def _on_draw(self, _area: Gtk.DrawingArea, ctx, width: int, height: int, _data: object) -> None:
        count = max(1, len(self._rendered_levels))
        dot_w = 3.0
        total_dot_w = count * dot_w
        spacing = max(2.0, (width - total_dot_w) / max(1, count - 1))
        used_w = total_dot_w + spacing * max(0, count - 1)
        start_x = max(0.0, (width - used_w) / 2.0)
        max_h = min(float(self._max_height), float(height))
        center_y = height / 2.0
        r, g, b = self._tint

        for idx, level in enumerate(self._rendered_levels):
            clamped = max(0.0, min(1.0, level))
            bar_h = dot_w + clamped * max(0.0, max_h - dot_w)
            alpha = 0.34 + clamped * 0.58
            x = start_x + idx * (dot_w + spacing)
            y = center_y - bar_h / 2.0
            radius = dot_w / 2.0

            ctx.set_source_rgba(r, g, b, alpha)
            ctx.new_sub_path()
            ctx.arc(x + radius, y + radius, radius, math.pi, 2.0 * math.pi)
            ctx.arc(x + radius, y + bar_h - radius, radius, 0.0, math.pi)
            ctx.close_path()
            ctx.fill()


class SmoothProgressBar(Gtk.DrawingArea):
    """60 FPS Cairo capsule progress bar with silky interpolation and a subtle moving sheen."""

    def __init__(
        self,
        tint: tuple[float, float, float] = (1.0, 1.0, 1.0),
        bar_height: int = 6,
        shimmer: bool = True,
        on_display_fraction: Callable[[float], None] | None = None,
    ) -> None:
        super().__init__()
        self._tint = tint
        self._bar_height = bar_height
        self._shimmer = shimmer
        self._on_display_fraction = on_display_fraction
        self._target: float = 0.0
        self._displayed: float = 0.0
        self._shimmer_phase: float = 0.0
        self._tick_id: int | None = None
        self._last_tick_us: int | None = None

        self.set_content_height(bar_height)
        self.set_hexpand(True)
        self.set_valign(Gtk.Align.CENTER)
        self.set_draw_func(self._on_draw, None)
        self.connect("map", self._on_map)
        self.connect("unmap", self._on_unmap)

    def reset(self, value: float = 0.04) -> None:
        clamped = max(0.03, min(1.0, float(value)))
        self._target = clamped
        self._displayed = clamped
        self._shimmer_phase = 0.0
        if self._on_display_fraction:
            self._on_display_fraction(self._displayed)
        self._ensure_tick()
        self.queue_draw()

    def set_fraction(self, value: float) -> None:
        self._target = max(0.03, min(1.0, float(value)))
        self._ensure_tick()
        self.queue_draw()

    def set_tint(self, tint: tuple[float, float, float]) -> None:
        if tint != self._tint:
            self._tint = tint
            self.queue_draw()

    def _on_map(self, _widget) -> None:
        if self._shimmer or abs(self._target - self._displayed) > 0.001:
            self._ensure_tick()

    def _on_unmap(self, _widget) -> None:
        self._stop_tick()

    def _ensure_tick(self) -> None:
        if self._tick_id is None and self.get_mapped():
            self._last_tick_us = None
            self._tick_id = self.add_tick_callback(self._on_tick)

    def _stop_tick(self) -> None:
        if self._tick_id is not None:
            self.remove_tick_callback(self._tick_id)
            self._tick_id = None
            self._last_tick_us = None

    def _on_tick(self, _widget, frame_clock) -> bool:
        now_us = frame_clock.get_frame_time()
        if self._last_tick_us is None:
            dt = 1.0 / 60.0
        else:
            dt = max(0.004, min(0.05, (now_us - self._last_tick_us) / 1_000_000.0))
        self._last_tick_us = now_us

        # Smooth asymptotic glide toward target progress (~140ms time constant)
        alpha = 1.0 - math.exp(-dt / 0.14)
        diff = self._target - self._displayed
        if abs(diff) < 0.0008:
            self._displayed = self._target
        else:
            self._displayed += diff * alpha

        if self._on_display_fraction:
            self._on_display_fraction(self._displayed)

        if self._shimmer and self._displayed < 0.995:
            self._shimmer_phase = (self._shimmer_phase + dt * 0.85) % 1.6
            self.queue_draw()
            return True

        self.queue_draw()
        if abs(self._target - self._displayed) < 0.0008:
            self._tick_id = None
            self._last_tick_us = None
            return False
        return True

    @staticmethod
    def _capsule_path(ctx, x: float, y: float, w: float, h: float) -> None:
        r = min(h / 2.0, w / 2.0)
        ctx.new_sub_path()
        ctx.arc(x + w - r, y + r, r, -math.pi / 2.0, math.pi / 2.0)
        ctx.arc(x + r, y + r, r, math.pi / 2.0, 3.0 * math.pi / 2.0)
        ctx.close_path()

    def _on_draw(self, _area: Gtk.DrawingArea, ctx, width: int, height: int, _data: object) -> None:
        if width <= 0 or height <= 0:
            return
        h = min(float(self._bar_height), float(height))
        y = (height - h) / 2.0
        r, g, b = self._tint

        # Track trough
        self._capsule_path(ctx, 0.0, y, float(width), h)
        ctx.set_source_rgba(1.0, 1.0, 1.0, 0.11)
        ctx.fill()

        # Filled capsule with soft horizontal gradient
        fill_w = max(h, width * max(0.03, min(1.0, self._displayed)))
        self._capsule_path(ctx, 0.0, y, fill_w, h)
        grad = cairo.LinearGradient(0.0, y, fill_w, y)
        grad.add_color_stop_rgba(0.0, r, g, b, 0.72)
        grad.add_color_stop_rgba(1.0, r, g, b, 0.98)
        ctx.set_source(grad)
        ctx.fill_preserve()

        # Subtle traveling sheen inside filled capsule while transcribing
        if self._shimmer and self._displayed < 0.995 and fill_w > 24.0:
            ctx.save()
            ctx.clip()
            sheen_w = max(36.0, fill_w * 0.35)
            sheen_x = -sheen_w + (fill_w + 2.0 * sheen_w) * (self._shimmer_phase / 1.6)
            sheen = cairo.LinearGradient(sheen_x, y, sheen_x + sheen_w, y)
            sheen.add_color_stop_rgba(0.0, 1.0, 1.0, 1.0, 0.0)
            sheen.add_color_stop_rgba(0.5, 1.0, 1.0, 1.0, 0.28)
            sheen.add_color_stop_rgba(1.0, 1.0, 1.0, 1.0, 0.0)
            ctx.set_source(sheen)
            ctx.rectangle(0.0, y, fill_w, h)
            ctx.fill()
            ctx.restore()
        else:
            ctx.new_path()
