// Native desktop integration. GTK owns the surface and calls detach before
// releasing its widgets. Tasks retain pane state, never the surface itself.
#include "embodied/preview.h"
#include <math.h>

GList *panes;

Pane *pane_ref(Pane *p) {
    return g_atomic_rc_box_acquire(p);
}
static void pane_free(gpointer data) {
    Pane *p = data;
    session_clear(&p->session);
    g_free(p->id);
    g_free(p->link);
    g_free(p->fg);
    g_free(p->bg);
    g_free(p->last_session);
    g_free(p->destination);
}
void pane_unref(gpointer p) {
    g_atomic_rc_box_release_full(p, pane_free);
}
GtkWindow *pane_root(Pane *p) {
    return p->closed ? NULL : GTK_WINDOW(gtk_widget_get_root(p->surface));
}
GtkOverlay *pane_overlay(Pane *p) {
    return GTK_OVERLAY(gtk_widget_get_ancestor(p->render, GTK_TYPE_OVERLAY));
}
gboolean pane_focused(Pane *p) {
    GtkWindow *root = pane_root(p);
    return root && gtk_widget_get_mapped(p->render) && gtk_window_is_active(root) &&
           gtk_widget_has_focus(p->render);
}
void pane_alert(Pane *p, const char *message) {
    if (!pane_root(p)) return;
    g_autoptr(GtkAlertDialog) dialog = gtk_alert_dialog_new("%s", message);
    gtk_alert_dialog_show(dialog, pane_root(p));
}
void margins(GtkWidget *w, int x, int y) {
    gtk_widget_set_margin_start(w, x);
    gtk_widget_set_margin_end(w, x);
    gtk_widget_set_margin_top(w, y);
    gtk_widget_set_margin_bottom(w, y);
}
GtkWidget *label_new(const char *text) {
    GtkWidget *label = gtk_label_new(text);
    gtk_label_set_xalign(GTK_LABEL(label), 0);
    gtk_widget_set_hexpand(label, TRUE);
    return label;
}
GtkWidget *scroller(GtkWidget *child) {
    GtkWidget *scroll = gtk_scrolled_window_new();
    gtk_widget_set_vexpand(scroll, TRUE);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), child);
    return scroll;
}
void set_icon(GtkWidget *button, const char *icon, const char *label) {
    gtk_button_set_icon_name(GTK_BUTTON(button), icon);
    gtk_widget_set_tooltip_text(button, label);
    gtk_accessible_update_property(GTK_ACCESSIBLE(button), GTK_ACCESSIBLE_PROPERTY_LABEL, label, -1);
}
GtkWidget *icon_button(GtkWidget *box, const char *icon, const char *label, GCallback action,
                       gpointer data) {
    GtkWidget *button = gtk_button_new();
    set_icon(button, icon, label);
    gtk_widget_set_focus_on_click(button, FALSE);
    gtk_widget_add_css_class(button, "flat");
    g_signal_connect_swapped(button, "clicked", action, data);
    gtk_box_append(GTK_BOX(box), button);
    return button;
}

static void cancel_read(Pane *p) {
    if (p->read) {
        g_cancellable_cancel(p->read);
        g_clear_object(&p->read);
    }
}
void pane_reset(Pane *p) {
    cancel_read(p);
    preview_close(p);
}
static void focus_changed(GtkWidget *w, GParamSpec *prop, Pane *p) {
    cancel_read(p);
    if (!gtk_widget_has_focus(w) && !preview_expanded(p)) preview_close(p);
}

typedef struct {
    Pane *pane;
    GCancellable *cancel;
    GInputStream *stream;
    char text[32769];
} ClipboardRead;

