#include "desktop.h"
#include <json-glib/json-glib.h>

typedef struct {
    Kind kind;
    const char *language, *extensions;
} Format;
static const Format formats[] = {
    {CODE, "bash", "sh bash zsh"},
    {CODE, "c", "c h"},
    {CODE, "cpp", "cc cpp cxx c++ hh hpp hxx"},
    {CODE, "python", "py pyw"},
    {CODE, "applescript", "applescript"},
    {CODE, "awk", "awk"},
    {CODE, "clojure", "clj cljs"},
    {CODE, "csharp", "cs"},
    {CODE, "css", "css"},
    {CODE, "dart", "dart"},
    {CODE, "diff", "diff patch"},
    {CODE, "elixir", "ex exs"},
    {CODE, "erlang", "erl"},
    {CODE, "fortran", "f f90"},
    {CODE, "go", "go"},
    {CODE, "graphql", "graphql gql"},
    {CODE, "haskell", "hs"},
    {CODE, "ini", "ini toml"},
    {CODE, "java", "java"},
    {CODE, "javascript", "js mjs cjs jsx"},
    {CODE, "json", "json jsonc"},
    {CODE, "julia", "jl"},
    {CODE, "kotlin", "kt kts"},
    {CODE, "latex", "tex sty"},
    {CODE, "less", "less"},
    {CODE, "lua", "lua"},
    {CODE, "nix", "nix"},
    {CODE, "objectivec", "mm"},
    {CODE, "ocaml", "ml mli"},
    {CODE, "perl", "pl pm"},
    {CODE, "php", "php"},
    {CODE, "protobuf", "proto"},
    {CODE, "r", "r"},
    {CODE, "ruby", "rb"},
    {CODE, "rust", "rs"},
    {CODE, "scala", "scala sbt"},
    {CODE, "scss", "scss"},
    {CODE, "sql", "sql"},
    {CODE, "swift", "swift"},
    {CODE, "typescript", "ts tsx mts cts"},
    {CODE, "xml", "xml html htm xhtml"},
    {CODE, "yaml", "yaml yml"},
    {IMAGE, NULL, "png jpg jpeg gif webp heic tif tiff bmp"},
    {VIDEO, NULL, "mp4 mov m4v"},
    {AUDIO, NULL, "mp3 wav m4a aiff"},
    {PDF, NULL, "pdf"},
    {MARKDOWN, NULL, "md markdown"},
    {TEXT, NULL, "conf csv log mdx svelte txt vue zig"},
};

static const char *names[] = {"hidden", "text", "code", "markdown", "image", "video", "audio", "pdf"};
static const char *labels[] = {"Do Not Preview", "Plain Text", "Code Preview", "Rendered Markdown",
                               "Image",          "Video",      "Audio",        "Document Preview"};
static GHashTable *defaults;
static JsonObject *settings, *overrides;
static char *filename;

