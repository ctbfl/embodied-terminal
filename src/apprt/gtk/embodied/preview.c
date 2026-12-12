#include "preview.h"
#include <sys/stat.h>
#ifdef EMBODIED_X11
#include <gdk/x11/gdkx.h>
#endif

Preview *preview_ref(Preview *v) {
    return g_atomic_rc_box_acquire(v);
}
static void destroy(gpointer data) {
    Preview *v = data;
    pdf_close(&v->pdf, v->stop);
    image_clear(&v->image);
    g_clear_pointer(&v->bytes, g_bytes_unref);
    if (v->remote) remote_free(v->remote);
    session_clear(&v->session);
    g_object_unref(v->stop);
    g_free(v->input);
    g_free(v->name);
    g_free(v->path);
    g_free(v->pwd);
    pane_unref(v->pane);
}
void preview_unref(gpointer data) {
    g_atomic_rc_box_release_full(data, destroy);
}
gboolean preview_expanded(Pane *p) {
    return p->preview && p->preview->expanded;
}
static void dismiss_popup(Preview *v) {
    GtkWidget *popup = g_steal_pointer(&v->popup);
    if (!popup) return;
    if (GTK_IS_WINDOW(popup)) {
        gtk_window_set_child(GTK_WINDOW(popup), NULL);
        gtk_window_destroy(GTK_WINDOW(popup));
    } else {
        if (!v->pane->closed && gtk_widget_get_focus_child(popup))
            gtk_widget_grab_focus(v->pane->render);
        gtk_popover_set_child(GTK_POPOVER(popup), NULL);
        gtk_widget_unparent(popup);
    }
}
void preview_close(Pane *p) {
    Preview *v = g_steal_pointer(&p->preview);
    if (!v) return;
    v->closed = TRUE;
    g_cancellable_cancel(v->stop);
    media_stop(v);
    dismiss_popup(v);
    g_clear_object(&v->card);
    preview_unref(v);
}
void preview_replace(Preview *v, GtkWidget *child) {
    if (v->view) gtk_box_remove(GTK_BOX(v->content), v->view);
    gtk_widget_set_vexpand(child, TRUE);
    gtk_widget_set_hexpand(child, TRUE);
    gtk_box_append(GTK_BOX(v->content), child);
    v->view = child;
}
void preview_error(Preview *v, const char *message) {
    if (v->closed) return;
    GtkWidget *label = gtk_label_new(message);
    gtk_label_set_wrap(GTK_LABEL(label), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(label), PANGO_WRAP_WORD_CHAR);
    margins(label, 12, 12);
    preview_replace(v, label);
}
#ifdef EMBODIED_X11
static gboolean close_window(GtkWindow *window, Preview *v) {
    preview_close(v->pane);
    return TRUE;
}
#endif
static gboolean key(GtkEventControllerKey *ctrl, guint key, guint code, GdkModifierType state,
                    Preview *v) {
    if (key == GDK_KEY_Escape) {
        preview_close(v->pane);
        return TRUE;
    }
    return media_key(v, key, state);
}
static void buttons(Preview *v) {
    gboolean expanded = v->expanded;
    set_icon(v->expand, expanded ? "view-restore-symbolic" : "view-fullscreen-symbolic",
             expanded ? "Shrink preview" : "Expand preview");
    gtk_widget_set_visible(v->save, expanded && v->loaded && v->kind != FORMULA);
    gtk_widget_set_visible(v->controls, v->kind == VIDEO || v->kind == AUDIO ||
                                            (expanded && (v->kind == IMAGE || v->kind == PDF)));
    if (v->loaded && v->kind == CODE && GTK_IS_SCROLLED_WINDOW(v->view)) {
        GtkWidget *source = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(v->view));
        if (GTK_SOURCE_IS_VIEW(source))
            gtk_source_view_set_show_line_numbers(GTK_SOURCE_VIEW(source), expanded);
    }
}
// Match MediaPreviewPanel.resizeForMode. Keep the original anchor independent
// of the compact card's drag position and of where the user clicks to expand.
enum { GAP = 16, INSET = 10 };