static void read_done(ClipboardRead *r) {
    if (r->pane->read == r->cancel) g_clear_object(&r->pane->read);
    g_clear_object(&r->stream);
    g_object_unref(r->cancel);
    pane_unref(r->pane);
    g_free(r);
}
static gboolean current(ClipboardRead *r) {
    return !g_cancellable_is_cancelled(r->cancel) && pane_focused(r->pane) && rules_automatic();
}
static void clipboard_text(GObject *object, GAsyncResult *res, gpointer data) {
    ClipboardRead *r = data;
    g_autoptr(GError) error = NULL;
    gsize n;
    if (g_input_stream_read_all_finish(r->stream, res, &n, &error) && current(r) && n < sizeof r->text &&
        g_utf8_validate(r->text, n, NULL)) {
        g_strstrip(r->text);
        if (formula(r->text))
            preview_open(r->pane, r->text, FORMULA, TRUE, FALSE);
        else {
            gboolean local;
            g_autofree char *path = selection(r->text, &local);
            if (path) preview_open(r->pane, path, rules_kind(path), local, FALSE);
        }
    }
    read_done(r);
}
static void clipboard_stream(GObject *object, GAsyncResult *res, gpointer data) {
    ClipboardRead *r = data;
    g_autoptr(GError) error = NULL;
    r->stream = gdk_clipboard_read_finish(GDK_CLIPBOARD(object), res, NULL, &error);
    if (!r->stream || !current(r)) {
        read_done(r);
        return;
    }
    g_input_stream_read_all_async(r->stream, r->text, sizeof r->text, G_PRIORITY_DEFAULT, r->cancel,
                                  clipboard_text, r);
}
static void clipboard_files(GObject *object, GAsyncResult *res, gpointer data) {
    ClipboardRead *r = data;
    g_autoptr(GError) error = NULL;
    const GValue *value = gdk_clipboard_read_value_finish(GDK_CLIPBOARD(object), res, &error);
    if (value && current(r)) {
        GSList *items = gdk_file_list_get_files(g_value_get_boxed(value));
        if (items && !items->next) {
            g_autofree char *path = g_file_get_path(items->data);
            if (path) preview_open(r->pane, path, rules_kind(path), TRUE, FALSE);
        }
    }
    read_done(r);
}
static void clipboard_changed(GdkClipboard *clipboard, gpointer unused) {
    for (GList *i = panes; i; i = i->next) {
        Pane *p = i->data;
        if (p->clipboard != clipboard) continue;
        cancel_read(p);
        if (p->preview && !p->preview->explicit_link && !p->preview->loaded) preview_close(p);
        if (p->secure || p->password || !pane_focused(p) || !rules_automatic()) continue;
        GdkContentFormats *fmt = gdk_clipboard_get_formats(clipboard);
        gboolean files = gdk_content_formats_contain_gtype(fmt, GDK_TYPE_FILE_LIST) ||
                         gdk_content_formats_contain_mime_type(fmt, "text/uri-list");
        if (!files && !gdk_content_formats_contain_gtype(fmt, G_TYPE_STRING) &&
            !gdk_content_formats_contain_mime_type(fmt, "text/plain") &&
            !gdk_content_formats_contain_mime_type(fmt, "text/plain;charset=utf-8"))
            return;
        ClipboardRead *r = g_new0(ClipboardRead, 1);
        r->pane = pane_ref(p);
        p->read = g_cancellable_new();
        r->cancel = g_object_ref(p->read);
        if (files)
            gdk_clipboard_read_value_async(clipboard, GDK_TYPE_FILE_LIST, G_PRIORITY_DEFAULT, r->cancel,
                                           clipboard_files, r);
        else {
            static const char *mimes[] = {"text/plain;charset=utf-8", "text/plain", NULL};
            gdk_clipboard_read_async(clipboard, mimes, G_PRIORITY_DEFAULT, r->cancel, clipboard_stream,
                                     r);
        }
        return;
    }
}

static gboolean needs_upload(Pane *p) {
    return strcmp(gtk_label_get_text(GTK_LABEL(p->machine)), g_get_host_name()) ||
           session_registered(&p->session);
}
static void drag_leave(GtkDropControllerMotion *controller, Pane *p) {
    if (p->hint) {
        GtkWidget *parent = gtk_widget_get_parent(p->hint);
        if (parent) gtk_overlay_remove_overlay(GTK_OVERLAY(parent), p->hint);
        g_clear_object(&p->hint);
    }
}
static void drag_enter(GtkDropControllerMotion *controller, double x, double y, Pane *p) {
    GdkDrop *drop = gtk_drop_controller_motion_get_drop(controller);
    if (!drop || p->hint || !needs_upload(p)) return;
    GdkContentFormats *formats = gdk_drop_get_formats(drop);
    if (!gdk_content_formats_contain_gtype(formats, GDK_TYPE_FILE_LIST) &&
        !gdk_content_formats_contain_mime_type(formats, "text/uri-list"))
        return;
    g_autofree char *msg = g_strdup_printf("Upload to %s    ·    Alt to paste paths",
                                           gtk_label_get_text(GTK_LABEL(p->machine)));
    p->hint = g_object_ref_sink(gtk_label_new(msg));
    gtk_widget_add_css_class(p->hint, "osd");
    gtk_widget_set_can_target(p->hint, FALSE);
    gtk_widget_set_halign(p->hint, GTK_ALIGN_CENTER);
    gtk_widget_set_valign(p->hint, GTK_ALIGN_CENTER);
    gtk_overlay_add_overlay(pane_overlay(p), p->hint);
}

