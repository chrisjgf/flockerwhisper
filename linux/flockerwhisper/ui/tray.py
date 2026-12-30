from __future__ import annotations

import logging
from typing import Callable

from gi.repository import Gio, GLib

from .icons import ensure_generated_icons, tray_icon_argb_bytes

logger = logging.getLogger(__name__)

_SNI_XML = """
<node>
  <interface name="org.kde.StatusNotifierItem">
    <property name="Category" type="s" access="read"/>
    <property name="Id" type="s" access="read"/>
    <property name="Title" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="WindowId" type="i" access="read"/>
    <property name="IconThemePath" type="s" access="read"/>
    <property name="IconName" type="s" access="read"/>
    <property name="IconPixmap" type="a(iiay)" access="read"/>
    <property name="AttentionIconName" type="s" access="read"/>
    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
    <property name="ItemIsMenu" type="b" access="read"/>
    <property name="Menu" type="o" access="read"/>
    <method name="ContextMenu">
      <arg name="x" type="i" direction="in"/>
      <arg name="y" type="i" direction="in"/>
    </method>
    <method name="Activate">
      <arg name="x" type="i" direction="in"/>
      <arg name="y" type="i" direction="in"/>
    </method>
    <method name="SecondaryActivate">
      <arg name="x" type="i" direction="in"/>
      <arg name="y" type="i" direction="in"/>
    </method>
    <method name="Scroll">
      <arg name="delta" type="i" direction="in"/>
      <arg name="orientation" type="s" direction="in"/>
    </method>
    <signal name="NewTitle"/>
    <signal name="NewIcon"/>
    <signal name="NewAttentionIcon"/>
    <signal name="NewToolTip"/>
    <signal name="NewStatus">
      <arg name="status" type="s"/>
    </signal>
  </interface>
</node>
"""

_DBUSMENU_XML = """
<node>
  <interface name="com.canonical.dbusmenu">
    <property name="Version" type="u" access="read"/>
    <property name="TextDirection" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconThemePath" type="as" access="read"/>
    <method name="GetLayout">
      <arg name="parentId" type="i" direction="in"/>
      <arg name="recursionDepth" type="i" direction="in"/>
      <arg name="propertyNames" type="as" direction="in"/>
      <arg name="revision" type="u" direction="out"/>
      <arg name="layout" type="(ia{sv}av)" direction="out"/>
    </method>
    <method name="GetGroupProperties">
      <arg name="ids" type="ai" direction="in"/>
      <arg name="propertyNames" type="as" direction="in"/>
      <arg name="properties" type="a(ia{sv})" direction="out"/>
    </method>
    <method name="GetProperty">
      <arg name="id" type="i" direction="in"/>
      <arg name="name" type="s" direction="in"/>
      <arg name="value" type="v" direction="out"/>
    </method>
    <method name="Event">
      <arg name="id" type="i" direction="in"/>
      <arg name="eventId" type="s" direction="in"/>
      <arg name="data" type="v" direction="in"/>
      <arg name="timestamp" type="u" direction="in"/>
    </method>
    <method name="EventGroup">
      <arg name="events" type="a(isvu)" direction="in"/>
      <arg name="idErrors" type="ai" direction="out"/>
    </method>
    <method name="AboutToShow">
      <arg name="id" type="i" direction="in"/>
      <arg name="needUpdate" type="b" direction="out"/>
    </method>
    <method name="AboutToShowGroup">
      <arg name="ids" type="ai" direction="in"/>
      <arg name="updatesNeeded" type="ai" direction="out"/>
      <arg name="idErrors" type="ai" direction="out"/>
    </method>
    <signal name="ItemsPropertiesUpdated">
      <arg name="updatedProps" type="a(ia{sv})"/>
      <arg name="removedProps" type="a(ias)"/>
    </signal>
    <signal name="LayoutUpdated">
      <arg name="revision" type="u"/>
      <arg name="parent" type="i"/>
    </signal>
    <signal name="ItemActivationRequested">
      <arg name="id" type="i"/>
      <arg name="timestamp" type="u"/>
    </signal>
  </interface>
</node>
"""


