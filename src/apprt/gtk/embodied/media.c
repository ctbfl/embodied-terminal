#include "preview.h"
#include <gst/app/gstappsrc.h>
#include <math.h>

struct Playback {
    Preview *preview;
    GstElement *player;
    GtkWidget *pause, *slider, *clock;
    guint bus, timer;
    guint64 offset;
    gboolean playing;
};

static gboolean seek_data(GstAppSrc *src, guint64 offset, gpointer data) {
    Playback *play = data;
    if (offset > remote_size(play->preview->remote)) return FALSE;
    play->offset = offset;
    return TRUE;
}

static void need_data(GstAppSrc *src, guint length, gpointer data) {
    Playback *play = data;
    Remote *r = play->preview->remote;
    g_autoptr(GError) err = NULL;
    gsize count = MIN(length, 512 * 1024);
    GstBuffer *buf = gst_buffer_new_allocate(NULL, count, NULL);
    GstMapInfo map;
    if (!gst_buffer_map(buf, &map, GST_MAP_WRITE)) {
        gst_buffer_unref(buf);
        GST_ELEMENT_ERROR(src, RESOURCE, READ, ("Cannot map media buffer"), (NULL));
        return;
    }
    gssize n = remote_read(r, play->offset, map.data, count, &err);
    gst_buffer_unmap(buf, &map);
    if (n <= 0) {
        gst_buffer_unref(buf);
        if (err && !g_error_matches(err, G_IO_ERROR, G_IO_ERROR_CANCELLED))
            GST_ELEMENT_ERROR(src, RESOURCE, READ, ("%s", err->message), (NULL));
        gst_app_src_end_of_stream(src);
        return;
    }
    gst_buffer_resize(buf, 0, n);
    GST_BUFFER_OFFSET(buf) = play->offset;
    play->offset += n;
    gst_app_src_push_buffer(src, buf);
}
static void setup(GstElement *player, GstElement *source, Playback *play) {
    static GstAppSrcCallbacks callbacks = {.need_data = need_data, .seek_data = seek_data};
    GstAppSrc *src = GST_APP_SRC(source);
    gst_app_src_set_stream_type(src, GST_APP_STREAM_TYPE_RANDOM_ACCESS);
    gst_app_src_set_size(src, remote_size(play->preview->remote));
    gst_app_src_set_max_bytes(src, 512 * 1024);
    gst_app_src_set_emit_signals(src, FALSE);
    gst_app_src_set_callbacks(src, &callbacks, play, NULL);
}
static gboolean tick(gpointer data) {
    Playback *play = data;
    gint64 duration, pos;
    if (gst_element_query_duration(play->player, GST_FORMAT_TIME, &duration) && duration > 0 &&
        gst_element_query_position(play->player, GST_FORMAT_TIME, &pos) && pos >= 0) {
        gtk_range_set_range(GTK_RANGE(play->slider), 0, (double)duration / GST_SECOND);
        gtk_range_set_value(GTK_RANGE(play->slider), (double)pos / GST_SECOND);
        char text[48];
        gint64 seconds = pos / GST_SECOND;
        g_snprintf(text, sizeof text, "%" G_GINT64_FORMAT ":%02d", seconds / 60, (int)(seconds % 60));
        gtk_label_set_text(GTK_LABEL(play->clock), text);
    }
    return G_SOURCE_CONTINUE;
}
static void stop_timer(Playback *play) {
    if (play->timer) {
        g_source_remove(play->timer);
        play->timer = 0;
    }
}
static void update_player(Playback *play) {
    gboolean run = play->playing && gtk_widget_get_mapped(play->slider);
    if (!run)
        stop_timer(play);
    else if (!play->timer)
        play->timer = g_timeout_add(300, tick, play);
    gst_element_set_state(play->player, run ? GST_STATE_PLAYING : GST_STATE_PAUSED);
}
static void toggle(Playback *play) {
    play->playing = !play->playing;
    set_icon(play->pause,
             play->playing ? "media-playback-pause-symbolic" : "media-playback-start-symbolic",
             "Play or pause");
    update_player(play);
}
static gboolean seek(GtkRange *range, GtkScrollType type, double seconds, Playback *play) {
    return gst_element_seek_simple(play->player, GST_FORMAT_TIME,
                                   GST_SEEK_FLAG_FLUSH | GST_SEEK_FLAG_KEY_UNIT,
                                   (gint64)(seconds * GST_SECOND));
}
static gboolean message(GstBus *bus, GstMessage *msg, gpointer data) {
    Playback *play = data;
    if (GST_MESSAGE_TYPE(msg) == GST_MESSAGE_ERROR) {
        g_autoptr(GError) error = NULL;
        gst_message_parse_error(msg, &error, NULL);
        play->playing = FALSE;
        stop_timer(play);
        preview_error(play->preview, error->message);
    } else if (GST_MESSAGE_TYPE(msg) == GST_MESSAGE_EOS)
        seek(NULL, 0, 0, play);
    return G_SOURCE_CONTINUE;
}