int embodied_drop(Pane *p, GSList *list, GFile *single) {
    drag_leave(NULL, p);
    if (!needs_upload(p)) return FALSE;
    g_autoptr(GPtrArray) files = g_ptr_array_new_with_free_func(g_free);
    if (single) g_ptr_array_add(files, g_file_get_path(single));
    for (; list; list = list->next)
        g_ptr_array_add(files, g_file_get_path(list->data));
    upload_files(p, files);
    return TRUE;
}
static void chosen(GObject *obj, GAsyncResult *res, gpointer data) {
    Pane *p = data;
    g_autoptr(GError) error = NULL;
    g_autoptr(GListModel) list = gtk_file_dialog_open_multiple_finish(GTK_FILE_DIALOG(obj), res, &error);
    if (!p->closed && list) {
        g_autoptr(GPtrArray) files = g_ptr_array_new_with_free_func(g_free);
        for (guint i = 0; i < g_list_model_get_n_items(list); i++) {
            g_autoptr(GFile) file = g_list_model_get_item(list, i);
            g_ptr_array_add(files, g_file_get_path(file));
        }
        upload_files(p, files);
    } else if (error && !g_error_matches(error, GTK_DIALOG_ERROR, GTK_DIALOG_ERROR_DISMISSED))
        pane_alert(p, error->message);
    pane_unref(p);
}

static void track(GTask *task, gpointer source, gpointer data, GCancellable *cancel) {
    Session *s = data;
    g_autoptr(GError) err = NULL;
    if (!session_resolve(s, FALSE, cancel, &err))
        g_task_return_error(task, g_steal_pointer(&err));
    else if (!*s->alias)
        g_task_return_new_error(task, G_IO_ERROR, G_IO_ERROR_FAILED,
                                "SSH destination could not be confirmed");
    else
        g_task_return_boolean(task, TRUE);
}
static void tracked(GObject *source, GAsyncResult *res, gpointer data) {
    Pane *p = data;
    GTask *task = G_TASK(res);
    const char *shell = g_task_get_name(task);
    Session *s = g_task_get_task_data(task);
    g_autoptr(GError) error = NULL;
    if (!g_task_propagate_boolean(task, &error))
        pane_alert(p, error->message);
    else if (!p->closed && !strcmp(p->session.id, s->id)) {
        const char *report = "[[ $PWD != *[[:cntrl:]]* ]] && builtin printf "
                             "'\\033]7;ghostty-ssh-cwd://%s%s\\007' \"$__embodied_id\" \"$PWD\";";
        g_autofree char *command = NULL;
        if (!strcmp(shell, "bash"))
            command = g_strconcat(
                "__embodied_pwd() { local s=$?; ", report,
                " return \"$s\"; }; if [[ -z ${__embodied_id-} ]]; then case $(declare -p "
                "PROMPT_COMMAND 2>/dev/null) in 'declare -a '*) PROMPT_COMMAND=(__embodied_pwd "
                "\"${PROMPT_COMMAND[@]}\");; *) PROMPT_COMMAND=\"__embodied_pwd;${PROMPT_COMMAND-}\";; "
                "esac; fi; __embodied_id=",
                s->id, "; __embodied_pwd", NULL);
        else if (!strcmp(shell, "zsh"))
            command = g_strconcat("typeset -g __embodied_id=", s->id, "; __embodied_pwd() { ", report,
                                  " return 0; }; autoload -Uz add-zsh-hook; add-zsh-hook chpwd "
                                  "__embodied_pwd; add-zsh-hook precmd __embodied_pwd; __embodied_pwd",
                                  NULL);
        else
            command = g_strconcat(
                "set -g __embodied_id ", s->id,
                "; function __embodied_pwd --on-variable PWD --on-event fish_prompt; if not string "
                "match -rq '[[:cntrl:]]' -- \"$PWD\"; printf '\\033]7;ghostty-ssh-cwd://%s%s\\007' "
                "\"$__embodied_id\" \"$PWD\"; end; end; __embodied_pwd",
                NULL);
        gdk_clipboard_set_text(p->clipboard, command);
        g_autofree char *msg =
            g_strdup_printf("Tracking command copied. Run it in %s on %s.", shell, session_host(s));
        pane_alert(p, msg);
    }
    session_clear(s);
    pane_unref(p);
}

