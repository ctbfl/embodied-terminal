"""Linux desktop features attached to a GTK terminal surface."""

import subprocess
import logging
from pathlib import Path
from weakref import WeakSet
from threading import Thread

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
from gi.repository import Gdk, Gio, GLib, Gtk

from .session import Session, Target, Unconfirmed
from .rules import Rules, file_url, formula, selection

ERRORS = (OSError, ValueError, ImportError, subprocess.SubprocessError, Unconfirmed, GLib.Error)


def background(work, done, failed):
    """Run blocking file and SSH operations outside the GTK main thread."""
    def run():
        try:
            result = work()
        except ERRORS as exc:
            GLib.idle_add(failed, exc)
        else:
            GLib.idle_add(done, result)
    Thread(target=run, daemon=True).start()


def tracking_command(shell, session):
    report = r"""[[ $PWD != *[[:cntrl:]]* ]] && builtin printf '\033]7;ghostty-ssh-cwd://%s%s\007' "$__embodied_id" "$PWD";"""
    if shell == "bash":
        return ('__embodied_pwd() { local s=$?; ' + report + ' return "$s"; }; '
                'if [[ -z ${__embodied_id-} ]]; then case $(declare -p PROMPT_COMMAND 2>/dev/null) in '
                '\'declare -a \'*) PROMPT_COMMAND=(__embodied_pwd "${PROMPT_COMMAND[@]}");; '
                '*) PROMPT_COMMAND="__embodied_pwd;${PROMPT_COMMAND-}";; esac; fi; '
                f'__embodied_id={session}; __embodied_pwd')
    if shell == "zsh":
        return (f"typeset -g __embodied_id={session}; " + "__embodied_pwd() { " + report +
                " return 0; }; autoload -Uz add-zsh-hook; add-zsh-hook chpwd __embodied_pwd; "
                "add-zsh-hook precmd __embodied_pwd; __embodied_pwd")
    if shell == "fish":
        return (f"set -g __embodied_id {session}; "
                "function __embodied_pwd --on-variable PWD --on-event fish_prompt; "
                "if not string match -rq '[[:cntrl:]]' -- \"$PWD\"; "
                r"""printf '\033]7;ghostty-ssh-cwd://%s%s\007' "$__embodied_id" "$PWD"; end; end; __embodied_pwd""")
    raise ValueError(shell)


