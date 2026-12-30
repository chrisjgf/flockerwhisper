from __future__ import annotations

from datetime import datetime, timezone
from typing import TYPE_CHECKING

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
from gi.repository import Gdk, GLib, Gtk  # noqa: E402

from ..core.models import (
    AppMode,
    ModelStatusKind,
    PasteShortcut,
    TranscriptItem,
    WhisperModelOption,
)

if TYPE_CHECKING:
    from .app import FlockerwhisperApp


HISTORY_CSS = """
window.fw-history-window {
    background-color: #1a1a1c;
    color: rgba(255, 255, 255, 0.92);
}

.fw-hist-header {
    padding: 12px 14px;
    border-bottom: 1px solid rgba(255, 255, 255, 0.08);
}

.fw-hist-title {
    font-size: 14.5px;
    font-weight: 700;
    color: rgba(255, 255, 255, 0.95);
}

.fw-hist-status {
    font-size: 11.5px;
    color: rgba(255, 255, 255, 0.56);
}

.fw-hist-banner {
    background-color: rgba(255, 160, 56, 0.12);
    border-bottom: 1px solid rgba(255, 160, 56, 0.22);
    padding: 8px 14px;
}

entry.fw-search-entry {
    background-color: rgba(255, 255, 255, 0.07);
    color: rgba(255, 255, 255, 0.92);
    border: 1px solid rgba(255, 255, 255, 0.08);
    border-radius: 8px;
    padding: 5px 10px;
    font-size: 12.5px;
}

.fw-item-card {
    background-color: rgba(255, 255, 255, 0.045);
    border: 1px solid rgba(255, 255, 255, 0.06);
    border-radius: 10px;
    padding: 10px;
}
.fw-item-card:hover {
    background-color: rgba(255, 255, 255, 0.08);
    border-color: rgba(255, 255, 255, 0.13);
}

.fw-item-text {
    color: rgba(255, 255, 255, 0.90);
    font-size: 12.5px;
}

.fw-item-meta {
    color: rgba(255, 255, 255, 0.46);
    font-size: 11px;
}

button.fw-copy-pill {
    background-color: rgba(255, 255, 255, 0.09);
    border: none;
    border-radius: 999px;
    padding: 2px 9px;
    min-height: 0;
    color: rgba(255, 255, 255, 0.86);
    font-size: 11px;
    font-weight: 500;
}
button.fw-copy-pill:hover {
    background-color: rgba(255, 255, 255, 0.16);
}
button.fw-copy-pill.copied {
    background-color: rgba(82, 217, 133, 0.20);
    color: #52d985;
}

button.fw-hdr-btn {
    background-color: rgba(255, 255, 255, 0.08);
    border: 1px solid rgba(255, 255, 255, 0.10);
    border-radius: 7px;
    padding: 4px 10px;
    min-height: 0;
    color: rgba(255, 255, 255, 0.90);
    font-size: 12px;
    font-weight: 500;
}
button.fw-hdr-btn:hover {
    background-color: rgba(255, 255, 255, 0.15);
}

.fw-hist-footer {
    padding: 10px 14px;
    border-top: 1px solid rgba(255, 255, 255, 0.08);
}

.fw-status-dot-sm {
    border-radius: 999px;
    min-width: 7px;
    min-height: 7px;
    background-color: rgba(255, 255, 255, 0.45);
}
.fw-status-dot-sm.green { background-color: #52d985; }
.fw-status-dot-sm.orange { background-color: #ffa038; }
.fw-status-dot-sm.red { background-color: #ff5c5c; }
"""


def _relative_timestamp(dt: datetime) -> str:
    now = datetime.now(timezone.utc)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    delta = max(0.0, (now - dt).total_seconds())
    if delta < 45:
        return "Just now"
    if delta < 3600:
        return f"{int(delta // 60)}m ago"
    if delta < 86400:
        return f"{int(delta // 3600)}h ago"
    return f"{int(delta // 86400)}d ago"


