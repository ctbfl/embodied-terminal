"""Update the running Flatpak only through its configured signed origin."""

import configparser
import re
import subprocess
from pathlib import Path
from threading import Event

from .session import HOST


class Flatpak:
    def __init__(self, metadata):
        app, instance = metadata["Application"], metadata["Instance"]
        name = app["name"]
        if name not in ("dev.embodied.terminal", "dev.embodied.terminal-debug"):
            raise ValueError("This build has no configured update channel.")
        self.ref = f"app/{name}/{instance['arch']}/{instance['branch']}"
        self.running = instance["app-commit"]
        self.scope = "--system" if instance["app-path"].startswith("/var/lib/flatpak/") else "--user"
        self.cancel = Event()
        self.latest = None

    def command(self, operation, *args):
        cmd = [*HOST, "/usr/bin/flatpak", operation, self.scope, *args]
        with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
            try:
                while True:
                    if self.cancel.is_set():
                        raise InterruptedError("Update cancelled")
                    try:
                        stdout, stderr = child.communicate(timeout=0.25)
                        break
                    except subprocess.TimeoutExpired:
                        continue
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()
        if child.returncode:
            raise OSError(stderr.strip() or f"Flatpak {operation} failed ({child.returncode})")
        return stdout.strip()

    def origin(self):
        origin = self.command("info", "--show-origin", self.ref)
        remotes = self.command("remotes", "--show-disabled", "--columns=name,options")
        for line in remotes.splitlines():
            name, _, options = line.partition("\t")
            if name == origin and not {"disabled", "no-gpg-verify"}.intersection(options.split(",")):
                return origin
        raise ValueError("No enabled, signed update source is configured for this installation.")

    def check(self):
        origin = self.origin()
        latest = self.command("remote-info", "--show-commit", origin, self.ref)
        if not re.fullmatch("[0-9a-f]{64}", latest):
            raise ValueError("Invalid Flatpak revision")
        self.latest = latest
        installed = self.command("info", "--show-commit", self.ref)
        if latest != installed:
            return "available"
        return "current" if installed == self.running else "installed"

    def update(self, download_only):
        selected = self.latest
        if self.check() != "available" or self.latest != selected:
            raise ValueError("The release changed. Check for updates again.")
        args = ["--noninteractive", "--no-related", "--commit=" + selected]
        if download_only:
            args.append("--no-deploy")
        self.command("update", *args, self.ref)
        if download_only:
            return "downloaded"
        if self.command("info", "--show-commit", self.ref) != selected:
            raise ValueError("Flatpak did not deploy the selected revision")
        return "installed"


class Updates:
    def __init__(self, run):
        from gi.repository import GLib, Gtk
        self.run = run
        self.channel = None
        self.busy = False
        self.window = Gtk.Window(title="Embodied Terminal Updates", default_width=430,
                                 resizable=False, hide_on_close=True)
        self.window.connect("close-request", self.close)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16, margin_start=24,
                      margin_end=24, margin_top=24, margin_bottom=24)
        self.window.set_child(box)
        self.heading = Gtk.Label(label="Embodied Terminal", xalign=0)
        self.heading.add_css_class("title-2")
        box.append(self.heading)
        self.detail = Gtk.Label(wrap=True, max_width_chars=48, selectable=True, xalign=0)
        box.append(self.detail)
        self.preference = Path(GLib.get_user_config_dir()) / "embodied-terminal" / "download-only"
        self.download = Gtk.CheckButton(label="Download first and ask before installing",
                                        active=self.preference.exists())
        self.download.connect("toggled", self.configure)
        box.append(self.download)
        row = Gtk.Box(halign=Gtk.Align.END, spacing=10)
        box.append(row)
        self.cancel = Gtk.Button(label="Close")
        self.cancel.connect("clicked", lambda *_: self.window.close())
        self.action = Gtk.Button(label="Check Again")
        self.action.add_css_class("suggested-action")
        self.action.connect("clicked", self.clicked)
        row.append(self.cancel)
        row.append(self.action)

    def configure(self, button):
        self.preference.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        if button.get_active():
            self.preference.touch(mode=0o600)
        else:
            self.preference.unlink(missing_ok=True)
        if self.state == "available":
            self.show("available")

    def close(self, *_):
        if self.busy:
            self.channel.cancel.set()
            return True
        return False

    def present(self):
        self.window.present()
        if self.busy:
            return
        self.state = "check"
        if not Path("/.flatpak-info").exists():
            self.heading.set_label("Updates are managed by your package manager")
            self.detail.set_label("For a local .deb installation, install a newer package with APT.")
            self.action.set_visible(False)
            self.download.set_visible(False)
            return
        metadata = configparser.ConfigParser(interpolation=None, strict=False)
        metadata.read("/.flatpak-info")
        try:
            if "Instance" not in metadata or "app-commit" not in metadata["Instance"]:
                raise ValueError("This build has no configured update channel.")
            self.channel = Flatpak(metadata)
        except ValueError as error:
            self.failure(error)
            return
        self.start(self.channel.check, "Checking for updates…")

    def start(self, work, message):
        self.busy = True
        self.heading.set_label(message)
        self.detail.set_label(self.channel.ref)
        self.action.set_visible(False)
        self.download.set_sensitive(False)
        self.cancel.set_label("Cancel")
        self.run(work, self.show, self.failure)

    def failure(self, error):
        self.show("check", str(error))

    def show(self, state, error=""):
        self.busy = False
        self.state = state
        self.download.set_sensitive(True)
        self.action.set_visible(True)
        self.cancel.set_label("Close")
        title, label = {
            "check": ("Unable to check or update", "Try Again"),
            "current": ("Embodied Terminal is up to date", "Check Again"),
            "available": ("An update is available", "Download" if self.download.get_active() else "Install"),
            "downloaded": ("Download complete", "Install"),
            "installed": ("Update installed", "Open Updated Version"),
        }[state]
        self.heading.set_label(title)
        self.action.set_label(label)
        if state == "installed":
            self.detail.set_label("Open the updated app in a new window. Quit this version when your work is saved.")
        else:
            self.detail.set_label(error or f"{self.channel.ref}\nRevision {self.channel.latest[:12]}")

    def clicked(self, *_):
        if self.state == "installed":
            subprocess.Popen([*HOST, "/usr/bin/flatpak", "run", self.channel.scope, self.channel.ref,
                              "--gtk-single-instance=false"])
            self.window.close()
        elif self.state in ("available", "downloaded"):
            download = self.state == "available" and self.download.get_active()
            self.start(lambda: self.channel.update(download), "Downloading…" if download else "Installing…")
        else:
            self.present()