static void playback(Preview *v) {
    g_autoptr(GError) error = NULL;
    if (!gst_init_check(NULL, NULL, &error)) {
        preview_error(v, error->message);
        return;
    }
    GstElement *player = gst_element_factory_make("playbin3", NULL);
    if (!player) {
        preview_error(v, "GStreamer playback is unavailable");
        return;
    }
    GtkWidget *view;
    if (v->kind == AUDIO) {
        guint flags;
        g_object_get(player, "flags", &flags, NULL);
        g_object_set(player, "flags", flags & ~1u, NULL);
        view = gtk_image_new_from_icon_name("audio-x-generic-symbolic");
        gtk_image_set_pixel_size(GTK_IMAGE(view), 80);
    } else {
        GstElement *sink = gst_element_factory_make("gtk4paintablesink", NULL);
        if (!sink) {
            gst_object_unref(player);
            preview_error(v, "GStreamer GTK sink is unavailable");
            return;
        }
        g_autoptr(GdkPaintable) paintable = NULL;
        g_object_get(sink, "paintable", &paintable, NULL);
        view = gtk_picture_new_for_paintable(paintable);
        g_object_set(player, "video-sink", sink, NULL);
    }
    Playback *play = v->playback = g_new0(Playback, 1);
    play->preview = v;
    play->player = player;
    play->playing = TRUE;
    if (v->remote) {
        g_signal_connect(player, "source-setup", G_CALLBACK(setup), play);
        g_object_set(player, "uri", "appsrc://", NULL);
    } else {
        g_autofree char *uri = web_source(v->path) ? g_strdup(v->path)
                                                   : g_filename_to_uri(v->path, NULL, NULL);
        g_object_set(player, "uri", uri, NULL);
    }
    preview_replace(v, view);
    play->pause = icon_button(v->controls, "media-playback-pause-symbolic", "Play or pause",
                              G_CALLBACK(toggle), play);
    play->slider = gtk_scale_new_with_range(GTK_ORIENTATION_HORIZONTAL, 0, 1, 0.01);
    gtk_widget_set_size_request(play->slider, v->clip_error ? 48 : 160, -1);
    gtk_widget_set_hexpand(play->slider, TRUE);
    gtk_box_append(GTK_BOX(v->controls), play->slider);
    play->clock = gtk_label_new("0:00");
    gtk_box_append(GTK_BOX(v->controls), play->clock);
    g_signal_connect(play->slider, "change-value", G_CALLBACK(seek), play);
    g_signal_connect_swapped(play->slider, "map", G_CALLBACK(update_player), play);
    g_signal_connect_swapped(play->slider, "unmap", G_CALLBACK(update_player), play);
    GstBus *bus = gst_element_get_bus(player);
    play->bus = gst_bus_add_watch(bus, message, play);
    gst_object_unref(bus);
    gtk_widget_set_visible(v->controls, TRUE);
    update_player(play);
}

static void shutdown_player(GTask *task, gpointer source, gpointer data, GCancellable *cancel) {
    Playback *play = data;
    // GMainContext.invoke may run synchronously on a worker if its
    // thread-default context is the idle GTK context. Keep the sink's
    // final paintable update queued on the GTK thread even during close.
    g_autoptr(GMainContext) context = g_main_context_new();
    g_main_context_push_thread_default(context);
    gst_element_set_state(play->player, GST_STATE_NULL);
    g_main_context_pop_thread_default(context);
    g_task_return_boolean(task, TRUE);
}
static void stopped(GObject *obj, GAsyncResult *res, gpointer data) {
    Playback *play = data;
    // gtk4paintablesink owns GTK objects bound to the creating thread.
    gst_object_unref(play->player);
    preview_unref(play->preview);
    g_free(play);
}

