// Run the actual asynchronous renderer, including GTK tag and texture insertion.
#include <adwaita.h>
#include "../../src/apprt/gtk/embodied/preview.h"
#include <cairo-pdf.h>
#include <turbojpeg.h>
#include <gtksourceview/gtksource.h>
#include <string.h>
#include <libsoup/soup.h>

GType embodied_document_get_type(void);

static GtkTextView *render(const char *kind, const char *text) {
    GtkTextView *view = g_object_ref_sink(g_object_new(embodied_document_get_type(), kind, text, NULL));
    // A visible preview can lay out its empty buffer before parsing finishes.
    gtk_text_view_get_ltr_context(view);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    while (!gtk_text_buffer_get_char_count(buffer)) {
        g_assert_true(g_get_monotonic_time() < deadline);
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
    return view;
}

static char *family_at(GtkTextBuffer *buffer, const char *word) {
    GtkTextIter start, match;
    gtk_text_buffer_get_start_iter(buffer, &start);
    g_assert_true(gtk_text_iter_forward_search(&start, word, 0, &match, NULL, NULL));
    g_autoptr(GSList) tags = gtk_text_iter_get_tags(&match);
    char *family = NULL;
    for (GSList *t = tags; t; t = t->next) {
        gboolean set;
        g_object_get(t->data, "family-set", &set, NULL);
        if (!set) continue;
        g_free(family);
        g_object_get(t->data, "family", &family, NULL);
    }
    return family;
}

static void reader_fonts(GtkTextView *view) {
    PangoFontMap *map = gtk_widget_get_font_map(GTK_WIDGET(view));
    PangoContext *context = gtk_text_view_get_ltr_context(view);
    g_assert_true(map != pango_cairo_font_map_get_default());
    g_assert_true(pango_context_get_font_map(context) == map);
    g_assert_true(pango_context_get_font_map(gtk_text_view_get_rtl_context(view)) == map);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    const char *words[] = {"标题", "bold", "中文"};
    for (guint i = 0; i < G_N_ELEMENTS(words); i++) {
        g_autofree char *family = family_at(buffer, words[i]);
        g_assert_cmpstr(family, ==, "Noto Sans SC");
    }
    g_autoptr(PangoFontDescription) desc = pango_font_description_from_string("Noto Sans SC 12");
    g_autoptr(PangoFont) font = pango_context_load_font(context, desc);
    g_assert_nonnull(font);
    g_autoptr(PangoFontDescription) actual = pango_font_describe(font);
    g_assert_cmpstr(pango_font_description_get_family(actual), ==, "Noto Sans SC");
    g_assert_true(pango_font_has_char(font, 'A'));
    g_assert_true(pango_font_has_char(font, 0x4e2d));
    g_autofree char *code = family_at(buffer, "int x");
    g_assert_nonnull(code);
    g_assert_true(g_str_has_suffix(code, ", Noto Sans SC"));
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

static GtkWindow *present(GtkTextView *view) {
    GtkWindow *w = GTK_WINDOW(gtk_window_new());
    GtkWidget *scroll = gtk_scrolled_window_new();
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), GTK_WIDGET(view));
    gtk_window_set_child(w, scroll);
    gtk_window_set_default_size(w, 640, 460);
    gtk_window_present(w);
    return w;
}

static int pictures(GtkTextBuffer *buffer, GdkPaintable **first) {
    int count = 0;
    GtkTextIter i;
    gtk_text_buffer_get_start_iter(buffer, &i);
    do {
        GdkPaintable *p = gtk_text_iter_get_paintable(&i);
        if (p) {
            if (first) {
                if (!count)
                    *first = p;
                else
                    g_assert_true(*first == p);
            }
            count++;
        }
    } while (gtk_text_iter_forward_char(&i));
    return count;
}

