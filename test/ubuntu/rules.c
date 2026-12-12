#include "../../src/apprt/gtk/embodied/rules.c"
#include <gtksourceview/gtksource.h>
#include <glib/gstdio.h>
GList *panes;
void pane_reset(Pane *p) {
    g_assert_not_reached();
}

int main(void) {
    g_autoptr(GError) error = NULL;
    g_autofree char *dir = g_dir_make_tmp("native-rules-XXXXXX", &error);
    g_assert_no_error(error);
    g_setenv("XDG_CONFIG_HOME", dir, TRUE);
    GtkSourceLanguageManager *manager = gtk_source_language_manager_get_default();
    gtk_source_language_manager_prepend_search_path(manager, "src/apprt/gtk/embodied");
    g_assert_true(rules_automatic());
    g_assert_true(save_settings(NULL, NULL, HIDDEN, "automatic", FALSE));
    g_assert_false(rules_automatic());
    g_assert_false(rules_web_images());
    g_assert_true(save_settings(NULL, NULL, HIDDEN, "web-images", TRUE));
    GHashTableIter iter;
    gpointer key, value;
    g_hash_table_iter_init(&iter, defaults);
    while (g_hash_table_iter_next(&iter, &key, &value)) {
        Format *f = value;
        g_autofree char *upper = g_ascii_strup(key, -1);
        g_autofree char *path = g_strconcat("file.", upper, NULL);
        g_assert_cmpint(rules_kind(path), ==, f->kind);
        if (f->language)
            g_assert_nonnull(gtk_source_language_manager_get_language(manager, file_language(path)));
        Kind options[3];
        guint n = choices(key, options);
        for (guint i = 0; i < n; i++) {
            g_assert_true(save_settings(NULL, key, options[i], NULL, FALSE));
            g_assert_cmpint(rules_kind(path), ==, options[i]);
        }
    }
    g_assert_true(save_settings(NULL, "abc", TEXT, NULL, FALSE));
    g_clear_pointer(&defaults, g_hash_table_unref);
    g_clear_pointer(&settings, json_object_unref);
    g_clear_pointer(&filename, g_free);
    g_assert_cmpint(rules_kind("a.abc"), ==, TEXT);
    g_assert_true(rules_web_images());
    g_assert_cmpint(rules_kind("README"), ==, TEXT);
    g_assert_false(rules_automatic());
    const char *bad[] = {"..abc", "", "x/y", "x y", "+", "123456789012345678901234567890123"};
    for (guint i = 0; i < G_N_ELEMENTS(bad); i++)
        g_assert_false(extension_valid(bad[i]));
    const char *invalid[] = {
        "x\ny",           "user@machine:/x", "robot:log.txt", "user@host:dir/x.png",
        "~another/a.txt", "file://host/a",   "file:///a%FF",  "file:///a%E2%80%AEb.png"};
    for (guint i = 0; i < G_N_ELEMENTS(invalid); i++) {
        g_autofree char *s = g_strdup(invalid[i]);
        gboolean local;
        g_assert_null(selection(s, &local));
    }
    const char *values[] = {"a.txt", "/sp ace/中文.md", "~/quote's [2].png", "../file.mp4"};
    const char *wrap[] = {"%s", "\"%s\"", "`%s`", "```text\n%s\n```"};
    for (guint i = 0; i < G_N_ELEMENTS(values); i++)
        for (guint j = 0; j < G_N_ELEMENTS(wrap); j++) {
            g_autofree char *s = g_strdup_printf(wrap[j], values[i]);
            gboolean local;
            g_autofree char *path = selection(s, &local);
            g_assert_cmpstr(path, ==, values[i]);
            g_assert_false(local);
        }
    g_autofree char *a = file_url("file://localhost/a%20b.md:25:2#L3", TRUE);
    g_autofree char *b = file_url("file:///a.md%3A25", TRUE);
    g_assert_cmpstr(a, ==, "/a b.md");
    g_assert_cmpstr(b, ==, "/a.md:25");
    g_assert_null(file_url("file:///a.desktop", TRUE));
    g_assert_null(file_url("file:///x%0A", TRUE));
    g_assert_true(formula("$$a+b$$"));
    g_assert_true(formula("\\[a+b\\]"));
    g_assert_true(formula("$a+b$"));
    const char *no[] = {"$x $", "$5 and $10", "$", "$$$x$$$", "$a$ $b$", "\\$x$", "$a\nb$"};
    for (guint i = 0; i < G_N_ELEMENTS(no); i++)
        g_assert_false(formula(no[i]));
    g_assert_cmpint(g_remove(filename), ==, 0);
    g_autofree char *settings_dir = g_path_get_dirname(filename);
    g_assert_cmpint(g_rmdir(settings_dir), ==, 0);
    g_assert_cmpint(g_rmdir(dir), ==, 0);
    return 0;
}