static void size_panels(Preview *v, GdkRectangle area) {
    int width = MAX(1, area.width - 2 * INSET);
    int height = MAX(1, area.height - 2 * INSET);
    v->compact = (GdkRectangle){GAP, GAP, MIN(420, width), MIN(260, height)};
    v->large = (GdkRectangle){GAP, GAP, MIN(1080, width * 85 / 100), MIN(760, height * 82 / 100)};
}

#ifdef EMBODIED_X11
static int place(int anchor, int length, int origin, int available) {
    int end = origin + available - INSET - length;
    return anchor + GAP <= end ? anchor + GAP : MAX(origin + INSET, anchor - GAP - length);
}

static void anchor_x11(Preview *v, GdkSurface *surface) {
    GdkDisplay *display = gdk_surface_get_display(surface);
    Display *dpy = GDK_SURFACE_XDISPLAY(surface);
    Window root, child;
    int x, y, wx, wy;
    unsigned mask;
    XQueryPointer(dpy, DefaultRootWindow(dpy), &root, &child, &x, &y, &wx, &wy, &mask);
    int scale = gdk_surface_get_scale_factor(surface);
    x /= scale;
    y /= scale;
    GdkRectangle area = {0, 0, DisplayWidth(dpy, DefaultScreen(dpy)) / scale,
                         DisplayHeight(dpy, DefaultScreen(dpy)) / scale};
    GListModel *monitors = gdk_display_get_monitors(display);
    for (guint i = 0; i < g_list_model_get_n_items(monitors); ++i) {
        g_autoptr(GdkMonitor) monitor = g_list_model_get_item(monitors, i);
        GdkRectangle bounds;
        gdk_monitor_get_geometry(monitor, &bounds);
        if (gdk_rectangle_contains_point(&bounds, x, y)) {
            gdk_x11_monitor_get_workarea(monitor, &area);
            break;
        }
    }
    size_panels(v, area);
    v->compact.x = place(x, v->compact.width, area.x, area.width);
    v->compact.y = place(y, v->compact.height, area.y, area.height);
    v->large.x = place(x, v->large.width, area.x, area.width);
    v->large.y = place(y, v->large.height, area.y, area.height);
}

static void position_x11(GdkSurface *surface, const GdkRectangle *frame) {
    int scale = gdk_surface_get_scale_factor(surface);
    XMoveWindow(GDK_SURFACE_XDISPLAY(surface), GDK_SURFACE_XID(surface), frame->x * scale,
                frame->y * scale);
}

static void show_x11(Preview *v, const GdkRectangle *frame) {
    GtkWindow *window = GTK_WINDOW(gtk_window_new());
    v->popup = GTK_WIDGET(window);
    gtk_window_set_title(window, v->expanded ? v->name : "Embodied Terminal Preview");
    gtk_widget_add_css_class(v->popup, "floating-preview");
    gtk_window_set_transient_for(window, pane_root(v->pane));
    gtk_window_set_decorated(window, FALSE);
    gtk_window_set_resizable(window, FALSE);
    gtk_window_set_default_size(window, frame->width, frame->height);
    gtk_window_set_child(window, v->card);
    gtk_widget_realize(v->popup);
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(window));
    if (v->expanded) {
        gtk_window_set_destroy_with_parent(window, TRUE);
        g_signal_connect(window, "close-request", G_CALLBACK(close_window), v);
        gtk_window_present(window);
        // A managed window's position request must follow its map request.
        position_x11(surface, frame);
    } else {
        gtk_widget_set_can_focus(v->popup, FALSE);
        XSetWindowAttributes attrs = {.override_redirect = True};
        XChangeWindowAttributes(GDK_SURFACE_XDISPLAY(surface), GDK_SURFACE_XID(surface),
                                CWOverrideRedirect, &attrs);
        position_x11(surface, frame);
        gtk_widget_set_visible(v->popup, TRUE);
    }
}
#endif

// A Wayland compositor can grant less space on either side of the anchor.
// A minimum size request would make GtkPopover close in that case.
typedef struct {
    GtkPopover parent;
    int width, height;
} PreviewPopover;
typedef GtkPopoverClass PreviewPopoverClass;
G_DEFINE_TYPE(PreviewPopover, preview_popover, GTK_TYPE_POPOVER)