static void wait_for_pictures(GtkTextView *view, int expected) {
    gint64 deadline = g_get_monotonic_time() + 8 * G_TIME_SPAN_SECOND;
    while (pictures(gtk_text_view_get_buffer(view), NULL) < expected) {
        g_assert_true(g_get_monotonic_time() < deadline);
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
}

static GBytes *sample_jpeg(int width, int height) {
    tjhandle codec = tjInitCompress();
    g_autofree unsigned char *pixels = g_malloc0_n(width * height, 3);
    unsigned char *data = NULL;
    unsigned long n = 0;
    g_assert_cmpint(tjCompress2(codec, pixels, width, 0, height, TJPF_RGB, &data, &n, TJSAMP_420, 85, 0),
                    ==, 0);
    tjDestroy(codec);
    GBytes *bytes = g_bytes_new(data, n);
    tjFree(data);
    return bytes;
}
static void inline_images(void) {
    g_autofree char *path = g_build_filename(g_get_tmp_dir(), "sample picture.jpg", NULL);
    g_autoptr(GBytes) fixture = sample_jpeg(60, 40);
    g_assert_true(
        g_file_set_contents(path, g_bytes_get_data(fixture, NULL), g_bytes_get_size(fixture), NULL));
    g_autoptr(GString) md =
        g_string_new("![a](sample%20picture.jpg) ![**b**](sample%20picture.jpg#plot)\n\n"
                     "![third][ref] <img alt='fourth' src=\"sample%20picture.jpg\">\n\n"
                     "[ref]: <sample picture.jpg>\n\n"
                     "`<img src='sample%20picture.jpg'>`\n\n");
    for (int i = 0; i < 200; i++)
        g_string_append(md, "more lines\n\n");
    g_string_append(md, "$x^2$ and $x^2$\n");
    g_autoptr(GtkWidget) widget = g_object_ref_sink(document_view("markdown", md->str, path, NULL));
    GtkTextView *view = GTK_TEXT_VIEW(widget);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    GtkWindow *window = present(view);
    wait_for_pictures(view, 4);
    GdkPaintable *one = NULL;
    g_assert_cmpint(pictures(buffer, &one), ==, 4);
    g_assert_cmpint(gdk_paintable_get_intrinsic_width(one), ==, 60);
    GtkTextIter end;
    gtk_text_buffer_get_end_iter(buffer, &end);
    gtk_text_view_scroll_to_iter(view, &end, 0.0, TRUE, 0, 1);
    wait_for_pictures(view, 6);
    gtk_window_destroy(window);
}

static void media_sources(void) {
    const char *cases[][2] = {
        {"img/a%20b.png#figure", "/project/img/a b.png"},
        {"../图.png", "/project/../图.png"}, {"/plots/a.png", "/plots/a.png"},
        {"file://localhost/tmp/test.jpg", "/tmp/test.jpg"}, {"~/photo.jpg", "~/photo.jpg"},
        {"file://another.host/test.jpg", NULL}, {"//example.com/img", NULL},
        {"%2F%2Fexample.com/x", NULL}, {"bad%00name", NULL}, {"ftp://example.org/x", NULL},
        {"https://user:pass@example.org/a.png", NULL}, {"http:///a.png", NULL},
    };
    for (guint i = 0; i < G_N_ELEMENTS(cases); i++) {
        g_autofree char *resolved = media_source(cases[i][0], "/project", TRUE);
        g_assert_cmpstr(resolved, ==, cases[i][1]);
    }
    g_autoptr(GBytes) fixture = sample_jpeg(900, 450);
    g_autofree char *encoded = g_base64_encode(g_bytes_get_data(fixture, NULL), g_bytes_get_size(fixture));
    g_assert_cmpuint(strlen(encoded), >, 4096);
    g_autofree char *md = g_strdup_printf("![photo](data:image/jpeg;base64,%s)\n\n"
                                          "![bad data](data:image/png;base64,!!)", encoded);
    g_autoptr(GtkTextView) view = render("markdown", md);
    GtkWindow *window = present(view);
    wait_for_pictures(view, 1);
    gtk_window_destroy(window);
}

static void serve_image(SoupServer *server, SoupServerMessage *msg, const char *path,
                        GHashTable *query, gpointer data) {
    (*(int *)data)++;
    if (g_str_has_suffix(path, ".mp4")) {
        g_autofree char *bytes = NULL;
        gsize length;
        g_assert_true(g_file_get_contents("docs/media/rollout-017.mp4", &bytes, &length, NULL));
        soup_server_message_set_status(msg, SOUP_STATUS_OK, NULL);
        soup_server_message_set_response(msg, "video/mp4", SOUP_MEMORY_COPY, bytes, length);
        return;
    }
    g_autoptr(GBytes) image = sample_jpeg(80, 40);
    soup_server_message_set_status(msg, SOUP_STATUS_OK, NULL);
    soup_server_message_set_response(msg, "image/jpeg", SOUP_MEMORY_COPY,
                                     g_bytes_get_data(image, NULL), g_bytes_get_size(image));
}

static GtkWidget *labelled(GtkWidget *widget, const char *text) {
    if (GTK_IS_LABEL(widget) && !strcmp(gtk_label_get_text(GTK_LABEL(widget)), text)) return widget;
    for (GtkWidget *child = gtk_widget_get_first_child(widget); child;
         child = gtk_widget_get_next_sibling(child)) {
        GtkWidget *label = labelled(child, text);
        if (label) return label;
    }
    return NULL;
}

static GtkWidget *wait_label(GtkWidget *widget, const char *text) {
    gint64 deadline = g_get_monotonic_time() + 8 * G_TIME_SPAN_SECOND;
    GtkWidget *label;
    while (!(label = labelled(widget, text))) {
        if (g_get_monotonic_time() > deadline) {
            GtkWidget *parent = gtk_widget_get_parent(widget);
            g_error("Missing label %s on %s (%dx%d). Player error: %s", text,
                    parent ? G_OBJECT_TYPE_NAME(parent) : "detached widget",
                    gtk_widget_get_width(widget), gtk_widget_get_height(widget),
                    gtk_widget_get_tooltip_text(widget));
        }
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
    return label;
}

static GtkWidget *play_button(GtkWidget *frame) {
    for (GtkWidget *w = gtk_widget_get_first_child(frame); w; w = gtk_widget_get_next_sibling(w))
        if (GTK_IS_BUTTON(w) && gtk_button_get_icon_name(GTK_BUTTON(w))) return w;
    g_error("Missing video play button");
}

static void web_images(void) {
    int requests = 0;
    g_autoptr(SoupServer) server = soup_server_new(NULL, NULL);
    soup_server_add_handler(server, NULL, serve_image, &requests, NULL);
    g_autoptr(GError) error = NULL;
    soup_server_listen_local(server, 0, SOUP_SERVER_LISTEN_IPV4_ONLY, &error);
    g_assert_no_error(error);
    GSList *urls = soup_server_get_uris(server);
    g_autofree char *url = g_uri_to_string(urls->data);
    g_slist_free_full(urls, (GDestroyNotify)g_uri_unref);
    g_autofree char *md = g_strdup_printf("![a](%spic.jpg) <img src='%spic.jpg'>", url, url);
    g_assert_false(rules_web_images());
    g_autofree char *video = g_strdup_printf("<video poster='%scover.jpg' src='%smovie.mp4'></video>\n\n"
                                             "[ordinary](%sdownload?file=movie.mp4)\n\n"
                                             "`<video src='%sexample.mp4'>`\n", url, url, url, url);
    g_autoptr(GtkTextView) article = render("markdown", video);
    GtkWindow *preview = present(article);
    GtkWidget *frame = gtk_widget_get_parent(wait_label(GTK_WIDGET(article), "movie.mp4"));
    wait_label(frame, "Load image");
    g_assert_cmpint(requests, ==, 0);
    g_signal_emit_by_name(play_button(frame), "clicked");
    wait_label(frame, "0:01");
    g_assert_cmpint(requests, >, 0);
    gtk_window_destroy(preview);
    g_clear_object(&article);
    requests = 0;
    for (int automatic = 0; automatic <= 1; automatic++) {
        g_autoptr(GtkTextView) view = render("markdown", md);
        GtkWindow *window = present(view);
        if (!automatic) {
            GtkWidget *button = NULL;
            gint64 deadline = g_get_monotonic_time() + 4 * G_TIME_SPAN_SECOND;
            while (!button) {
                g_assert_true(g_get_monotonic_time() < deadline);
                g_main_context_iteration(NULL, FALSE);
                for (GtkWidget *w = gtk_widget_get_first_child(GTK_WIDGET(view)); w;
                     w = gtk_widget_get_next_sibling(w))
                    if (GTK_IS_BUTTON(w)) button = w;
            }
            g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(button)), ==, "Load image");
            g_assert_cmpint(requests, ==, 0);
            g_signal_emit_by_name(button, "clicked");
        }
        wait_for_pictures(view, 2);
        g_assert_cmpint(requests, ==, automatic + 1);
        if (!automatic) {
            settings_present(window);
            GListModel *windows = gtk_window_get_toplevels();
            g_autoptr(GtkWindow) settings = g_list_model_get_item(windows, g_list_model_get_n_items(windows) - 1);
            g_assert_cmpstr(gtk_window_get_title(settings), ==, "Preview Settings");
            GtkWidget *first = gtk_widget_get_first_child(gtk_window_get_child(settings));
            GtkWidget *second = gtk_widget_get_next_sibling(first);
            GtkSwitch *toggle = GTK_SWITCH(gtk_widget_get_last_child(second));
            g_assert_false(gtk_switch_get_active(toggle));
            gtk_switch_set_active(toggle, TRUE);
            g_assert_true(rules_web_images());
            gtk_window_destroy(settings);
        }
        gtk_window_destroy(window);
    }
}

