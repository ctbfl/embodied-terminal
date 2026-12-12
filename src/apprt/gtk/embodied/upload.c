#include "desktop.h"

typedef enum { LOOKUP, SUGGEST, SEND } Operation;
typedef struct {
    Pane *pane;
    Session target;
    GtkWidget *window, *heading, *names, *entry, *complete, *list, *matches, *status, *progress,
        *results, *copy, *stop, *send;
    GPtrArray *files;
    GString *uploaded;
    char *cwd, *folder, *text;
    GCancellable *cancel;
    Operation op;
    guint completed;
    gboolean closed;
} Upload;

static void free_upload(gpointer data) {
    Upload *u = data;
    pane_unref(u->pane);
    session_clear(&u->target);
    g_ptr_array_unref(u->files);
    g_string_free(u->uploaded, TRUE);
    g_free(u->cwd);
    g_free(u->folder);
    g_free(u->text);
}
static void release(gpointer data) {
    g_atomic_rc_box_release_full(data, free_upload);
}
static void dismissed(gpointer data) {
    Upload *u = data;
    u->closed = TRUE;
    if (u->cancel) g_cancellable_cancel(u->cancel);
    release(u);
}
static void controls(Upload *u) {
    gboolean pending = u->completed < u->files->len;
    gboolean ready = !u->cancel && *u->target.alias && pending;
    gtk_widget_set_sensitive(u->send, ready && *gtk_editable_get_text(GTK_EDITABLE(u->entry)));
    gtk_widget_set_sensitive(u->complete, ready);
    gtk_widget_set_sensitive(u->entry, !u->cancel && pending);
    gtk_button_set_label(GTK_BUTTON(u->stop), u->cancel && u->op == SEND ? "Stop"
                                              : pending                  ? "Cancel"
                                                                         : "Done");
}
static void changed(GtkEditable *entry, Upload *u) {
    gtk_widget_set_visible(u->matches, FALSE);
    const char *path = gtk_editable_get_text(entry);
    const char *msg = !*path ? "Current folder unavailable. Enter an absolute path or ~/folder."
                      : !g_strcmp0(path, u->cwd)               ? "Current shell directory"
                      : !g_strcmp0(path, u->pane->destination) ? "Last successful upload folder"
                                                               : "Custom destination";
    gtk_label_set_text(GTK_LABEL(u->status), msg);
    controls(u);
}
static void set_path(Upload *u, const char *path) {
    gtk_editable_set_text(GTK_EDITABLE(u->entry), path ? path : "");
    gtk_editable_set_position(GTK_EDITABLE(u->entry), -1);
    changed(GTK_EDITABLE(u->entry), u);
}
static void list_files(Upload *u) {
    g_autoptr(GString) files = g_string_new(NULL);
    for (guint i = u->completed; i < u->files->len; i++) {
        g_autofree char *name = g_path_get_basename(u->files->pdata[i]);
        if (files->len) g_string_append_c(files, '\n');
        g_string_append(files, name);
    }
    gtk_label_set_text(GTK_LABEL(u->names), files->str);
}
typedef struct {
    Upload *upload;
    guint index;
    double fraction;
    char *path;
} Notice;
static gboolean notify(gpointer data) {
    Notice *n = data;
    Upload *u = n->upload;
    if (!u->closed) {
        gtk_progress_bar_set_fraction(GTK_PROGRESS_BAR(u->progress), n->fraction);
        if (n->path) {
            g_free(u->pane->last_session);
            u->pane->last_session = g_strdup(u->target.id);
            g_free(u->pane->destination);
            u->pane->destination = g_strdup(u->folder);
            if (u->uploaded->len) g_string_append_c(u->uploaded, '\n');
            g_string_append(u->uploaded, n->path);
            gtk_label_set_text(GTK_LABEL(u->results), u->uploaded->str);
            gtk_widget_set_visible(u->copy, TRUE);
            u->completed = n->index + 1;
            list_files(u);
        } else {
            g_autofree char *name = g_path_get_basename(u->files->pdata[n->index]);
            g_autofree char *text = g_strdup_printf("%u of %u    %s", n->index + 1, u->files->len, name);
            gtk_progress_bar_set_text(GTK_PROGRESS_BAR(u->progress), text);
        }
    }
    release(u);
    g_free(n->path);
    g_free(n);
    return G_SOURCE_REMOVE;
}
typedef struct {
    Upload *upload;
    guint index;
    gint64 updated;
} Batch;
static void post(Batch *batch, double fraction, char *path) {
    Notice *n = g_new(Notice, 1);
    n->upload = g_atomic_rc_box_acquire(batch->upload);
    n->index = batch->index;
    n->fraction = (batch->index + fraction) / batch->upload->files->len;
    n->path = path;
    g_main_context_invoke(NULL, notify, n);
}
static void progress(guint64 sent, guint64 size, gpointer data) {
    Batch *batch = data;
    gint64 now = g_get_monotonic_time();
    if (now - batch->updated < 80000) return;
    batch->updated = now;
    post(batch, (double)sent / size, NULL);
}
static void worker(GTask *task, gpointer source, gpointer data, GCancellable *cancel) {
    Upload *u = data;
    g_autoptr(GError) error = NULL;
    if (u->op == LOOKUP && !session_resolve(&u->target, FALSE, cancel, &error)) {
        g_task_return_error(task, g_steal_pointer(&error));
        return;
    }
    g_autoptr(Channel) c = channel_open(&u->target, FALSE, cancel, &error);
    if (c && u->op == LOOKUP) u->cwd = channel_cwd(c, &error);
    if (c && u->op == SUGGEST) {
        GPtrArray *paths = channel_complete(c, u->text, u->cwd, &error);
        if (paths) {
            g_task_return_pointer(task, paths, (GDestroyNotify)g_ptr_array_unref);
            return;
        }
    }
    if (c && u->op == SEND) {
        u->folder = channel_folder(c, u->text, u->cwd, &error);
        if (u->folder) {
            Batch batch = {u, u->completed, 0};
            for (; batch.index < u->files->len; batch.index++) {
                char *path =
                    channel_upload(c, u->files->pdata[batch.index], u->folder, progress, &batch, &error);
                if (!path) break;
                post(&batch, 1, path);
            }
        }
    }
    if (error)
        g_task_return_error(task, g_steal_pointer(&error));
    else
        g_task_return_pointer(task, NULL, NULL);
}
static void done(GObject *obj, GAsyncResult *res, gpointer data) {
    Upload *u = data;
    g_autoptr(GError) error = NULL;
    g_autoptr(GPtrArray) paths = g_task_propagate_pointer(G_TASK(res), &error);
    g_clear_object(&u->cancel);
    if (u->closed) return;
    if (error) {
        if (u->op == LOOKUP) {
            u->target.alias[0] = 0;
            gtk_label_set_text(GTK_LABEL(u->heading), "Upload unavailable");
        }
        if (u->op == SEND) {
            gtk_button_set_label(GTK_BUTTON(u->send), "Retry Remaining");
            gtk_widget_set_visible(u->progress, FALSE);
        }
        gtk_label_set_text(GTK_LABEL(u->status), error->message);
    } else if (u->op == LOOKUP) {
        g_autofree char *caption = g_strdup_printf("Upload to %s", session_host(&u->target));
        gtk_label_set_text(GTK_LABEL(u->heading), caption);
        const char *last = !g_strcmp0(u->pane->last_session, u->target.id) ? u->pane->destination : NULL;
        set_path(u, u->cwd ? u->cwd : last);
        gtk_entry_grab_focus_without_selecting(GTK_ENTRY(u->entry));
    } else if (u->op == SUGGEST) {
        gtk_list_box_remove_all(GTK_LIST_BOX(u->list));
        if (paths->len == 1)
            set_path(u, paths->pdata[0]);
        else if (paths->len) {
            for (guint i = 0; i < MIN(paths->len, 200); i++) {
                GtkWidget *label = label_new(paths->pdata[i]);
                gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_START);
                gtk_list_box_append(GTK_LIST_BOX(u->list), label);
            }
            gtk_widget_set_visible(u->matches, TRUE);
            g_autofree char *text =
                g_strdup_printf("Showing %u of %u folders", MIN(paths->len, 200), paths->len);
            gtk_label_set_text(GTK_LABEL(u->status), text);
        } else
            gtk_label_set_text(GTK_LABEL(u->status), "No matching folders");
        gtk_entry_grab_focus_without_selecting(GTK_ENTRY(u->entry));
    } else {
        gtk_progress_bar_set_fraction(GTK_PROGRESS_BAR(u->progress), 1);
        gtk_progress_bar_set_text(GTK_PROGRESS_BAR(u->progress), "Upload complete");
        g_autofree char *msg =
            g_strdup_printf("Uploaded %u to %s", u->files->len, session_host(&u->target));
        gtk_label_set_text(GTK_LABEL(u->status), msg);
        gtk_widget_set_visible(u->send, FALSE);
    }
    controls(u);
}
static void run(Upload *u, Operation op) {
    if (u->cancel) return;
    u->op = op;
    u->cancel = g_cancellable_new();
    gtk_widget_set_visible(u->matches, FALSE);
    gtk_widget_set_visible(u->progress, op == SEND);
    g_free(u->folder);
    u->folder = NULL;
    g_free(u->text);
    u->text = g_strdup(gtk_editable_get_text(GTK_EDITABLE(u->entry)));
    controls(u);
    g_autoptr(GTask) task = g_task_new(NULL, u->cancel, done, u);
    g_task_set_task_data(task, g_atomic_rc_box_acquire(u), release);
    g_task_run_in_thread(task, worker);
}
static void suggest(Upload *u) {
    run(u, SUGGEST);
}
static void start(Upload *u) {
    run(u, SEND);
}
static void copy_paths(Upload *u) {
    if (!u->pane->closed) gdk_clipboard_set_text(u->pane->clipboard, u->uploaded->str);
}
static gboolean close_upload(GtkWindow *w, Upload *u) {
    if (u->cancel) {
        g_cancellable_cancel(u->cancel);
        if (u->op == SEND) {
            gtk_label_set_text(GTK_LABEL(u->status), "Stopping transfer…");
            return TRUE;
        }
    }
    u->closed = TRUE;
    return FALSE;
}
static void accept(GtkListBox *list, GtkListBoxRow *row, Upload *u) {
    set_path(u, gtk_label_get_text(GTK_LABEL(gtk_list_box_row_get_child(row))));
}
static gboolean key(GtkEventControllerKey *controller, guint keyval, guint keycode, GdkModifierType mods,
                    Upload *u) {
    if (keyval == GDK_KEY_Tab) {
        suggest(u);
        return TRUE;
    }
    if (gtk_widget_get_visible(u->matches)) {
        GtkListBox *list = GTK_LIST_BOX(u->list);
        GtkListBoxRow *row = gtk_list_box_get_selected_row(list);
        if (keyval == GDK_KEY_Return && row)
            accept(list, row, u);
        else if (keyval == GDK_KEY_Escape)
            gtk_widget_set_visible(u->matches, FALSE);
        else if (keyval == GDK_KEY_Up || keyval == GDK_KEY_Down) {
            int i = row ? gtk_list_box_row_get_index(row) : -1;
            GtkListBoxRow *next =
                gtk_list_box_get_row_at_index(list, MAX(0, i + (keyval == GDK_KEY_Down ? 1 : -1)));
            if (next) {
                gtk_list_box_select_row(list, next);
                GtkAllocation a;
                gtk_widget_get_allocation(GTK_WIDGET(next), &a);
                gtk_adjustment_clamp_page(
                    gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(u->matches)), a.y,
                    a.y + a.height);
            }
        } else
            return FALSE;
        return TRUE;
    }
    if (keyval != GDK_KEY_Escape) return FALSE;
    gtk_window_close(GTK_WINDOW(u->window));
    return TRUE;
}