static void measure_popover(GtkWidget *widget, GtkOrientation orientation, int for_size,
                            int *minimum, int *natural, int *min_baseline, int *nat_baseline) {
    GTK_WIDGET_CLASS(preview_popover_parent_class)
        ->measure(widget, orientation, for_size, minimum, natural, min_baseline, nat_baseline);
    PreviewPopover *popup = (PreviewPopover *)widget;
    *natural = MAX(*minimum, orientation == GTK_ORIENTATION_HORIZONTAL ? popup->width : popup->height);
}
static void preview_popover_class_init(PreviewPopoverClass *klass) {
    GTK_WIDGET_CLASS(klass)->measure = measure_popover;
}
static void preview_popover_init(PreviewPopover *self) {
    gtk_popover_set_autohide(GTK_POPOVER(self), FALSE);
    gtk_popover_set_has_arrow(GTK_POPOVER(self), FALSE);
    gtk_widget_set_halign(GTK_WIDGET(self), GTK_ALIGN_START);
}

static void anchor_panels(Preview *v) {
    GtkWidget *parent = v->pane->render;
    GdkDisplay *display = gtk_widget_get_display(parent);
    GtkNative *native = gtk_widget_get_native(parent);
    GdkSurface *surface = gtk_native_get_surface(native);
#ifdef EMBODIED_X11
    if (GDK_IS_X11_DISPLAY(display)) {
        anchor_x11(v, surface);
        return;
    }
#endif
    GdkMonitor *monitor = gdk_display_get_monitor_at_surface(display, surface);
    GdkRectangle area = {0, 0, gtk_widget_get_width(parent), gtk_widget_get_height(parent)};
    if (monitor) gdk_monitor_get_geometry(monitor, &area);
    size_panels(v, area);
    graphene_point_t point = GRAPHENE_POINT_INIT(v->pane->x, v->pane->y);
    if (!v->explicit_link) {
        GdkSeat *seat = gdk_display_get_default_seat(display);
        GdkDevice *device = seat ? gdk_seat_get_pointer(seat) : NULL;
        double x, y;
        point =
            GRAPHENE_POINT_INIT(gtk_widget_get_width(parent) / 2, gtk_widget_get_height(parent) / 2);
        if (device && gdk_surface_get_device_position(surface, device, &x, &y, NULL)) {
            graphene_point_t src = GRAPHENE_POINT_INIT(x, y), local;
            if (gtk_widget_compute_point(GTK_WIDGET(native), parent, &src, &local)) point = local;
        }
    }
    v->anchor = (GdkRectangle){point.x, point.y, 1, 1};
}

static void show_panel(Preview *v) {
    GtkWidget *parent = v->pane->render;
    const GdkRectangle *frame = v->expanded ? &v->large : &v->compact;
#ifdef EMBODIED_X11
    if (GDK_IS_X11_DISPLAY(gtk_widget_get_display(parent))) {
        dismiss_popup(v);
        show_x11(v, frame);
        return;
    }
#endif
    // Let the compositor adjust the popup around its parent-relative anchor.
    if (!v->popup) {
        v->popup = g_object_new(preview_popover_get_type(), NULL);
        GtkPopover *popup = GTK_POPOVER(v->popup);
        gtk_widget_set_parent(v->popup, parent);
        gtk_popover_set_child(popup, v->card);
        gtk_popover_set_pointing_to(popup, &v->anchor);
    }
    GtkPopover *popup = GTK_POPOVER(v->popup);
    gtk_widget_set_can_focus(v->popup, v->expanded);
    PreviewPopover *panel = (PreviewPopover *)v->popup;
    panel->width = frame->width;
    panel->height = frame->height;
    gtk_widget_set_size_request(v->popup, v->expanded ? -1 : frame->width,
                                v->expanded ? -1 : frame->height);
    gtk_popover_set_offset(popup, frame->x, frame->y);
    if (gtk_widget_get_visible(v->popup))
        gtk_popover_present(popup);
    else
        gtk_popover_popup(popup);
    if (v->expanded)
        gtk_widget_grab_focus(v->card);
    else if (v->changing)
        gtk_widget_grab_focus(parent);
}