class StatusNotifierTray:
    """Native Linux top-bar tray icon via org.kde.StatusNotifierItem + com.canonical.dbusmenu.

    Works out-of-the-box with GNOME AppIndicator (`appindicatorsupport@rgcjonas.gmail.com`),
    KDE Plasma, Waybar, XFCE, and Cinnamon without needing Gtk3 or AyatanaAppIndicator3.
    """

    SNI_PATH = "/StatusNotifierItem"
    MENU_PATH = "/MenuBar"

    def __init__(
        self,
        on_open_history: Callable[[], None],
        on_toggle_dictation: Callable[[], None],
        on_toggle_control: Callable[[], None],
        on_toggle_auto_paste: Callable[[], None],
        on_quit: Callable[[], None],
        get_menu_state: Callable[[], dict[str, object]],
    ) -> None:
        self._on_open_history = on_open_history
        self._on_toggle_dictation = on_toggle_dictation
        self._on_toggle_control = on_toggle_control
        self._on_toggle_auto_paste = on_toggle_auto_paste
        self._on_quit = on_quit
        self._get_menu_state = get_menu_state

        self._icons_dir = str(ensure_generated_icons())
        self._icon_pixmaps = {
            st: tray_icon_argb_bytes(st, size=32) for st in ("idle", "recording", "processing", "control")
        }
        self._state = "idle"
        self._tooltip_body = "Press Alt+Space anywhere to dictate"
        self._menu_revision = 1
        self._bus: Gio.DBusConnection | None = None
        self._sni_reg_id = 0
        self._menu_reg_id = 0
        self._watcher_id = 0
        self._bus_name_id = 0
        self._bus_name = ""

    def start(self) -> None:
        try:
            self._bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        except Exception as exc:
            logger.warning("Could not connect to session D-Bus for tray icon: %s", exc)
            return

        sni_info = Gio.DBusNodeInfo.new_for_xml(_SNI_XML).interfaces[0]
        menu_info = Gio.DBusNodeInfo.new_for_xml(_DBUSMENU_XML).interfaces[0]

        self._sni_reg_id = self._bus.register_object(
            self.SNI_PATH,
            sni_info,
            self._on_sni_method,
            self._on_sni_get_prop,
            None,
        )
        self._menu_reg_id = self._bus.register_object(
            self.MENU_PATH,
            menu_info,
            self._on_menu_method,
            self._on_menu_get_prop,
            None,
        )

        import os

        self._bus_name = f"org.kde.StatusNotifierItem-{os.getpid()}-1"
        self._bus_name_id = Gio.bus_own_name_on_connection(
            self._bus,
            self._bus_name,
            Gio.BusNameOwnerFlags.NONE,
            self._on_name_acquired,
            None,
        )

        self._watcher_id = Gio.bus_watch_name_on_connection(
            self._bus,
            "org.kde.StatusNotifierWatcher",
            Gio.BusNameWatcherFlags.NONE,
            self._on_watcher_appeared,
            None,
        )

    def stop(self) -> None:
        if self._watcher_id:
            Gio.bus_unwatch_name(self._watcher_id)
            self._watcher_id = 0
        if self._bus_name_id:
            Gio.bus_unown_name(self._bus_name_id)
            self._bus_name_id = 0
        if self._bus is not None:
            if self._sni_reg_id:
                self._bus.unregister_object(self._sni_reg_id)
                self._sni_reg_id = 0
            if self._menu_reg_id:
                self._bus.unregister_object(self._menu_reg_id)
                self._menu_reg_id = 0

    def update(self, state: str, tooltip_body: str | None = None) -> None:
        changed_icon = state != self._state
        self._state = state
        if tooltip_body is not None:
            self._tooltip_body = tooltip_body
        self._menu_revision += 1

        if self._bus is None:
            return
        try:
            if changed_icon:
                self._bus.emit_signal(
                    None, self.SNI_PATH, "org.kde.StatusNotifierItem", "NewIcon", None
                )
            self._bus.emit_signal(
                None, self.SNI_PATH, "org.kde.StatusNotifierItem", "NewToolTip", None
            )
            self._bus.emit_signal(
                None,
                self.MENU_PATH,
                "com.canonical.dbusmenu",
                "LayoutUpdated",
                GLib.Variant("(ui)", (self._menu_revision, 0)),
            )
        except Exception:
            pass

    def _on_name_acquired(self, _conn, _name) -> None:
        self._register_with_watcher()

    def _on_watcher_appeared(self, _conn, _name, _owner) -> None:
        self._register_with_watcher()

    def _register_with_watcher(self) -> None:
        if self._bus is None or not self._bus_name:
            return
        try:
            self._bus.call(
                "org.kde.StatusNotifierWatcher",
                "/StatusNotifierWatcher",
                "org.kde.StatusNotifierWatcher",
                "RegisterStatusNotifierItem",
                GLib.Variant("(s)", (self._bus_name,)),
                None,
                Gio.DBusCallFlags.NONE,
                3000,
                None,
                None,
            )
        except Exception as exc:
            logger.debug("RegisterStatusNotifierItem failed: %s", exc)

    # MARK: - SNI Interface

    def _on_sni_method(self, _conn, _sender, _path, _iface, method, _params, invocation) -> None:
        if method in ("Activate", "SecondaryActivate"):
            GLib.idle_add(self._on_open_history)
        invocation.return_value(None)

    def _on_sni_get_prop(self, _conn, _sender, _path, _iface, prop_name):
        if prop_name == "Category":
            return GLib.Variant("s", "ApplicationStatus")
        if prop_name == "Id":
            return GLib.Variant("s", "flockerwhisper")
        if prop_name == "Title":
            return GLib.Variant("s", "Flockerwhisper")
        if prop_name == "Status":
            return GLib.Variant("s", "Active")
        if prop_name == "WindowId":
            return GLib.Variant("i", 0)
        if prop_name == "IconThemePath":
            return GLib.Variant("s", self._icons_dir)
        if prop_name == "IconName":
            return GLib.Variant("s", f"flockerwhisper-{self._state}")
        if prop_name == "IconPixmap":
            w, h, data = self._icon_pixmaps.get(self._state, self._icon_pixmaps["idle"])
            return GLib.Variant("a(iiay)", [(w, h, list(data))])
        if prop_name == "AttentionIconName":
            return GLib.Variant("s", "")
        if prop_name == "ToolTip":
            return GLib.Variant("(sa(iiay)ss)", ("", [], "Flockerwhisper", self._tooltip_body))
        if prop_name == "ItemIsMenu":
            return GLib.Variant("b", False)
        if prop_name == "Menu":
            return GLib.Variant("o", self.MENU_PATH)
        return None

    # MARK: - DBusMenu Interface

    def _build_menu_items(self) -> list[tuple[int, dict[str, GLib.Variant]]]:
        st = self._get_menu_state()
        is_recording = bool(st.get("is_recording", False))
        is_control = bool(st.get("is_control", False))
        model_label = str(st.get("model_label", "Flockerwhisper"))
        auto_paste = bool(st.get("auto_paste", True))

        return [
            (
                1,
                {
                    "label": GLib.Variant("s", "Stop Dictation (Alt+Space)" if is_recording else "Dictate (Alt+Space)"),
                    "enabled": GLib.Variant("b", True),
                    "visible": GLib.Variant("b", True),
                },
            ),
            (
                2,
                {
                    "label": GLib.Variant("s", "Exit Control Mode" if is_control else "Hands-Free Control Mode"),
                    "enabled": GLib.Variant("b", True),
                    "visible": GLib.Variant("b", True),
                },
            ),
            (
                3,
                {
                    "label": GLib.Variant("s", "History & Settings…"),
                    "enabled": GLib.Variant("b", True),
                    "visible": GLib.Variant("b", True),
                },
            ),
            (4, {"type": GLib.Variant("s", "separator"), "visible": GLib.Variant("b", True)}),
            (
                5,
                {
                    "label": GLib.Variant("s", f"Model: {model_label}"),
                    "enabled": GLib.Variant("b", False),
                    "visible": GLib.Variant("b", True),
                },
            ),
            (
                6,
                {
                    "label": GLib.Variant("s", "Auto-Paste"),
                    "toggle-type": GLib.Variant("s", "checkmark"),
                    "toggle-state": GLib.Variant("i", 1 if auto_paste else 0),
                    "enabled": GLib.Variant("b", True),
                    "visible": GLib.Variant("b", True),
                },
            ),
            (7, {"type": GLib.Variant("s", "separator"), "visible": GLib.Variant("b", True)}),
            (
                8,
                {
                    "label": GLib.Variant("s", "Quit Flockerwhisper"),
                    "enabled": GLib.Variant("b", True),
                    "visible": GLib.Variant("b", True),
                },
            ),
        ]

    def _on_menu_method(self, _conn, _sender, _path, _iface, method, params, invocation) -> None:
        if method == "GetLayout":
            items = self._build_menu_items()
            children = [
                GLib.Variant("(ia{sv}av)", (item_id, props, []))
                for item_id, props in items
            ]
            root = (
                0,
                {"children-display": GLib.Variant("s", "submenu")},
                children,
            )
            invocation.return_value(GLib.Variant("(u(ia{sv}av))", (self._menu_revision, root)))
            return

        if method == "GetGroupProperties":
            ids = set(params.unpack()[0])
            items = self._build_menu_items()
            matched = [(item_id, props) for item_id, props in items if not ids or item_id in ids]
            invocation.return_value(GLib.Variant("(a(ia{sv}))", (matched,)))
            return

        if method == "GetProperty":
            item_id, prop_name = params.unpack()
            for iid, props in self._build_menu_items():
                if iid == item_id and prop_name in props:
                    invocation.return_value(GLib.Variant("(v)", (props[prop_name],)))
                    return
            invocation.return_value(GLib.Variant("(v)", (GLib.Variant("s", ""),)))
            return

        if method == "Event":
            item_id, event_id, _data, _ts = params.unpack()
            if event_id == "clicked":
                if item_id == 1:
                    GLib.idle_add(self._on_toggle_dictation)
                elif item_id == 2:
                    GLib.idle_add(self._on_toggle_control)
                elif item_id == 3:
                    GLib.idle_add(self._on_open_history)
                elif item_id == 6:
                    GLib.idle_add(self._on_toggle_auto_paste)
                elif item_id == 8:
                    GLib.idle_add(self._on_quit)
            invocation.return_value(None)
            return

        if method == "EventGroup":
            events = params.unpack()[0]
            for item_id, event_id, _data, _ts in events:
                if event_id == "clicked":
                    if item_id == 1:
                        GLib.idle_add(self._on_toggle_dictation)
                    elif item_id == 2:
                        GLib.idle_add(self._on_toggle_control)
                    elif item_id == 3:
                        GLib.idle_add(self._on_open_history)
                    elif item_id == 6:
                        GLib.idle_add(self._on_toggle_auto_paste)
                    elif item_id == 8:
                        GLib.idle_add(self._on_quit)
            invocation.return_value(GLib.Variant("(ai)", ([],)))
            return

        if method == "AboutToShow":
            invocation.return_value(GLib.Variant("(b)", (True,)))
            return

        if method == "AboutToShowGroup":
            invocation.return_value(GLib.Variant("(aiai)", ([], [])))
            return

        invocation.return_value(None)

    def _on_menu_get_prop(self, _conn, _sender, _path, _iface, prop_name):
        if prop_name == "Version":
            return GLib.Variant("u", 3)
        if prop_name == "TextDirection":
            return GLib.Variant("s", "ltr")
        if prop_name == "Status":
            return GLib.Variant("s", "normal")
        if prop_name == "IconThemePath":
            return GLib.Variant("as", [self._icons_dir])
        return None
