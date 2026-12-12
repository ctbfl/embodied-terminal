"""Load, display and release one pane's file preview."""

import os
import shutil
import stat
import subprocess
import tempfile
from contextlib import ExitStack
from pathlib import Path
from threading import Event

import gi

from gi.repository import Gdk, GLib, Gtk, Pango

from .media import GdkPixbuf, Image, Playback, button
from .rules import LANGUAGE, LIMIT
from .session import HOST, Target
from .sftp import open_remote


def pdf_page(path, page):
    with path.open("rb") as source:
        output = subprocess.run([*HOST, "/usr/bin/pdftocairo", "-png", "-singlefile",
                                 "-scale-to", "1650", "-f", str(page), "-", "-"],
                                stdin=source, stdout=subprocess.PIPE, check=True, timeout=20)
    return Gdk.Texture.new_from_bytes(GLib.Bytes.new(output.stdout))


class Preview:
    def __init__(self, pane, kind, text, local, anchor):
        self.pane = pane
        self.kind = kind
        self.text = text
        self.name = "Formula" if kind == "formula" else Path(text).name
        self.local = local
        self.anchor = anchor or pane.pointer
        self.cancel = Event()
        self.stack = ExitStack()
        self.window = self.media = self.remote = self.target = self.path = self.box = None
        self.source = self.language = None
        self.origin = "Local"
        self.cwd = pane.surface().props.pwd
        self.overlay = pane.render().get_ancestor(Gtk.Overlay)
        self.page = 1

    def load(self):
        if self.kind == "formula":
            from .document import render
            return render("formula", self.text, self.name)
        limit = LIMIT[self.kind]
        relative = not self.text.startswith(("/", "~/"))
        job = None if self.local else self.pane.session.resolve(relative and not self.cwd)
        if isinstance(job, Target):
            self.target = job
            self.origin = job.name
            remote = self.stack.enter_context(open_remote(self.pane.session, job, self.text, self.cancel))
            if limit and remote.size > limit:
                raise ValueError("File exceeds the preview size limit")
            if self.kind == "video":
                self.remote = remote
            else:
                directory = self.stack.enter_context(tempfile.TemporaryDirectory(prefix="embodied-"))
                self.path = Path(directory) / self.name
                with self.path.open("xb") as output:
                    remote.copy(output)
            self.pane.session.check(job)
        else:
            path = Path(self.text).expanduser()
            if relative:
                base = self.cwd or job
                if not base or not base.startswith("/"):
                    raise ValueError("Current directory unknown")
                path = Path(base) / path
            self.path = path.resolve(strict=True)
            info = self.path.stat()
            if not stat.S_ISREG(info.st_mode):
                raise ValueError("Choose a regular file")
        if self.cancel.is_set():
            raise InterruptedError()
        if self.kind in ("text", "code", "markdown"):
            with self.path.open("rb") as source:
                raw = source.read(limit + 1)
            if len(raw) > limit or b"\0" in raw:
                raise ValueError("The file is too large or contains binary data")
            if self.kind == "markdown":
                from .document import render
                return render("markdown", raw.decode(), self.name)
            if self.kind == "code" and len(raw) <= 32768:
                self.language = LANGUAGE.get(Path(self.name).suffix[1:].lower())
            return raw.decode()
        if self.kind == "image":
            return GdkPixbuf.PixbufAnimation.new_from_file(str(self.path))
        if self.kind == "pdf":
            return pdf_page(self.path, self.page)

    def build(self):
        self.box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=5, overflow=Gtk.Overflow.HIDDEN)
        self.box.add_css_class("card")
        self.box.add_css_class("embodied-preview")
        self.header = Gtk.Box(spacing=4, margin_start=12, margin_end=4, margin_top=4)
        title = Gtk.Label(label=self.name, xalign=0, hexpand=True, ellipsize=Pango.EllipsizeMode.MIDDLE,
                          tooltip_text=self.text, max_width_chars=36)
        title.add_css_class("heading")
        self.header.append(title)
        self.subtitle = Gtk.Label(label=self.origin, max_width_chars=14, ellipsize=Pango.EllipsizeMode.END)
        self.subtitle.add_css_class("dim-label")
        self.header.append(self.subtitle)
        self.save_button = button("document-save-as-symbolic", "Save a Copy", self.choose_save)
        self.save_button.set_visible(False)
        self.header.append(self.save_button)
        self.expand = button("view-fullscreen-symbolic", "Expand preview", self.toggle)
        self.header.append(self.expand)
        self.header.append(button("window-close-symbolic", "Close preview", lambda: GLib.idle_add(self.close)))
        self.box.append(self.header)
        self.content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, vexpand=True, hexpand=True,
                               overflow=Gtk.Overflow.HIDDEN)
        self.box.append(self.content)
        self.controls = Gtk.Box(spacing=4, halign=Gtk.Align.CENTER, visible=False, margin_bottom=4)
        self.box.append(self.controls)
        click = Gtk.GestureClick()
        click.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        click.connect("released", lambda *_: self.toggle() if not self.window else None)
        self.content.add_controller(click)
        self.replace(Gtk.Spinner(spinning=True, halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER))
        self.compact()

    def compact(self):
        width, height = self.overlay.get_width(), self.overlay.get_height()
        w, h = min(430, width), min(295, height)
        x, y = self.anchor or (width - w - 20, 10)
        self.box.set_halign(Gtk.Align.START)
        self.box.set_valign(Gtk.Align.START)
        self.box.set_size_request(w, h)
        self.box.set_margin_start(max(0, min(int(x) + 10, width - w)))
        self.box.set_margin_top(max(0, min(int(y) + 12, height - h)))
        self.overlay.add_overlay(self.box)

    def replace(self, child):
        if previous := self.content.get_first_child():
            self.content.remove(previous)
        child.set_vexpand(True)
        child.set_hexpand(True)
        self.content.append(child)

    def text_view(self, text):
        gi.require_version("GtkSource", "5")
        gi.require_version("Adw", "1")
        from gi.repository import Adw, GtkSource

        buffer = GtkSource.Buffer(enable_undo=False)
        if self.language:
            aliases = {"bash": "sh", "csharp": "c-sharp", "javascript": "js", "objectivec": "objc",
                       "protobuf": "proto", "python": "python3"}
            language = GtkSource.LanguageManager.get_default().get_language(aliases.get(self.language, self.language))
            if not language:
                # The GNOME runtime lacks some grammars, including GraphQL.
                from .document import render
                return self.web_view(render("code", text, self.name))
            buffer.set_language(language)
        dark = Adw.StyleManager.get_default().get_dark()
        buffer.set_style_scheme(GtkSource.StyleSchemeManager.get_default().get_scheme(
            "Adwaita-dark" if dark else "Adwaita"))
        buffer.set_text(text)
        self.source = GtkSource.View(buffer=buffer, editable=False, monospace=True, cursor_visible=False,
                                     wrap_mode=Gtk.WrapMode.WORD_CHAR, left_margin=12, right_margin=12,
                                     top_margin=12, bottom_margin=12)
        return Gtk.ScrolledWindow(child=self.source)

    def web_view(self, html):
        gi.require_version("WebKit", "6.0")
        from gi.repository import WebKit
        settings = WebKit.Settings(enable_media=False, auto_load_images=False,
                                   enable_developer_extras=False, javascript_can_open_windows_automatically=False)
        view = WebKit.WebView(settings=settings, network_session=WebKit.NetworkSession.new_ephemeral())
        view.connect("decide-policy", self.policy)
        view.load_html(html, Path(__file__).parent.as_uri() + "/")
        return view

    def show(self, result):
        if not self.box:
            self.build()
        self.subtitle.set_label(self.origin)
        if self.kind in ("text", "code"):
            self.replace(self.text_view(result))
        elif self.kind in ("formula", "markdown"):
            self.replace(self.web_view(result))
        elif self.kind == "pdf":
            self.picture = Gtk.Picture(paintable=result, can_shrink=True)
            self.replace(self.picture)
            self.previous = button("go-previous-symbolic", "Previous page", lambda: self.turn(-1))
            self.previous.set_sensitive(False)
            self.controls.append(self.previous)
            self.number = Gtk.Label(label="Page 1")
            self.controls.append(self.number)
            self.controls.append(button("go-next-symbolic", "Next page", lambda: self.turn(1)))
        else:
            if self.kind == "image":
                self.media = Image(self, result)
            else:
                self.media = Playback(self, self.path, self.remote, self.kind == "audio")
            self.replace(self.media.view)
        self.buttons()

    def turn(self, amount):
        page = self.page + amount

        def update(texture):
            if self.cancel.is_set():
                return
            self.page = page
            self.picture.set_paintable(texture)
            self.number.set_label(f"Page {page}")
            self.previous.set_sensitive(page > 1)
        self.pane.run(lambda: pdf_page(self.path, page), update, self.pane.alert)

    def policy(self, view, decision, kind):
        from gi.repository import WebKit
        if kind == WebKit.PolicyDecisionType.RESPONSE:
            return False
        action = decision.get_navigation_action()
        uri = action.get_request().get_uri()
        if action.is_user_gesture() and uri.startswith(("https://", "http://")) and self.window:
            Gtk.UriLauncher(uri=uri).launch(self.window, None)
        elif not action.is_user_gesture() and uri in ("about:blank", Path(__file__).parent.as_uri() + "/"):
            return False
        decision.ignore()
        return True

    def error(self, error):
        if self.cancel.is_set():
            return
        if not self.box:
            self.build()
        self.replace(Gtk.Label(label=str(error), wrap=True, max_width_chars=40, margin_start=12, margin_end=12))

    def buttons(self):
        if self.source:
            self.source.set_show_line_numbers(self.window is not None)
        self.controls.set_visible(self.kind in ("audio", "video") or
                                  (self.window is not None and self.kind in ("image", "pdf")))
        self.save_button.set_visible(self.window is not None and bool(self.path or self.remote))
        self.expand.set_icon_name("view-restore-symbolic" if self.window else "view-fullscreen-symbolic")
        label = "Shrink preview" if self.window else "Expand preview"
        self.expand.set_tooltip_text(label)
        self.expand.update_property([Gtk.AccessibleProperty.LABEL], [label])

    def toggle(self):
        # Finish the pointer event before reparenting the widget that received it.
        GLib.idle_add(self.move)

    def move(self):
        if self.cancel.is_set():
            return
        if self.window:
            self.window.set_child(None)
            self.window.destroy()
            self.window = None
            self.compact()
        else:
            self.overlay.remove_overlay(self.box)
            self.box.set_halign(Gtk.Align.FILL)
            self.box.set_valign(Gtk.Align.FILL)
            self.box.set_margin_top(0)
            self.box.set_margin_start(0)
            self.window = Gtk.Window(title=self.name, child=self.box, transient_for=self.pane.root(),
                                     default_width=940, default_height=700, destroy_with_parent=True)
            self.window.connect("close-request", lambda *_: self.close() or True)
            keys = Gtk.EventControllerKey()
            keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
            keys.connect("key-pressed", self.key)
            self.window.add_controller(keys)
            self.window.present()
        self.buttons()

    def key(self, controller, key, code, mods):
        if key == Gdk.KEY_Escape:
            self.close()
        elif isinstance(self.media, Image) and mods & Gdk.ModifierType.CONTROL_MASK:
            if key in (Gdk.KEY_plus, Gdk.KEY_equal):
                self.media.scale(1.25)
            elif key == Gdk.KEY_minus:
                self.media.scale(0.8)
            elif key == Gdk.KEY_0:
                self.media.fit()
            elif key == Gdk.KEY_1:
                self.media.resize(1)
            else:
                return False
        elif key == Gdk.KEY_space and isinstance(self.media, Playback):
            self.media.toggle()
        else:
            return False
        return True

    def choose_save(self):
        def chosen(dialog, result):
            try:
                destination = dialog.save_finish(result)
            except GLib.Error as error:
                if not error.matches(Gtk.DialogError.quark(), Gtk.DialogError.DISMISSED):
                    self.pane.alert(error)
                return
            if destination.get_path():
                self.pane.run(lambda: self.save(Path(destination.get_path())), lambda _: None, self.pane.alert)
            else:
                self.pane.alert("Choose a local destination")
        Gtk.FileDialog(title="Save a Copy", initial_name=self.name).save(self.window, None, chosen)

    def save(self, destination):
        # The document portal allows staging a sibling file, but may
        # reject a new subdirectory next to the chosen destination.
        with tempfile.NamedTemporaryFile(dir=destination.parent, delete_on_close=False) as output:
            if self.remote:
                # The name may have been replaced since playback started.
                self.pane.session.check(self.target)
                self.remote.copy(output)
            else:
                with self.path.open("rb") as source:
                    shutil.copyfileobj(source, output)
            output.close()
            if not self.cancel.is_set():
                os.replace(output.name, destination)

    def release(self):
        if self.remote:
            # Wait for the current SFTP read before closing the handle.
            # Further reads see the cancellation flag under the same lock.
            with self.remote.lock:
                self.stack.close()
        else:
            self.stack.close()

    def close(self):
        if self.cancel.is_set():
            return
        self.cancel.set()
        if self.window:
            self.window.destroy()
        elif self.box:
            self.overlay.remove_overlay(self.box)
        if self.media:
            self.media.stop()
        if self.box and self.kind in ("text", "code", "formula", "markdown"):
            self.content.remove(self.content.get_first_child())
            self.source = None
        self.pane.dismiss(self)