static void begin_drag(GtkGestureDrag *drag, double x, double y, Preview *v) {
    if (!v->expanded || !GTK_IS_WINDOW(v->popup)) return;

    // The window manager moves the expanded toplevel. Offsets measured
    // inside it go stale when several motions precede a configure event.
    GdkEvent *event = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(drag));
    if (!event || !gdk_event_get_position(event, &x, &y)) return;
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(v->popup));
    gdk_toplevel_begin_move(GDK_TOPLEVEL(surface), gdk_event_get_device(event),
                            gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(drag)), x, y,
                            gdk_event_get_time(event));
}

static void drag_panel(GtkGestureDrag *drag, double dx, double dy, Preview *v) {
    // GDK synthesizes untimed motion after a popup moves. Replaying that
    // delta moves it again even when the pointer is already stationary.
    if (!v->popup || (v->expanded && GTK_IS_WINDOW(v->popup)) ||
        gtk_event_controller_get_current_event_time(GTK_EVENT_CONTROLLER(drag)) == GDK_CURRENT_TIME)
        return;
    GdkRectangle *frame = v->expanded ? &v->large : &v->compact;
    frame->x += (int)dx;
    frame->y += (int)dy;
#ifdef EMBODIED_X11
    if (GTK_IS_WINDOW(v->popup)) {
        position_x11(gtk_native_get_surface(GTK_NATIVE(v->popup)), frame);
        return;
    }
#endif
    GtkPopover *popup = GTK_POPOVER(v->popup);
    gtk_popover_set_offset(popup, frame->x, frame->y);
    gtk_popover_present(popup);
}

static gboolean move(gpointer data) {
    Preview *v = data;
    if (v->closed || !pane_root(v->pane)) return G_SOURCE_REMOVE;
    v->expanded = !v->expanded;
    buttons(v);
    show_panel(v);
    v->changing = FALSE;
    if (v->loaded) media_toggle(v);
    return G_SOURCE_REMOVE;
}
static void toggle(Preview *v) {
    if (!v->changing) {
        v->changing = TRUE;
        g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, move, preview_ref(v), preview_unref);
    }
}
static void click(GtkGestureClick *gesture, int count, double x, double y, Preview *v) {
    if (!v->expanded) toggle(v);
}