static gboolean extension_valid(const char *s) {
    if (!s || !g_ascii_isalnum(*s) || strlen(s) > 32) return FALSE;
    for (; *s; s++)
        if (!g_ascii_isalnum(*s) && !strchr("_+-", *s)) return FALSE;
    return TRUE;
}
static void init_rules(void) {
    if (defaults) return;
    defaults = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
    for (guint i = 0; i < G_N_ELEMENTS(formats); i++) {
        g_auto(GStrv) keys = g_strsplit(formats[i].extensions, " ", -1);
        for (char **k = keys; *k; k++)
            g_hash_table_insert(defaults, g_strdup(*k), (gpointer)&formats[i]);
    }
    filename = g_build_filename(g_get_user_config_dir(), "embodied-terminal", "preview.json", NULL);
    settings = json_object_new();
    json_object_set_boolean_member(settings, "automatic", TRUE);
    json_object_set_boolean_member(settings, "web-images", FALSE);
    overrides = json_object_new();
    json_object_set_object_member(settings, "formats", overrides);
    g_autoptr(JsonParser) parser = json_parser_new();
    g_autoptr(GError) error = NULL;
    if (!json_parser_load_from_file(parser, filename, &error)) {
        if (!g_error_matches(error, G_FILE_ERROR, G_FILE_ERROR_NOENT))
            g_warning("Cannot load preview settings: %s", error->message);
        return;
    }
    JsonNode *root = json_parser_get_root(parser);
    if (!root || !JSON_NODE_HOLDS_OBJECT(root)) {
        g_warning("Invalid preview settings");
        return;
    }
    JsonObject *obj = json_node_get_object(root);
    const char *options[] = {"automatic", "web-images"};
    for (guint i = 0; i < G_N_ELEMENTS(options); i++) {
        JsonNode *value = json_object_get_member(obj, options[i]);
        if (value && json_node_get_value_type(value) == G_TYPE_BOOLEAN)
            json_object_set_boolean_member(settings, options[i], json_node_get_boolean(value));
    }
    JsonNode *list = json_object_get_member(obj, "formats");
    if (!list || !JSON_NODE_HOLDS_OBJECT(list)) return;
    JsonObjectIter iter;
    const char *key;
    JsonNode *value;
    json_object_iter_init(&iter, json_node_get_object(list));
    while (json_object_iter_next(&iter, &key, &value))
        if (extension_valid(key) && json_node_get_value_type(value) == G_TYPE_STRING)
            json_object_set_string_member(overrides, key, json_node_get_string(value));
}
gboolean rules_automatic(void) {
    init_rules();
    return json_object_get_boolean_member(settings, "automatic");
}
gboolean rules_web_images(void) {
    init_rules();
    return json_object_get_boolean_member(settings, "web-images");
}
static Kind default_kind(const char *key) {
    const Format *f = g_hash_table_lookup(defaults, key);
    return f ? f->kind : HIDDEN;
}
static Kind by_extension(const char *key) {
    Kind base = default_kind(key);
    const char *choice = json_object_get_string_member_with_default(overrides, key, NULL);
    if (choice) {
        if (!strcmp(choice, "hidden") && base != MARKDOWN) return HIDDEN;
        if (!strcmp(choice, "text") && (base == HIDDEN || base == MARKDOWN || base == CODE)) return TEXT;
    }
    return base;
}
Kind rules_kind(const char *path) {
    init_rules();
    const char *base = strrchr(path, '/');
    g_autofree char *name = g_ascii_strdown(base ? base + 1 : path, -1);
    const char *known[] = {"readme",    "makefile",   "dockerfile", "license",
                           "changelog", ".gitignore", NULL};
    if (g_strv_contains(known, name)) return TEXT;
    char *dot = strrchr(name, '.');
    return dot && dot != name ? by_extension(dot + 1) : HIDDEN;
}
const char *rules_language(const char *name) {
    static const char *aliases[][2] = {{"bash", "sh"},        {"csharp", "c-sharp"},
                                       {"javascript", "js"},  {"objectivec", "objc"},
                                       {"protobuf", "proto"}, {"python", "python3"}};
    for (guint i = 0; i < G_N_ELEMENTS(aliases); i++)
        if (!g_ascii_strcasecmp(name, aliases[i][0])) return aliases[i][1];
    return name;
}
const char *file_language(const char *name) {
    init_rules();
    const char *dot = strrchr(name, '.');
    if (!dot) return NULL;
    g_autofree char *key = g_ascii_strdown(dot + 1, -1);
    const Format *f = g_hash_table_lookup(defaults, key);
    return f && f->language ? rules_language(f->language) : NULL;
}

gboolean formula(const char *s) {
    if (*s != '$' && *s != '\\') return FALSE;
    gsize n = strlen(s);
    if (n < 3 || n > 32768) return FALSE;
    gboolean brackets = g_str_has_prefix(s, "\\[") && g_str_has_suffix(s, "\\]");
    gsize mark = brackets || g_str_has_prefix(s, "$$") ? 2 : 1;
    if (n <= 2 * mark || (!brackets && (*s != '$' || !g_str_has_suffix(s, mark == 1 ? "$" : "$$"))))
        return FALSE;
    g_autofree char *body = g_strndup(s + mark, n - 2 * mark);
    if (mark == 1 && (g_ascii_isspace(body[0]) || g_ascii_isspace(body[n - 3]) || strchr(body, '\n')))
        return FALSE;
    if (!*g_strstrip(body)) return FALSE;
    if (brackets) return !strstr(body, "\\[") && !strstr(body, "\\]");
    for (char *p = body; *p; p++) {
        if (*p == '$') return FALSE;
        if (*p == '\\' && !*++p) return FALSE;
    }
    return TRUE;
}
char *file_url(const char *uri, gboolean link) {
    if (!valid_path(uri) || g_ascii_strncasecmp(uri, "file:/", 6)) return NULL;
    g_autofree char *raw = g_strdup(uri + 5);
    char *hash = strchr(raw, '#');
    if (hash) {
        if (!link) return NULL;
        *hash = 0;
    }
    if (strchr(raw, '?')) return NULL;
    char *s = raw;
    if (g_str_has_prefix(s, "//")) {
        s += 2;
        if (!g_ascii_strncasecmp(s, "localhost/", 10)) s += 9;
        if (*s != '/') return NULL;
    }
    if (link) {
        for (int i = 0; i < 2; i++) {
            char *colon = strrchr(s, ':');
            if (!colon || !colon[1] || strspn(colon + 1, "0123456789") != strlen(colon + 1)) break;
            *colon = 0;
        }
    }
    g_autofree char *path = g_uri_unescape_string(s, NULL);
    if (!valid_path(path) || g_str_has_suffix(path, "/")) return NULL;
    if (link) {
        const char *dot = strrchr(path, '.');
        if (dot) {
            g_autofree char *key = g_ascii_strdown(dot + 1, -1);
            const char *unsafe[] = {"action",  "app",          "appimage", "applescript", "class",
                                    "inetloc", "mobileconfig", "mpkg",     "scpt",        "terminal",
                                    "tool",    "bat",          "cmd",      "com",         "command",
                                    "desktop", "dll",          "exe",      "jar",         "lnk",
                                    "msi",     "pkg",          "ps1",      "run",         "scr",
                                    "url",     "webloc",       "workflow", NULL};
            if (g_strv_contains(unsafe, key)) return NULL;
        }
    }
    return g_steal_pointer(&path);
}
char *selection(char *s, gboolean *local) {
    g_strstrip(s);
    if (g_str_has_prefix(s, "```") && g_str_has_suffix(s, "```") && strchr(s, '\n')) {
        s[strlen(s) - 3] = 0;
        s = g_strstrip(strchr(s, '\n') + 1);
    }
    gsize n = strlen(s);
    if (n > 1 && strchr("'\"`", *s) && s[n - 1] == *s) {
        s[n - 1] = 0;
        s++;
    }
    *local = !g_ascii_strncasecmp(s, "file:", 5);
    if (*local) return file_url(s, FALSE);
    if (!valid_path(s) || g_str_has_suffix(s, "/") || (*s == '~' && s[1] != '/')) return NULL;
    for (char *p = s; *p && *p != '/' && !g_ascii_isspace(*p); p++)
        if (*p == ':') return NULL;
    return g_strdup(s);
}