class HistoryWindow(Gtk.Window):
    """Searchable transcript history, model switcher, and settings window (mirrors macOS MenuBarPopoverView)."""

    def __init__(self, app: FlockerwhisperApp) -> None:
        super().__init__(application=app)
        self._app = app
        self._copied_id: str | None = None

        self.set_title("Flockerwhisper")
        self.set_default_size(380, 490)
        self.set_hide_on_close(True)
        self.add_css_class("fw-history-window")

        provider = Gtk.CssProvider()
        provider.load_from_string(HISTORY_CSS)
        display = Gdk.Display.get_default()
        if display is not None:
            Gtk.StyleContext.add_provider_for_display(
                display, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
            )

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        self.set_child(root)

        # Header
        header = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        header.add_css_class("fw-hist-header")
        left_hdr = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
        left_hdr.set_hexpand(True)
        title = Gtk.Label(label="Flockerwhisper")
        title.add_css_class("fw-hist-title")
        title.set_halign(Gtk.Align.START)
        status_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        self._status_dot = Gtk.Box()
        self._status_dot.add_css_class("fw-status-dot-sm")
        self._status_dot.set_valign(Gtk.Align.CENTER)
        self._status_label = Gtk.Label(label="Not loaded")
        self._status_label.add_css_class("fw-hist-status")
        self._status_label.set_halign(Gtk.Align.START)
        self._status_label.set_ellipsize(3)
        status_row.append(self._status_dot)
        status_row.append(self._status_label)
        left_hdr.append(title)
        left_hdr.append(status_row)
        header.append(left_hdr)

        self._ctrl_btn = Gtk.Button(label="Control")
        self._ctrl_btn.add_css_class("fw-hdr-btn")
        self._ctrl_btn.connect("clicked", self._on_control_clicked)
        header.append(self._ctrl_btn)

        self._dictate_btn = Gtk.Button(label="Dictate")
        self._dictate_btn.add_css_class("fw-hdr-btn")
        self._dictate_btn.connect("clicked", self._on_dictate_clicked)
        header.append(self._dictate_btn)
        root.append(header)

        # Auto-Paste permission banner (Wayland portal authorization)
        self._paste_banner = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        self._paste_banner.add_css_class("fw-hist-banner")
        banner_lbl = Gtk.Label(label="Authorize desktop portal for Auto-Paste")
        banner_lbl.add_css_class("fw-item-text")
        banner_lbl.set_hexpand(True)
        banner_lbl.set_halign(Gtk.Align.START)
        banner_btn = Gtk.Button(label="Enable")
        banner_btn.add_css_class("fw-prominent-btn")
        banner_btn.connect("clicked", lambda _b: self._app.request_paste_permission())
        self._paste_banner.append(banner_lbl)
        self._paste_banner.append(banner_btn)
        root.append(self._paste_banner)

        # Search
        search_wrap = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL)
        search_wrap.set_margin_start(12)
        search_wrap.set_margin_end(12)
        search_wrap.set_margin_top(10)
        search_wrap.set_margin_bottom(8)
        self._search_entry = Gtk.Entry()
        self._search_entry.set_placeholder_text("Search past transcripts…")
        self._search_entry.add_css_class("fw-search-entry")
        self._search_entry.set_hexpand(True)
        self._search_entry.connect("changed", lambda _e: self._rebuild_list())
        search_wrap.append(self._search_entry)
        root.append(search_wrap)

        # History scroll area
        scroll = Gtk.ScrolledWindow()
        scroll.set_vexpand(True)
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        self._list_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        self._list_box.set_margin_start(12)
        self._list_box.set_margin_end(12)
        self._list_box.set_margin_bottom(12)
        scroll.set_child(self._list_box)
        root.append(scroll)

        # Footer
        footer = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        footer.add_css_class("fw-hist-footer")

        self._settings_btn = Gtk.MenuButton()
        self._settings_btn.add_css_class("fw-action-hint")
        self._settings_lbl = Gtk.Label(label=self._app.settings.selected_model.display_name)
        sbox = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        sbox.append(Gtk.Image.new_from_icon_name("emblem-system-symbolic"))
        sbox.append(self._settings_lbl)
        self._settings_btn.set_child(sbox)

        self._settings_popover = Gtk.Popover()
        self._settings_popover.add_css_class("fw-pane-popover")
        self._settings_popover_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        self._settings_popover.set_child(self._settings_popover_box)
        self._settings_btn.set_popover(self._settings_popover)
        self._settings_popover.connect("show", lambda _p: self._populate_settings_popover())
        footer.append(self._settings_btn)

        sp = Gtk.Box()
        sp.set_hexpand(True)
        footer.append(sp)

        quit_btn = Gtk.Button(label="Quit")
        quit_btn.add_css_class("fw-action-hint")
        quit_btn.connect("clicked", lambda _b: self._app.quit_app())
        footer.append(quit_btn)
        root.append(footer)

    def _on_control_clicked(self, _btn) -> None:
        self.set_visible(False)
        if self._app.mode is AppMode.CONTROL:
            GLib.idle_add(self._app.exit_control_mode)
        else:
            GLib.idle_add(self._app.switch_to_control_mode)

    def _on_dictate_clicked(self, _btn) -> None:
        self.set_visible(False)
        if self._app.mode is AppMode.CONTROL:
            GLib.idle_add(self._app.switch_to_dictation_mode)
        else:
            GLib.idle_add(self._app.toggle_from_hotkey)

    def refresh(self) -> None:
        st = self._app.model_status
        self._status_label.set_label(st.short_label)
        for cls in ("green", "orange", "red"):
            self._status_dot.remove_css_class(cls)
        if st.kind is ModelStatusKind.READY:
            self._status_dot.add_css_class("green")
        elif st.kind in (ModelStatusKind.DOWNLOADING, ModelStatusKind.LOADING):
            self._status_dot.add_css_class("orange")
        elif st.kind is ModelStatusKind.FAILED:
            self._status_dot.add_css_class("red")

        self._ctrl_btn.set_label("Exit" if self._app.mode is AppMode.CONTROL else "Control")
        self._dictate_btn.set_label(
            "Stop"
            if (self._app.mode is AppMode.DICTATION and self._app.phase.is_recording)
            else "Dictate"
        )
        self._settings_lbl.set_label(self._app.settings.selected_model.display_name)
        self._paste_banner.set_visible(
            self._app.settings.auto_paste_enabled and not self._app.auto_paste_service.is_authorized
        )
        self._rebuild_list()

    def _rebuild_list(self) -> None:
        while (child := self._list_box.get_first_child()) is not None:
            self._list_box.remove(child)

        query = self._search_entry.get_text()
        items = self._app.transcript_store.filtered(query)

        if not items:
            empty = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
            empty.set_margin_top(64)
            empty.set_halign(Gtk.Align.CENTER)
            t = Gtk.Label(label="No transcripts yet" if not query.strip() else "No matching transcripts")
            t.add_css_class("fw-status-text")
            sub = Gtk.Label(
                label=(
                    "Press Alt+Space anywhere to dictate.\n"
                    "Your text is copied to clipboard and auto-pasted."
                    if not query.strip()
                    else "Try a different search term."
                )
            )
            sub.add_css_class("fw-status-sub")
            sub.set_justify(Gtk.Justification.CENTER)
            empty.append(t)
            empty.append(sub)
            self._list_box.append(empty)
            return

        for item in items:
            self._list_box.append(self._make_row(item))

    def _make_row(self, item: TranscriptItem) -> Gtk.Widget:
        card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        card.add_css_class("fw-item-card")

        lbl = Gtk.Label(label=item.text)
        lbl.add_css_class("fw-item-text")
        lbl.set_wrap(True)
        lbl.set_xalign(0.0)
        lbl.set_lines(4)
        lbl.set_ellipsize(3)
        card.append(lbl)

        meta_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        meta = Gtk.Label(label=f"{_relative_timestamp(item.created_at)}  •  {item.duration_seconds:.1f}s")
        meta.add_css_class("fw-item-meta")
        meta.set_hexpand(True)
        meta.set_halign(Gtk.Align.START)
        meta_row.append(meta)

        del_btn = Gtk.Button(icon_name="user-trash-symbolic")
        del_btn.add_css_class("fw-icon-ghost")
        del_btn.set_tooltip_text("Delete transcript")
        del_btn.connect("clicked", lambda _b, iid=item.id: self._app.transcript_store.delete(iid))
        meta_row.append(del_btn)

        is_copied = self._copied_id == item.id
        copy_btn = Gtk.Button(label="Copied" if is_copied else "Copy")
        copy_btn.add_css_class("fw-copy-pill")
        if is_copied:
            copy_btn.add_css_class("copied")
        copy_btn.connect("clicked", lambda _b, it=item: self._copy_item(it))
        meta_row.append(copy_btn)
        card.append(meta_row)

        click = Gtk.GestureClick()
        click.connect("released", lambda _g, _n, _x, _y, it=item: self._copy_item(it))
        card.add_controller(click)
        return card

    def _copy_item(self, item: TranscriptItem) -> None:
        self._app.copy_to_clipboard(item.text)
        self._copied_id = item.id
        self._rebuild_list()

        def _clear(target_id: str) -> bool:
            if self._copied_id == target_id:
                self._copied_id = None
                self._rebuild_list()
            return False

        GLib.timeout_add(1400, _clear, item.id)

    def _populate_settings_popover(self) -> None:
        while (child := self._settings_popover_box.get_first_child()) is not None:
            self._settings_popover_box.remove(child)

        def _add_section(title: str) -> None:
            lbl = Gtk.Label(label=title)
            lbl.add_css_class("fw-menu-section")
            lbl.set_halign(Gtk.Align.START)
            self._settings_popover_box.append(lbl)

        def _add_row(label: str, cb) -> None:
            btn = Gtk.Button(label=label)
            btn.add_css_class("fw-menu-row")
            if isinstance(btn.get_child(), Gtk.Label):
                btn.get_child().set_halign(Gtk.Align.START)
            btn.connect("clicked", lambda _b: (self._settings_popover.popdown(), cb()))
            self._settings_popover_box.append(btn)

        _add_section("Dictation Model")
        for opt in WhisperModelOption:
            chk = "✓ " if self._app.settings.selected_model is opt else "   "
            _add_row(f"{chk}{opt.display_name}", lambda o=opt: self._app.select_model(o))

        _add_section("Control Mode Model (Fast)")
        for opt in WhisperModelOption.fast_control_options():
            chk = "✓ " if self._app.settings.selected_control_model is opt else "   "
            _add_row(f"{chk}{opt.display_name}", lambda o=opt: self._app.select_control_model(o))

        self._settings_popover_box.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))

        ap_chk = "✓ " if self._app.settings.auto_paste_enabled else "   "
        _add_row(
            f"{ap_chk}Auto-Paste",
            lambda: self._app.set_auto_paste_enabled(not self._app.settings.auto_paste_enabled),
        )

        _add_section("Auto-Paste Shortcut")
        for sc in PasteShortcut:
            chk = "✓ " if self._app.settings.paste_shortcut is sc else "   "
            _add_row(f"{chk}{sc.display_name}", lambda s=sc: self._app.set_paste_shortcut(s))

        self._settings_popover_box.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))

        login_chk = "✓ " if self._app.launch_at_login else "   "
        _add_row(
            f"{login_chk}Launch at Login",
            lambda: self._app.set_launch_at_login(not self._app.launch_at_login),
        )

        if self._app.transcript_store.items:
            self._settings_popover_box.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))
            _add_row("Clear History", self._app.transcript_store.clear_all)