typedef struct {
    Preview *v;
    GFile *file;
} Save;
static void save_worker(GTask *task, gpointer source, gpointer data, GCancellable *stop) {
    Save *save = data;
    Preview *v = save->v;
    g_autoptr(GError) err = NULL;
    if (!*v->session.alias) {
        g_autoptr(GFile) from = g_file_new_for_path(v->path);
        if (!g_file_copy(from, save->file, G_FILE_COPY_OVERWRITE, stop, NULL, NULL, &err)) {
            g_task_return_error(task, g_steal_pointer(&err));
            return;
        }
    } else {
        if (!session_check(&v->session, stop, &err)) {
            g_task_return_error(task, g_steal_pointer(&err));
            return;
        }
        g_autoptr(Remote) reopened = NULL;
        if (!v->remote) {
            reopened = remote_open(&v->session, v->path, stop, &err);
            if (!reopened) {
                g_task_return_error(task, g_steal_pointer(&err));
                return;
            }
        }
        Remote *remote = v->remote ? v->remote : reopened;
        g_autoptr(GFile) parent = g_file_get_parent(save->file);
        g_autofree char *uuid = g_uuid_string_random();
        g_autoptr(GFile) tmp = g_file_get_child(parent, uuid);
        g_autoptr(GFileOutputStream) out = g_file_create(tmp, G_FILE_CREATE_PRIVATE, stop, &err);
        if (out) {
            g_autofree guint8 *buf = g_malloc(512 * 1024);
            for (guint64 pos = 0; pos < remote_size(remote);) {
                gssize n = remote_read(remote, pos, buf, 512 * 1024, &err);
                if (n < 0 || !g_output_stream_write_all(G_OUTPUT_STREAM(out), buf, n, NULL, stop, &err))
                    break;
                pos += n;
            }
            if (!err && g_output_stream_close(G_OUTPUT_STREAM(out), stop, &err))
                g_file_move(tmp, save->file, G_FILE_COPY_OVERWRITE, stop, NULL, NULL, &err);
            if (err) g_file_delete(tmp, NULL, NULL);
        }
        if (err) {
            g_task_return_error(task, g_steal_pointer(&err));
            return;
        }
    }
    g_task_return_boolean(task, TRUE);
}
static void saved(GObject *obj, GAsyncResult *res, gpointer data) {
    Save *save = data;
    g_autoptr(GError) err = NULL;
    if (!g_task_propagate_boolean(G_TASK(res), &err) && !save->v->closed)
        pane_alert(save->v->pane, err->message);
    g_object_unref(save->file);
    preview_unref(save->v);
    g_free(save);
}
static void destination(GObject *obj, GAsyncResult *res, gpointer data) {
    Preview *v = data;
    g_autoptr(GError) err = NULL;
    g_autoptr(GFile) file = gtk_file_dialog_save_finish(GTK_FILE_DIALOG(obj), res, &err);
    if (!v->closed && file && g_file_is_native(file)) {
        Save *save = g_new(Save, 1);
        save->v = v;
        save->file = g_steal_pointer(&file);
        g_autoptr(GTask) task = g_task_new(NULL, v->stop, saved, save);
        g_task_set_task_data(task, save, NULL);
        g_task_run_in_thread(task, save_worker);
        return;
    }
    if (!v->closed && (!err || !g_error_matches(err, GTK_DIALOG_ERROR, GTK_DIALOG_ERROR_DISMISSED)))
        pane_alert(v->pane, err ? err->message : "Choose a local destination");
    preview_unref(v);
}
static void save_as(Preview *v) {
    g_autoptr(GtkFileDialog) dialog = gtk_file_dialog_new();
    gtk_file_dialog_set_title(dialog, "Save a Copy");
    gtk_file_dialog_set_initial_name(dialog, v->name);
    gtk_file_dialog_save(dialog, GTK_WINDOW(gtk_widget_get_root(v->card)), v->stop, destination,
                         preview_ref(v));
}

static void build(Preview *v) {
    v->card = g_object_ref_sink(gtk_box_new(GTK_ORIENTATION_VERTICAL, 5));
    gtk_widget_add_css_class(v->card, "card");
    gtk_widget_add_css_class(v->card, "embodied-preview");
    gtk_widget_set_overflow(v->card, GTK_OVERFLOW_HIDDEN);
    GtkWidget *header = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    margins(header, 8, 4);
    GtkWidget *title = label_new(v->name);
    gtk_label_set_ellipsize(GTK_LABEL(title), PANGO_ELLIPSIZE_MIDDLE);
    gtk_label_set_max_width_chars(GTK_LABEL(title), 36);
    gtk_widget_set_tooltip_text(title, v->input);
    gtk_widget_add_css_class(title, "heading");
    v->handle = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_box_append(GTK_BOX(header), v->handle);
    gtk_box_append(GTK_BOX(v->handle), title);
    GtkGesture *drag = gtk_gesture_drag_new();
    g_signal_connect(drag, "drag-begin", G_CALLBACK(begin_drag), v);
    g_signal_connect(drag, "drag-update", G_CALLBACK(drag_panel), v);
    gtk_widget_add_controller(v->handle, GTK_EVENT_CONTROLLER(drag));
    v->subtitle = gtk_label_new("Local");
    gtk_widget_add_css_class(v->subtitle, "dim-label");
    gtk_label_set_ellipsize(GTK_LABEL(v->subtitle), PANGO_ELLIPSIZE_MIDDLE);
    gtk_label_set_max_width_chars(GTK_LABEL(v->subtitle), 14);
    gtk_box_append(GTK_BOX(v->handle), v->subtitle);
    v->save = icon_button(header, "document-save-as-symbolic", "Save a Copy", G_CALLBACK(save_as), v);
    gtk_widget_set_visible(v->save, FALSE);
    v->expand = icon_button(header, "view-fullscreen-symbolic", "Expand preview", G_CALLBACK(toggle), v);
    icon_button(header, "window-close-symbolic", "Close preview", G_CALLBACK(preview_close), v->pane);
    gtk_box_append(GTK_BOX(v->card), header);
    v->content = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_vexpand(v->content, TRUE);
    gtk_widget_set_overflow(v->content, GTK_OVERFLOW_HIDDEN);
    gtk_box_append(GTK_BOX(v->card), v->content);
    v->controls = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_widget_set_halign(v->controls, GTK_ALIGN_CENTER);
    gtk_widget_set_visible(v->controls, FALSE);
    gtk_widget_set_margin_bottom(v->controls, 4);
    gtk_box_append(GTK_BOX(v->card), v->controls);
    GtkGesture *gesture = gtk_gesture_click_new();
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(gesture), GTK_PHASE_CAPTURE);
    g_signal_connect(gesture, "released", G_CALLBACK(click), v);
    gtk_widget_add_controller(v->content, GTK_EVENT_CONTROLLER(gesture));
    if (v->explicit_link) {
        GtkWidget *spinner = gtk_spinner_new();
        gtk_widget_set_halign(spinner, GTK_ALIGN_CENTER);
        gtk_widget_set_valign(spinner, GTK_ALIGN_CENTER);
        gtk_spinner_start(GTK_SPINNER(spinner));
        preview_replace(v, spinner);
    }
    gtk_widget_set_cursor_from_name(v->handle, "move");
    gtk_widget_set_focusable(v->card, TRUE);
    GtkEventController *keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(key), v);
    gtk_widget_add_controller(v->card, keys);
    show_panel(v);
}

