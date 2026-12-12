"""Drive a packaged GTK app on a private Xvfb display. See docs/ubuntu-parity.md."""

import base64
import os
import shlex
import shutil
import socket
import subprocess
import sys
import time
import threading
from contextlib import ExitStack, contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import gi

gi.require_version("Atspi", "2.0")
gi.require_version("Gdk", "4.0")
gi.require_version("Gtk", "4.0")
from gi.repository import Atspi, Gdk, Gio, GLib, Gtk

from ssh import servers

ROOT = Path(__file__).resolve().parents[2]
TITLE = "Embodied Terminal desktop test"
PREVIEW = "Embodied Terminal Preview"
LOCAL = socket.gethostname()


def drag_source(path):
    window = Gtk.Window(title="File drop fixture", default_width=240, default_height=130)
    label = Gtk.Label(label="Drag test image")
    window.set_child(label)
    source = Gtk.DragSource(actions=Gdk.DragAction.COPY)
    files = Gdk.FileList.new_from_list([Gio.File.new_for_path(str(path))])
    uri = GLib.Bytes.new((path.as_uri() + "\r\n").encode())
    source.set_content(Gdk.ContentProvider.new_union([
        Gdk.ContentProvider.new_for_bytes("text/uri-list", uri),
        Gdk.ContentProvider.new_for_value(files),
    ]))
    label.add_controller(source)
    window.present()
    GLib.MainLoop().run()


def wait(probe, description):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        result = probe()
        if result:
            return result
        time.sleep(0.1)
    raise AssertionError(f"Timed out waiting for {description}")


def nodes(node):
    yield node
    for index in range(node.get_child_count()):
        if child := node.get_child_at_index(index):
            yield from nodes(child)


def bounds(node):
    return node.get_extents(Atspi.CoordType.WINDOW)


def xdo(*args):
    # Some XKB maps make xdotool synthesize Alt with a named F key.
    # Use the Xvfb keycode for F1..F10 to send exactly Ctrl+Fn.
    if len(args) == 2 and args[0] == "key" and args[1].startswith("ctrl+F"):
        args = ("key", "ctrl+" + str(66 + int(args[1][6:])))
    return subprocess.check_output(["xdotool", *map(str, args)], text=True).strip()


def window_id(title):
    return xdo("search", "--onlyvisible", "--name", "^" + title + "$").splitlines()[-1]


def clipboard():
    pending = []
    clipboard = Gdk.Display.get_default().get_clipboard()
    clipboard.read_text_async(None, lambda cb, result: pending.append(result))
    context = GLib.MainContext.default()

    def tick():
        while context.pending():
            context.iteration(False)
        return pending

    result = wait(tick, "clipboard")[0]
    try:
        return clipboard.read_text_finish(result) or ""
    except GLib.Error as error:
        # The first read can precede the X11 selection ownership change.
        if error.matches(Gio.io_error_quark(), Gio.IOErrorEnum.NOT_FOUND):
            return ""
        raise


def check_idle():
    # The private test bus carries Flatpak's host launches. Profile message
    # headers only. Allow two full ticks of the old per-pane timer.
    result = subprocess.run([
        "timeout", "2.5", "stdbuf", "-oL", "dbus-monitor", "--session", "--profile",
        "type='method_call',interface='org.freedesktop.Flatpak.Development',member='HostCommand'",
    ], stdout=subprocess.PIPE, text=True)
    assert result.returncode == 124 and "NameAcquired" in result.stdout, result
    assert "HostCommand" not in result.stdout, result.stdout


