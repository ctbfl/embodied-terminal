"""Image inspection and seekable playback in the GTK preview card."""

import gi

gi.require_version("Gst", "1.0")
gi.require_version("GstApp", "1.0")
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import Gdk, GdkPixbuf, GLib, Gst, GstApp, Gtk


def button(icon, label, action):
    widget = Gtk.Button(icon_name=icon, tooltip_text=label, focus_on_click=False)
    widget.update_property([Gtk.AccessibleProperty.LABEL], [label])
    widget.add_css_class("flat")
    widget.connect("clicked", lambda _: action())
    return widget


class Image:
    def __init__(self, card, image):
        self.card = card
        self.picture = Gtk.Picture(can_shrink=True, content_fit=Gtk.ContentFit.CONTAIN)
        self.view = Gtk.ScrolledWindow(child=self.picture, hexpand=True, vexpand=True)
        self.timer = None
        self.zoom = None
        if isinstance(image, Gdk.Texture):
            self.picture.set_paintable(image)
        elif image.is_static_image():
            self.picture.set_pixbuf(image.get_static_image().apply_embedded_orientation())
        else:
            self.animation = image.get_iter(None)
            self.animate()
        self.percent = Gtk.Label(label="Fit")
        card.controls.append(button("zoom-out-symbolic", "Zoom out", lambda: self.scale(0.8)))
        card.controls.append(self.percent)
        card.controls.append(button("zoom-in-symbolic", "Zoom in", lambda: self.scale(1.25)))
        card.controls.append(button("zoom-fit-best-symbolic", "Fit", self.fit))
        card.controls.append(button("zoom-original-symbolic", "Actual pixels", lambda: self.resize(1)))
        drag = Gtk.GestureDrag()
        drag.connect("drag-begin", self.drag_start)
        drag.connect("drag-update", self.drag)
        self.view.add_controller(drag)
        pinch = Gtk.GestureZoom()
        pinch.connect("begin", lambda *_: setattr(self, "initial", self.current()))
        pinch.connect("scale-changed", lambda _, amount: self.resize(self.initial * amount))
        self.view.add_controller(pinch)
        click = Gtk.GestureClick()
        click.connect("pressed", self.click)
        self.view.add_controller(click)
        wheel = Gtk.EventControllerScroll(flags=Gtk.EventControllerScrollFlags.VERTICAL)
        wheel.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        wheel.connect("scroll", self.scroll)
        self.view.add_controller(wheel)
        self.pointer = None
        motion = Gtk.EventControllerMotion()
        motion.connect("motion", lambda _, x, y: setattr(self, "pointer", (x, y)))
        self.view.add_controller(motion)

    def animate(self):
        self.animation.advance(None)
        self.picture.set_pixbuf(self.animation.get_pixbuf())
        delay = self.animation.get_delay_time()
        self.timer = GLib.timeout_add(max(20, delay), self.animate) if delay >= 0 else None
        return False

    def stop(self):
        if self.timer:
            GLib.source_remove(self.timer)
            self.timer = None

    def dimensions(self):
        paint = self.picture.get_paintable()
        scale = self.view.get_scale_factor()
        return paint.get_intrinsic_width() / scale, paint.get_intrinsic_height() / scale

    def current(self):
        width, height = self.dimensions()
        return self.zoom or min(self.view.get_width() / width, self.view.get_height() / height)

    def adjustments(self):
        return self.view.get_hadjustment(), self.view.get_vadjustment()

    def fit(self):
        self.zoom = None
        self.percent.set_label("Fit")
        self.picture.set_size_request(-1, -1)
        self.picture.set_halign(Gtk.Align.FILL)
        self.picture.set_valign(Gtk.Align.FILL)

    def scale(self, factor):
        self.resize(self.current() * factor)

    def resize(self, zoom, point=None):
        width, height = self.dimensions()
        old = max(self.current(), 0.001)
        self.zoom = max(0.02, min(zoom, 16))
        self.percent.set_label(f"{self.zoom:.0%}")
        self.picture.set_halign(Gtk.Align.CENTER)
        self.picture.set_valign(Gtk.Align.CENTER)
        self.picture.set_size_request(max(1, round(width * self.zoom)), max(1, round(height * self.zoom)))
        values = []
        for i, (adj, size) in enumerate(zip(self.adjustments(), (width, height))):
            anchor = point[i] if point else adj.get_page_size() / 2
            margin = max(0, (adj.get_page_size() - size * old) / 2)
            values.append((adj.get_value() + anchor - margin) * self.zoom / old - anchor)

        def move():
            for adj, value in zip(self.adjustments(), values):
                adj.set_value(value)
        GLib.idle_add(move, priority=GLib.PRIORITY_LOW)

    def click(self, gesture, count, x, y):
        if count == 2 and self.card.window:
            if self.zoom:
                self.fit()
            else:
                self.resize(1, (x, y))

    def scroll(self, controller, dx, dy):
        if not self.card.window or not controller.get_current_event_state() & Gdk.ModifierType.CONTROL_MASK:
            return False
        self.resize(self.current() * 1.18 ** -dy, self.pointer)
        return True

    def drag_start(self, gesture, x, y):
        self.origin = [a.get_value() for a in self.adjustments()]

    def drag(self, gesture, x, y):
        if self.card.window and self.zoom:
            for adj, initial, delta in zip(self.adjustments(), self.origin, (x, y)):
                adj.set_value(initial - delta)


