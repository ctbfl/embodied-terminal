#include "desktop.h"
#include <glib/gstdio.h>

typedef enum { CHECK, AVAILABLE, DOWNLOADED, INSTALLED, CURRENT } State;
typedef struct {
    GtkWidget *window, *heading, *detail, *download, *action, *close;
    GCancellable *cancel;
    char *preference, *latest;
    State state;
} Updates;
static Updates ui;

static char *flatpak(const char *scope, const char *op, const char *const *args, GCancellable *cancel,
                     GError **error) {
    const char *argv[16] = {"/usr/bin/flatpak", op, scope};
    for (guint i = 0; args[i]; i++)
        argv[3 + i] = args[i];
    char *s = host_command(argv, cancel, error);
    return s ? g_strstrip(s) : NULL;
}

static gboolean signed_remote(const char *output, const char *origin) {
    if (!*origin || *origin == '-') return FALSE;
    g_auto(GStrv) lines = g_strsplit(output, "\n", -1);
    for (char **line = lines; *line; line++) {
        g_auto(GStrv) fields = g_strsplit(*line, "\t", 2);
        if (strcmp(fields[0], origin) || !fields[1]) continue;
        g_auto(GStrv) options = g_strsplit(fields[1], ",", -1);
        for (char **it = options; *it; it++) {
            const char *s = g_strstrip(*it);
            if (!strcmp(s, "disabled") || !strcmp(s, "no-gpg-verify")) return FALSE;
        }
        return TRUE;
    }
    return FALSE;
}