@contextmanager
def picture_server():
    requests = []
    picture = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")

    class Fixture(BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append(self.path)
            self.send_response(200)
            self.send_header("Content-Type", "image/png")
            self.send_header("Content-Length", str(len(picture)))
            self.end_headers()
            self.wfile.write(picture)

    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", requests
        finally:
            server.shutdown()
            thread.join()


def exercise(out, fixture):
    desktop = Atspi.get_desktop(0)
    app = wait(lambda: next((a for i in range(desktop.get_child_count())
                             if (a := desktop.get_child_at_index(i))
                             and a.get_name().lower().startswith(("ghostty", "embodied"))
                             and any(n.get_name() == TITLE for n in nodes(a))), None), "GTK startup")
    window = window_id(TITLE)
    xdo("windowfocus", "--sync", window)

    def find(name):
        return next((n for n in nodes(app) if n.get_name() == name), None)

    def shown(name):
        return wait(lambda: find(name), name)

    def button(name, target=window):
        rect = bounds(shown(name))
        if target == window and name in ("Expand preview", "Close preview", "Play or pause"):
            target = window_id(PREVIEW)
        xdo("mousemove", "--window", target, rect.x + rect.width // 2, rect.y + rect.height // 2, "click", 1)

    def geometry(target):
        lines = xdo("getwindowgeometry", "--shell", target).splitlines()
        return {key: int(value) for key, value in (line.split("=") for line in lines)}

    def panes():
        return sorted((n for n in nodes(app) if n.get_name() == "Pane title"), key=lambda n: bounds(n).x)

    def count(n):
        wait(lambda: len(panes()) == n, f"{n} panes")

    def click(index, title=False):
        rect = bounds(panes()[index])
        xdo("mousemove", "--window", window, rect.x + 60, rect.y + (16 if title else 180), "click", 1)

    def capture(name):
        subprocess.run(["import", "-window", "root", str(out / name)], check=True)

    def focus_article(reader):
        # The centered Markdown column has empty gutters on wide displays.
        xdo("windowfocus", "--sync", reader)
        xdo("mousemove", "--window", reader, geometry(reader)["WIDTH"] // 2, 95, "click", 1)

    def shell(text):
        # Keep synthetic keystrokes independent of the command's quoting,
        # modifiers and base64 data. Both test shells share this directory.
        script = out / "command"
        script.write_text(text + "\n")
        xdo("type", "--clearmodifiers", "--", ". " + shlex.quote(str(script)))
        xdo("key", "Return")

    def copy(text):
        encoded = base64.b64encode(text.encode()).decode()
        shell(f"printf '\033]52;c;%s\007' {encoded}")
        wait(lambda: clipboard().strip() == text, "OSC 52 clipboard")

    def marker(command):
        path = out / "shell-result"
        path.unlink(missing_ok=True)
        shell(f"{command} > {shlex.quote(str(path))}")
        return wait(lambda: path.exists() and path.read_text().strip(), command)

    def drag(index):
        rect = bounds(panes()[index])
        xdo("mousemove", 1460, 190, "mousedown", 1, "sleep", 0.2, "mousemove", 1485, 210,
            "sleep", 0.35, "mousemove", "--window", window, rect.x + 220, rect.y + 170,
            "sleep", 0.35, "mousemove", "--window", window, rect.x + 190, rect.y + 170,
            "sleep", 0.55, "mouseup", 1)
        time.sleep(0.4)

    count(1)
    shown(LOCAL)
    xdo("windowmove", window_id("File drop fixture"), 1345, 130)
    time.sleep(0.6)
    assert marker("echo $TERM") == "xterm-256color"
    assert marker("type -t ssh") == "function", "Host shell integration missing"
    check_idle()
    hints = subprocess.check_output(["xprop", "-id", window, "WM_NORMAL_HINTS"], text=True)
    assert "resize increment" in hints, hints
    xdo("key", "ctrl+F2")
    count(2)
    quick = next(n for n in xdo("search", "--onlyvisible", "--name", "^" + TITLE + "$").splitlines()
                 if n != window)
    wait(lambda: "Geometry: 960x350" in xdo("getwindowgeometry", quick), "quick terminal size")
    assert "370,700" in xdo("getwindowgeometry", quick)
    xdo("windowfocus", "--sync", quick)
    quick_pid = marker("echo $$")
    xdo("key", "ctrl+F2")
    wait(lambda: quick not in xdo("search", "--onlyvisible", "--name", "^" + TITLE + "$").splitlines(),
         "hidden quick terminal")
    xdo("windowfocus", "--sync", window)
    xdo("key", "ctrl+F2")
    xdo("windowfocus", "--sync", quick)
    assert marker("echo $$") == quick_pid
    xdo("key", "ctrl+F9")
    count(1)
    xdo("windowfocus", "--sync", window)
    print("Verified X11 size hints and quick terminal placement and shell retention")

    shell(r"printf '\033[2J\033[H%s\n' " + shlex.quote(str(fixture)))
    time.sleep(0.4)
    xdo("mousemove", "--window", window, 65, bounds(panes()[0]).y + 42, "click", "--repeat", 3,
        "--delay", 75, 1)
    terminal = geometry(window)
    anchor_x = terminal["X"] + terminal["WIDTH"] - 100
    anchor_y = terminal["Y"] + 140
    xdo("mousemove", anchor_x, anchor_y)
    xdo("key", "ctrl+shift+c")
    wait(lambda: clipboard().strip() == str(fixture), "selected terminal path")
    title = shown(fixture.name)
    panel = window_id(PREVIEW)
    first = geometry(panel)
    assert xdo("getwindowfocus") == window, "Preview took keyboard focus"
    assert first["X"] + first["WIDTH"] > terminal["X"] + terminal["WIDTH"], first
    wait(lambda: bounds(title).width > 0, "preview title layout")
    handle = bounds(title)
    xdo("mousemove", "--window", panel, handle.x + handle.width // 2, handle.y + handle.height // 2,
        "sleep", 0.1, "mousedown", 1, "sleep", 0.1, "mousemove_relative", "--", -220, 100,
        "sleep", 0.2, "mouseup", 1)
    wait(lambda: geometry(panel)["X"] != first["X"], "preview drag")
    moved = geometry(panel)
    assert abs(first["X"] - moved["X"] - 220) <= 2, (first, moved)
    assert abs(moved["Y"] - first["Y"] - 100) <= 2, (first, moved)
    assert xdo("getwindowfocus") == window, "Dragging preview took keyboard focus"
    print("Verified free floating preview outside the terminal, dragging and keyboard focus")
    button("Expand preview")
    shown("Shrink preview")
    zoom = window_id(fixture.name)
    large = geometry(zoom)
    assert (large["WIDTH"], large["HEIGHT"]) == (1080, 760), large
    assert large["X"] == max(10, anchor_x - 16 - large["WIDTH"]), large
    assert large["Y"] == anchor_y + 16, large
    xdo("windowfocus", "--sync", zoom)
    # A stale motion offset can throw the window across the screen and
    # return it to the right place before button release. Check the path.
    label = next(n for n in nodes(app) if n.get_role() == Atspi.Role.LABEL
                 and n.get_name() == fixture.name)
    title = bounds(label)
    grab_x, grab_y = title.x + 30, title.y + title.height // 2
    xdo("mousemove", "--window", zoom, grab_x, grab_y, "sleep", 0.1, "mousedown", 1)
    try:
        for start, end in [(0, 240), (240, 0)]:
            step = 6 if start < end else -6
            for pos in range(start, end, step):
                xdo("mousemove", large["X"] + grab_x + pos + step, large["Y"] + grab_y)
                current = geometry(zoom)
                assert large["X"] - 2 <= current["X"] <= large["X"] + 242, current
                assert abs(current["Y"] - large["Y"]) <= 2, current
            wait(lambda: abs(geometry(zoom)["X"] - large["X"] - end) <= 2, "expanded preview drag")
    finally:
        xdo("mouseup", 1)
    print("Verified expanded preview stays on the drag path through a reversal")
    button("Actual pixels", zoom)
    shown("100%")
    xdo("key", "ctrl+equal")
    shown("125%")
    shown("Save a Copy")
    capture("zoom.png")
    button("Shrink preview", zoom)
    shown("Expand preview")
    restored = geometry(window_id(PREVIEW))
    assert (moved["X"], moved["Y"]) == (restored["X"], restored["Y"]), restored
    button("Close preview")
    xdo("windowfocus", "--sync", window)
    click(0)
    screen_width, screen_height = map(int, xdo("getdisplaygeometry").split())
    x, y = screen_width - 15, screen_height - 15
    xdo("mousemove", x, y)
    copy(fixture.as_uri())
    shown(fixture.name)
    flipped = geometry(window_id(PREVIEW))
    assert 0 < x - flipped["X"] - flipped["WIDTH"] <= 32, flipped
    assert 0 < y - flipped["Y"] - flipped["HEIGHT"] <= 32, flipped
    button("Expand preview")
    shown("Shrink preview")
    zoom = window_id(fixture.name)
    large = geometry(zoom)
    assert large["X"] + large["WIDTH"] == x - 16, large
    assert large["Y"] + large["HEIGHT"] == y - 16, large
    button("Shrink preview", zoom)
    shown("Expand preview")
    button("Close preview")
    # Xvfb has no window manager to restore focus when a toplevel closes.
    xdo("windowfocus", "--sync", window)
    print("Verified both preview sizes use the original pointer and flip at screen edges")
    click(0)
    shell("printf '\\033[2J\\033[H\\033]8;;%s:4:2#L4\\007PREVIEW FILE\\033]8;;\\007\\n' " +
          shlex.quote(fixture.as_uri()))
    time.sleep(0.4)
    xdo("mousemove", "--window", window, 65, bounds(panes()[0]).y + 42, "click", 1)
    shown(fixture.name)
    button("Close preview")
    print("Verified image zoom, shrink and OSC 8 file links")

    for name, text in [
        ("literal.txt", "你好\n\n$x$ **literal**\n"),
        ("source.py", 'def hello():\n\n    return "你好"\n'),
    ]:
        path = out / name
        path.write_text(text)
        click(0)
        copy(path.as_uri())
        shown(name)
        button("Expand preview")
        shown("Shrink preview")
        editor = window_id(name)
        xdo("windowfocus", "--sync", editor)
        xdo("mousemove", "--window", editor, 160, 110, "click", 1)
        capture(path.stem + ".png")
        xdo("key", "ctrl+a", "ctrl+c")
        wait(lambda: clipboard() == text, "copy text without markup or line numbers")
        xdo("key", "Escape")
        wait(lambda: not find("Shrink preview"), "close preview")
        xdo("windowfocus", "--sync", window)
    print("Verified plain text, source code, Unicode selection and empty lines")

    pdf = out / "pages.pdf"
    export = Gtk.PrintOperation(n_pages=200, export_filename=str(pdf))
    assert export.run(Gtk.PrintOperationAction.EXPORT, None) == Gtk.PrintOperationResult.APPLY
    click(0)
    # A plain path is not an OSC 8 link. Clicking it and selecting it must
    # leave the terminal alone until the user explicitly copies it.
    shell(r"printf '\033[2J\033[H%s\n' " + shlex.quote(str(pdf)))
    time.sleep(0.4)
    line = ("mousemove", "--window", window, 65, bounds(panes()[0]).y + 42)
    xdo(*line, "click", 1)
    time.sleep(0.4)
    assert not find(pdf.name), "Clicking a plain path opened the PDF"
    xdo(*line, "click", "--repeat", 3, "--delay", 75, 1)
    assert not find(pdf.name), "Selecting a plain path opened the PDF"
    xdo("key", "ctrl+c")
    wait(lambda: clipboard().strip() == str(pdf), "Ctrl+C copies the selected PDF path")
    shown(pdf.name)
    button("Expand preview")
    shown("Page 1 of 200")
    reader = window_id(pdf.name)
    xdo("windowfocus", "--sync", reader)
    button("Zoom in", reader)
    button("Zoom out", reader)
    button("Fit width", reader)
    xdo("mousemove", "--window", reader, 400, 250, "click", "--repeat", 16, "--delay", 18, 5)
    wait(lambda: not find("Page 1 of 200"), "scroll across the first PDF page")
    xdo("key", "End")
    shown("Page 200 of 200")
    button("Previous page", reader)
    shown("Page 199 of 200")
    button("Shrink preview", reader)
    shown("Expand preview")
    button("Expand preview")
    shown("Page 199 of 200")
    reader = window_id(pdf.name)
    xdo("windowfocus", "--sync", reader)
    xdo("key", "Home")
    shown("Page 1 of 200")
    xdo("key", "Escape")
    wait(lambda: not find("Shrink preview"), "close PDF")
    xdo("windowfocus", "--sync", window)
    print("Verified Ctrl+C preview, PDF zoom, fit width, scrolling, page jumps, resize and close")
    click(0)
    ready = out / "interrupt-ready"
    ready.unlink(missing_ok=True)
    shell("touch " + shlex.quote(str(ready)) + " && sleep 60")
    wait(ready.exists, "foreground command")
    xdo("key", "ctrl+c")
    assert marker("echo interrupted") == "interrupted"
    assert clipboard().strip() == str(pdf), "Interrupt unexpectedly changed the clipboard"
    print("Verified Ctrl+C interrupts without a selection")

    doc = out / "example.md"
    doc.write_text("# Native preview · 你好\n\nA **bold** word, *italics* and [a link](https://example.org).\n\n"
                   "|Name|Count|\n|:---|---:|\n|中文|2|\n|Linux|42|\n\n"
                   "```python\ndef hello():\n    return 'world'\n```\n\n"
                   "Inline $x^2$ and a fraction $\\frac{1}{2}$\n")
    click(0)
    copy(doc.as_uri())
    shown(doc.name)
    button("Expand preview")
    shown("Shrink preview")
    reader = window_id(doc.name)
    time.sleep(0.5)
    capture("markdown.png")
    focus_article(reader)
    xdo("key", "ctrl+a", "ctrl+c")
    wait(lambda: "Native preview · 你好" in clipboard() and "def hello()" in clipboard(), "copy Markdown")
    xdo("key", "Escape")
    wait(lambda: not find("Shrink preview"), "close Markdown")
    xdo("windowfocus", "--sync", window)
    print("Verified Markdown rendering and text selection")

    with picture_server() as (url, requests):
        gallery = out / "pictures.md"
        gallery.write_text(f"![one]({url}/top.png) ![two]({url}/top.png)\n\n"
                           + "line\n\n" * 100 + f"![last]({url}/end.png)\n")
        click(0)
        copy(gallery.as_uri())
        shown(gallery.name)
        shown("Load image")
        assert not requests, requests
        button("Expand preview")
        shown("Shrink preview")
        reader = window_id(gallery.name)
        xdo("windowfocus", "--sync", reader)
        button("Load image", reader)
        wait(lambda: requests, "user-requested HTTP image")
        wait(lambda: not find("Load image"), "image replaces both buttons")
        focus_article(reader)
        assert requests == ["/top.png"], requests
        xdo("key", "ctrl+End")
        shown("Load image")
        assert requests == ["/top.png"], requests
        button("Load image", reader)
        wait(lambda: "/end.png" in requests, "image near the end of the document")
        assert requests == ["/top.png", "/end.png"], requests
        xdo("key", "Escape")
        wait(lambda: not find("Shrink preview"), "close picture gallery")
        xdo("windowfocus", "--sync", window)
    print("Verified opt-in HTTP images, deduplication and deferred requests")

    click(0)
    xdo("key", "ctrl+F3")
    copy("$$x^2$$")
    time.sleep(0.6)
    assert not find("Expand preview")
    xdo("key", "ctrl+F3")
    copy("$$x^3$$")
    shown("Formula")
    time.sleep(1)
    capture("math.png")
    button("Close preview")
    print("Verified clipboard suppression and formula preview")

    xdo("key", "ctrl+shift+o")
    count(2)
    click(1)
    pid = marker("echo $$")
    check_idle()
    click(1, True)
    xdo("type", "  temporary  ")
    xdo("key", "Return")
    time.sleep(0.2)
    assert Atspi.Text.get_text(panes()[1], 0, -1) == "temporary"
    xdo("key", "ctrl+F9")
    count(1)
    xdo("key", "ctrl+F6")
    count(2)
    click(1)
    assert marker("echo $$") == pid
    assert not Atspi.Text.get_text(panes()[1], 0, -1)
    xdo("key", "ctrl+F7")
    count(1)
    xdo("key", "ctrl+F6")
    count(2)
    print("Verified temporary titles and timed undo/redo of a live shell")

    click(1)
    local = out / "drop-result"
    local.unlink(missing_ok=True)
    xdo("type", "--clearmodifiers", "--", f"printf '%s' > {shlex.quote(str(local))} ")
    drag(1)
    xdo("key", "Return")
    wait(local.exists, "local file drop")
    assert Path(local.read_text()).read_bytes() == fixture.read_bytes()
    print("Verified local drop with a space in the filename")

    with servers(out) as (config, _):
        click(0)
        local_pid = marker("echo $$")
        remote = config.parent / "remote"
        remote.mkdir()
        (remote / "remote.txt").write_text("Text from the final host.\n")
        returned = out / "returned"
        after_logout = f" && echo $$ > {shlex.quote(str(returned))}"
        shell(f"ssh -F {shlex.quote(str(config))} robot" + after_logout)
        shown("robot")
        time.sleep(1)
        assert marker(f"cd {shlex.quote(str(remote))} && pwd") == str(remote)
        check_idle()
        shown("robot")
        copy("remote.txt")
        shown("remote.txt")
        time.sleep(1)
        capture("remote.png")
        button("Close preview")
        click(0)
        shutil.copyfile(fixture, remote / "figure.png")
        (remote / "report.md").write_text("# SSH report\n\n![Pending figure](figure.png)\n")
        copy("report.md")
        shown("report.md")
        button("Expand preview")
        shown("Shrink preview")
        reader = window_id("report.md")
        focus_article(reader)

        def figure_loaded():
            xdo("key", "ctrl+a", "ctrl+c")
            text = clipboard()
            return "SSH report" in text and "Pending figure" not in text

        wait(figure_loaded, "relative Markdown image over SSH")
        capture("remote-markdown.png")
        xdo("key", "Escape")
        wait(lambda: not find("Shrink preview"), "close SSH document")
        xdo("windowfocus", "--sync", window)
        click(0)
        print("Verified Markdown image resolution beside a remote document")

        shutil.copyfile(pdf, remote / "remote.pdf")
        copy("remote.pdf")
        shown("remote.pdf")
        button("Expand preview")
        shown("Page 1 of 200")
        xdo("windowfocus", "--sync", window_id("remote.pdf"))
        xdo("key", "End")
        shown("Page 200 of 200")
        xdo("key", "Escape")
        wait(lambda: not find("Shrink preview"), "close remote PDF")
        xdo("windowfocus", "--sync", window)
        click(0)
        print("Verified PDF navigation over SSH")

        shutil.copyfile(ROOT / "docs/media/rollout-017.mp4", remote / "video.mp4")
        (remote / "video-notes.md").write_text(
            "# SSH video · 实验记录\n\n\\[\\frac{1}{2} + x^2\\]\n\n"
            "[![preview](figure.png)](video.mp4)\n\n" + "more text\n\n" * 90)
        copy("video-notes.md")
        shown("video-notes.md")
        button("Expand preview")
        shown("Shrink preview")
        reader = window_id("video-notes.md")
        focus_article(reader)
        shown("Play video.mp4")
        assert not find("Play or pause")
        button("Play video.mp4", reader)
        shown("0:01")
        capture("inline-ssh-video.png")
        xdo("key", "ctrl+End")
        time.sleep(0.4)
        xdo("key", "Escape")
        wait(lambda: not find("Shrink preview"), "close inline player")
        xdo("windowfocus", "--sync", window)
        click(0)
        print("Verified embedded video playback over SSH")
        copy("video.mp4")
        shown("video.mp4")
        shown("Play or pause")
        shown("0:01")
        button("Play or pause")
        capture("video.png")
        button("Close preview")
        print("Verified video playback over the SSH connection")
        drag(0)
        shown("Upload to robot")
        win = window_id("Upload Files")
        xdo("windowfocus", "--sync", win)
        button("Upload", win)
        destination = remote / fixture.name
        wait(destination.exists, "remote file")
        assert destination.read_bytes() == fixture.read_bytes()
        button("Copy Paths", win)
        assert clipboard() == str(destination)
        capture("upload.png")
        button("Done", win)
        xdo("windowfocus", "--sync", window)
        click(0)
        copy(fixture.name)
        shown(fixture.name)
        wait(lambda: sum(n.get_name() == "robot" for n in nodes(app)) == 2,
             "SSH badge and preview origin")
        capture("remote-image.png")
        button("Close preview")
        click(0)
        shell("exit")
        wait(lambda: returned.exists() and returned.read_text().strip() == local_pid, "original shell")
        wait(lambda: not find("robot"), "disconnect")
        print("Verified upload bytes, copied path, remote image preview and disconnect")

        returned.unlink()
        shell(f"/usr/bin/ssh -F {shlex.quote(str(config))} robot" + after_logout)
        shown("robot")
        check_idle()
        shell("exit")
        wait(lambda: returned.exists() and returned.read_text().strip() == local_pid, "original shell")
        wait(lambda: not find("robot"), "direct SSH disconnect")
        check_idle()
        print("Verified direct SSH and idle local and remote panes without repeated host commands")


def main():
    if os.environ.get("GDK_BACKEND") != "x11" or not os.environ.get("XAUTHORITY", "").startswith(
            str(ROOT / "output") + "/"):
        raise SystemExit("Run inside the private Xvfb display described in docs/ubuntu-parity.md")
    if sys.argv[1] == "--drag":
        drag_source(Path(sys.argv[2]))
        return
    app_id, directory = sys.argv[1:]
    out = Path(directory).resolve()
    if not out.is_relative_to(ROOT / "output"):
        raise SystemExit("Use a project output directory")
    fixture = out / "preview file.png"
    shutil.copyfile(ROOT / "docs/media/notes.png", fixture)
    Atspi.init()
    with ExitStack() as stack:
        log = stack.enter_context((out / "desktop-app.log").open("w"))
        override = ["--app-path=" + os.environ["APP_FILES"]] if "APP_FILES" in os.environ else []
        if os.path.isabs(app_id):
            launch = ["/usr/bin/env"]
            binary = app_id
        else:
            launch = ["flatpak", "run", *override, "--command=/usr/bin/env", "--share=ipc", "--socket=x11",
                      "--device=all", "--filesystem=home:ro", f"--filesystem={out}",
                      "--talk-name=org.freedesktop.Flatpak", "--cwd=" + str(ROOT), app_id]
            binary = "/app/bin/ghostty"
        for command in [
            [sys.executable, "-B", __file__, "--drag", str(fixture)],
            [*launch, "GDK_BACKEND=x11", f"XDG_CONFIG_HOME={out}/config", f"XDG_CACHE_HOME={out}/cache",
             f"XDG_STATE_HOME={out}/state", f"TMPDIR={out}", binary,
             "--config-default-files=false", "--gtk-single-instance=false",
             "--title=" + TITLE, "--gtk-opengl-debug=false", "--window-width=126", "--window-height=45",
             "--font-size=12", "--clipboard-write=allow", "--confirm-close-surface=false", "--undo-timeout=60s",
             "--window-step-resize=true", "--keybind=ctrl+f2=toggle_quick_terminal",
             "--quick-terminal-size=350px,960px", "--quick-terminal-position=bottom",
             "--keybind=ctrl+f3=toggle_secure_input", "--keybind=ctrl+f6=undo", "--keybind=ctrl+f7=redo",
             "--keybind=ctrl+f9=close_surface", "--command=/bin/bash"],
        ]:
            child = stack.enter_context(subprocess.Popen(command, stdout=log, stderr=log))
            stack.callback(child.terminate)
        exercise(out, fixture)
    errors = [line for line in (out / "desktop-app.log").read_text().splitlines()
              if any(word in line for word in ("Traceback (most recent call last)", "CRITICAL:", "panic:"))]
    assert not errors, errors


if __name__ == "__main__":
    main()
