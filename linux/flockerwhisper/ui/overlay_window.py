from __future__ import annotations

from typing import TYPE_CHECKING, Sequence

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
from gi.repository import Gdk, Gtk  # noqa: E402

from ..core.models import (
    AppMode,
    ControlPaneSource,
    ControlPaneStatus,
    ControlPhaseKind,
    ModelStatusKind,
    OverlayPhase,
    OverlayPhaseKind,
    WhisperModelOption,
)
from .waveform_widget import SmoothProgressBar, WaveformDotsWidget

if TYPE_CHECKING:
    from .app import FlockerwhisperApp


HUD_CSS = """
window.fw-overlay-window {
    background-color: transparent;
    box-shadow: none;
}

.fw-standard-card {
    background-color: #171718;
    border-radius: 24px;
    border: 1px solid rgba(255, 255, 255, 0.13);
    box-shadow: 0 14px 32px rgba(0, 0, 0, 0.62), inset 0 1px 0 rgba(255, 255, 255, 0.05);
}

.fw-compact-card {
    background-color: #141415;
    border-radius: 18px;
    border: 1px solid rgba(255, 255, 255, 0.13);
    box-shadow: 0 10px 24px rgba(0, 0, 0, 0.56), inset 0 1px 0 rgba(255, 255, 255, 0.05);
    padding: 8px 16px;
}

.fw-control-card {
    background-color: #141416;
    border-radius: 18px;
    border: 1px solid rgba(255, 255, 255, 0.14);
    box-shadow: 0 10px 22px rgba(0, 0, 0, 0.54), inset 0 1px 0 rgba(255, 255, 255, 0.05);
    padding: 6px 14px;
    transition: border-color 180ms ease;
}
.fw-control-card.accent-green {
    border-color: rgba(82, 217, 133, 0.62);
}
.fw-control-card.accent-blue {
    border-color: rgba(107, 194, 255, 0.52);
}
.fw-control-card.accent-purple {
    border-color: rgba(184, 143, 255, 0.64);
}
.fw-control-card.accent-orange {
    border-color: rgba(255, 160, 56, 0.60);
}

.fw-bottom-bar {
    background-color: #0f0f10;
    border-radius: 14px;
    border: 1px solid rgba(255, 255, 255, 0.06);
    padding: 6px 12px;
}

.fw-mode-pill {
    background-color: rgba(255, 255, 255, 0.10);
    border-radius: 999px;
    padding: 4px 10px;
    color: rgba(255, 255, 255, 0.90);
    font-size: 13px;
    font-weight: 500;
}

button.fw-control-btn {
    background-color: rgba(82, 173, 255, 0.16);
    border: 1px solid rgba(115, 204, 255, 0.34);
    border-radius: 999px;
    padding: 4px 10px;
    min-height: 0;
    color: #8ad9ff;
    font-size: 12.5px;
    font-weight: 600;
    transition: background-color 140ms ease, border-color 140ms ease;
}
button.fw-control-btn:hover {
    background-color: rgba(82, 173, 255, 0.26);
}

button.fw-icon-ghost {
    background: transparent;
    border: none;
    border-radius: 8px;
    padding: 4px;
    min-width: 26px;
    min-height: 26px;
    color: rgba(255, 255, 255, 0.44);
    transition: background-color 140ms ease, color 140ms ease;
}
button.fw-icon-ghost:hover {
    color: rgba(255, 255, 255, 0.85);
    background-color: rgba(255, 255, 255, 0.08);
}

button.fw-circle-btn {
    background-color: rgba(255, 255, 255, 0.08);
    border: none;
    border-radius: 999px;
    min-width: 26px;
    min-height: 26px;
    padding: 0;
    color: rgba(255, 255, 255, 0.78);
    transition: background-color 140ms ease, color 140ms ease;
}
button.fw-circle-btn:hover {
    background-color: rgba(255, 255, 255, 0.16);
}
button.fw-circle-btn.tint-green {
    color: #57e09e;
}
button.fw-circle-btn.tint-orange {
    color: #ffa038;
}
button.fw-circle-btn.tint-blue {
    color: #6bc2ff;
    background-color: rgba(89, 184, 255, 0.16);
}

button.fw-action-hint {
    background: transparent;
    border: none;
    padding: 2px 4px;
    min-height: 0;
    color: rgba(255, 255, 255, 0.56);
    font-size: 13px;
}
button.fw-action-hint:hover {
    color: rgba(255, 255, 255, 0.90);
}

.fw-keycap {
    background-color: rgba(255, 255, 255, 0.18);
    border: 1px solid rgba(255, 255, 255, 0.09);
    border-radius: 6px;
    padding: 2px 8px;
    color: rgba(255, 255, 255, 0.92);
    font-size: 12px;
    font-weight: 600;
}

button.fw-pane-pill {
    background-color: rgba(255, 255, 255, 0.08);
    border: none;
    border-radius: 999px;
    padding: 4px 10px;
    min-height: 0;
    color: rgba(255, 255, 255, 0.92);
    font-size: 12.5px;
    font-weight: 600;
}
button.fw-pane-pill:hover {
    background-color: rgba(255, 255, 255, 0.14);
}

.fw-divider-v {
    background-color: rgba(255, 255, 255, 0.12);
    min-width: 1px;
    min-height: 22px;
}

.fw-status-text {
    color: rgba(255, 255, 255, 0.80);
    font-size: 13.5px;
    font-weight: 500;
}
.fw-status-sub {
    color: rgba(255, 255, 255, 0.50);
    font-size: 12px;
}
.fw-status-title-sm {
    color: rgba(255, 255, 255, 0.88);
    font-size: 12px;
    font-weight: 600;
}
.fw-status-title-sm.green {
    color: #6beaa8;
}
.fw-status-title-sm.blue {
    color: #8fd6ff;
}
.fw-status-title-sm.purple {
    color: #c2a3ff;
}
.fw-status-title-sm.orange {
    color: #ffa038;
}
.fw-status-sub-sm {
    color: rgba(255, 255, 255, 0.48);
    font-size: 11px;
}
.fw-pct-label {
    color: rgba(255, 255, 255, 0.56);
    font-family: monospace;
    font-size: 12.5px;
    font-weight: 600;
}
.fw-error-text {
    color: rgba(255, 255, 255, 0.86);
    font-size: 13px;
    font-weight: 500;
}
.fw-green-text {
    color: #52d985;
    font-weight: 600;
}
.fw-orange-text {
    color: #ffa038;
    font-weight: 600;
}

progressbar.fw-progress trough {
    background-color: rgba(255, 255, 255, 0.11);
    border-radius: 999px;
    min-height: 6px;
}
progressbar.fw-progress progress {
    background-color: rgba(255, 255, 255, 0.92);
    border-radius: 999px;
    min-height: 6px;
}
progressbar.fw-progress.green progress {
    background-color: #52d985;
}

.fw-dot {
    border-radius: 999px;
    min-width: 7px;
    min-height: 7px;
    background-color: #52d985;
}
.fw-dot.blue { background-color: #6bc2ff; }
.fw-dot.orange { background-color: #ffa038; }
.fw-dot.muted { background-color: rgba(255, 255, 255, 0.45); }

button.fw-prominent-btn {
    background-color: #2f7cf6;
    color: white;
    border-radius: 8px;
    padding: 4px 10px;
    min-height: 0;
    font-size: 12px;
    font-weight: 600;
}
button.fw-prominent-btn:hover {
    background-color: #468dff;
}

popover.fw-pane-popover contents {
    background-color: #1c1c1e;
    color: rgba(255, 255, 255, 0.92);
    border: 1px solid rgba(255, 255, 255, 0.12);
    border-radius: 12px;
    padding: 6px;
}
button.fw-menu-row {
    background: transparent;
    border: none;
    border-radius: 7px;
    padding: 5px 10px;
    min-height: 0;
    color: rgba(255, 255, 255, 0.88);
    font-size: 12.5px;
}
button.fw-menu-row:hover {
    background-color: rgba(255, 255, 255, 0.10);
}
.fw-menu-section {
    color: rgba(255, 255, 255, 0.45);
    font-size: 11px;
    font-weight: 600;
    padding: 4px 10px 2px 10px;
}
"""