static void markdown_video(void) {
    g_autofree char *doc = g_canonicalize_filename("docs/media/report.md", NULL);
    g_autoptr(GtkWidget) widget = g_object_ref_sink(document_view(
        "markdown",
        "| **A** | B |\n|---|---|\n"
        "| [![Poster](notes.png)](rollout-017.mp4) | <video poster='notes.png'><source src='skip.webm'>"
        "<source src='missing%20clip.MP4?query'></video> |\n\n"
        "<a href='third.mp4'><img src='notes.png' alt='play'></a>\n\n"
        "![hidden](fourth.mp4)\n\n"
        "`<video src='inline.mp4'>`\n\n~~~html\n<video src='code.mp4'></video>\n~~~\n",
        doc, NULL));
    GtkWindow *window = present(GTK_TEXT_VIEW(widget));
    GtkWidget *first = gtk_widget_get_parent(wait_label(widget, "rollout-017.mp4"));
    GtkWidget *second = gtk_widget_get_parent(wait_label(widget, "missing clip.MP4"));
    wait_label(widget, "third.mp4");
    GtkPicture *poster = GTK_PICTURE(gtk_widget_get_first_child(first));
    GtkPicture *other = GTK_PICTURE(gtk_widget_get_first_child(second));
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    while (!gtk_picture_get_paintable(poster) || !gtk_picture_get_paintable(other) ||
           !gtk_widget_get_width(second)) {
        g_assert_true(g_get_monotonic_time() < deadline);
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
    g_assert_true(gtk_picture_get_paintable(poster) == gtk_picture_get_paintable(other));
    graphene_rect_t a, b;
    g_assert_true(gtk_widget_compute_bounds(first, widget, &a));
    g_assert_true(gtk_widget_compute_bounds(second, widget, &b));
    g_assert_cmpfloat(a.size.width, >, 100);
    g_assert_cmpfloat(a.origin.x + a.size.width, <=, b.origin.x);
    g_assert_cmpfloat(b.origin.x + b.size.width, <=, gtk_widget_get_width(widget));
    g_assert_null(labelled(widget, "0:00"));
    g_assert_null(labelled(widget, "code.mp4"));
    g_assert_null(labelled(widget, "inline.mp4"));
    g_signal_emit_by_name(play_button(first), "clicked");
    wait_label(first, "0:01");
    GtkWidget *card = gtk_widget_get_last_child(first);
    GtkWidget *controls = gtk_widget_get_last_child(card);
    GtkButton *pause = GTK_BUTTON(gtk_widget_get_first_child(controls));
    g_assert_cmpstr(gtk_button_get_icon_name(pause), ==, "media-playback-pause-symbolic");
    GtkTextView *view = GTK_TEXT_VIEW(widget);
    GtkTextIter iter;
    gtk_text_buffer_get_end_iter(gtk_text_view_get_buffer(view), &iter);
    gtk_text_view_scroll_to_iter(view, &iter, 0, TRUE, 0, 1);
    deadline = g_get_monotonic_time() + 4 * G_TIME_SPAN_SECOND;
    while (strcmp(gtk_button_get_icon_name(pause), "media-playback-start-symbolic")) {
        g_assert_true(g_get_monotonic_time() < deadline);
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
    gtk_text_buffer_get_start_iter(gtk_text_view_get_buffer(view), &iter);
    gtk_text_view_scroll_to_iter(view, &iter, 0, TRUE, 0, 0);
    g_signal_emit_by_name(play_button(second), "clicked");
    wait_label(second, "Could not play · Click to retry");
    g_assert_null(labelled(first, "0:01"));
    g_signal_emit_by_name(play_button(first), "clicked");
    wait_label(first, "0:00");
    gtk_window_destroy(window);
}

static gboolean has_pixels(GdkPaintable *paintable) {
    GtkSnapshot *snapshot = gtk_snapshot_new();
    gdk_paintable_snapshot(paintable, snapshot, 16, 16);
    g_autoptr(GskRenderNode) node = gtk_snapshot_free_to_node(snapshot);
    return node != NULL;
}

static void image_cache(void) {
    g_autoptr(GBytes) sample = sample_jpeg(1200, 900);
    g_autofree char *path = g_build_filename(g_get_tmp_dir(), "index.md", NULL);
    // Distinct files exercise eviction beyond the 16 MP texture budget.
    g_autoptr(GString) md = g_string_new(NULL);
    for (int i = 0; i < 17; i++) {
        g_autofree char *name = g_strdup_printf("full%d.jpg", i);
        g_autofree char *copy = g_build_filename(g_get_tmp_dir(), name, NULL);
        g_assert_true(g_file_set_contents(copy, g_bytes_get_data(sample, NULL), g_bytes_get_size(sample), NULL));
        g_string_append_printf(md, "![image](%s)\n\n", name);
        for (int j = 0; j < 50; j++)
            g_string_append(md, "line\n\n");
    }
    g_autoptr(GtkWidget) widget = g_object_ref_sink(document_view("markdown", md->str, path, NULL));
    GtkTextView *view = GTK_TEXT_VIEW(widget);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    GtkWindow *w = present(view);
    wait_for_pictures(view, 1);
    GtkTextIter iter;
    gtk_text_buffer_get_start_iter(buffer, &iter);
    GdkPaintable *first = gtk_text_iter_get_paintable(&iter);
    g_assert_true(has_pixels(first));
    int width = gdk_paintable_get_intrinsic_width(first);
    for (int i = 1; i < 17; i++) {
        g_assert_true(gtk_text_buffer_get_iter_at_line(buffer, &iter, i * 51));
        gtk_text_view_scroll_to_iter(view, &iter, 0, TRUE, 0, 0);
        wait_for_pictures(view, i + 1);
    }
    g_assert_false(has_pixels(first));
    g_assert_cmpint(gdk_paintable_get_intrinsic_width(first), ==, width);
    gtk_text_buffer_get_start_iter(buffer, &iter);
    gtk_text_view_scroll_to_iter(view, &iter, 0, TRUE, 0, 0);
    gint64 deadline = g_get_monotonic_time() + 8 * G_TIME_SPAN_SECOND;
    while (!has_pixels(first)) {
        g_assert_true(g_get_monotonic_time() < deadline);
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
    gtk_window_destroy(w);
}

static void wide_table(void) {
    g_autoptr(GtkTextView) view =
        render("markdown", "|One|Two|Three|Four|\n|---|---|---|---|\n"
                           "|Long text wraps in a cell instead of growing forever. 这里也会自动换行。|"
                           "A very wide column with more words|Another wide column here|12345|\n\n"
                           "After the table $a+b$.\n");
    GtkWindow *window = present(view);
    wait_for_pictures(view, 1);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    GtkTextIter a;
    gtk_text_buffer_get_start_iter(buffer, &a);
    GtkTextChildAnchor *anchor = gtk_text_iter_get_child_anchor(&a);
    g_assert_nonnull(anchor);
    guint n;
    g_autofree GtkWidget **children = gtk_text_child_anchor_get_widgets(anchor, &n);
    g_assert_cmpint(n, ==, 1);
    g_assert_true(GTK_IS_SCROLLED_WINDOW(children[0]));
    GtkWidget *table = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(children[0]));
    g_assert_true(GTK_IS_TEXT_VIEW(table));
    g_assert_true(pango_context_get_font_map(gtk_text_view_get_ltr_context(GTK_TEXT_VIEW(table))) ==
                  gtk_widget_get_font_map(GTK_WIDGET(view)));
    GtkAdjustment *vertical = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(children[0]));
    GtkAdjustment *horizontal = gtk_scrolled_window_get_hadjustment(GTK_SCROLLED_WINDOW(children[0]));
    gint64 deadline = g_get_monotonic_time() + 3 * G_TIME_SPAN_SECOND;
    while (gtk_adjustment_get_upper(horizontal) <= gtk_adjustment_get_page_size(horizontal) ||
           gtk_adjustment_get_page_size(vertical) < 60 ||
           gtk_adjustment_get_page_size(vertical) < gtk_adjustment_get_upper(vertical)) {
        g_assert_true(g_get_monotonic_time() < deadline);
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
    g_assert_cmpint(gtk_text_buffer_get_line_count(gtk_text_view_get_buffer(GTK_TEXT_VIEW(table))), >,
                    2);
    gtk_window_set_default_size(window, 1190, 460);
    deadline = g_get_monotonic_time() + 3 * G_TIME_SPAN_SECOND;
    for (;;) {
        gtk_text_buffer_get_start_iter(buffer, &a);
        if (!gtk_text_iter_get_child_anchor(&a)) break;
        g_assert_true(g_get_monotonic_time() < deadline);
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
    GtkTextIter end;
    gtk_text_buffer_get_end_iter(buffer, &end);
    g_autofree char *text = gtk_text_buffer_get_text(buffer, &a, &end, TRUE);
    g_assert_true(g_str_has_prefix(text, "\tOne\tTwo\tThree\tFour\n"));
    g_assert_nonnull(strstr(text, "12345"));
    g_assert_nonnull(strstr(text, "\nAfter the table"));
    g_assert_cmpint(pictures(buffer, NULL), ==, 1);
    gtk_window_destroy(window);
}

static void display_math(void) {
    g_autoptr(GtkTextView) view = render("markdown",
        "Before\n\\[\n\\frac{a_1 + a_2}{2}\n\\]\nAfter\n$$x^2$$\nTail\n\n"
        "Inline $x^2$ and `$$y$$`\n\n~~~tex\n\\[x\\]\n~~~\n");
    GtkWindow *window = present(view);
    wait_for_pictures(view, 3);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    GtkTextIter a, b;
    gtk_text_buffer_get_bounds(buffer, &a, &b);
    g_autofree char *slice = gtk_text_buffer_get_slice(buffer, &a, &b, TRUE);
    g_assert_true(g_str_has_prefix(slice, "Before\n\xef\xbf\xbc\nAfter\n\xef\xbf\xbc\nTail"));
    g_assert_nonnull(strstr(slice, "Inline \xef\xbf\xbc and $$y$$"));
    g_assert_nonnull(strstr(slice, "\\[x\\]"));
    gtk_text_buffer_get_iter_at_line(buffer, &a, 1);
    g_autoptr(GSList) tags = gtk_text_iter_get_tags(&a);
    gboolean centered = FALSE;
    for (GSList *it = tags; it; it = it->next) {
        GtkJustification justify;
        g_object_get(it->data, "justification", &justify, NULL);
        centered |= justify == GTK_JUSTIFY_CENTER;
    }
    g_assert_true(centered);
    gtk_window_destroy(window);
}

static void markdown_layout(void) {
    g_autoptr(GtkTextView) view =
        render("markdown", "# Title\n\nSoft\nbreak  \nhard break\n\n> Quote\n\n---\n\n"
                           "## Section\n\n- Item\n\n```c\nint a;\nint b;\n```\n");
    GtkWindow *window = present(view);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    GtkTextIter start, end, pos;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    g_autofree char *text = gtk_text_buffer_get_text(buffer, &start, &end, TRUE);
    g_assert_cmpstr(text, ==, "Title\nSoft break\nhard break\nQuote\n\nSection\n• Item\nint a;\nint b;\n");
    const char *words[] = {"Title", "Section", "Soft", "Quote", "int a", "int b"};
    GdkRectangle bounds[G_N_ELEMENTS(words)];
    for (guint i = 0; i < G_N_ELEMENTS(words); i++) {
        g_assert_true(gtk_text_iter_forward_search(&start, words[i], 0, &pos, NULL, NULL));
        gtk_text_view_get_iter_location(view, &pos, &bounds[i]);
    }
    g_assert_cmpint(bounds[0].height, >, bounds[1].height);
    g_assert_cmpint(bounds[1].height, >, bounds[2].height);
    g_assert_cmpint(bounds[3].x, >, bounds[2].x);
    g_assert_cmpint(bounds[4].x, >, bounds[2].x);
    g_assert_cmpint(bounds[5].x, ==, bounds[4].x);
    gtk_window_destroy(window);
}

static void png_preview(gboolean alpha) {
    g_autofree char *path = g_build_filename(g_get_tmp_dir(), "预览.png", NULL);
    cairo_surface_t *png =
        cairo_image_surface_create(alpha ? CAIRO_FORMAT_ARGB32 : CAIRO_FORMAT_RGB24, 960, 640);
    cairo_t *cr = cairo_create(png);
    cairo_set_source_rgba(cr, 1, 0, 0, alpha ? 0.5 : 1);
    cairo_paint(cr);
    cairo_destroy(cr);
    g_assert_cmpint(cairo_surface_write_to_png(png, path), ==, CAIRO_STATUS_SUCCESS);
    cairo_surface_destroy(png);

    g_autoptr(GCancellable) stop = g_cancellable_new();
    g_autoptr(GError) error = NULL;
    g_autoptr(GBytes) bytes = read_file(path, NULL, MEDIA_LIMIT, FALSE, NULL, stop, &error);
    g_assert_no_error(error);
    Image img = {0};
    g_assert_true(image_decode(&img, bytes, 500, 200, stop, &error));
    g_assert_no_error(error);
    g_assert_null(img.animation);
    g_assert_cmpint(img.width, ==, 960);
    g_assert_cmpint(img.height, ==, 640);
    g_assert_cmpint(gdk_texture_get_width(img.texture), ==, 300);
    g_assert_cmpint(gdk_texture_get_height(img.texture), ==, 200);
    g_autofree guint32 *pixels = g_new(guint32, 300 * 200);
    gdk_texture_download(img.texture, (guchar *)pixels, 300 * 4);
    g_assert_cmphex(pixels[100 * 300 + 150], ==, alpha ? 0x80800000 : 0xffff0000);
    image_clear(&img);

    // Reuse the encoded bytes on zoom, never upscale past actual pixels.
    g_assert_true(image_decode(&img, bytes, 1200, 1200, stop, &error));
    g_assert_no_error(error);
    g_assert_cmpint(gdk_texture_get_width(img.texture), ==, 960);
    g_assert_cmpint(gdk_texture_get_height(img.texture), ==, 640);
    image_clear(&img);
}

// Verify pixels, not just navigation state. The first page is red and
// the last green, with a landscape page among the portrait pages.
static void wait_for_color(GtkWidget *scroll, guint32 expected) {
    g_autoptr(GdkPaintable) paintable = gtk_widget_paintable_new(scroll);
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    while (g_get_monotonic_time() < deadline) {
        g_main_context_iteration(NULL, FALSE);
        int w = gtk_widget_get_width(scroll), h = gtk_widget_get_height(scroll);
        if (w && h) {
            GtkSnapshot *snapshot = gtk_snapshot_new();
            gdk_paintable_snapshot(paintable, snapshot, w, h);
            g_autoptr(GskRenderNode) node = gtk_snapshot_free_to_node(snapshot);
            if (node) {
                GskRenderer *renderer = gtk_native_get_renderer(gtk_widget_get_native(scroll));
                graphene_rect_t center = GRAPHENE_RECT_INIT(w / 2, h / 2, 1, 1);
                g_autoptr(GdkTexture) pixel = gsk_renderer_render_texture(renderer, node, &center);
                guint32 actual;
                gdk_texture_download(pixel, (guchar *)&actual, 4);
                if (actual == expected) return;
            }
        }
        g_usleep(1000);
    }
    g_error("Timed out waiting for PDF page color %#x", expected);
}

static void scroll_pdf(void) {
    g_autofree char *path = g_build_filename(g_get_tmp_dir(), "mixed.pdf", NULL);
    cairo_surface_t *pdf = cairo_pdf_surface_create(path, 600, 800);
    cairo_t *cr = cairo_create(pdf);
    for (int i = 1; i <= 500; i++) {
        cairo_pdf_surface_set_size(pdf, i == 2 ? 800 : 600, i == 2 ? 400 : 800);
        cairo_set_source_rgb(cr, i == 1, i == 500, i == 2);
        cairo_paint(cr);
        if (i == 1) {
            cairo_set_source_rgb(cr, 0, 0, 0);
            cairo_move_to(cr, 32, 40);
            cairo_show_text(cr, "Selectable text");
        }
        cairo_show_page(cr);
    }
    cairo_destroy(cr);
    cairo_surface_finish(pdf);
    g_assert_cmpint(cairo_surface_status(pdf), ==, CAIRO_STATUS_SUCCESS);
    cairo_surface_destroy(pdf);
    g_autoptr(GCancellable) stop = g_cancellable_new();
    g_autoptr(GError) error = NULL;
    Preview preview = {.stop = stop, .path = path};
    g_assert_true(pdf_open(&preview, &error));
    g_assert_no_error(error);
    g_autoptr(GBytes) data = read_file(path, NULL, MEDIA_LIMIT, FALSE, NULL, stop, &error);
    g_assert_no_error(error);
    g_assert_cmpint(remove(path), ==, 0);
    GtkWidget *controls = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    GtkWidget *scroll = preview.pdf->reader(preview.document, controls);
    GtkWidget *view = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(scroll));
    g_assert_cmpstr(G_OBJECT_TYPE_NAME(view), ==, "PpsView");
    GtkAdjustment *y = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll));
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_box_append(GTK_BOX(box), scroll);
    gtk_box_append(GTK_BOX(box), controls);
    GtkWidget *back = gtk_widget_get_first_child(controls);
    GtkLabel *number = GTK_LABEL(gtk_widget_get_next_sibling(back));
    GtkWidget *next = gtk_widget_get_next_sibling(GTK_WIDGET(number));
    GtkWindow *window = GTK_WINDOW(gtk_window_new());
    gtk_window_set_child(window, box);
    gtk_window_set_default_size(window, 504, 338);
    gtk_window_present(window);
    wait_for_color(scroll, 0xffff0000);
    g_assert_cmpstr(gtk_label_get_text(number), ==, "Page 1 of 500");
    g_assert_false(gtk_widget_get_sensitive(back));
    double height = gtk_adjustment_get_upper(y);
    g_assert_true(preview.pdf->key(scroll, GDK_KEY_plus, GDK_CONTROL_MASK));
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    while (gtk_adjustment_get_upper(y) <= height) {
        g_assert_true(g_get_monotonic_time() < deadline);
        g_main_context_iteration(NULL, FALSE);
    }
    g_assert_true(preview.pdf->key(scroll, GDK_KEY_0, GDK_CONTROL_MASK));
    while (gtk_adjustment_get_upper(y) != height) {
        g_assert_true(g_get_monotonic_time() < deadline);
        g_main_context_iteration(NULL, FALSE);
    }
    g_signal_emit_by_name(next, "clicked");
    wait_for_color(scroll, 0xff0000ff);
    g_assert_cmpstr(gtk_label_get_text(number), ==, "Page 2 of 500");
    g_assert_true(gtk_widget_grab_focus(back));
    g_signal_emit_by_name(back, "clicked");
    wait_for_color(scroll, 0xffff0000);
    g_assert_cmpstr(gtk_label_get_text(number), ==, "Page 1 of 500");
    GtkWidget *focus = gtk_window_get_focus(window);
    g_assert_nonnull(focus);
    g_assert_true(focus == view || gtk_widget_is_ancestor(focus, view));
    for (int i = 1; i <= 50; i++) gtk_adjustment_set_value(y, i * height / 50);
    wait_for_color(scroll, 0xff00ff00);
    g_assert_cmpstr(gtk_label_get_text(number), ==, "Page 500 of 500");
    g_assert_false(gtk_widget_get_sensitive(next));
    g_assert_true(preview.pdf->key(scroll, GDK_KEY_Home, 0));
    wait_for_color(scroll, 0xffff0000);
    g_assert_true(preview.pdf->key(scroll, GDK_KEY_a, GDK_CONTROL_MASK));
    g_assert_true(preview.pdf->key(scroll, GDK_KEY_c, GDK_CONTROL_MASK));
    GdkContentProvider *copy = gdk_clipboard_get_content(gtk_widget_get_clipboard(view));
    g_assert_nonnull(copy);
    g_auto(GValue) value = G_VALUE_INIT;
    g_value_init(&value, G_TYPE_STRING);
    g_assert_true(gdk_content_provider_get_value(copy, &value, &error));
    g_assert_no_error(error);
    g_assert_nonnull(strstr(g_value_get_string(&value), "Selectable text"));
    gtk_adjustment_set_value(y, height / 2);
    GObject *doc = preview.document;
    g_object_add_weak_pointer(doc, (gpointer *)&doc);
    g_clear_object(&preview.document);
    gtk_window_destroy(window);
    deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    while (doc && g_get_monotonic_time() < deadline) {
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
    g_assert_null(doc);

    // Exercise the SFTP byte path, including cancellation and a bad file.
    preview.bytes = data;
    g_assert_true(pdf_open(&preview, &error));
    g_assert_no_error(error);
    g_clear_object(&preview.document);
    g_cancellable_cancel(stop);
    g_assert_false(pdf_open(&preview, &error));
    g_assert_error(error, G_IO_ERROR, G_IO_ERROR_CANCELLED);
    g_clear_error(&error);
    g_cancellable_reset(stop);
    g_autoptr(GBytes) invalid = g_bytes_new_static("%PDF-", 5);
    preview.bytes = invalid;
    g_assert_false(pdf_open(&preview, &error));
    g_assert_nonnull(error);
}

static void decoder(void) {
    g_autoptr(GCancellable) stop = g_cancellable_new();
    g_autoptr(GError) error = NULL;
    g_autoptr(GBytes) bytes = sample_jpeg(3200, 2400);
    Image img = {0};
    g_assert_true(image_decode(&img, bytes, 800, 600, stop, &error));
    g_assert_no_error(error);
    g_assert_cmpint(img.width, ==, 3200);
    g_assert_cmpint(gdk_texture_get_width(img.texture), ==, 800);
    image_clear(&img);
}

int main(void) {
    g_autofree char *config = g_dir_make_tmp("document-settings-XXXXXX", NULL);
    g_assert_nonnull(config);
    g_setenv("XDG_CONFIG_HOME", config, TRUE);
    adw_init();
    g_object_set(gtk_settings_get_default(), "gtk-enable-animations", FALSE, NULL);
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
    g_autoptr(GtkTextView) view =
        render("markdown",
               "# 标题 🙂\n\nA **bold** [link](https://example.org) [bad](javascript:alert)\n\n"
               "|Name|Count|\n|:---|---:|\n|中文|2|\n||3|\n\n"
               "```c\nint x = 42;\n```\n\n$5 and $10\n\n$x^2$ and `$y$`\n\n\\[x^2\\] and `\\[x\\]`\n");
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    g_assert_cmpint(pictures(buffer, NULL), ==, 0);
    GtkWindow *window = present(view);
    wait_for_pictures(view, 2);
    reader_fonts(view);
    g_assert_null(gtk_widget_get_font_map(GTK_WIDGET(plain)));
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
    gtk_window_destroy(window);
    inline_images();
    media_sources();
    markdown_video();
    web_images();
    markdown_layout();
    display_math();
    wide_table();
    image_cache();
    decoder();
    scroll_pdf();
    png_preview(FALSE);
    png_preview(TRUE);
    const char *formulas[] = {"$$x^3$$", "$\\frac{1}{2}$", "\\[x+1\\]"};
    for (size_t i = 0; i < G_N_ELEMENTS(formulas); ++i) {
        g_autoptr(GtkTextView) math = render("formula", formulas[i]);
        gtk_text_buffer_get_start_iter(gtk_text_view_get_buffer(math), &a);
        GdkPaintable *image = gtk_text_iter_get_paintable(&a);
        g_assert_nonnull(image);
        g_assert_cmpint(gdk_paintable_get_intrinsic_width(image), >, 4);
    }
    for (int i = 0; i < 25; ++i) {
        g_autoptr(GtkTextView) closing =
            g_object_ref_sink(g_object_new(embodied_document_get_type(), "markdown", "$x_2$", NULL));
    }
    g_autoptr(GtkTextView) last = render("markdown", "done");
    return 0;
}