static void activate(GSimpleAction *action, GVariant *param, Pane *p) {
    const char *name = g_action_get_name(G_ACTION(action));
    if (!strcmp(name, "label")) {
        gtk_widget_grab_focus(p->title);
        gtk_editable_select_region(GTK_EDITABLE(p->title), 0, -1);
    } else if (!strcmp(name, "settings"))
        settings_present(pane_root(p));
    else if (!strcmp(name, "upload")) {
        g_autoptr(GtkFileDialog) dialog = gtk_file_dialog_new();
        gtk_file_dialog_set_title(dialog, "Upload Files");
        gtk_file_dialog_open_multiple(dialog, pane_root(p), NULL, chosen, pane_ref(p));
    } else {
        Session *snapshot = g_new(Session, 1);
        *snapshot = session_copy(&p->session);
        g_autoptr(GTask) task = g_task_new(NULL, NULL, tracked, pane_ref(p));
        g_task_set_name(task, name + 6);
        g_task_set_task_data(task, snapshot, g_free);
        g_task_run_in_thread(task, track);
    }
}

int embodied_action(const char *name) {
    if (!strcmp(name, "check_for_updates")) {
        updates_present();
        return TRUE;
    }
    gboolean toggle = !strcmp(name, "toggle_visibility");
    if (!toggle && strcmp(name, "close_all_windows")) return FALSE;
    g_autoptr(GPtrArray) windows = g_ptr_array_new_with_free_func(g_object_unref);
    gboolean hide = FALSE;
    for (GList *it = panes; it; it = it->next) {
        GtkWindow *win = pane_root(it->data);
        if (!win || g_ptr_array_find(windows, win, NULL)) continue;
        g_ptr_array_add(windows, g_object_ref(win));
        hide |= gtk_window_is_active(win);
    }
    for (guint i = 0; i < windows->len; i++) {
        GtkWindow *win = windows->pdata[i];
        if (!toggle)
            gtk_window_close(win);
        else if (hide)
            gtk_widget_set_visible(GTK_WIDGET(win), FALSE);
        else
            gtk_window_present(win);
    }
    return windows->len > 0;
}

int embodied_event(Pane *p, const char *method, const char *text, double x, double y) {
    if (!strcmp(method, "report")) return session_report(&p->session, text);
    if (!strcmp(method, "ssh_end")) {
        cancel_read(p);
        if (p->preview && !p->preview->local &&
            (!p->preview->loaded || *p->preview->session.alias))
            preview_close(p);
        g_clear_pointer(&p->session.cwd, g_free);
        p->session.id[0] = 0;
        p->session.pid = 0;
    } else if (!strcmp(method, "tty")) {
        g_free(p->session.tty);
        p->session.tty = g_strdup(text);
    } else if (!strcmp(method, "secure_input")) {
        if (!strcmp(text, "toggle"))
            p->secure = !p->secure;
        else
            p->password = !strcmp(text, "on");
        gboolean on = p->secure || p->password;
        if (on) pane_reset(p);
        gtk_widget_set_visible(p->indicator, on);
        g_object_set(p->im, "input-purpose",
                     on ? GTK_INPUT_PURPOSE_PASSWORD : GTK_INPUT_PURPOSE_FREE_FORM, "input-hints",
                     on ? GTK_INPUT_HINT_PRIVATE : GTK_INPUT_HINT_NONE, NULL);
    } else if (!strcmp(method, "foreground") || !strcmp(method, "background")) {
        char **target = method[0] == 'f' ? &p->fg : &p->bg;
        g_free(*target);
        *target = g_strdup_printf("%s: %s;", method[0] == 'f' ? "color" : "background-color", text);
        if (!p->css) {
            p->css = gtk_css_provider_new();
            gtk_style_context_add_provider(gtk_widget_get_style_context(gtk_widget_get_parent(p->title)),
                                           GTK_STYLE_PROVIDER(p->css),
                                           GTK_STYLE_PROVIDER_PRIORITY_APPLICATION + 1);
        }
        g_autofree char *style =
            g_strconcat(".pane-title-bar {", p->fg ? p->fg : "", p->bg ? p->bg : "", "}", NULL);
        gtk_css_provider_load_from_string(p->css, style);
    } else if (!strcmp(method, "selection_changed")) {
        if (p->invoke && !p->secure && !p->password) automation_selection(p);
    } else if (!strcmp(method, "detached"))
        pane_reset(p);
    else if (!strcmp(method, "press")) {
        g_clear_pointer(&p->link, g_free);
        if (g_ascii_strncasecmp(text, "file:", 5)) return FALSE;
        p->link = g_strdup(text);
        p->start_x = x;
        p->start_y = y;
    } else if (!strcmp(method, "release")) {
        g_autofree char *link = g_steal_pointer(&p->link);
        if (link && !strcmp(link, text) && hypot(x - p->start_x, y - p->start_y) <= 4) {
            g_autofree char *path = file_url(text, TRUE);
            if (path) {
                p->x = x;
                p->y = y;
                preview_open(p, path, rules_kind(path), FALSE, TRUE);
            }
        }
    } else
        return FALSE;
    return TRUE;
}