typedef struct {
    char *revision;
    gboolean download;
    State state;
} UpdateRequest;
static void release(gpointer data) {
    UpdateRequest *r = data;
    g_free(r->revision);
    g_free(r);
}
static gboolean check(UpdateRequest *r, GCancellable *cancel, GError **error) {
    g_autoptr(GKeyFile) metadata = g_key_file_new();
    if (!g_key_file_load_from_file(metadata, "/.flatpak-info", 0, error)) return FALSE;
    g_autofree char *app = g_key_file_get_string(metadata, "Application", "name", NULL);
    g_autofree char *arch = g_key_file_get_string(metadata, "Instance", "arch", NULL);
    g_autofree char *branch = g_key_file_get_string(metadata, "Instance", "branch", NULL);
    g_autofree char *path = g_key_file_get_string(metadata, "Instance", "app-path", NULL);
    g_autofree char *running = g_key_file_get_string(metadata, "Instance", "app-commit", NULL);
    if (!app || !arch || !branch || !path || !running ||
        (strcmp(app, "dev.embodied.terminal") && strcmp(app, "dev.embodied.terminal-debug"))) {
        g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED,
                            "This build has no configured update channel.");
        return FALSE;
    }
    const char *scope = g_str_has_prefix(path, "/var/lib/flatpak/") ? "--system" : "--user";
    g_autofree char *ref = g_strdup_printf("app/%s/%s/%s", app, arch, branch);
    const char *origin_args[] = {"--show-origin", ref, NULL};
    g_autofree char *origin = flatpak(scope, "info", origin_args, cancel, error);
    if (!origin) return FALSE;
    const char *remote_args[] = {"--show-disabled", "--columns=name,options", NULL};
    g_autofree char *remotes = flatpak(scope, "remotes", remote_args, cancel, error);
    if (!remotes) return FALSE;
    if (!signed_remote(remotes, origin)) {
        g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED,
                            "No enabled, signed update source is configured.");
        return FALSE;
    }
    const char *query[] = {"--show-commit", origin, ref, NULL};
    g_autofree char *latest = flatpak(scope, "remote-info", query, cancel, error);
    if (!latest) return FALSE;
    if (strlen(latest) != 64 || strspn(latest, "0123456789abcdef") != 64 ||
        (r->revision && strcmp(latest, r->revision))) {
        g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED,
                            "Invalid or changed revision. Check for updates again.");
        return FALSE;
    }
    const char *installed_args[] = {"--show-commit", ref, NULL};
    g_autofree char *installed = flatpak(scope, "info", installed_args, cancel, error);
    if (!installed) return FALSE;
    if (!strcmp(installed, latest))
        r->state = strcmp(installed, running) ? INSTALLED : CURRENT;
    else if (!r->revision) {
        r->revision = g_steal_pointer(&latest);
        r->state = AVAILABLE;
    } else {
        g_autofree char *commit = g_strconcat("--commit=", latest, NULL);
        const char *args[] = {"--noninteractive",
                              "--no-related",
                              commit,
                              r->download ? "--no-deploy" : ref,
                              r->download ? ref : NULL,
                              NULL};
        g_autofree char *out = flatpak(scope, "update", args, cancel, error);
        if (!out) return FALSE;
        if (r->download)
            r->state = DOWNLOADED;
        else {
            g_autofree char *after = flatpak(scope, "info", installed_args, cancel, error);
            if (!after) return FALSE;
            if (strcmp(after, latest)) {
                g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED,
                                    "Flatpak did not deploy the selected revision.");
                return FALSE;
            }
            r->state = INSTALLED;
        }
    }
    return TRUE;
}
static void work(GTask *task, gpointer source, gpointer data, GCancellable *cancel) {
    g_autoptr(GError) error = NULL;
    if (!check(data, cancel, &error))
        g_task_return_error(task, g_steal_pointer(&error));
    else
        g_task_return_boolean(task, TRUE);
}
static void action_label(void) {
    const char *name = "Check Again";
    if (ui.state == DOWNLOADED) name = "Install";
    if (ui.state == AVAILABLE)
        name = gtk_check_button_get_active(GTK_CHECK_BUTTON(ui.download)) ? "Download" : "Install";
    gtk_button_set_label(GTK_BUTTON(ui.action), name);
}
static void finished(GObject *obj, GAsyncResult *res, gpointer data) {
    UpdateRequest *r = g_task_get_task_data(G_TASK(res));
    g_autoptr(GError) err = NULL;
    gboolean ok = g_task_propagate_boolean(G_TASK(res), &err);
    ui.state = ok ? r->state : CHECK;
    g_free(ui.latest);
    ui.latest = g_steal_pointer(&r->revision);
    g_clear_object(&ui.cancel);
    const char *titles[] = {"Unable to check or update", "An update is available", "Download complete",
                            "Update installed", "Embodied Terminal is up to date"};
    gtk_label_set_text(GTK_LABEL(ui.heading), titles[ui.state]);
    gtk_label_set_text(
        GTK_LABEL(ui.detail),
        err ? err->message
        : ui.state == INSTALLED
            ? "Open the updated app separately. Quit this version when your work is saved."
        : ui.latest ? ui.latest
                    : "");
    action_label();
    gtk_widget_set_visible(ui.action, TRUE);
    gtk_widget_set_sensitive(ui.download, TRUE);
    gtk_button_set_label(GTK_BUTTON(ui.close), "Close");
}
static void start(void) {
    if (ui.cancel) return;
    UpdateRequest *r = g_new0(UpdateRequest, 1);
    if (ui.state == AVAILABLE || ui.state == DOWNLOADED) r->revision = g_strdup(ui.latest);
    r->download = ui.state == AVAILABLE && gtk_check_button_get_active(GTK_CHECK_BUTTON(ui.download));
    gtk_label_set_text(GTK_LABEL(ui.heading), !r->revision  ? "Checking for updates…"
                                              : r->download ? "Downloading…"
                                                            : "Installing…");
    gtk_label_set_text(GTK_LABEL(ui.detail), "");
    gtk_widget_set_visible(ui.action, FALSE);
    gtk_widget_set_sensitive(ui.download, FALSE);
    gtk_button_set_label(GTK_BUTTON(ui.close), "Cancel");
    ui.cancel = g_cancellable_new();
    g_autoptr(GTask) task = g_task_new(NULL, ui.cancel, finished, NULL);
    g_task_set_task_data(task, r, release);
    g_task_run_in_thread(task, work);
}
static gboolean close_request(void) {
    if (!ui.cancel) return FALSE;
    g_cancellable_cancel(ui.cancel);
    return TRUE;
}
static void preference(GtkCheckButton *button) {
    g_autofree char *dir = g_path_get_dirname(ui.preference);
    gboolean active = gtk_check_button_get_active(button);
    if (g_mkdir_with_parents(dir, 0700) < 0 ||
        (active ? !g_file_set_contents(ui.preference, "", 0, NULL) : g_remove(ui.preference) < 0))
        gtk_label_set_text(GTK_LABEL(ui.detail), "Could not save the update preference");
    action_label();
}
void updates_present(void) {
    if (!ui.window) {
        ui.window = gtk_window_new();
        GtkWindow *w = GTK_WINDOW(ui.window);
        gtk_window_set_title(w, "Embodied Terminal Updates");
        gtk_window_set_default_size(w, 430, -1);
        gtk_window_set_hide_on_close(w, TRUE);
        g_signal_connect(w, "close-request", G_CALLBACK(close_request), NULL);
        GtkBox *box = GTK_BOX(gtk_box_new(GTK_ORIENTATION_VERTICAL, 16));
        margins(GTK_WIDGET(box), 24, 24);
        gtk_window_set_child(w, GTK_WIDGET(box));
        ui.heading = label_new("Embodied Terminal");
        gtk_widget_add_css_class(ui.heading, "title-2");
        ui.detail = label_new("");
        gtk_label_set_wrap(GTK_LABEL(ui.detail), TRUE);
        gtk_label_set_wrap_mode(GTK_LABEL(ui.detail), PANGO_WRAP_WORD_CHAR);
        ui.preference =
            g_build_filename(g_get_user_config_dir(), "embodied-terminal", "download-only", NULL);
        ui.download = gtk_check_button_new_with_label("Download first and ask before installing");
        gtk_check_button_set_active(GTK_CHECK_BUTTON(ui.download),
                                    g_file_test(ui.preference, G_FILE_TEST_EXISTS));
        g_signal_connect(ui.download, "toggled", G_CALLBACK(preference), NULL);
        gtk_box_append(box, ui.heading);
        gtk_box_append(box, ui.detail);
        gtk_box_append(box, ui.download);
        GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
        gtk_widget_set_halign(row, GTK_ALIGN_END);
        gtk_box_append(box, row);
        ui.close = gtk_button_new_with_label("Close");
        ui.action = gtk_button_new_with_label("Check Again");
        gtk_widget_add_css_class(ui.action, "suggested-action");
        g_signal_connect_swapped(ui.close, "clicked", G_CALLBACK(gtk_window_close), w);
        g_signal_connect(ui.action, "clicked", G_CALLBACK(start), NULL);
        gtk_box_append(GTK_BOX(row), ui.close);
        gtk_box_append(GTK_BOX(row), ui.action);
    }
    gtk_window_present(GTK_WINDOW(ui.window));
    if (ui.cancel) return;
    if (!g_file_test("/.flatpak-info", G_FILE_TEST_EXISTS)) {
        gtk_label_set_text(GTK_LABEL(ui.heading), "Updates are managed by your package manager");
        gtk_label_set_text(GTK_LABEL(ui.detail),
                           "For a local .deb installation, install a newer package with APT.");
        gtk_widget_set_visible(ui.action, FALSE);
        gtk_widget_set_visible(ui.download, FALSE);
        return;
    }
    ui.state = CHECK;
    start();
}