class Pane:
    panes = WeakSet()
    rules = None
    automation = None
    updates = None
    run = staticmethod(background)

    def __init__(self, surface, render, title, machine, im, directory, tty, invoke):
        self.surface = surface.weak_ref()
        self.render = render.weak_ref()
        self.machine = machine.weak_ref()
        self.im = im.weak_ref()
        self.password = self.private = False
        self.indicator = Gtk.Image(icon_name="changes-prevent-symbolic", visible=False,
                                   tooltip_text="Private input — clipboard previews paused")
        title.get_parent().append(self.indicator)
        self.colors = {}
        self.color_provider = Gtk.CssProvider()
        title.get_parent().get_style_context().add_provider(self.color_provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 1)
        self.title = title.weak_ref()
        self.session = Session(directory, tty)
        self.closed = False
        self.preview = None
        self.revision = 0
        self.pointer = None
        motion = Gtk.EventControllerMotion()
        motion.connect("motion", lambda _, x, y: setattr(self, "pointer", (x, y)))
        render.add_controller(motion)
        self.click = None
        self.panes.add(self)
        self.invoke = invoke
        self.identifier = GLib.uuid_string_random()
        if invoke and Pane.automation is None:
            from .automation import Automation
            Pane.automation = Automation(Gio.Application.get_default(), self.panes)
        if Pane.rules is None:
            app = Gio.Application.get_default()
            check = Gio.SimpleAction.new("embodied-updates", None)
            check.connect("activate", lambda *_: Pane.dispatch("check_for_updates"))
            app.add_action(check)
            Pane.rules = Rules(Path(GLib.get_user_config_dir()) / "embodied-terminal" / "preview.json")
        self.clipboard = surface.get_clipboard()
        render.connect("notify::has-focus", self.focus_changed)
        self.listener = self.clipboard.connect("changed", self.changed)
        self.actions = Gio.SimpleActionGroup()
        surface.insert_action_group("embodied", self.actions)
        self.action("label", self.edit_title)
        self.action("settings", self.settings)
        self.action("upload", self.choose_upload)
        self.destinations = {}
        self.drag_hint = None
        motion = Gtk.DropControllerMotion()
        motion.connect("enter", self.drag_enter)
        motion.connect("leave", self.drag_leave)
        surface.add_controller(motion)
        for shell in ("bash", "zsh", "fish"):
            self.action("track-" + shell, lambda shell=shell: self.track(shell))

    def action(self, name, callback):
        action = Gio.SimpleAction.new(name, None)
        action.connect("activate", lambda *_: callback())
        self.actions.add_action(action)

    @classmethod
    def dispatch(cls, name):
        if name == "check_for_updates":
            from .updates import Updates
            if cls.updates is None:
                cls.updates = Updates(cls.run)
            cls.updates.present()
            return True
        windows = {pane.root() for pane in cls.panes if not pane.closed and pane.root()}
        if not windows:
            return False
        if name == "toggle_visibility":
            hide = any(window.is_active() for window in windows)
            for window in windows:
                if hide:
                    window.set_visible(False)
                else:
                    window.present()
        elif name == "close_all_windows":
            for window in windows:
                window.close()  # Keep GTK's running-process confirmation.
        else:
            return False
        return True

    def detached(self, *_):
        self.revision += 1
        if self.preview:
            self.preview.close()
        return True

    def focus_changed(self, *_):
        self.revision += 1
        if self.preview and not self.preview.window and not self.render().has_focus():
            self.preview.close()

    def secure_input(self, mode, *_):
        if mode == "toggle":
            self.private = not self.private
        else:
            self.password = mode == "on"
        enabled = self.password or self.private
        self.revision += 1
        if enabled and self.preview:
            self.preview.close()
        self.indicator.set_visible(enabled)
        self.im().props.input_purpose = Gtk.InputPurpose.PASSWORD if enabled else Gtk.InputPurpose.FREE_FORM
        self.im().props.input_hints = Gtk.InputHints.PRIVATE if enabled else Gtk.InputHints.NONE
        return True

    def background(self, color, *_):
        return self.set_color("background-color", color)

    def foreground(self, color, *_):
        return self.set_color("color", color)

    def set_color(self, prop, color):
        self.colors[prop] = color
        style = "".join(f"{key}: {value};" for key, value in self.colors.items())
        self.color_provider.load_from_string(".pane-title-bar {" + style + "}")
        return True

    def edit_title(self):
        def focus():
            if not self.closed:
                self.title().grab_focus()
                self.title().select_region(0, -1)
        GLib.idle_add(focus)

    def alert(self, error):
        if self.closed:
            return
        dialog = Gtk.AlertDialog(message=str(error))
        dialog.show(self.surface().get_root())

    def track(self, shell):
        def copy(target):
            if self.closed:
                return
            if not isinstance(target, Target):
                self.alert(Unconfirmed())
                return
            self.surface().get_clipboard().set(tracking_command(shell, target.session))
            self.alert(f"Tracking command copied. Run it in {shell} on {target.name}.")
        background(self.session.resolve, copy, self.alert)

    def tty(self, value, x, y):
        self.session.tty = value

    def selection_changed(self, *_):
        if self.automation and self.invoke and not self.private and not self.password:
            self.automation.selection_changed(self)
        return True

    def report(self, value, x, y):
        return self.session.report(value)

    def close(self):
        self.closed = True
        self.clipboard.disconnect(self.listener)
        if self.preview:
            self.preview.close()
        self.panes.discard(self)
        surface = self.surface()
        if surface:
            surface.insert_action_group("embodied", None)
        for name in self.actions.list_actions():
            self.actions.remove_action(name)

    def root(self):
        return self.surface().get_root()

    def focused(self):
        return (not self.closed and self.render().get_mapped() and self.root()
                and self.root().is_active() and self.render().has_focus())

    def changed(self, clipboard):
        self.revision += 1
        if self.password or self.private:
            return
        if not self.rules.automatic or not self.focused():
            return
        revision = self.revision
        formats = clipboard.get_formats()
        files = formats.contain_gtype(Gdk.FileList) or formats.contain_mime_type("text/uri-list")

        def read(cb, result):
            if revision != self.revision or not self.focused() or not self.rules.automatic:
                return
            try:
                if files:
                    items = cb.read_value_finish(result).get_files()
                    if len(items) == 1 and items[0].get_path():
                        self.present(items[0].get_path(), True)
                elif text := cb.read_text_finish(result):
                    if formula(text):
                        self.present(text.strip(), True, kind="formula")
                    else:
                        path, local = selection(text)
                        if path:
                            self.present(path, local)
            except GLib.Error as error:
                if not error.matches(Gio.io_error_quark(), Gio.IOErrorEnum.NOT_SUPPORTED):
                    logging.warning("Clipboard content unavailable: %s", error)
        if files:
            clipboard.read_value_async(Gdk.FileList, GLib.PRIORITY_DEFAULT, None, read)
        elif formats.contain_gtype(str) or formats.contain_mime_type("text/plain"):
            clipboard.read_text_async(None, read)

    def press(self, value, x, y):
        self.click = None
        if not value.lower().startswith("file:"):
            return False
        path = file_url(value, link=True)
        if path and self.rules.renderer(path) != "hidden":
            self.click = (value, x, y, path)
        return True

    def release(self, value, x, y):
        if not self.click:
            return True
        uri, start_x, start_y, path = self.click
        self.click = None
        if uri == value and (x - start_x) ** 2 + (y - start_y) ** 2 <= 16:
            self.present(path, False, (x, y))
        return True

    def dismiss(self, preview):
        if self.preview is preview:
            self.preview = None
        if preview.target and not preview.loading:
            self.run(preview.release, lambda _: None, self.alert)

    def present(self, path, local, anchor=None, kind=None):
        kind = kind or self.rules.renderer(path)
        if kind == "hidden":
            return
        from .preview import Preview

        for pane in self.panes:
            if pane.preview:
                pane.preview.close()
        revision = self.revision
        preview = self.preview = Preview(self, kind, path, local, anchor)
        preview.loading = True
        if anchor:
            preview.build()

        def finish(data=None, error=None):
            preview.loading = False
            if preview.cancel.is_set():
                self.dismiss(preview)
            elif not anchor and (self.revision != revision or not self.focused()):
                preview.close()
            elif error:
                if anchor:
                    preview.error(error)
                else:
                    preview.close()
            else:
                try:
                    preview.show(data)
                except ERRORS as exc:
                    preview.error(exc)
        self.run(preview.load, finish, lambda error: finish(error=error))

    def settings(self):
        from .rules import DEFAULTS, choices, extension
        window = Gtk.Window(title="Preview Settings", default_width=460, default_height=540,
                            transient_for=self.root(), modal=True, destroy_with_parent=True)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin_top=16, margin_bottom=16,
                      margin_start=16, margin_end=16)
        window.set_child(box)
        top = Gtk.Box(spacing=10)
        top.append(Gtk.Label(label="Preview copied paths and formulas", xalign=0, hexpand=True))
        enabled = Gtk.Switch(active=self.rules.automatic)
        top.append(enabled)
        box.append(top)
        search = Gtk.SearchEntry(placeholder_text="Search or add a file extension", hexpand=True)
        row = Gtk.Box(spacing=8)
        row.append(search)
        add = Gtk.Button(label="Add")
        row.append(add)
        box.append(row)
        formats = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        formats.add_css_class("boxed-list")
        box.append(Gtk.ScrolledWindow(child=formats, vexpand=True))
        names = {"hidden": "Do Not Preview", "text": "Plain Text", "code": "Code Preview",
                 "markdown": "Rendered Markdown", "pdf": "Document Preview",
                 "image": "Image", "video": "Video", "audio": "Audio"}

        def change(key, value):
            try:
                self.rules.change(key, value)
            except (ValueError, OSError) as error:
                Gtk.AlertDialog(message=str(error)).show(window)
                return
            for pane in self.panes:
                pane.revision += 1
                if pane.preview:
                    pane.preview.close()

        def add_format(key):
            entry = Gtk.Box(spacing=6, margin_start=10, margin_end=10, margin_top=4, margin_bottom=4)
            entry.append(Gtk.Label(label="." + key, xalign=0, hexpand=True))
            options = choices(key)
            picker = Gtk.DropDown.new_from_strings([names[v] for v in options])
            picker.set_selected(options.index(self.rules.renderer("file." + key)))
            picker.connect("notify::selected", lambda obj, *_: change(key, options[obj.get_selected()]))
            entry.append(picker)
            formats.append(entry)

        def refresh(*_):
            formats.remove_all()
            text = search.get_text().strip().lower().removeprefix(".")
            keys = DEFAULTS.keys() | self.rules.stored.keys()
            add.set_sensitive(bool(text and text not in keys))
            for key in sorted(keys):
                if text in key:
                    add_format(key)

        def insert(*_):
            try:
                key = extension(search.get_text())
            except ValueError as error:
                Gtk.AlertDialog(message=str(error)).show(window)
                return
            if key not in DEFAULTS and key not in self.rules.stored:
                change(key, "hidden")
                refresh()

        enabled.connect("notify::active", lambda obj, *_: change(None, obj.get_active()))
        add.connect("clicked", insert)
        search.connect("search-changed", refresh)
        search.connect("activate", insert)
        refresh()
        window.present()

    def needs_upload(self):
        return (self.machine().get_label() != GLib.get_host_name()
                or next(self.session.registrations(), None) is not None)

    def drag_enter(self, controller, *_):
        drop = controller.get_drop()
        if not drop or self.drag_hint or not self.needs_upload():
            return
        formats = drop.get_formats()
        if not (formats.contain_gtype(Gdk.FileList) or formats.contain_mime_type("text/uri-list")):
            return
        host = self.machine().get_label()
        self.drag_hint = Gtk.Label(label=f"Upload to {host}    ·    Alt to paste paths",
                                   halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
        self.drag_hint.add_css_class("osd")
        self.drag_hint.set_can_target(False)
        self.render().get_ancestor(Gtk.Overlay).add_overlay(self.drag_hint)

    def drag_leave(self, *_):
        if self.drag_hint:
            self.render().get_ancestor(Gtk.Overlay).remove_overlay(self.drag_hint)
            self.drag_hint = None

    def drop(self, files):
        self.drag_leave()
        if not self.needs_upload():
            return False
        from .upload import Upload
        Upload(self, files)
        return True

    def choose_upload(self):
        from .upload import Upload

        def chosen(dialog, result):
            try:
                files = dialog.open_multiple_finish(result)
            except GLib.Error as error:
                if not error.matches(Gtk.DialogError.quark(), Gtk.DialogError.DISMISSED):
                    self.alert(error)
                return
            Upload(self, files)
        Gtk.FileDialog(title="Upload Files").open_multiple(self.root(), None, chosen)
