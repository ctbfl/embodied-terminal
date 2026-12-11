"""Opt-in session bus control. Grants expire when the calling connection closes."""

import json
import gi

gi.require_version("Adw", "1")
from gi.repository import Adw, Gio, GLib, GObject, Gtk

INTERFACE = "dev.embodied.terminal.Control"
PATH = "/dev/embodied/terminal/Control"
XML = f"""<node><interface name="{INTERFACE}">
  <method name="List"><arg type="s" direction="out"/></method>
  <method name="Perform">
    <arg name="pane" type="s" direction="in"/>
    <arg name="operation" type="s" direction="in"/>
    <arg name="value" type="s" direction="in"/>
    <arg type="s" direction="out"/>
  </method>
  <signal name="SelectionChanged"><arg type="s"/></signal>
</interface></node>"""


class Automation:
    def __init__(self, app, panes):
        self.panes = panes
        self.grants = {}
        self.pending = False
        self.bus = app.get_dbus_connection()
        if not self.bus:
            raise ValueError("Desktop automation requires a session bus")
        info = Gio.DBusNodeInfo.new_for_xml(XML)
        self.bus.register_object(PATH, info.interfaces[0], self.request, None, None)

    def request(self, bus, sender, path, interface, method, params, reply):
        if sender in self.grants:
            self.execute(method, params, reply)
            return
        parent = next((p.root() for p in self.panes if p.focused()), None)
        if not parent or self.pending:
            reply.return_dbus_error(INTERFACE + ".Busy", "Focus a terminal before requesting access")
            return
        self.pending = True
        dialog = Gtk.AlertDialog(message="Allow control of Embodied Terminal?",
                                 detail=f"Session bus connection {sender} can read all terminal output, "
                                        "type commands and control windows until it disconnects. "
                                        "Allow only a request you just initiated.",
                                 buttons=["Deny", "Allow"], cancel_button=0, default_button=0)

        def chosen(obj, result):
            self.pending = False
            if obj.choose_finish(result) != 1:
                reply.return_dbus_error(INTERFACE + ".Denied", "Access denied")
                return
            self.grants[sender] = Gio.bus_watch_name_on_connection(
                bus, sender, Gio.BusNameWatcherFlags.NONE, None, self.disconnected)
            self.execute(method, params, reply)
        dialog.choose(parent, None, chosen)

    def disconnected(self, bus, sender):
        Gio.bus_unwatch_name(self.grants.pop(sender))

    def selection_changed(self, pane):
        for sender in self.grants:
            self.bus.emit_signal(sender, PATH, INTERFACE, "SelectionChanged",
                                 GLib.Variant("(s)", (pane.identifier,)))

    def execute(self, method, params, reply):
        panes = {p.identifier: p for p in self.panes if p.invoke and not p.closed and p.root()}
        try:
            if method == "List":
                result = json.dumps([self.describe(p) for p in panes.values()])
            else:
                identifier, operation, value = params.unpack()
                if identifier not in panes:
                    raise ValueError("Unknown terminal")
                pane = panes[identifier]
                if pane.password or pane.private:
                    raise ValueError("Private input is active")
                if operation == "focus":
                    tab = pane.surface().get_ancestor(GObject.type_from_name("GhosttyTab"))
                    view = tab.get_ancestor(Adw.TabView)
                    view.set_selected_page(view.get_page(tab))
                    pane.root().present()
                    pane.render().grab_focus()
                    result = ""
                elif operation == "title":
                    pane.surface().props.title_override = value or None
                    result = ""
                else:
                    result = pane.invoke(pane.surface(), operation, value)
        except (ValueError, GLib.Error) as exc:
            reply.return_dbus_error(INTERFACE + ".Failed", str(exc))
            return
        reply.return_value(GLib.Variant("(s)", (result,)))

    @staticmethod
    def describe(pane):
        surface = pane.surface()
        tab = surface.get_ancestor(GObject.type_from_name("GhosttyTab"))
        view = tab.get_ancestor(Adw.TabView)
        page = view.get_page(tab)
        return dict(id=pane.identifier, window=pane.root().get_id(), tab=view.get_page_position(page),
                    selected=view.get_selected_page() == page, focused=bool(pane.focused()),
                    title=surface.props.title, directory=surface.props.pwd, machine=pane.machine().get_label())