def _make_keycap(label: str) -> Gtk.Label:
    lbl = Gtk.Label(label=label)
    lbl.add_css_class("fw-keycap")
    return lbl


class OverlayHUDWindow(Gtk.Window):
    """Floating borderless dark HUD supporting Standard Dictation, Compact Pill, and Control Mode Bar."""

    def __init__(self, app: FlockerwhisperApp) -> None:
        super().__init__(application=app)
        self._app = app
        self.set_title("Flockerwhisper")
        self.set_decorated(False)
        self.set_resizable(False)
        self.set_deletable(False)
        self.set_hide_on_close(True)
        self.add_css_class("fw-overlay-window")

        self._css_provider = Gtk.CssProvider()
        self._css_provider.load_from_string(HUD_CSS)
        display = Gdk.Display.get_default()
        if display is not None:
            Gtk.StyleContext.add_provider_for_display(
                display,
                self._css_provider,
                Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION,
            )

        # Escape cancels Dictation mode cleanly
        key_ctrl = Gtk.EventControllerKey()
        key_ctrl.connect("key-pressed", self._on_key_pressed)
        self.add_controller(key_ctrl)

        # Drag anywhere on the HUD to reposition
        drag_gesture = Gtk.GestureClick()
        drag_gesture.set_button(1)
        self.add_controller(drag_gesture)

        self._outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self._outer.set_margin_top(14)
        self._outer.set_margin_bottom(14)
        self._outer.set_margin_start(14)
        self._outer.set_margin_end(14)
        self.set_child(self._outer)

        self._stack = Gtk.Stack()
        self._stack.set_transition_type(Gtk.StackTransitionType.CROSSFADE)
        self._stack.set_transition_duration(140)
        self._stack.set_vhomogeneous(False)
        self._stack.set_hhomogeneous(False)
        self._outer.append(self._stack)

        self._fade_tick_id: int | None = None
        self._fade_start_us: int | None = None
        self._fade_from: float = 1.0
        self._fade_to: float = 1.0
        self._fade_duration_sec: float = 0.14
        self._fade_hide_on_complete: bool = False
        self._was_processing: bool = False

        self._build_standard_hud()
        self._build_compact_hud()
        self._build_control_bar()

    def show_smooth(self) -> None:
        self._cancel_fade()
        if not self.get_visible():
            self.set_opacity(0.0)
            self.present()
            self._start_fade(0.0, 1.0, 0.15, hide_on_done=False)
        else:
            self.set_opacity(1.0)

    def hide_smooth(self, immediate: bool = False) -> None:
        self._cancel_fade()
        if not self.get_visible():
            return
        if immediate:
            self.set_visible(False)
            self.set_opacity(1.0)
            return
        self._start_fade(self.get_opacity(), 0.0, 0.12, hide_on_done=True)

    def reset_waveforms(self) -> None:
        self._std_waveform.reset()
        self._cmp_waveform.reset()
        self._ctrl_waveform.reset()

    def _cancel_fade(self) -> None:
        if self._fade_tick_id is not None:
            self.remove_tick_callback(self._fade_tick_id)
            self._fade_tick_id = None
            self._fade_start_us = None

    def _start_fade(self, start: float, end: float, duration_sec: float, hide_on_done: bool) -> None:
        self._cancel_fade()
        self._fade_from = start
        self._fade_to = end
        self._fade_duration_sec = max(0.05, duration_sec)
        self._fade_hide_on_complete = hide_on_done
        self._fade_start_us = None
        self._fade_tick_id = self.add_tick_callback(self._on_fade_tick)

    def _on_fade_tick(self, _widget, frame_clock) -> bool:
        now_us = frame_clock.get_frame_time()
        if self._fade_start_us is None:
            self._fade_start_us = now_us
        t = min(1.0, (now_us - self._fade_start_us) / (self._fade_duration_sec * 1_000_000.0))
        # Ease-out cubic
        eased = 1.0 - (1.0 - t) ** 3
        self.set_opacity(self._fade_from + (self._fade_to - self._fade_from) * eased)
        if t >= 1.0:
            self._fade_tick_id = None
            self._fade_start_us = None
            if self._fade_hide_on_complete:
                self.set_visible(False)
                self.set_opacity(1.0)
            return False
        return True

    def _on_key_pressed(self, _ctrl, keyval: int, _keycode: int, _state) -> bool:
        if keyval == Gdk.KEY_Escape and self._app.mode is AppMode.DICTATION:
            self._app.cancel_current_session()
            return True
        return False

    # MARK: - Standard Dictation HUD (580x172)

    def _build_standard_hud(self) -> None:
        overlay = Gtk.Overlay()
        card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        card.add_css_class("fw-standard-card")
        card.set_size_request(580, 172)
        overlay.set_child(card)

        # Top-right collapse icon
        collapse_btn = Gtk.Button(icon_name="view-restore-symbolic")
        collapse_btn.add_css_class("fw-icon-ghost")
        collapse_btn.set_tooltip_text("Compact view")
        collapse_btn.set_halign(Gtk.Align.END)
        collapse_btn.set_valign(Gtk.Align.START)
        collapse_btn.set_margin_top(10)
        collapse_btn.set_margin_end(12)
        collapse_btn.connect("clicked", lambda _b: self._app.toggle_compact_hud())
        overlay.add_overlay(collapse_btn)

        # Upper display area
        self._std_upper = Gtk.Stack()
        self._std_upper.set_vexpand(True)
        self._std_upper.set_hexpand(True)
        self._std_upper.set_margin_start(28)
        self._std_upper.set_margin_end(28)
        self._std_upper.set_margin_top(22)
        self._std_upper.set_margin_bottom(12)
        card.append(self._std_upper)

        # Page: waveform
        self._std_waveform = WaveformDotsWidget(bar_count=64, max_height=46)
        wf_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        wf_box.set_valign(Gtk.Align.CENTER)
        wf_box.append(self._std_waveform)
        self._std_upper.add_named(wf_box, "recording")

        # Page: progress
        prog_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        prog_box.set_valign(Gtk.Align.CENTER)
        prog_top = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        self._std_prog_label = Gtk.Label(label="Analysing audio…")
        self._std_prog_label.add_css_class("fw-status-text")
        self._std_prog_label.set_halign(Gtk.Align.START)
        self._std_prog_label.set_hexpand(True)
        self._std_prog_pct = Gtk.Label(label="0%")
        self._std_prog_pct.add_css_class("fw-pct-label")
        prog_top.append(self._std_prog_label)
        prog_top.append(self._std_prog_pct)
        self._std_prog_bar = SmoothProgressBar(
            tint=(1.0, 1.0, 1.0),
            bar_height=6,
            shimmer=True,
            on_display_fraction=lambda frac: self._std_prog_pct.set_label(
                f"{int(round(max(0.0, min(1.0, frac)) * 100))}%"
            ),
        )
        prog_box.append(prog_top)
        prog_box.append(self._std_prog_bar)
        self._std_upper.add_named(prog_box, "processing")

        # Page: copied / pasted
        copied_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        copied_box.set_valign(Gtk.Align.CENTER)
        copied_top = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        chk = Gtk.Image.new_from_icon_name("emblem-ok-symbolic")
        chk.add_css_class("fw-green-text")
        self._std_copied_title = Gtk.Label(label="Copied to clipboard")
        self._std_copied_title.add_css_class("fw-status-text")
        self._std_copied_title.set_halign(Gtk.Align.START)
        self._std_copied_title.set_hexpand(True)
        self._std_enable_paste_btn = Gtk.Button(label="Enable Auto-Paste")
        self._std_enable_paste_btn.add_css_class("fw-prominent-btn")
        self._std_enable_paste_btn.connect("clicked", lambda _b: self._app.request_paste_permission())
        copied_top.append(chk)
        copied_top.append(self._std_copied_title)
        copied_top.append(self._std_enable_paste_btn)
        self._std_copied_preview = Gtk.Label(label="")
        self._std_copied_preview.add_css_class("fw-status-sub")
        self._std_copied_preview.set_halign(Gtk.Align.START)
        self._std_copied_preview.set_ellipsize(3)  # Pango.EllipsizeMode.END
        self._std_copied_preview.set_max_width_chars(62)
        copied_bar = SmoothProgressBar(tint=(0.32, 0.85, 0.52), bar_height=6, shimmer=False)
        copied_bar.reset(1.0)
        copied_box.append(copied_top)
        copied_box.append(self._std_copied_preview)
        copied_box.append(copied_bar)
        self._std_upper.add_named(copied_box, "copied")

        # Page: error
        err_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        err_box.set_valign(Gtk.Align.CENTER)
        err_ico = Gtk.Image.new_from_icon_name("dialog-warning-symbolic")
        err_ico.add_css_class("fw-orange-text")
        self._std_error_label = Gtk.Label(label="")
        self._std_error_label.add_css_class("fw-error-text")
        self._std_error_label.set_wrap(True)
        self._std_error_label.set_halign(Gtk.Align.START)
        self._std_error_label.set_hexpand(True)
        err_box.append(err_ico)
        err_box.append(self._std_error_label)
        self._std_upper.add_named(err_box, "error")

        # Bottom recessed pill bar
        bottom = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        bottom.add_css_class("fw-bottom-bar")
        bottom.set_margin_start(12)
        bottom.set_margin_end(12)
        bottom.set_margin_bottom(12)
        card.append(bottom)

        # Left mode switcher
        mode_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        dictate_pill = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        dictate_pill.add_css_class("fw-mode-pill")
        self._std_leading_icon = Gtk.Image.new_from_icon_name("audio-input-microphone-symbolic")
        self._std_mode_label = Gtk.Label(label="Dictate")
        dictate_pill.append(self._std_leading_icon)
        dictate_pill.append(self._std_mode_label)
        mode_box.append(dictate_pill)

        ctrl_btn = Gtk.Button()
        ctrl_btn.add_css_class("fw-control-btn")
        ctrl_btn_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=5)
        ctrl_btn_box.append(Gtk.Image.new_from_icon_name("network-wireless-signal-excellent-symbolic"))
        ctrl_btn_box.append(Gtk.Label(label="Control"))
        ctrl_btn.set_child(ctrl_btn_box)
        ctrl_btn.set_tooltip_text("Switch to hands-free Control Mode paired with a Flock / Herdr pane")
        ctrl_btn.connect("clicked", lambda _b: self._app.switch_to_control_mode())
        mode_box.append(ctrl_btn)

        spacer = Gtk.Box()
        spacer.set_hexpand(True)

        # Right action hints
        self._std_stop_btn = Gtk.Button()
        self._std_stop_btn.add_css_class("fw-action-hint")
        stop_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=5)
        stop_inner.append(Gtk.Label(label="Stop"))
        stop_inner.append(_make_keycap("Alt"))
        stop_inner.append(_make_keycap("Space"))
        self._std_stop_btn.set_child(stop_inner)
        self._std_stop_btn.connect("clicked", lambda _b: self._app.stop_and_transcribe())

        self._std_cancel_btn = Gtk.Button()
        self._std_cancel_btn.add_css_class("fw-action-hint")
        cancel_inner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=5)
        self._std_cancel_lbl = Gtk.Label(label="Cancel")
        cancel_inner.append(self._std_cancel_lbl)
        cancel_inner.append(_make_keycap("esc"))
        self._std_cancel_btn.set_child(cancel_inner)
        self._std_cancel_btn.connect("clicked", lambda _b: self._app.cancel_current_session())

        bottom.append(mode_box)
        bottom.append(spacer)
        bottom.append(self._std_stop_btn)
        bottom.append(self._std_cancel_btn)

        self._stack.add_named(overlay, "standard")

    # MARK: - Compact Pill HUD

    def _build_compact_hud(self) -> None:
        card = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        card.add_css_class("fw-compact-card")
        card.set_valign(Gtk.Align.CENTER)

        self._cmp_icon = Gtk.Image.new_from_icon_name("audio-input-microphone-symbolic")
        card.append(self._cmp_icon)

        self._cmp_center = Gtk.Stack()
        self._cmp_center.set_size_request(156, 26)
        self._cmp_waveform = WaveformDotsWidget(bar_count=24, max_height=24)
        self._cmp_center.add_named(self._cmp_waveform, "recording")

        self._cmp_prog = SmoothProgressBar(tint=(1.0, 1.0, 1.0), bar_height=6, shimmer=True)
        self._cmp_center.add_named(self._cmp_prog, "processing")

        self._cmp_label = Gtk.Label(label="")
        self._cmp_label.add_css_class("fw-status-text")
        self._cmp_label.set_halign(Gtk.Align.START)
        self._cmp_label.set_ellipsize(3)
        self._cmp_center.add_named(self._cmp_label, "status")
        card.append(self._cmp_center)

        self._cmp_stop_btn = Gtk.Button()
        self._cmp_stop_btn.add_css_class("fw-action-hint")
        sbox = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
        sbox.append(_make_keycap("Alt"))
        sbox.append(_make_keycap("Space"))
        self._cmp_stop_btn.set_child(sbox)
        self._cmp_stop_btn.connect("clicked", lambda _b: self._app.stop_and_transcribe())
        card.append(self._cmp_stop_btn)

        esc_btn = Gtk.Button()
        esc_btn.add_css_class("fw-action-hint")
        esc_btn.set_child(_make_keycap("esc"))
        esc_btn.connect("clicked", lambda _b: self._app.cancel_current_session())
        card.append(esc_btn)

        ctrl_btn = Gtk.Button(icon_name="network-wireless-signal-excellent-symbolic")
        ctrl_btn.add_css_class("fw-circle-btn")
        ctrl_btn.add_css_class("tint-blue")
        ctrl_btn.set_tooltip_text("Switch to Control Mode")
        ctrl_btn.connect("clicked", lambda _b: self._app.switch_to_control_mode())
        card.append(ctrl_btn)

        expand_btn = Gtk.Button(icon_name="view-fullscreen-symbolic")
        expand_btn.add_css_class("fw-icon-ghost")
        expand_btn.set_tooltip_text("Expand view")
        expand_btn.connect("clicked", lambda _b: self._app.toggle_compact_hud())
        card.append(expand_btn)

        self._stack.add_named(card, "compact")

    # MARK: - Control Mode Bar HUD

    def _build_control_bar(self) -> None:
        self._ctrl_card = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        self._ctrl_card.add_css_class("fw-control-card")
        self._ctrl_card.set_valign(Gtk.Align.CENTER)

        # Pane picker button + popover
        self._ctrl_pane_btn = Gtk.MenuButton()
        self._ctrl_pane_btn.add_css_class("fw-pane-pill")
        self._ctrl_pane_btn.set_tooltip_text("Choose paired Flock / Herdr pane")
        pill_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        self._ctrl_pane_dot = Gtk.Box()
        self._ctrl_pane_dot.add_css_class("fw-dot")
        self._ctrl_pane_dot.set_valign(Gtk.Align.CENTER)
        self._ctrl_pane_label = Gtk.Label(label="No pane")
        self._ctrl_pane_label.set_max_width_chars(18)
        self._ctrl_pane_label.set_ellipsize(3)
        chev = Gtk.Image.new_from_icon_name("pan-down-symbolic")
        pill_box.append(self._ctrl_pane_dot)
        pill_box.append(self._ctrl_pane_label)
        pill_box.append(chev)
        self._ctrl_pane_btn.set_child(pill_box)

        self._ctrl_popover = Gtk.Popover()
        self._ctrl_popover.add_css_class("fw-pane-popover")
        self._ctrl_popover_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        self._ctrl_popover.set_child(self._ctrl_popover_box)
        self._ctrl_pane_btn.set_popover(self._ctrl_popover)
        self._ctrl_popover.connect("show", lambda _p: self._populate_pane_popover())
        self._ctrl_card.append(self._ctrl_pane_btn)

        div1 = Gtk.Box()
        div1.add_css_class("fw-divider-v")
        self._ctrl_card.append(div1)

        # Live center: compact waveform + 2-line status
        center = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        self._ctrl_waveform = WaveformDotsWidget(bar_count=20, max_height=22)
        self._ctrl_waveform.set_size_request(104, 22)
        center.append(self._ctrl_waveform)

        text_col = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=1)
        text_col.set_valign(Gtk.Align.CENTER)
        text_col.set_size_request(150, -1)
        self._ctrl_title_lbl = Gtk.Label(label="Pairing pane…")
        self._ctrl_title_lbl.add_css_class("fw-status-title-sm")
        self._ctrl_title_lbl.set_halign(Gtk.Align.START)
        self._ctrl_title_lbl.set_ellipsize(3)
        self._ctrl_title_lbl.set_max_width_chars(28)
        self._ctrl_sub_lbl = Gtk.Label(label="Just speak a command")
        self._ctrl_sub_lbl.add_css_class("fw-status-sub-sm")
        self._ctrl_sub_lbl.set_halign(Gtk.Align.START)
        self._ctrl_sub_lbl.set_ellipsize(3)
        self._ctrl_sub_lbl.set_max_width_chars(32)
        text_col.append(self._ctrl_title_lbl)
        text_col.append(self._ctrl_sub_lbl)
        center.append(text_col)

        self._ctrl_retry_btn = Gtk.Button(label="Retry")
        self._ctrl_retry_btn.add_css_class("fw-menu-row")
        self._ctrl_retry_btn.connect("clicked", lambda _b: self._app.refresh_control_panes())
        self._ctrl_retry_btn.set_visible(False)
        center.append(self._ctrl_retry_btn)

        self._ctrl_card.append(center)

        div2 = Gtk.Box()
        div2.add_css_class("fw-divider-v")
        self._ctrl_card.append(div2)

        # Trailing buttons
        actions = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)

        self._ctrl_send_btn = Gtk.Button(icon_name="go-up-symbolic")
        self._ctrl_send_btn.add_css_class("fw-circle-btn")
        self._ctrl_send_btn.add_css_class("tint-green")
        self._ctrl_send_btn.set_tooltip_text("Send now")
        self._ctrl_send_btn.connect("clicked", lambda _b: self._app.control_coordinator.flush_current_speech())
        self._ctrl_send_btn.set_visible(False)
        actions.append(self._ctrl_send_btn)

        self._ctrl_stop_btn = Gtk.Button(icon_name="media-playback-stop-symbolic")
        self._ctrl_stop_btn.add_css_class("fw-circle-btn")
        self._ctrl_stop_btn.add_css_class("tint-orange")
        self._ctrl_stop_btn.set_tooltip_text("Interrupt running command")
        self._ctrl_stop_btn.connect("clicked", lambda _b: self._app.control_coordinator.manual_interrupt(False))
        self._ctrl_stop_btn.set_visible(False)
        actions.append(self._ctrl_stop_btn)

        self._ctrl_mute_btn = Gtk.Button(icon_name="audio-input-microphone-symbolic")
        self._ctrl_mute_btn.add_css_class("fw-circle-btn")
        self._ctrl_mute_btn.set_tooltip_text("Pause listening")
        self._ctrl_mute_btn.connect("clicked", lambda _b: self._app.control_coordinator.toggle_mute())
        actions.append(self._ctrl_mute_btn)

        dictate_btn = Gtk.Button(icon_name="document-edit-symbolic")
        dictate_btn.add_css_class("fw-circle-btn")
        dictate_btn.set_tooltip_text("Switch back to Voice to Text")
        dictate_btn.connect("clicked", lambda _b: self._app.switch_to_dictation_mode())
        actions.append(dictate_btn)

        close_btn = Gtk.Button(icon_name="window-close-symbolic")
        close_btn.add_css_class("fw-circle-btn")
        close_btn.set_tooltip_text("Exit Control Mode (Alt+Space)")
        close_btn.connect("clicked", lambda _b: self._app.exit_control_mode())
        actions.append(close_btn)

        self._ctrl_card.append(actions)
        self._stack.add_named(self._ctrl_card, "control")

    # MARK: - Live State Updates

    def update_waveform(self, levels: Sequence[float]) -> None:
        if self._app.mode is AppMode.CONTROL:
            coord = self._app.control_coordinator
            if coord.phase.kind is ControlPhaseKind.AWAITING_PANE_SELECTION:
                tint = (0.72, 0.56, 1.0) if coord.is_user_speaking else (0.52, 0.84, 1.0)
            elif coord.is_user_speaking:
                tint = (0.34, 0.88, 0.62)
            elif coord.phase.kind is ControlPhaseKind.WAITING_FOR_PANE:
                tint = (0.42, 0.76, 1.0)
            else:
                tint = (1.0, 1.0, 1.0)
            self._ctrl_waveform.set_levels(levels[-20:], tint=tint)
        elif self._app.is_compact_hud:
            self._cmp_waveform.set_levels(levels[-24:], tint=(1.0, 1.0, 1.0))
        else:
            self._std_waveform.set_levels(levels, tint=(1.0, 1.0, 1.0))

    def sync_view(self) -> None:
        mode = self._app.mode
        phase = self._app.phase

        if mode is AppMode.CONTROL:
            self._stack.set_visible_child_name("control")
            self._sync_control_bar()
            self.set_default_size(-1, -1)
            return

        if self._app.is_compact_hud:
            self._stack.set_visible_child_name("compact")
            self._sync_compact(phase)
            self.set_default_size(-1, -1)
        else:
            self._stack.set_visible_child_name("standard")
            self._sync_standard(phase)
            self.set_default_size(-1, -1)

    def _sync_standard(self, phase: OverlayPhase) -> None:
        self._std_stop_btn.set_visible(phase.is_recording)
        self._std_cancel_lbl.set_label("Close" if phase.kind is OverlayPhaseKind.ERROR else "Cancel")

        if phase.kind is OverlayPhaseKind.RECORDING:
            self._was_processing = False
            self._std_upper.set_visible_child_name("recording")
            self._std_leading_icon.set_from_icon_name("audio-input-microphone-symbolic")
            self._std_mode_label.set_label("Dictate")
        elif phase.kind in (OverlayPhaseKind.DOWNLOADING_MODEL, OverlayPhaseKind.TRANSCRIBING):
            self._std_upper.set_visible_child_name("processing")
            self._std_leading_icon.set_from_icon_name("emblem-synchronizing-symbolic")
            self._std_mode_label.set_label(
                "Downloading" if phase.kind is OverlayPhaseKind.DOWNLOADING_MODEL else "Transcribing"
            )
            clamped = max(0.03, min(1.0, phase.progress))
            self._std_prog_label.set_label(phase.status_text or "Analysing audio…")
            if not self._was_processing:
                self._was_processing = True
                self._std_prog_bar.reset(clamped)
            else:
                self._std_prog_bar.set_fraction(clamped)
        elif phase.kind is OverlayPhaseKind.COPIED:
            self._was_processing = False
            self._std_upper.set_visible_child_name("copied")
            self._std_leading_icon.set_from_icon_name("emblem-ok-symbolic")
            self._std_mode_label.set_label("Dictate")
            self._std_copied_title.set_label("Pasted" if phase.did_auto_paste else "Copied to clipboard")
            self._std_copied_preview.set_label(phase.preview)
            self._std_copied_preview.set_visible(bool(phase.preview))
            self._std_enable_paste_btn.set_visible(phase.needs_paste_permission)
        elif phase.kind is OverlayPhaseKind.ERROR:
            self._was_processing = False
            self._std_upper.set_visible_child_name("error")
            self._std_leading_icon.set_from_icon_name("microphone-sensitivity-muted-symbolic")
            self._std_mode_label.set_label("Dictate")
            self._std_error_label.set_label(phase.message)

    def _sync_compact(self, phase: OverlayPhase) -> None:
        self._cmp_stop_btn.set_visible(phase.is_recording)
        if phase.kind is OverlayPhaseKind.RECORDING:
            self._was_processing = False
            self._cmp_icon.set_from_icon_name("audio-input-microphone-symbolic")
            self._cmp_center.set_visible_child_name("recording")
        elif phase.kind in (OverlayPhaseKind.DOWNLOADING_MODEL, OverlayPhaseKind.TRANSCRIBING):
            self._cmp_icon.set_from_icon_name("emblem-synchronizing-symbolic")
            self._cmp_center.set_visible_child_name("processing")
            clamped = max(0.03, min(1.0, phase.progress))
            if not self._was_processing:
                self._was_processing = True
                self._cmp_prog.reset(clamped)
            else:
                self._cmp_prog.set_fraction(clamped)
        elif phase.kind is OverlayPhaseKind.COPIED:
            self._was_processing = False
            self._cmp_icon.set_from_icon_name("emblem-ok-symbolic")
            self._cmp_center.set_visible_child_name("status")
            self._cmp_label.set_label("Pasted" if phase.did_auto_paste else "Copied to clipboard")
        elif phase.kind is OverlayPhaseKind.ERROR:
            self._was_processing = False
            self._cmp_icon.set_from_icon_name("dialog-warning-symbolic")
            self._cmp_center.set_visible_child_name("status")
            self._cmp_label.set_label(phase.message)

    def _sync_control_bar(self) -> None:
        coord = self._app.control_coordinator
        pane = coord.paired_pane
        cphase = coord.phase

        # Pane pill & status dot
        self._ctrl_pane_label.set_label(pane.display_name if pane else "No pane")
        for cls in ("blue", "orange", "muted"):
            self._ctrl_pane_dot.remove_css_class(cls)
        if pane is None or pane.status is ControlPaneStatus.BLOCKED:
            self._ctrl_pane_dot.add_css_class("orange")
        elif pane.status is ControlPaneStatus.WORKING:
            self._ctrl_pane_dot.add_css_class("blue")
        elif pane.status is ControlPaneStatus.UNKNOWN:
            self._ctrl_pane_dot.add_css_class("muted")

        # Card border accent
        for cls in ("accent-green", "accent-blue", "accent-purple", "accent-orange"):
            self._ctrl_card.remove_css_class(cls)
        if coord.is_user_speaking or cphase.kind is ControlPhaseKind.ACTION_FEEDBACK:
            self._ctrl_card.add_css_class("accent-green")
        elif cphase.kind is ControlPhaseKind.AWAITING_PANE_SELECTION:
            self._ctrl_card.add_css_class("accent-purple")
        elif cphase.kind is ControlPhaseKind.WAITING_FOR_PANE:
            self._ctrl_card.add_css_class("accent-blue")
        elif cphase.kind is ControlPhaseKind.CANCELLED or (pane and pane.status is ControlPaneStatus.BLOCKED):
            self._ctrl_card.add_css_class("accent-orange")

        # Title & subtitle styling
        for cls in ("green", "blue", "purple", "orange"):
            self._ctrl_title_lbl.remove_css_class(cls)

        self._ctrl_retry_btn.set_visible(cphase.kind is ControlPhaseKind.NO_PANE_AVAILABLE)
        self._ctrl_send_btn.set_visible(coord.is_user_speaking)
        self._ctrl_stop_btn.set_visible(cphase.is_waiting_for_pane)

        if cphase.is_muted:
            self._ctrl_mute_btn.set_icon_name("microphone-sensitivity-muted-symbolic")
            self._ctrl_mute_btn.add_css_class("tint-orange")
            self._ctrl_mute_btn.set_tooltip_text("Resume listening")
        else:
            self._ctrl_mute_btn.set_icon_name("audio-input-microphone-symbolic")
            self._ctrl_mute_btn.remove_css_class("tint-orange")
            self._ctrl_mute_btn.set_tooltip_text("Pause listening")

        self._ctrl_waveform.set_visible(
            cphase.kind
            in (
                ControlPhaseKind.LISTENING,
                ControlPhaseKind.AWAITING_PANE_SELECTION,
                ControlPhaseKind.WAITING_FOR_PANE,
                ControlPhaseKind.TRANSCRIBING,
            )
        )

        if cphase.kind is ControlPhaseKind.PAIRING:
            self._ctrl_title_lbl.set_label("Pairing pane…")
            self._ctrl_sub_lbl.set_label("Looking for Flock / Herdr")
        elif cphase.kind is ControlPhaseKind.LISTENING:
            if cphase.is_speaking:
                self._ctrl_title_lbl.add_css_class("green")
                title = f"Hearing you · {cphase.queued_count} queued" if cphase.queued_count else "Hearing you…"
                sub = "Pause to send"
            elif pane and pane.status is ControlPaneStatus.BLOCKED:
                self._ctrl_title_lbl.add_css_class("orange")
                title = "Needs input"
                sub = cphase.last_transcript or "Just speak a command"
            else:
                title = "Control ready"
                sub = self._control_idle_subtitle(cphase.last_transcript)
            self._ctrl_title_lbl.set_label(title)
            self._ctrl_sub_lbl.set_label(sub)
        elif cphase.kind is ControlPhaseKind.AWAITING_PANE_SELECTION:
            self._ctrl_title_lbl.add_css_class("purple")
            self._ctrl_title_lbl.set_label("Hearing pane name…" if cphase.is_speaking else "Which pane?")
            self._ctrl_sub_lbl.set_label("Say a pane name (or Cancel)")
        elif cphase.kind is ControlPhaseKind.ACTION_FEEDBACK:
            self._ctrl_title_lbl.add_css_class("green")
            self._ctrl_title_lbl.set_label(cphase.message)
            self._ctrl_sub_lbl.set_label("")
        elif cphase.kind is ControlPhaseKind.MUTED:
            self._ctrl_title_lbl.set_label("Paused")
            self._ctrl_sub_lbl.set_label(cphase.last_transcript or "Mic muted")
        elif cphase.kind is ControlPhaseKind.TRANSCRIBING:
            if coord.is_user_speaking:
                self._ctrl_title_lbl.add_css_class("green")
                q = cphase.queued_count + 1
                self._ctrl_title_lbl.set_label(f"Hearing you · {q} queued")
            else:
                q_suffix = f" (+{cphase.queued_count} queued)" if cphase.queued_count else ""
                self._ctrl_title_lbl.set_label(f"Transcribing…{q_suffix}")
            self._ctrl_sub_lbl.set_label(self._control_model_hint())
        elif cphase.kind is ControlPhaseKind.SENDING:
            self._ctrl_title_lbl.add_css_class("blue")
            q_suffix = f" (+{cphase.queued_count} queued)" if cphase.queued_count else ""
            self._ctrl_title_lbl.set_label(f"Sending…{q_suffix}")
            self._ctrl_sub_lbl.set_label(cphase.prompt)
        elif cphase.kind is ControlPhaseKind.WAITING_FOR_PANE:
            if cphase.is_speaking:
                self._ctrl_title_lbl.add_css_class("green")
                title = (
                    f"Hearing you · queuing ({cphase.queued_count + 1})"
                    if cphase.queued_count
                    else "Hearing you · will queue"
                )
            elif cphase.pane_status is ControlPaneStatus.BLOCKED:
                self._ctrl_title_lbl.add_css_class("orange")
                title = "Needs input · Speak to reply"
            elif cphase.queued_count:
                self._ctrl_title_lbl.add_css_class("blue")
                title = f"Working · {cphase.queued_count} queued"
            else:
                self._ctrl_title_lbl.add_css_class("blue")
                title = "Working · Speak to queue"
            self._ctrl_title_lbl.set_label(title)
            self._ctrl_sub_lbl.set_label(cphase.prompt)
        elif cphase.kind is ControlPhaseKind.CANCELLED:
            self._ctrl_title_lbl.add_css_class("orange")
            self._ctrl_title_lbl.set_label("Cancelled")
            self._ctrl_sub_lbl.set_label("")
        elif cphase.kind is ControlPhaseKind.NO_PANE_AVAILABLE:
            self._ctrl_title_lbl.add_css_class("orange")
            self._ctrl_title_lbl.set_label("No pane available")
            self._ctrl_sub_lbl.set_label(cphase.message)
        elif cphase.kind is ControlPhaseKind.ERROR:
            self._ctrl_title_lbl.add_css_class("orange")
            self._ctrl_title_lbl.set_label("Error")
            self._ctrl_sub_lbl.set_label(cphase.message)

    def _control_idle_subtitle(self, last_transcript: str | None) -> str:
        hint = self._control_model_hint()
        if hint:
            return hint
        return last_transcript if last_transcript else "Just speak a command"

    def _control_model_hint(self) -> str:
        st = self._app.control_model_status
        if st.kind is ModelStatusKind.DOWNLOADING:
            return f"Downloading fast model ({int(round(st.progress * 100))}%)…"
        if st.kind is ModelStatusKind.LOADING:
            return "Warming fast model…"
        return ""

    def _populate_pane_popover(self) -> None:
        while (child := self._ctrl_popover_box.get_first_child()) is not None:
            self._ctrl_popover_box.remove(child)

        coord = self._app.control_coordinator
        panes = coord.available_panes

        def _add_section(title: str) -> None:
            lbl = Gtk.Label(label=title)
            lbl.add_css_class("fw-menu-section")
            lbl.set_halign(Gtk.Align.START)
            self._ctrl_popover_box.append(lbl)

        def _add_row(label: str, cb) -> None:
            btn = Gtk.Button(label=label)
            btn.add_css_class("fw-menu-row")
            btn.set_halign(Gtk.Align.FILL)
            if isinstance(btn.get_child(), Gtk.Label):
                btn.get_child().set_halign(Gtk.Align.START)
            btn.connect("clicked", lambda _b: (self._ctrl_popover.popdown(), cb()))
            self._ctrl_popover_box.append(btn)

        if not panes:
            _add_section("No Flock or Herdr panes detected")
        else:
            groups = [
                ("Flock · Local", [p for p in panes if p.source is ControlPaneSource.FLOCK_LOCAL]),
                ("Flock · Remote Herdr", [p for p in panes if p.source is ControlPaneSource.FLOCK_REMOTE]),
                ("Local Herdr", [p for p in panes if p.source is ControlPaneSource.DIRECT_HERDR]),
            ]
            for heading, group in groups:
                if not group:
                    continue
                _add_section(heading)
                for p in group:
                    check = "✓ " if coord.paired_pane and coord.paired_pane.id == p.id else "   "
                    tag = f"[{p.agent_kind}] " if p.is_agent else ""
                    st_tag = (
                        " · working"
                        if p.status is ControlPaneStatus.WORKING
                        else (" · needs input" if p.status is ControlPaneStatus.BLOCKED else "")
                    )
                    _add_row(f"{check}{tag}{p.display_name} — {p.subtitle}{st_tag}", lambda target=p: coord.select_pane(target))

        sep = Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL)
        sep.set_margin_top(4)
        sep.set_margin_bottom(4)
        self._ctrl_popover_box.append(sep)

        if coord.paired_pane is not None:
            _add_row("Show Pane", coord.focus_paired_pane)
            _add_row("Re-send Context on Next Command", coord.reset_context_priming_for_paired_pane)

        _add_section("Control Model (Fast)")
        for opt in WhisperModelOption.fast_control_options():
            check = "✓ " if self._app.settings.selected_control_model is opt else "   "
            _add_row(f"{check}{opt.display_name}", lambda o=opt: self._app.select_control_model(o))

        sep2 = Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL)
        sep2.set_margin_top(4)
        sep2.set_margin_bottom(4)
        self._ctrl_popover_box.append(sep2)
        _add_row("Refresh Panes", self._app.refresh_control_panes)