static GtkWidget *code_view(Preview *v, const char *text) {
    g_autoptr(GtkSourceBuffer) buffer = gtk_source_buffer_new(NULL);
    gtk_text_buffer_set_enable_undo(GTK_TEXT_BUFFER(buffer), FALSE);
    gtk_source_buffer_set_highlight_matching_brackets(buffer, FALSE);
    const char *language = file_language(v->name);
    if (language && !v->truncated && g_bytes_get_size(v->bytes) <= 256 * 1024) {
        GtkSourceLanguage *lang = gtk_source_language_manager_get_language(
            gtk_source_language_manager_get_default(), language);
        if (lang) gtk_source_buffer_set_language(buffer, lang);
    }
    gboolean dark = adw_style_manager_get_dark(adw_style_manager_get_default());
    gtk_source_buffer_set_style_scheme(
        buffer, gtk_source_style_scheme_manager_get_scheme(gtk_source_style_scheme_manager_get_default(),
                                                           dark ? "Adwaita-dark" : "Adwaita"));
    gtk_text_buffer_set_text(GTK_TEXT_BUFFER(buffer), text, -1);
    GtkTextView *view = GTK_TEXT_VIEW(gtk_source_view_new_with_buffer(buffer));
    gtk_text_view_set_editable(view, FALSE);
    gtk_text_view_set_cursor_visible(view, FALSE);
    gtk_text_view_set_monospace(view, TRUE);
    gtk_text_view_set_wrap_mode(view, GTK_WRAP_WORD_CHAR);
    gtk_text_view_set_left_margin(view, 12);
    gtk_text_view_set_right_margin(view, 12);
    gtk_text_view_set_top_margin(view, 12);
    gtk_text_view_set_bottom_margin(view, 12);
    return GTK_WIDGET(view);
}

static void update_page(Preview *v) {
    char text[48];
    g_snprintf(text, sizeof text, "Page %u of %u", v->page, v->pdf.pages);
    gtk_label_set_text(GTK_LABEL(v->number), text);
    gtk_widget_set_sensitive(v->previous, v->page > 1);
    gtk_widget_set_sensitive(v->next, v->page < v->pdf.pages);
}
static void render_page(GTask *task, gpointer source, gpointer data, GCancellable *stop) {
    Preview *v = data;
    g_autoptr(GError) err = NULL;
    GdkTexture *texture = pdf_render(&v->pdf, v->page, 1650, stop, &err);
    if (texture)
        g_task_return_pointer(task, texture, g_object_unref);
    else
        g_task_return_error(task, g_steal_pointer(&err));
}
static void rendered_page(GObject *obj, GAsyncResult *res, gpointer data) {
    Preview *v = data;
    g_autoptr(GError) err = NULL;
    g_autoptr(GdkTexture) tex = g_task_propagate_pointer(G_TASK(res), &err);
    if (tex && !v->closed) {
        gtk_picture_set_paintable(GTK_PICTURE(v->picture), GDK_PAINTABLE(tex));
        update_page(v);
    } else if (!v->closed)
        pane_alert(v->pane, err->message);
    preview_unref(v);
}
static void turn(Preview *v, GtkWidget *button) {
    gtk_widget_set_sensitive(v->previous, FALSE);
    gtk_widget_set_sensitive(v->next, FALSE);
    v->page += button == v->next ? 1 : -1;
    g_autoptr(GTask) task = g_task_new(NULL, v->stop, rendered_page, preview_ref(v));
    g_task_set_task_data(task, v, NULL);
    g_task_run_in_thread(task, render_page);
}