static GtkWidget *button(GtkWidget *box, const char *text, GCallback click, gpointer data) {
    GtkWidget *b = gtk_button_new_with_label(text);
    gtk_box_append(GTK_BOX(box), b);
    g_signal_connect_swapped(b, "clicked", click, data);
    return b;
}
static GtkWidget *scroll(GtkWidget *widget, int height) {
    GtkWidget *wrap = scroller(widget);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(wrap), TRUE);
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(wrap), height);
    return wrap;
}
void upload_files(Pane *p, GPtrArray *files) {
    if (!files->len) return;
    for (guint i = 0; i < files->len; i++) {
        if (!files->pdata[i]) {
            pane_alert(p, "Choose regular local files to upload");
            return;
        }
    }
    Upload *u = g_atomic_rc_box_new0(Upload);
    u->pane = pane_ref(p);
    u->target = session_copy(&p->session);
    u->files = g_ptr_array_ref(files);
    u->uploaded = g_string_new(NULL);
    u->window = gtk_window_new();
    GtkWindow *w = GTK_WINDOW(u->window);
    gtk_window_set_modal(w, TRUE);
    gtk_window_set_title(w, "Upload Files");
    gtk_window_set_default_size(w, 515, -1);
    gtk_window_set_transient_for(w, pane_root(p));
    gtk_window_set_destroy_with_parent(w, TRUE);
    g_object_set_data_full(G_OBJECT(w), "upload", u, dismissed);
    g_signal_connect(w, "close-request", G_CALLBACK(close_upload), u);
    GtkBox *box = GTK_BOX(gtk_box_new(GTK_ORIENTATION_VERTICAL, 12));
    margins(GTK_WIDGET(box), 20, 18);
    gtk_window_set_child(w, GTK_WIDGET(box));
    u->heading = label_new("Checking SSH destination…");
    gtk_widget_add_css_class(u->heading, "title-3");
    gtk_box_append(box, u->heading);
    u->names = label_new("");
    list_files(u);
    gtk_box_append(box, scroll(u->names, 100));
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_box_append(box, row);
    u->entry = gtk_entry_new();
    gtk_widget_set_hexpand(u->entry, TRUE);
    gtk_entry_set_placeholder_text(GTK_ENTRY(u->entry), "Remote folder, for example ~/results");
    gtk_box_append(GTK_BOX(row), u->entry);
    u->complete = button(row, "Complete Path", G_CALLBACK(suggest), u);
    u->list = gtk_list_box_new();
    u->matches = scroll(u->list, 170);
    gtk_box_append(box, u->matches);
    g_signal_connect(u->list, "row-activated", G_CALLBACK(accept), u);
    u->status = label_new("");
    gtk_widget_add_css_class(u->status, "dim-label");
    gtk_box_append(box, u->status);
    u->progress = gtk_progress_bar_new();
    gtk_progress_bar_set_show_text(GTK_PROGRESS_BAR(u->progress), TRUE);
    gtk_box_append(box, u->progress);
    u->results = label_new("");
    gtk_box_append(box, scroll(u->results, 130));
    GtkWidget *labels[] = {u->names, u->results, u->status};
    for (guint i = 0; i < G_N_ELEMENTS(labels); i++) {
        gtk_label_set_wrap(GTK_LABEL(labels[i]), TRUE);
        gtk_label_set_wrap_mode(GTK_LABEL(labels[i]), PANGO_WRAP_WORD_CHAR);
        gtk_label_set_max_width_chars(GTK_LABEL(labels[i]), 52);
        gtk_label_set_selectable(GTK_LABEL(labels[i]), TRUE);
    }
    GtkWidget *buttons = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_set_halign(buttons, GTK_ALIGN_END);
    gtk_box_append(box, buttons);
    u->copy = button(buttons, "Copy Paths", G_CALLBACK(copy_paths), u);
    gtk_widget_set_visible(u->copy, FALSE);
    u->stop = button(buttons, "Cancel", G_CALLBACK(gtk_window_close), w);
    u->send = button(buttons, "Upload", G_CALLBACK(start), u);
    gtk_widget_add_css_class(u->send, "suggested-action");
    GtkEventController *keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(key), u);
    gtk_widget_add_controller(u->entry, keys);
    g_signal_connect(u->entry, "changed", G_CALLBACK(changed), u);
    run(u, LOOKUP);
    gtk_window_present(w);
}