Pane *embodied_attach(GtkWidget *surface, GtkWidget *render, GtkWidget *title, GtkWidget *machine,
                      GtkIMContext *im, const char *directory, Automation invoke) {
    Pane *p = g_atomic_rc_box_new0(Pane);
    p->surface = surface;
    p->render = render;
    p->machine = machine;
    p->im = im;
    p->title = title;
    p->session.directory = g_strdup(directory);
    p->invoke = invoke;
    p->indicator = gtk_image_new_from_icon_name("changes-prevent-symbolic");
    gtk_widget_set_visible(p->indicator, FALSE);
    gtk_widget_set_tooltip_text(p->indicator, "Private input — clipboard previews paused");
    gtk_box_append(GTK_BOX(gtk_widget_get_parent(title)), p->indicator);
    panes = g_list_prepend(panes, p);
    if (invoke) {
        p->id = g_uuid_string_random();
        automation_start();
    }
    GActionMap *app = G_ACTION_MAP(g_application_get_default());
    if (!g_action_map_lookup_action(app, "embodied-updates")) {
        g_autoptr(GSimpleAction) check = g_simple_action_new("embodied-updates", NULL);
        g_signal_connect(check, "activate", G_CALLBACK(updates_present), NULL);
        g_action_map_add_action(app, G_ACTION(check));
    }
    p->clipboard = gtk_widget_get_clipboard(surface);
    if (!g_object_get_data(G_OBJECT(p->clipboard), "embodied-listener")) {
        g_signal_connect(p->clipboard, "changed", G_CALLBACK(clipboard_changed), NULL);
        g_object_set_data(G_OBJECT(p->clipboard), "embodied-listener", GINT_TO_POINTER(1));
    }
    g_signal_connect(render, "notify::has-focus", G_CALLBACK(focus_changed), p);
    g_autoptr(GSimpleActionGroup) group = g_simple_action_group_new();
    const char *names[] = {"label", "settings", "upload", "track-bash", "track-zsh", "track-fish"};
    for (guint i = 0; i < G_N_ELEMENTS(names); i++) {
        g_autoptr(GSimpleAction) action = g_simple_action_new(names[i], NULL);
        g_signal_connect(action, "activate", G_CALLBACK(activate), p);
        g_action_map_add_action(G_ACTION_MAP(group), G_ACTION(action));
    }
    gtk_widget_insert_action_group(surface, "embodied", G_ACTION_GROUP(group));
    p->drop = gtk_drop_controller_motion_new();
    g_signal_connect(p->drop, "enter", G_CALLBACK(drag_enter), p);
    g_signal_connect(p->drop, "leave", G_CALLBACK(drag_leave), p);
    gtk_widget_add_controller(surface, p->drop);
    return p;
}
void embodied_detach(Pane *p) {
    panes = g_list_remove(panes, p);
    g_signal_handlers_disconnect_by_data(p->render, p);
    gtk_widget_remove_controller(p->surface, p->drop);
    drag_leave(NULL, p);
    pane_reset(p);
    p->closed = TRUE;
    gtk_widget_insert_action_group(p->surface, "embodied", NULL);
    g_clear_object(&p->css);
    pane_unref(p);
}
