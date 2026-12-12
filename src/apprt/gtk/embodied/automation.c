// Grants belong to a unique bus connection and expire on disconnect.
#include "desktop.h"
#include <json-glib/json-glib.h>

#define CONTROL "dev.embodied.terminal.Control"
#define PATH "/dev/embodied/terminal/Control"
static GDBusConnection *bus;
static GHashTable *grants;
static gboolean pending;
static const char xml[] =
    "<node><interface name='" CONTROL "'>"
    "<method name='List'><arg type='s' direction='out'/></method>"
    "<method name='Perform'><arg type='s' direction='in'/><arg type='s' direction='in'/>"
    "<arg type='s' direction='in'/><arg type='s' direction='out'/></method>"
    "<signal name='SelectionChanged'><arg type='s'/></signal></interface></node>";

void automation_selection(Pane *p) {
    if (!grants) return;
    GHashTableIter iter;
    gpointer sender;
    g_hash_table_iter_init(&iter, grants);
    while (g_hash_table_iter_next(&iter, &sender, NULL))
        g_dbus_connection_emit_signal(bus, sender, PATH, CONTROL, "SelectionChanged",
                                      g_variant_new("(s)", p->id), NULL);
}

static void perform(GDBusMethodInvocation *call) {
    gboolean list = !strcmp(g_dbus_method_invocation_get_method_name(call), "List");
    const char *id = NULL, *op = NULL, *value = NULL;
    g_autoptr(JsonArray) items = list ? json_array_new() : NULL;
    if (!list)
        g_variant_get(g_dbus_method_invocation_get_parameters(call), "(&s&s&s)", &id, &op, &value);
    for (GList *it = panes; it; it = it->next) {
        Pane *p = it->data;
        GtkWindow *win = pane_root(p);
        if (!p->invoke || !win || (!list && strcmp(id, p->id))) continue;
        GType type = g_type_from_name("GhosttyTab");
        GtkWidget *tab = type ? gtk_widget_get_ancestor(p->surface, type) : NULL;
        AdwTabView *view = tab ? ADW_TAB_VIEW(gtk_widget_get_ancestor(tab, ADW_TYPE_TAB_VIEW)) : NULL;
        AdwTabPage *page = view ? adw_tab_view_get_page(view, tab) : NULL;
        if (list) {
            g_autofree char *title = NULL, *pwd = NULL;
            g_object_get(p->surface, "title", &title, "pwd", &pwd, NULL);
            JsonObject *obj = json_object_new();
            json_object_set_string_member(obj, "id", p->id);
            json_object_set_int_member(obj, "window",
                                       gtk_application_window_get_id(GTK_APPLICATION_WINDOW(win)));
            json_object_set_int_member(obj, "tab",
                                       page ? adw_tab_view_get_page_position(view, page) : -1);
            json_object_set_boolean_member(obj, "selected",
                                           page && adw_tab_view_get_selected_page(view) == page);
            json_object_set_boolean_member(obj, "focused", pane_focused(p));
            json_object_set_string_member(obj, "title", title ? title : "");
            if (pwd)
                json_object_set_string_member(obj, "directory", pwd);
            else
                json_object_set_null_member(obj, "directory");
            json_object_set_string_member(obj, "machine", gtk_label_get_text(GTK_LABEL(p->machine)));
            json_array_add_object_element(items, obj);
            continue;
        }
        if (p->secure || p->password) {
            g_dbus_method_invocation_return_dbus_error(call, CONTROL ".Failed",
                                                       "Private input is active");
            return;
        }
        g_autofree char *result = NULL;
        if (!strcmp(op, "focus")) {
            if (page) adw_tab_view_set_selected_page(view, page);
            gtk_window_present(win);
            gtk_widget_grab_focus(p->render);
        } else if (!strcmp(op, "title"))
            g_object_set(p->surface, "title-override", *value ? value : NULL, NULL);
        else if (!p->invoke(p->surface, op, value, &result)) {
            g_dbus_method_invocation_return_dbus_error(call, CONTROL ".Failed",
                                                       result ? result : "Action failed");
            return;
        }
        g_dbus_method_invocation_return_value(call, g_variant_new("(s)", result ? result : ""));
        return;
    }
    if (!list) {
        g_dbus_method_invocation_return_dbus_error(call, CONTROL ".Failed", "Unknown terminal");
        return;
    }
    g_autoptr(JsonNode) node = json_node_new(JSON_NODE_ARRAY);
    json_node_set_array(node, items);
    g_autofree char *json = json_to_string(node, FALSE);
    g_dbus_method_invocation_return_value(call, g_variant_new("(s)", json));
}
static void disconnected(GDBusConnection *conn, const char *name, gpointer data) {
    guint watcher = GPOINTER_TO_UINT(g_hash_table_lookup(grants, name));
    if (watcher) {
        g_hash_table_remove(grants, name);
        g_bus_unwatch_name(watcher);
    }
}
static void permission(GObject *obj, GAsyncResult *res, gpointer data) {
    GDBusMethodInvocation *call = data;
    pending = FALSE;
    if (gtk_alert_dialog_choose_finish(GTK_ALERT_DIALOG(obj), res, NULL) != 1) {
        g_dbus_method_invocation_return_dbus_error(call, CONTROL ".Denied", "Access denied");
        return;
    }
    const char *name = g_dbus_method_invocation_get_sender(call);
    guint watcher = g_bus_watch_name_on_connection(bus, name, G_BUS_NAME_WATCHER_FLAGS_NONE, NULL,
                                                   disconnected, NULL, NULL);
    g_hash_table_insert(grants, g_strdup(name), GUINT_TO_POINTER(watcher));
    perform(call);
}
static void request(GDBusConnection *conn, const char *sender, const char *path, const char *iface,
                    const char *method, GVariant *params, GDBusMethodInvocation *call, gpointer data) {
    if (g_hash_table_contains(grants, sender)) {
        perform(call);
        return;
    }
    GtkWindow *win = NULL;
    for (GList *it = panes; it; it = it->next)
        if (pane_focused(it->data)) {
            win = pane_root(it->data);
            break;
        }
    if (!win || pending) {
        g_dbus_method_invocation_return_dbus_error(call, CONTROL ".Busy",
                                                   "Focus a terminal before requesting access");
        return;
    }
    pending = TRUE;
    g_autoptr(GtkAlertDialog) dialog = gtk_alert_dialog_new("Allow control of Embodied Terminal?");
    g_autofree char *detail =
        g_strdup_printf("Session bus connection %s can read all terminal output, type commands and "
                        "control windows until it disconnects. Allow only a request you just initiated.",
                        sender);
    gtk_alert_dialog_set_detail(dialog, detail);
    const char *buttons[] = {"Deny", "Allow", NULL};
    gtk_alert_dialog_set_buttons(dialog, buttons);
    gtk_alert_dialog_set_cancel_button(dialog, 0);
    gtk_alert_dialog_set_default_button(dialog, 0);
    gtk_alert_dialog_choose(dialog, win, NULL, permission, call);
}
void automation_start(void) {
    if (grants) return;
    bus = g_application_get_dbus_connection(g_application_get_default());
    if (!bus) {
        g_warning("Desktop automation requires a session bus");
        return;
    }
    g_autoptr(GError) error = NULL;
    g_autoptr(GDBusNodeInfo) node = g_dbus_node_info_new_for_xml(xml, &error);
    static const GDBusInterfaceVTable vtable = {.method_call = request};
    if (!node || !g_dbus_connection_register_object(bus, PATH, node->interfaces[0], &vtable, NULL, NULL,
                                                    &error)) {
        g_warning("Desktop automation unavailable: %s", error->message);
        return;
    }
    grants = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
}