static void image_frame(Preview *v);
static gboolean next_frame(gpointer data) {
    Preview *v = data;
    v->timer = 0;
    if (!v->closed && gtk_widget_get_mapped(v->picture)) image_frame(v);
    return G_SOURCE_REMOVE;
}
static void schedule_frame(Preview *v) {
    if (!v->timer && !v->closed && !v->decoding && v->image.animation &&
        gtk_widget_get_mapped(v->picture))
        v->timer = g_timeout_add(v->image.delay, next_frame, v);
}
static void advanced(GObject *obj, GAsyncResult *res, gpointer data) {
    Preview *v = data;
    v->decoding = FALSE;
    g_autoptr(GError) err = NULL;
    g_autoptr(GlyFrame) frame = gly_image_next_frame_finish(GLY_IMAGE(obj), res, &err);
    if (!v->closed && frame) {
        g_autoptr(GdkTexture) texture = gly_gtk_frame_get_texture(frame);
        gtk_picture_set_paintable(GTK_PICTURE(v->picture), GDK_PAINTABLE(texture));
        v->image.delay = CLAMP(gly_frame_get_delay(frame) / 1000, 20, 60000);
        schedule_frame(v);
    } else if (!v->closed && err)
        preview_error(v, err->message);
    preview_unref(v);
}
static void image_frame(Preview *v) {
    v->decoding = TRUE;
    gly_image_next_frame_async(v->image.animation, v->stop, advanced, preview_ref(v));
}

static GtkAdjustment *adjustment(Preview *v, gboolean y) {
    GtkScrolledWindow *scroll = GTK_SCROLLED_WINDOW(v->view);
    return y ? gtk_scrolled_window_get_vadjustment(scroll) : gtk_scrolled_window_get_hadjustment(scroll);
}
static double current(Preview *v) {
    if (v->zoom) return v->zoom;
    return gtk_widget_get_scale_factor(v->view) *
           MIN((double)gtk_widget_get_width(v->view) / v->image.width,
               (double)gtk_widget_get_height(v->view) / v->image.height);
}
static gboolean move(gpointer data) {
    Preview *v = data;
    v->adjust = 0;
    gtk_adjustment_set_value(adjustment(v, FALSE), v->anchor_x);
    gtk_adjustment_set_value(adjustment(v, TRUE), v->anchor_y);
    return G_SOURCE_REMOVE;
}

static void refine(GTask *task, gpointer source, gpointer data, GCancellable *stop) {
    Preview *v = data;
    Image larger = {0};
    g_autoptr(GError) err = NULL;
    if (!image_decode(&larger, v->bytes, v->decode_width, v->decode_height, stop, &err)) {
        g_task_return_error(task, g_steal_pointer(&err));
        return;
    }
    g_clear_object(&larger.animation);
    g_task_return_pointer(task, larger.texture, g_object_unref);
}
static void request_detail(Preview *v, double factor);
static void refined(GObject *obj, GAsyncResult *res, gpointer data) {
    Preview *v = data;
    v->decoding = FALSE;
    g_autoptr(GError) err = NULL;
    g_autoptr(GdkTexture) tex = g_task_propagate_pointer(G_TASK(res), &err);
    if (!v->closed && tex) {
        gtk_picture_set_paintable(GTK_PICTURE(v->picture), GDK_PAINTABLE(tex));
        g_set_object(&v->image.texture, tex);
    } else if (!v->closed && err)
        pane_alert(v->pane, err->message);
    if (!tex || texture_edge(tex) >= MAX(v->image.width, v->image.height) ||
        texture_edge(tex) < MAX(v->decode_width, v->decode_height))
        g_clear_pointer(&v->bytes, g_bytes_unref);
    else if (!v->closed && v->zoom > 0)
        request_detail(v, v->zoom);
    preview_unref(v);
}

