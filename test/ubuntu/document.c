// Run the actual asynchronous renderer, including GTK tag and texture insertion.
#include <adwaita.h>
#include <gtksourceview/gtksource.h>
#include <string.h>

GType embodied_document_get_type(void);

static GtkTextView *render(const char *kind, const char *text) {
    GtkTextView *view = g_object_ref_sink(g_object_new(embodied_document_get_type(), kind, text, NULL));
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    while (!gtk_text_buffer_get_char_count(buffer)) {
        g_assert_true(g_get_monotonic_time() < deadline);
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
    return view;
}

static const char *link_at(GtkTextBuffer *buffer, const char *word) {
    GtkTextIter iter, match;
    gtk_text_buffer_get_start_iter(buffer, &iter);
    g_assert_true(gtk_text_iter_forward_search(&iter, word, 0, &match, NULL, NULL));
    g_autoptr(GSList) tags = gtk_text_iter_get_tags(&match);
    for (GSList *t = tags; t; t = t->next) {
        const char *link = g_object_get_data(t->data, "href");
        if (link) return link;
    }
    return NULL;
}

int main(void) {
    adw_init();
    gtk_source_language_manager_prepend_search_path(gtk_source_language_manager_get_default(),
                                                    "src/apprt/gtk/embodied");
    const char *literal = "你好\n\n$x$ **literal**\n";
    g_autoptr(GtkTextView) plain = render("text", literal);
    GtkTextBuffer *plain_buffer = gtk_text_view_get_buffer(plain);
    g_assert_true(gtk_text_view_get_monospace(plain));
    g_assert_false(GTK_SOURCE_IS_BUFFER(plain_buffer));
    GtkTextIter first, last_char;
    gtk_text_buffer_get_bounds(plain_buffer, &first, &last_char);
    g_autofree char *original = gtk_text_buffer_get_text(plain_buffer, &first, &last_char, TRUE);
    g_assert_cmpstr(original, ==, literal);
    const char *extra[] = {"clojure", "graphql", "applescript"};
    for (size_t i = 0; i < G_N_ELEMENTS(extra); ++i) {
        GtkSourceLanguage *lang = gtk_source_language_manager_get_language(
            gtk_source_language_manager_get_default(), extra[i]);
        g_assert_nonnull(lang);
        g_autoptr(GtkSourceBuffer) code = gtk_source_buffer_new_with_language(lang);
        gtk_text_buffer_set_text(GTK_TEXT_BUFFER(code), "defn query tell", -1);
        GtkTextIter start, finish;
        gtk_text_buffer_get_bounds(GTK_TEXT_BUFFER(code), &start, &finish);
        gtk_source_buffer_ensure_highlight(code, &start, &finish);
        gtk_text_iter_forward_chars(&start, (int[]){0, 5, 11}[i]);
        g_autoptr(GSList) tags = gtk_text_iter_get_tags(&start);
        g_assert_nonnull(tags);
    }
    g_autoptr(GtkTextView) view = render("markdown",
        "# 标题 🙂\n\nA **bold** [link](https://example.org) [bad](javascript:alert)\n\n"
        "|Name|Count|\n|:---|---:|\n|中文|2|\n||3|\n\n"
        "```c\nint x = 42;\n```\n\n$5 and $10\n\n$x^2$ and `$y$`\n\n\\[x^2\\] and `\\[x\\]`\n");
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    GtkTextIter a, b;
    gtk_text_buffer_get_bounds(buffer, &a, &b);
    g_autofree char *s = gtk_text_buffer_get_slice(buffer, &a, &b, TRUE);

    g_assert_nonnull(strstr(s, "标题 🙂\nA bold link bad"));
    g_assert_nonnull(strstr(s, "\t中文\t2\n\t\t3"));
    GtkTextIter code;
    g_assert_true(gtk_text_iter_forward_search(&a, "int x", 0, &code, NULL, NULL));
    g_autoptr(GSList) styles = gtk_text_iter_get_tags(&code);
    g_assert_cmpuint(g_slist_length(styles), >=, 2);
    g_assert_nonnull(strstr(s, "$5 and $10"));
    g_assert_nonnull(strstr(s, "\xef\xbf\xbc and $y$"));
    g_assert_nonnull(strstr(s, "\xef\xbf\xbc and \\[x\\]"));
    g_assert_cmpstr(link_at(buffer, "link"), ==, "https://example.org");
    g_assert_null(link_at(buffer, "bad"));
    const char *formulas[] = {"$$x^3$$", "$\\frac{1}{2}$", "\\[x+1\\]"};
    for (size_t i = 0; i < G_N_ELEMENTS(formulas); ++i) {
        g_autoptr(GtkTextView) math = render("formula", formulas[i]);
        gtk_text_buffer_get_start_iter(gtk_text_view_get_buffer(math), &a);
        GdkPaintable *image = gtk_text_iter_get_paintable(&a);
        g_assert_nonnull(image);
        g_assert_cmpint(gdk_paintable_get_intrinsic_width(image), >, 4);
    }
    for (int i = 0; i < 25; ++i) {
        g_autoptr(GtkTextView) closing = g_object_ref_sink(
            g_object_new(embodied_document_get_type(), "markdown", "$x_2$", NULL));
    }
    g_autoptr(GtkTextView) last = render("markdown", "done");
    return 0;
}