static gboolean save_settings(GtkWidget *widget, const char *key, Kind kind,
                              const char *option, gboolean active) {
    g_autofree char *dir = g_path_get_dirname(filename);
    g_autoptr(GError) error = NULL;
    if (g_mkdir_with_parents(dir, 0700) < 0)
        g_set_error_literal(&error, G_FILE_ERROR, g_file_error_from_errno(errno), g_strerror(errno));
    g_autoptr(JsonNode) node = json_node_new(JSON_NODE_OBJECT);
    json_node_set_object(node, settings);
    g_autofree char *old =
        key ? g_strdup(json_object_get_string_member_with_default(overrides, key, NULL)) : NULL;
    gboolean previous = option && json_object_get_boolean_member(settings, option);
    if (key)
        json_object_set_string_member(overrides, key, names[kind]);
    else
        json_object_set_boolean_member(settings, option, active);
    g_autofree char *contents = json_to_string(node, FALSE);
    if (error || !g_file_set_contents_full(filename, contents, -1, G_FILE_SET_CONTENTS_CONSISTENT, 0600,
                                           &error)) {
        if (!key)
            json_object_set_boolean_member(settings, option, previous);
        else if (old)
            json_object_set_string_member(overrides, key, old);
        else
            json_object_remove_member(overrides, key);
        g_autoptr(GtkAlertDialog) dialog = gtk_alert_dialog_new("%s", error->message);
        gtk_alert_dialog_show(dialog, GTK_WINDOW(gtk_widget_get_root(widget)));
        return FALSE;
    }
    for (GList *it = panes; it; it = it->next)
        pane_reset(it->data);
    return TRUE;
}
static void toggle_option(GtkSwitch *toggle, GParamSpec *pspec, gpointer data) {
    gboolean active = gtk_switch_get_active(toggle);
    if (!save_settings(GTK_WIDGET(toggle), NULL, HIDDEN, data, active)) {
        g_signal_handlers_block_by_func(toggle, G_CALLBACK(toggle_option), data);
        gtk_switch_set_active(toggle, !active);
        g_signal_handlers_unblock_by_func(toggle, G_CALLBACK(toggle_option), data);
    }
}
static guint choices(const char *key, Kind list[3]) {
    Kind base = default_kind(key);
    list[0] = base == MARKDOWN ? TEXT : HIDDEN;
    list[1] = base == HIDDEN || base == CODE ? TEXT : base;
    list[2] = CODE;
    return base == CODE ? 3 : 2;
}
static void selected(GtkDropDown *dd, GParamSpec *pspec, char *key) {
    Kind options[3];
    guint i = gtk_drop_down_get_selected(dd);
    if (i < choices(key, options)) save_settings(GTK_WIDGET(dd), key, options[i], NULL, FALSE);
}
typedef struct {
    GtkWidget *list, *search, *add;
} Settings;
static char *query(Settings *s) {
    char *v = g_ascii_strdown(gtk_editable_get_text(GTK_EDITABLE(s->search)), -1);
    g_strstrip(v);
    if (*v == '.') memmove(v, v + 1, strlen(v));
    return v;
}
static void refresh(GtkWidget *widget, Settings *s) {
    g_autofree char *q = query(s);
    gtk_list_box_remove_all(GTK_LIST_BOX(s->list));
    g_autoptr(GHashTable) all = g_hash_table_new(g_str_hash, g_str_equal);
    g_autoptr(GList) keys = g_hash_table_get_keys(defaults);
    g_autoptr(GList) custom = json_object_get_members(overrides);
    for (GList *i = keys; i; i = i->next)
        g_hash_table_add(all, i->data);
    for (GList *i = custom; i; i = i->next)
        g_hash_table_add(all, i->data);
    gtk_widget_set_sensitive(s->add, extension_valid(q) && !g_hash_table_contains(all, q));
    g_autoptr(GList) sorted = g_list_sort(g_hash_table_get_keys(all), (GCompareFunc)g_strcmp0);
    for (GList *i = sorted; i; i = i->next) {
        char *key = i->data;
        if (!strstr(key, q)) continue;
        GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
        margins(row, 10, 4);
        g_autofree char *text = g_strconcat(".", key, NULL);
        gtk_box_append(GTK_BOX(row), label_new(text));
        Kind opts[3];
        guint count = choices(key, opts), index = 0;
        const char *strings[4] = {0};
        for (guint j = 0; j < count; j++) {
            strings[j] = labels[opts[j]];
            if (by_extension(key) == opts[j]) index = j;
        }
        GtkWidget *picker = gtk_drop_down_new_from_strings(strings);
        gtk_drop_down_set_selected(GTK_DROP_DOWN(picker), index);
        char *owned = g_strdup(key);
        g_object_set_data_full(G_OBJECT(picker), "key", owned, g_free);
        g_signal_connect(picker, "notify::selected", G_CALLBACK(selected), owned);
        gtk_box_append(GTK_BOX(row), picker);
        gtk_list_box_append(GTK_LIST_BOX(s->list), row);
    }
}
static void insert(GtkWidget *widget, Settings *s) {
    g_autofree char *q = query(s);
    if (extension_valid(q) && !g_hash_table_contains(defaults, q) &&
        !json_object_has_member(overrides, q) && save_settings(widget, q, HIDDEN, NULL, FALSE))
        refresh(widget, s);
}
void settings_present(GtkWindow *parent) {
    init_rules();
    GtkWindow *w = GTK_WINDOW(gtk_window_new());
    gtk_window_set_title(w, "Preview Settings");
    gtk_window_set_default_size(w, 460, 540);
    gtk_window_set_modal(w, TRUE);
    gtk_window_set_transient_for(w, parent);
    gtk_window_set_destroy_with_parent(w, TRUE);
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    margins(box, 16, 16);
    gtk_window_set_child(w, box);
    const char *labels[] = {"Preview copied paths and formulas",
                            "Automatically load web images in Markdown"};
    const char *options[] = {"automatic", "web-images"};
    for (guint i = 0; i < G_N_ELEMENTS(options); i++) {
        GtkWidget *top = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
        gtk_box_append(GTK_BOX(top), label_new(labels[i]));
        GtkWidget *enabled = gtk_switch_new();
        gtk_switch_set_active(GTK_SWITCH(enabled),
                              json_object_get_boolean_member(settings, options[i]));
        g_signal_connect(enabled, "notify::active", G_CALLBACK(toggle_option), (gpointer)options[i]);
        gtk_box_append(GTK_BOX(top), enabled);
        gtk_box_append(GTK_BOX(box), top);
    }
    Settings *s = g_new0(Settings, 1);
    g_object_set_data_full(G_OBJECT(w), "prefs", s, g_free);
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    s->search = gtk_search_entry_new();
    gtk_widget_set_hexpand(s->search, TRUE);
    gtk_search_entry_set_placeholder_text(GTK_SEARCH_ENTRY(s->search), "Search or add a file extension");
    s->add = gtk_button_new_with_label("Add");
    gtk_box_append(GTK_BOX(row), s->search);
    gtk_box_append(GTK_BOX(row), s->add);
    gtk_box_append(GTK_BOX(box), row);
    s->list = gtk_list_box_new();
    gtk_widget_add_css_class(s->list, "boxed-list");
    gtk_list_box_set_selection_mode(GTK_LIST_BOX(s->list), GTK_SELECTION_NONE);
    gtk_box_append(GTK_BOX(box), scroller(s->list));
    g_signal_connect(s->search, "search-changed", G_CALLBACK(refresh), s);
    g_signal_connect(s->search, "activate", G_CALLBACK(insert), s);
    g_signal_connect(s->add, "clicked", G_CALLBACK(insert), s);
    refresh(NULL, s);
    gtk_window_present(w);
}