static gboolean load(Preview *v, GError **error) {
    if (v->kind == FORMULA) return TRUE;
    gboolean relative = *v->input != '/' && !g_str_has_prefix(v->input, "~/");
    if (!v->local && !session_resolve(&v->session, relative && !v->pwd, v->stop, error)) return FALSE;
    gboolean stream = v->kind == AUDIO || v->kind == VIDEO;
    gboolean text = v->kind == TEXT || v->kind == MARKDOWN || v->kind == CODE;
    gsize limit = text ? (v->kind == MARKDOWN ? 4 : 1) * 1024 * 1024 : MEDIA_LIMIT;
    if (*v->session.alias) {
        v->remote = remote_open(&v->session, v->input, v->stop, error);
        if (!v->remote) return FALSE;
        v->path = g_strdup(remote_path(v->remote));
        if (!stream) {
            guint64 size = remote_size(v->remote);
            if (size > limit && !text) {
                g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED,
                                    "File exceeds preview size limit");
                return FALSE;
            }
            v->truncated = size > limit;
            gsize n = MIN(limit, size);
            g_autofree char *buf = g_malloc(n + 1);
            if (remote_read(v->remote, 0, buf, n, error) < 0) return FALSE;
            // A static preview must not hold the SSH master open after logout.
            g_clear_pointer(&v->remote, remote_free);
            buf[n] = 0;
            v->bytes = g_bytes_new_take(g_steal_pointer(&buf), n);
        }
        if (!session_check(&v->session, v->stop, error)) return FALSE;
    } else {
        const char *base = v->pwd ? v->pwd : v->session.cwd;
        if (relative && (!base || *base != '/')) {
            g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED, "Current directory unavailable");
            return FALSE;
        }
        v->path = relative           ? g_build_filename(base, v->input, NULL)
                  : *v->input == '~' ? g_build_filename(g_get_home_dir(), v->input + 2, NULL)
                                     : g_strdup(v->input);
        if (stream) {
            if (!g_file_test(v->path, G_FILE_TEST_IS_REGULAR)) {
                g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED, "Choose a regular file");
                return FALSE;
            }
        } else if (v->kind != PDF) {
            v->bytes = read_file(v->path, NULL, limit, text, &v->truncated, v->stop, error);
            if (!v->bytes) return FALSE;
        }
    }
    if (text) {
        gsize len;
        const char *s = g_bytes_get_data(v->bytes, &len);
        const char *end;
        if (!g_utf8_validate(s, len, &end)) {
            if (v->truncated && len - (end - s) < 4 &&
                g_utf8_get_char_validated(end, len - (end - s)) == (gunichar)-2) {
                char *copy = g_strndup(s, end - s);
                g_bytes_unref(v->bytes);
                v->bytes = g_bytes_new_take(copy, strlen(copy));
            } else {
                g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_INVALID_DATA,
                                    "Choose a UTF-8 text file");
                return FALSE;
            }
        }
    } else if (v->kind == IMAGE) {
        if (!image_decode(&v->image, v->bytes, 860, 590, v->stop, error)) return FALSE;
        if (v->image.animation || MAX(v->image.width, v->image.height) <= texture_edge(v->image.texture))
            g_clear_pointer(&v->bytes, g_bytes_unref);
    } else if (v->kind == PDF) {
        v->page = 1;
        v->image.texture = pdf_open(&v->pdf, v->path, v->bytes, 1650, v->stop, error);
        g_clear_pointer(&v->bytes, g_bytes_unref);
        if (!v->image.texture) return FALSE;
    }
    return TRUE;
}
static void worker(GTask *task, gpointer obj, gpointer data, GCancellable *stop) {
    g_autoptr(GError) err = NULL;
    if (load(data, &err))
        g_task_return_boolean(task, TRUE);
    else
        g_task_return_error(task, g_steal_pointer(&err));
}
static void loaded(GObject *obj, GAsyncResult *res, gpointer data) {
    Preview *v = data;
    g_autoptr(GError) err = NULL;
    gboolean ok = g_task_propagate_boolean(G_TASK(res), &err);
    if (v->closed) goto end;
    if (!pane_root(v->pane) || (!v->explicit_link && (!pane_focused(v->pane) || !ok))) {
        preview_close(v->pane);
        goto end;
    }
    if (!v->card) build(v);
    if (!ok) {
        preview_error(v, err->message);
        goto end;
    }
    v->loaded = TRUE;
    if (*v->session.alias) gtk_label_set_text(GTK_LABEL(v->subtitle), session_host(&v->session));
    if (v->kind == PDF) {
        v->picture = gtk_picture_new_for_paintable(GDK_PAINTABLE(v->image.texture));
        g_clear_object(&v->image.texture);
        preview_replace(v, v->picture);
        v->previous =
            icon_button(v->controls, "go-previous-symbolic", "Previous page", G_CALLBACK(turn), v);
        v->number = gtk_label_new("");
        gtk_box_append(GTK_BOX(v->controls), v->number);
        v->next = icon_button(v->controls, "go-next-symbolic", "Next page", G_CALLBACK(turn), v);
        update_page(v);
    } else if (v->kind == IMAGE || v->kind == AUDIO || v->kind == VIDEO)
        preview_media(v);
    else {
        const char *text = v->kind == FORMULA ? v->input : g_bytes_get_data(v->bytes, NULL);
        GtkWidget *view = v->kind == CODE ? code_view(v, text)
                                          : document_view(v->kind == MARKDOWN ? "markdown"
                                                          : v->kind == TEXT   ? "text"
                                                                              : "formula",
                                                          text, v->path, &v->session);
        if (v->kind == MARKDOWN) {
            GtkWidget *column = adw_clamp_scrollable_new();
            adw_clamp_scrollable_set_maximum_size(ADW_CLAMP_SCROLLABLE(column), 940);
            adw_clamp_scrollable_set_child(ADW_CLAMP_SCROLLABLE(column), view);
            gtk_widget_add_css_class(column, "view");
            view = column;
        }
        preview_replace(v, scroller(view));
        if (v->truncated) {
            GtkWidget *notice = gtk_label_new("Preview truncated — save a copy for the complete file");
            gtk_widget_add_css_class(notice, "dim-label");
            gtk_box_append(GTK_BOX(v->content), notice);
        }
        g_clear_pointer(&v->bytes, g_bytes_unref);
    }
    buttons(v);
end:
    preview_unref(v);
}
void preview_open(Pane *p, const char *path, Kind kind, gboolean local, gboolean explicit_link) {
    if (kind == HIDDEN || p->closed || !pane_root(p) || !gtk_widget_get_mapped(p->render)) return;
    for (GList *it = panes; it; it = it->next)
        preview_close(it->data);
    Preview *v = p->preview = g_atomic_rc_box_new0(Preview);
    v->pane = pane_ref(p);
    v->stop = g_cancellable_new();
    v->session = session_copy(&p->session);
    v->input = g_strdup(path);
    v->name = kind == FORMULA ? g_strdup("Formula") : g_path_get_basename(path);
    v->kind = kind;
    v->explicit_link = explicit_link;
    v->local = local;
    g_object_get(p->surface, "pwd", &v->pwd, NULL);
    anchor_panels(v);
    if (explicit_link) build(v);
    g_autoptr(GTask) task = g_task_new(NULL, v->stop, loaded, preview_ref(v));
    g_task_set_task_data(task, v, NULL);
    g_task_run_in_thread(task, worker);
}