class Playback:
    def __init__(self, card, file, remote, audio):
        Gst.init(None)
        self.card, self.remote = card, remote
        self.playing = True
        self.offset = 0
        self.player = Gst.ElementFactory.make("playbin3")
        sink = Gst.ElementFactory.make("gtk4paintablesink")
        if not self.player or not sink:
            raise ValueError("GStreamer playback or GTK video sink is unavailable")
        self.player.props.video_sink = sink
        self.view = (Gtk.Image(icon_name="audio-x-generic-symbolic", pixel_size=80) if audio
                     else Gtk.Picture(paintable=sink.props.paintable, can_shrink=True))
        self.pause = button("media-playback-pause-symbolic", "Play or pause", self.toggle)
        self.position = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 1, 0.01)
        self.position.set_hexpand(True)
        self.position.connect("change-value", self.seek)
        self.clock = Gtk.Label(label="0:00")
        card.controls.append(self.pause)
        card.controls.append(self.position)
        card.controls.append(self.clock)
        card.controls.set_visible(True)
        if remote:
            self.player.connect("source-setup", self.source_setup)
            self.player.props.uri = "appsrc://"
        else:
            self.player.props.uri = file.as_uri()
        self.bus = self.player.get_bus()
        self.bus.add_signal_watch()
        self.listener = self.bus.connect("message", self.message)
        self.timer = GLib.timeout_add(300, self.tick)
        self.player.set_state(Gst.State.PLAYING)

    def source_setup(self, player, source):
        source.set_stream_type(GstApp.AppStreamType.RANDOM_ACCESS)
        source.set_size(self.remote.size)
        source.props.format = Gst.Format.BYTES
        source.props.max_bytes = 524288
        source.connect("seek-data", self.seek_data)
        source.connect("need-data", self.need_data)

    def seek_data(self, source, offset):
        self.offset = offset
        return offset <= self.remote.size

    def need_data(self, source, length):
        try:
            data = self.remote.read(self.offset, min(length, 524288))
        except (ValueError, OSError) as error:
            GLib.idle_add(self.card.error, error)
            source.end_of_stream()
            return
        if not data:
            source.end_of_stream()
            return
        buf = Gst.Buffer.new_wrapped(data)
        buf.offset = self.offset
        self.offset += len(data)
        source.push_buffer(buf)

    def message(self, bus, msg):
        if msg.type == Gst.MessageType.ERROR:
            self.card.error(msg.parse_error()[0].message)
        elif msg.type == Gst.MessageType.EOS and not self.card.cancel.is_set():
            self.seek(None, None, 0)

    def tick(self):
        known, duration = self.player.query_duration(Gst.Format.TIME)
        ready, position = self.player.query_position(Gst.Format.TIME)
        if ready and known and duration > 0:
            self.position.set_range(0, duration / Gst.SECOND)
            self.position.set_value(position / Gst.SECOND)
            minutes, seconds = divmod(position // Gst.SECOND, 60)
            self.clock.set_label(f"{minutes}:{seconds:02d}")
        return True

    def toggle(self):
        self.playing = not self.playing
        self.pause.set_icon_name("media-playback-pause-symbolic" if self.playing else "media-playback-start-symbolic")
        self.player.set_state(Gst.State.PLAYING if self.playing else Gst.State.PAUSED)

    def seek(self, widget, reason, seconds):
        return self.player.seek_simple(Gst.Format.TIME, Gst.SeekFlags.FLUSH | Gst.SeekFlags.KEY_UNIT,
                                       int(seconds * Gst.SECOND))

    def stop(self):
        GLib.source_remove(self.timer)
        self.bus.disconnect(self.listener)
        self.bus.remove_signal_watch()
        self.player.set_state(Gst.State.NULL)
