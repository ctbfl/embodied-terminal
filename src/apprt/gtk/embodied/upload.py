"""Confirm the final SSH destination before sending a batch of local files."""

import time
from pathlib import Path
from threading import Event

from gi.repository import Gdk, GLib, Gtk, Pango

from .session import Target, Unconfirmed
from .sftp import SFTP


class Upload:
    def __init__(self, pane, files):
        self.pane = pane
        self.pending = []
        self.results = []
        self.target = None
        self.cwd = None
        self.stop = Event()
        self.busy = self.closed = False
        self.generation = 0
        for item in files:
            if not item.get_path() or not Path(item.get_path()).is_file():
                pane.alert("Choose regular local files to upload")
                return
            self.pending.append(Path(item.get_path()))
        self.window = Gtk.Window(title="Upload Files", transient_for=pane.root(), modal=True,
                                 default_width=515, resizable=True, destroy_with_parent=True)
        self.window.connect("close-request", self.close)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin_start=20,
                      margin_end=20, margin_top=18, margin_bottom=18)
        self.window.set_child(box)
        self.heading = Gtk.Label(label="Checking SSH destination…", xalign=0)
        self.heading.add_css_class("title-3")
        box.append(self.heading)
        self.names = Gtk.Label(xalign=0, wrap=True, max_width_chars=52, selectable=True)
        self.list_files()
        box.append(Gtk.ScrolledWindow(child=self.names, propagate_natural_height=True, max_content_height=100))
        self.entry = Gtk.Entry(placeholder_text="Remote folder, for example ~/results", hexpand=True)
        self.entry.connect("changed", self.changed)
        keys = Gtk.EventControllerKey()
        keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.key)
        self.entry.add_controller(keys)
        self.complete = Gtk.Button(label="Complete Path")
        self.complete.connect("clicked", self.suggest)
        row = Gtk.Box(spacing=8)
        row.append(self.entry)
        row.append(self.complete)
        box.append(row)
        self.matches = Gtk.ListBox()
        self.matches.connect("row-activated", self.accept)
        self.suggestions = Gtk.ScrolledWindow(child=self.matches, visible=False, max_content_height=170,
                                             propagate_natural_height=True)
        box.append(self.suggestions)
        self.status = Gtk.Label(xalign=0, wrap=True, max_width_chars=54, selectable=True)
        self.status.add_css_class("dim-label")
        box.append(self.status)
        self.progress = Gtk.ProgressBar(show_text=True, visible=False)
        box.append(self.progress)
        self.finished = Gtk.Label(xalign=0, wrap=True, selectable=True, max_width_chars=52)
        box.append(Gtk.ScrolledWindow(child=self.finished, propagate_natural_height=True, max_content_height=130))
        buttons = Gtk.Box(spacing=8, halign=Gtk.Align.END)
        self.copy = Gtk.Button(label="Copy Paths", visible=False)
        self.copy.connect("clicked", lambda *_: pane.clipboard.set("\n".join(self.results)))
        self.cancel = Gtk.Button(label="Cancel")
        self.cancel.connect("clicked", lambda *_: self.window.close())
        self.send = Gtk.Button(label="Upload")
        self.send.add_css_class("suggested-action")
        self.send.connect("clicked", self.start)
        for widget in (self.copy, self.cancel, self.send):
            buttons.append(widget)
        box.append(buttons)
        self.window.present()
        self.entry.grab_focus()
        self.lock(False)
        self.pane.run(self.resolve, self.ready, self.failure)

    def list_files(self):
        self.names.set_label("\n".join(f.name for f in self.pending))

    def lock(self, busy):
        self.busy = busy
        self.send.set_sensitive(not busy and bool(self.target and self.pending and self.entry.get_text()))
        self.complete.set_sensitive(not busy and bool(self.target))
        self.entry.set_sensitive(not busy)
        self.cancel.set_label("Stop" if busy else "Cancel" if self.pending else "Done")

    def resolve(self):
        target = self.pane.session.resolve()
        if not isinstance(target, Target):
            raise Unconfirmed()
        with SFTP(self.pane.session, target, self.stop) as channel:
            channel.foreground()
            return target, channel.cwd()

    def ready(self, info):
        if self.closed:
            return
        self.target, self.cwd = info
        self.heading.set_label(f"Upload to {self.target.name}")
        self.last = self.pane.destinations.get(self.target.session)
        if not self.entry.get_text():
            self.set_text(self.cwd or self.last or "")
        self.changed()

    def set_text(self, value):
        self.entry.set_text(value)
        self.entry.set_position(-1)

    def changed(self, *_):
        self.generation += 1
        self.suggestions.set_visible(False)
        text = self.entry.get_text()
        if not text:
            self.status.set_label("Current folder unavailable. Enter an absolute path or ~/folder.")
        elif text == self.cwd:
            self.status.set_label("Current shell directory")
        elif text == getattr(self, "last", None):
            self.status.set_label("Last successful upload folder")
        else:
            self.status.set_label("Custom destination")
        self.lock(self.busy)

    def key(self, controller, key, code, state):
        if key == Gdk.KEY_Tab and self.target:
            self.suggest()
        elif self.suggestions.get_visible():
            row = self.matches.get_selected_row()
            if key == Gdk.KEY_Escape:
                self.suggestions.set_visible(False)
            elif key == Gdk.KEY_Return and row:
                self.accept(self.matches, row)
            elif key in (Gdk.KEY_Down, Gdk.KEY_Up):
                index = row.get_index() if row else -1
                other = self.matches.get_row_at_index(max(0, index + (1 if key == Gdk.KEY_Down else -1)))
                if other:
                    self.matches.select_row(other)
                    self.suggestions.get_vadjustment().clamp_page(other.get_allocation().y,
                        other.get_allocation().y + other.get_height())
            else:
                return False
        elif key == Gdk.KEY_Escape:
            self.window.close()
        else:
            return False
        return True

    def accept(self, box, row):
        self.set_text(row.get_child().get_label())

    def suggest(self, *_):
        text = self.entry.get_text()
        generation = self.generation
        self.complete.set_sensitive(False)

        def fetch():
            with SFTP(self.pane.session, self.target, self.stop) as channel:
                channel.foreground()
                return channel.complete(text, self.cwd)

        def show(paths):
            if self.closed or generation != self.generation:
                return
            self.complete.set_sensitive(True)
            self.matches.remove_all()
            if len(paths) == 1:
                self.set_text(paths[0])
            elif paths:
                for path in paths[:200]:
                    self.matches.append(Gtk.Label(label=path, xalign=0, ellipsize=Pango.EllipsizeMode.START))
                self.suggestions.set_visible(True)
                self.status.set_label(f"Showing {min(200, len(paths))} of {len(paths)} folders")
            else:
                self.status.set_label("No matching folders")
            self.entry.grab_focus_without_selecting()
        self.pane.run(fetch, show, self.failure)

    def start(self, *_):
        self.stop.clear()
        self.lock(True)
        self.progress.set_visible(True)
        self.suggestions.set_visible(False)
        self.generation += 1
        text = self.entry.get_text()
        batch = self.pending.copy()

        def worker():
            with SFTP(self.pane.session, self.target, self.stop) as channel:
                folder = channel.directory(channel.named(channel.absolute(text, self.cwd)))
                for index, path in enumerate(batch):
                    updated = 0

                    def progress(offset, size):
                        nonlocal updated
                        now = time.monotonic()
                        if now - updated >= 0.08 or offset == size:
                            updated = now
                            GLib.idle_add(self.progress.set_fraction, (index + offset / max(1, size)) / len(batch))
                    GLib.idle_add(self.progress.set_text, f"{index + 1} of {len(batch)}    {path.name}")
                    result = channel.upload(path, folder, progress)
                    GLib.idle_add(self.success, folder, result)
        self.pane.run(worker, self.done, self.failure)

    def success(self, folder, path):
        self.pane.destinations[self.target.session] = folder
        self.pending.pop(0)
        self.results.append(path)
        self.finished.set_label("\n".join(self.results))
        self.copy.set_visible(True)
        self.list_files()

    def done(self, _):
        self.progress.set_fraction(1)
        self.progress.set_text("Upload complete")
        self.status.set_label(f"Uploaded {len(self.results)} to {self.target.name}")
        self.send.set_visible(False)
        self.lock(False)

    def failure(self, error):
        if self.closed:
            return
        if not self.target:
            self.heading.set_label("Upload unavailable")
        if self.busy:
            self.send.set_label("Retry Remaining")
            self.progress.set_visible(False)
        self.status.set_label(str(error))
        self.lock(False)

    def close(self, *_):
        self.stop.set()
        if self.busy:
            self.status.set_label("Stopping transfer…")
            return True
        self.closed = True
        return False