static void request_detail(Preview *v, double factor) {
    if (!v->bytes || v->decoding || v->image.animation) return;
    guint edge = MAX(v->image.width, v->image.height);
    guint loaded = texture_edge(v->image.texture);
    if (factor * edge <= loaded) return;
    double target = MIN(1., MAX(factor, 1.5 * loaded / edge));
    // Rounding down the short side can leave the decoded image a pixel
    // below the requested scale and prematurely end progressive zoom.
    v->decode_width = ceil(target * v->image.width);
    v->decode_height = ceil(target * v->image.height);
    v->decoding = TRUE;
    g_autoptr(GTask) task = g_task_new(NULL, v->stop, refined, preview_ref(v));
    g_task_set_task_data(task, v, NULL);
    g_task_run_in_thread(task, refine);
}
static void resize(Preview *v, double factor, double x, double y) {
    double old = MAX(0.001, current(v));
    double zoom = CLAMP(factor, 0.02, 16);
    double scale = gtk_widget_get_scale_factor(v->view);
    double w = v->image.width / scale, h = v->image.height / scale;
    GtkAdjustment *a = adjustment(v, FALSE), *b = adjustment(v, TRUE);
    if (x < 0) x = gtk_adjustment_get_page_size(a) / 2;
    if (y < 0) y = gtk_adjustment_get_page_size(b) / 2;
    v->anchor_x =
        (gtk_adjustment_get_value(a) + x - MAX(0., (gtk_adjustment_get_page_size(a) - w * old) / 2)) *
            zoom / old -
        x;
    v->anchor_y =
        (gtk_adjustment_get_value(b) + y - MAX(0., (gtk_adjustment_get_page_size(b) - h * old) / 2)) *
            zoom / old -
        y;
    v->zoom = zoom;
    char label[32];
    g_snprintf(label, sizeof label, "%.0f%%", zoom * 100);
    gtk_label_set_text(GTK_LABEL(v->zoom_label), label);
    gtk_widget_set_halign(v->picture, GTK_ALIGN_CENTER);
    gtk_widget_set_valign(v->picture, GTK_ALIGN_CENTER);
    gtk_widget_set_size_request(v->picture, MAX(1, (int)round(w * zoom)), MAX(1, (int)round(h * zoom)));
    if (!v->adjust) v->adjust = g_idle_add_full(G_PRIORITY_LOW, move, v, NULL);
    request_detail(v, zoom);
}
static void zoom_in(Preview *v) {
    resize(v, current(v) * 1.25, -1, -1);
}
static void zoom_out(Preview *v) {
    resize(v, current(v) * 0.8, -1, -1);
}
static void actual(Preview *v) {
    resize(v, 1, -1, -1);
}
static void fit(Preview *v) {
    v->zoom = 0;
    gtk_label_set_text(GTK_LABEL(v->zoom_label), "Fit");
    gtk_widget_set_size_request(v->picture, -1, -1);
    gtk_widget_set_halign(v->picture, GTK_ALIGN_FILL);
    gtk_widget_set_valign(v->picture, GTK_ALIGN_FILL);
}
static void drag_begin(GtkGestureDrag *drag, double x, double y, Preview *v) {
    v->drag_x = gtk_adjustment_get_value(adjustment(v, FALSE));
    v->drag_y = gtk_adjustment_get_value(adjustment(v, TRUE));
}
static void drag_update(GtkGestureDrag *drag, double dx, double dy, Preview *v) {
    if (!v->expanded || !v->zoom) return;
    gtk_adjustment_set_value(adjustment(v, FALSE), v->drag_x - dx);
    gtk_adjustment_set_value(adjustment(v, TRUE), v->drag_y - dy);
}
static void pinch_begin(GtkGesture *g, GdkEventSequence *seq, Preview *v) {
    v->initial_zoom = current(v);
}
static void pinch(GtkGestureZoom *g, double factor, Preview *v) {
    resize(v, v->initial_zoom * factor, -1, -1);
}
static void clicked(GtkGestureClick *g, int count, double x, double y, Preview *v) {
    if (count == 2 && v->expanded) {
        if (v->zoom)
            fit(v);
        else
            resize(v, 1, x, y);
    }
}
static gboolean scroll(GtkEventController *ctrl, double dx, double dy, Preview *v) {
    if (!v->expanded || !(gtk_event_controller_get_current_event_state(ctrl) & GDK_CONTROL_MASK))
        return FALSE;
    double x = -1, y = -1;
    GdkEvent *event = gtk_event_controller_get_current_event(ctrl);
    if (event && gdk_event_get_position(event, &x, &y)) {
        graphene_point_t origin = GRAPHENE_POINT_INIT(x, y), point;
        if (gtk_widget_compute_point(GTK_WIDGET(v->popup), v->view, &origin, &point)) {
            x = point.x;
            y = point.y;
        }
    }
    resize(v, current(v) * pow(1.18, -dy), x, y);
    return TRUE;
}
void preview_media(Preview *v) {
    if (v->kind != IMAGE) {
        playback(v);
        return;
    }
    v->picture = gtk_picture_new_for_paintable(GDK_PAINTABLE(v->image.texture));
    gtk_picture_set_content_fit(GTK_PICTURE(v->picture), GTK_CONTENT_FIT_CONTAIN);
    preview_replace(v, scroller(v->picture));
    icon_button(v->controls, "zoom-out-symbolic", "Zoom out", G_CALLBACK(zoom_out), v);
    v->zoom_label = gtk_label_new("Fit");
    gtk_box_append(GTK_BOX(v->controls), v->zoom_label);
    icon_button(v->controls, "zoom-in-symbolic", "Zoom in", G_CALLBACK(zoom_in), v);
    icon_button(v->controls, "zoom-fit-best-symbolic", "Fit", G_CALLBACK(fit), v);
    icon_button(v->controls, "zoom-original-symbolic", "Actual pixels", G_CALLBACK(actual), v);
    GtkGesture *drag = gtk_gesture_drag_new(), *zoom = gtk_gesture_zoom_new(),
               *click = gtk_gesture_click_new();
    g_signal_connect(drag, "drag-begin", G_CALLBACK(drag_begin), v);
    g_signal_connect(drag, "drag-update", G_CALLBACK(drag_update), v);
    gtk_widget_add_controller(v->view, GTK_EVENT_CONTROLLER(drag));
    g_signal_connect(zoom, "begin", G_CALLBACK(pinch_begin), v);
    g_signal_connect(zoom, "scale-changed", G_CALLBACK(pinch), v);
    gtk_widget_add_controller(v->view, GTK_EVENT_CONTROLLER(zoom));
    g_signal_connect(click, "pressed", G_CALLBACK(clicked), v);
    gtk_widget_add_controller(v->view, GTK_EVENT_CONTROLLER(click));
    GtkEventController *wheel = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_VERTICAL);
    gtk_event_controller_set_propagation_phase(wheel, GTK_PHASE_CAPTURE);
    g_signal_connect(wheel, "scroll", G_CALLBACK(scroll), v);
    gtk_widget_add_controller(v->view, wheel);
    if (v->image.animation) {
        g_signal_connect_swapped(v->picture, "map", G_CALLBACK(schedule_frame), v);
        schedule_frame(v);
    }
}
void media_toggle(Preview *v) {
    if (v->kind == IMAGE && v->expanded && v->bytes) {
        double scale = gtk_widget_get_scale_factor(v->card);
        request_detail(v, scale * MIN((double)v->large.width / v->image.width,
                                      (double)v->large.height / v->image.height));
    }
}
gboolean media_key(Preview *v, guint key, GdkModifierType mods) {
    if (v->playback && key == GDK_KEY_space) {
        toggle(v->playback);
        return TRUE;
    }
    if (!v->picture || v->kind != IMAGE || !(mods & GDK_CONTROL_MASK)) return FALSE;
    if (key == GDK_KEY_plus || key == GDK_KEY_equal)
        zoom_in(v);
    else if (key == GDK_KEY_minus)
        zoom_out(v);
    else if (key == GDK_KEY_0)
        fit(v);
    else if (key == GDK_KEY_1)
        actual(v);
    else
        return FALSE;
    return TRUE;
}
void media_pause(Preview *v) {
    if (v->playback && v->playback->playing) toggle(v->playback);
}

void media_stop(Preview *v) {
    if (v->timer) g_source_remove(v->timer);
    if (v->adjust) g_source_remove(v->adjust);
    Playback *play = g_steal_pointer(&v->playback);
    if (!play) return;
    g_signal_handlers_disconnect_by_data(play->slider, play);
    stop_timer(play);
    g_source_remove(play->bus);
    preview_ref(v);
    g_autoptr(GTask) task = g_task_new(NULL, NULL, stopped, play);
    g_task_set_task_data(task, play, NULL);
    g_task_run_in_thread(task, shutdown_player);
}
