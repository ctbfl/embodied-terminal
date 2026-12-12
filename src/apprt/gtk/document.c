// Native Markdown and math previews. Only the GTK thread touches the view.
// The worker produces UTF-8, character ranges and immutable textures.
#include "embodied/preview.h"
#include <gtksourceview/gtksource.h>
#include <lsmmathmldocument.h>
#include <lsmdomview.h>
#include <math.h>
#include <md4c.h>
#include <string.h>

typedef struct {
    GtkTextView parent;
    GCancellable *cancel;
    GTask *document;
    guint idle;
    char *directory;
    Session *session;
} EmbodiedDocument;
typedef GtkTextViewClass EmbodiedDocumentClass;
G_DEFINE_FINAL_TYPE(EmbodiedDocument, embodied_document, GTK_TYPE_TEXT_VIEW)

enum { PROP_MARKDOWN = 1, PROP_FORMULA, PROP_TEXT };

#define READER_FONT "Noto Sans SC"

typedef enum {
    BOLD,
    ITALIC,
    STRIKE,
    MONO,
    QUOTE,
    HEADING,
    LINK,
    TABLE,
    CODE_BLOCK,
    MATH,
    PICTURE,
    N_STYLES
} Style;

// A paintable preserves its place in the text when the texture is evicted.
// Multiple references to the same picture share both geometry and storage.
typedef struct {
    GObject parent;
    GdkTexture *texture;
    int width, height;
} InlinePicture;
typedef GObjectClass InlinePictureClass;

static int picture_width(GdkPaintable *p) {
    return ((InlinePicture *)p)->width;
}
static int picture_height(GdkPaintable *p) {
    return ((InlinePicture *)p)->height;
}
static void picture_snapshot(GdkPaintable *p, GdkSnapshot *snapshot, double w, double h) {
    InlinePicture *pic = (InlinePicture *)p;
    if (pic->texture) gdk_paintable_snapshot(GDK_PAINTABLE(pic->texture), snapshot, w, h);
}
static void paintable_init(GdkPaintableInterface *iface) {
    iface->get_intrinsic_width = picture_width;
    iface->get_intrinsic_height = picture_height;
    iface->snapshot = picture_snapshot;
}
G_DEFINE_FINAL_TYPE_WITH_CODE(InlinePicture, inline_picture, G_TYPE_OBJECT,
                              G_IMPLEMENT_INTERFACE(GDK_TYPE_PAINTABLE, paintable_init))
static void picture_dispose(GObject *obj) {
    g_clear_object(&((InlinePicture *)obj)->texture);
    G_OBJECT_CLASS(inline_picture_parent_class)->dispose(obj);
}
static void inline_picture_class_init(InlinePictureClass *klass) {
    G_OBJECT_CLASS(klass)->dispose = picture_dispose;
}
static void inline_picture_init(InlinePicture *pic) {
}

static void fit_picture(InlinePicture *pic, int width) {
    if (!pic->texture) return;
    int w = gdk_texture_get_width(pic->texture);
    int h = gdk_texture_get_height(pic->texture);
    int new_width = MIN(width, w);
    int new_height = MAX(1, (int)round((double)h * new_width / w));
    if (pic->width == new_width && pic->height == new_height) return;
    pic->width = new_width;
    pic->height = new_height;
    gdk_paintable_invalidate_size(GDK_PAINTABLE(pic));
}

typedef struct {
    Style style;
    int start, end;
    guint level;
    char *detail;
    GdkTexture *image;
    PangoTabArray *tabs;
    int table_width;
    GtkWidget *scroll;
    GtkTextMark *mark;
    gboolean done, ready, loading;
    InlinePicture *picture;
    guint64 seen;
} Range;

typedef struct {
    GWeakRef view;
    GCancellable *cancel;
    char *input;
    gboolean formula, dark;
    GString *text, *math;
    const char *bracket;
    int bracket_bytes, bracket_chars;
    GArray *ranges;
    int chars, depth, list_depth;
    guint stack[128], lists[64], column;
    int widths[128], row_widths[128], row_char;
    guint row_ranges, cells;
    gsize row_byte;
    PangoFontMap *fonts;
    PangoFontDescription *font;
    PangoLayout *measure;
    MD_ALIGN align[128];
    int cell_start, columns;
    guint pixels, formulas, in_image;
    guint pending, image_pixels, highlights;
    GPtrArray *deferred;
    GQueue resident;
    guint64 pass;
    GHashTable *languages, *resources;
    char *directory;
    Session *session;
} Document;

static void free_document(gpointer data) {
    Document *doc = data;
    g_weak_ref_clear(&doc->view);
    g_free(doc->input);
    g_clear_pointer(&doc->font, pango_font_description_free);
    g_clear_object(&doc->measure);
    g_clear_object(&doc->fonts);
    if (doc->text) g_string_free(doc->text, TRUE);
    if (doc->math) g_string_free(doc->math, TRUE);
    g_clear_pointer(&doc->deferred, g_ptr_array_unref);
    g_queue_clear(&doc->resident);
    g_clear_pointer(&doc->languages, g_hash_table_unref);
    g_clear_pointer(&doc->resources, g_hash_table_unref);
    g_free(doc->directory);
    if (doc->session) {
        session_clear(doc->session);
        g_free(doc->session);
    }
    for (guint i = 0; i < doc->ranges->len; i++) {
        Range *r = &g_array_index(doc->ranges, Range, i);
        g_free(r->detail);
        g_clear_object(&r->image);
        g_clear_object(&r->picture);
        if (r->tabs) pango_tab_array_free(r->tabs);
    }
    g_array_unref(doc->ranges);
    g_free(doc);
}

static void append(Document *d, const char *text, gssize len) {
    g_string_append_len(d->text, text, len);
    d->chars += g_utf8_strlen(text, len);
}

static void newline(Document *d) {
    if (d->text->len && d->text->str[d->text->len - 1] != '\n') append(d, "\n", 1);
}

static int begin(Document *d, Style style, const MD_ATTRIBUTE *detail) {
    if (d->depth == G_N_ELEMENTS(d->stack) || d->ranges->len >= 32768) return 1;
    Range r = {.style = style, .start = d->chars};
    if (detail && detail->size && detail->size <= 4096) r.detail = g_strndup(detail->text, detail->size);
    d->stack[d->depth++] = d->ranges->len;
    g_array_append_val(d->ranges, r);
    return 0;
}

static Range *end(Document *d) {
    Range *r = &g_array_index(d->ranges, Range, d->stack[--d->depth]);
    r->end = d->chars;
    return r;
}

// Lasem's embedded itex parser uses process-global lexer state. Serialize it
// off the UI thread and limit the total pixel storage across a document.
static GdkTexture *typeset(Document *d, const char *tex) {
    static GMutex lock;
    g_mutex_lock(&lock);
    GdkTexture *texture = NULL;
    if (g_cancellable_is_cancelled(d->cancel) || d->formulas++ >= 128 || strlen(tex) > 32768 ||
        !d->pixels)
        goto out;
    LsmMathmlDocument *doc = lsm_mathml_document_new_from_itex(tex, -1, NULL);
    if (!doc) goto out;
    LsmDomView *view = lsm_dom_document_create_view(LSM_DOM_DOCUMENT(doc));
    double w, h;
    lsm_dom_view_get_size(view, &w, &h, NULL);
    double scale = d->formula ? 2.0 : 1.3;
    if (w > 0 && h > 0 && w * scale <= 4096 && h * scale <= 2048) {
        int width = ceil(w * scale) + 4, height = ceil(h * scale) + 4;
        if ((guint)(width * height) <= d->pixels) {
            d->pixels -= width * height;
            cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, width, height);
            cairo_t *cr = cairo_create(surface);
            cairo_translate(cr, 2, 2);
            cairo_scale(cr, scale, scale);
            lsm_dom_view_render(view, cr, 0, 0);
            if (d->dark) {
                cairo_set_operator(cr, CAIRO_OPERATOR_IN);
                cairo_set_source_rgb(cr, .96, .96, .96);
                cairo_paint(cr);
            }
            if (cairo_status(cr) == CAIRO_STATUS_SUCCESS) {
                cairo_surface_flush(surface);
                int stride = cairo_image_surface_get_stride(surface);
                GBytes *bytes = g_bytes_new(cairo_image_surface_get_data(surface), stride * height);
                texture = gdk_memory_texture_new(width, height, GDK_MEMORY_DEFAULT, bytes, stride);
                g_bytes_unref(bytes);
            }
            cairo_destroy(cr);
            cairo_surface_destroy(surface);
        }
    }
    g_object_unref(view);
    g_object_unref(doc);
out:
    g_mutex_unlock(&lock);
    return texture;
}

static int equation(Document *d, const char *tex) {
    if (begin(d, MATH, NULL)) return 1;
    if (d->formula) {
        Range *range = end(d);
        range->image = typeset(d, tex);
        if (range->image)
            append(d, "\xef\xbf\xbc", 3);
        else
            append(d, tex, -1);
    } else {
        append(d, tex, -1);
        end(d)->detail = g_strdup(tex);
    }
    return 0;
}

// The parser owns this Pango layout. Only rows that need wrapping are
// split, and rich cells retain their original Markdown ranges.
#define CELL_WIDTH 288
static int measure_cell(Document *d, const char *text) {
    if (!d->measure) {
        PangoContext *context = pango_font_map_create_context(d->fonts);
        d->measure = pango_layout_new(context);
        g_object_unref(context);
        pango_layout_set_font_description(d->measure, d->font);
        pango_layout_set_wrap(d->measure, PANGO_WRAP_WORD_CHAR);
    }
    pango_layout_set_width(d->measure, -1);
    pango_layout_set_text(d->measure, text, -1);
    int width;
    pango_layout_get_pixel_size(d->measure, &width, NULL);
    return width;
}

static void finish_row(Document *d) {
    gboolean wrap = FALSE;
    for (int i = 0; i < d->columns; i++) {
        if (d->row_widths[i] > CELL_WIDTH) wrap = TRUE;
    }
    wrap = wrap && d->row_ranges == d->ranges->len;
    for (int i = 0; i < d->columns; i++) {
        int w = d->row_widths[i];
        if (wrap) w = MIN(CELL_WIDTH, w);
        d->widths[i] = MAX(d->widths[i], w);
    }
    if (!wrap) return;
    g_auto(GStrv) cells = g_strsplit(d->text->str + d->row_byte + 1, "\t", d->columns);
    GPtrArray *parts[128] = {0};
    guint rows = 1;
    for (int i = 0; i < d->columns; i++) {
        if (d->row_widths[i] <= CELL_WIDTH) continue;
        pango_layout_set_width(d->measure, CELL_WIDTH * PANGO_SCALE);
        pango_layout_set_text(d->measure, cells[i], -1);
        parts[i] = g_ptr_array_new_with_free_func(g_free);
        for (GSList *line = pango_layout_get_lines_readonly(d->measure); line; line = line->next) {
            PangoLayoutLine *l = line->data;
            g_ptr_array_add(parts[i], g_strndup(cells[i] + l->start_index, l->length));
        }
        rows = MAX(rows, parts[i]->len);
    }
    g_string_truncate(d->text, d->row_byte);
    d->chars = d->row_char;
    for (guint line = 0; line < rows; line++) {
        if (line) append(d, "\n", 1);
        for (int i = 0; i < d->columns; i++) {
            append(d, "\t", 1);
            if (!parts[i]) {
                if (!line) append(d, cells[i], -1);
            } else if (line < parts[i]->len)
                append(d, g_ptr_array_index(parts[i], line), -1);
        }
    }
    for (int i = 0; i < d->columns; i++)
        if (parts[i]) g_ptr_array_unref(parts[i]);
}

static int enter_block(MD_BLOCKTYPE type, void *detail, void *data) {
    Document *d = data;
    d->bracket = NULL;
    if (g_cancellable_is_cancelled(d->cancel)) return 1;
    switch (type) {
    case MD_BLOCK_H:
        return begin(d, HEADING, NULL);
    case MD_BLOCK_QUOTE:
        return begin(d, QUOTE, NULL);
    case MD_BLOCK_CODE:
        return begin(d, CODE_BLOCK, &((MD_BLOCK_CODE_DETAIL *)detail)->lang);
    case MD_BLOCK_OL:
    case MD_BLOCK_UL:
        if (d->list_depth == G_N_ELEMENTS(d->lists)) return 1;
        d->lists[d->list_depth++] = type == MD_BLOCK_UL ? 0 : ((MD_BLOCK_OL_DETAIL *)detail)->start;
        break;
    case MD_BLOCK_LI: {
        newline(d);
        for (int i = 1; i < d->list_depth; ++i)
            append(d, "  ", 2);
        guint *n = &d->lists[d->list_depth - 1];
        char prefix[24];
        if (*n)
            append(d, prefix, g_snprintf(prefix, sizeof prefix, "%u. ", (*n)++));
        else
            append(d, "• ", -1);
        break;
    }
    case MD_BLOCK_HR:
        append(d, "────────────\n", -1);
        break;
    case MD_BLOCK_TABLE:
        d->columns = ((MD_BLOCK_TABLE_DETAIL *)detail)->col_count;
        if (d->columns <= 0 || d->columns > (int)G_N_ELEMENTS(d->widths)) return 1;
        memset(d->widths, 0, sizeof d->widths);
        return begin(d, TABLE, NULL);
    case MD_BLOCK_TR:
        d->row_byte = d->text->len;
        d->row_char = d->chars;
        d->row_ranges = d->ranges->len;
        d->column = 0;
        break;
    case MD_BLOCK_TH:
    case MD_BLOCK_TD:
        if (d->column >= (guint)d->columns || ++d->cells > 65536) return 1;
        d->align[d->column] = ((MD_BLOCK_TD_DETAIL *)detail)->align;
        append(d, "\t", 1);
        d->cell_start = d->text->len;
        if (type == MD_BLOCK_TH) return begin(d, BOLD, NULL);
        break;
    default:
        break;
    }
    return 0;
}

static int leave_block(MD_BLOCKTYPE type, void *detail, void *data) {
    Document *d = data;
    switch (type) {
    case MD_BLOCK_OL:
    case MD_BLOCK_UL:
        d->list_depth--;
        break;
    case MD_BLOCK_H:
        end(d)->level = ((MD_BLOCK_H_DETAIL *)detail)->level;
        newline(d);
        break;
    case MD_BLOCK_QUOTE:
    case MD_BLOCK_CODE:
        end(d);
        newline(d);
        break;
    case MD_BLOCK_TR:
        if (d->column != (guint)d->columns) return 1;
        finish_row(d);
        newline(d);
        break;
    case MD_BLOCK_LI:
    case MD_BLOCK_P:
        newline(d);
        break;
    case MD_BLOCK_TH:
    case MD_BLOCK_TD: {
        if (type == MD_BLOCK_TH) end(d);
        if (d->text->len - d->cell_start > 32768) return 1;
        char *value = d->text->str + d->cell_start;
        g_strdelimit(value, "\t\n\r", ' ');
        d->row_widths[d->column++] = measure_cell(d, value);
        break;
    }
    case MD_BLOCK_TABLE: {
        Range *table = end(d);
        table->tabs = pango_tab_array_new(d->columns, TRUE);
        int x = 10;
        for (int i = 0; i < d->columns; ++i) {
            int width = MAX(42, d->widths[i] + 6);
            PangoTabAlign align = PANGO_TAB_LEFT;
            int pos = x;
            if (d->align[i] == MD_ALIGN_CENTER) {
                align = PANGO_TAB_CENTER;
                pos += width / 2;
            }
            if (d->align[i] == MD_ALIGN_RIGHT) {
                align = PANGO_TAB_RIGHT;
                pos += width;
            }
            pango_tab_array_set_tab(table->tabs, i, align, pos);
            x += width + 22;
        }
        table->table_width = x;
        // Nested media must keep its marks in this buffer.
        for (guint i = d->stack[d->depth] + 1; i < d->ranges->len; i++) {
            Style style = g_array_index(d->ranges, Range, i).style;
            if (style == PICTURE || style == MATH) table->table_width = 0;
        }
        d->columns = 0;
        break;
    }
    default:
        break;
    }
    return 0;
}

static int enter_span(MD_SPANTYPE type, void *detail, void *data) {
    Document *d = data;
    d->bracket = NULL;
    if (d->in_image) {
        if (type == MD_SPAN_IMG) d->in_image++;
        return 0;
    }
    switch (type) {
    case MD_SPAN_IMG:
        d->in_image++;
        return begin(d, PICTURE, &((MD_SPAN_IMG_DETAIL *)detail)->src);
    case MD_SPAN_EM:
        return begin(d, ITALIC, NULL);
    case MD_SPAN_STRONG:
        return begin(d, BOLD, NULL);
    case MD_SPAN_DEL:
        return begin(d, STRIKE, NULL);
    case MD_SPAN_CODE:
        return begin(d, MONO, NULL);
    case MD_SPAN_A:
        return begin(d, LINK, &((MD_SPAN_A_DETAIL *)detail)->href);
    case MD_SPAN_LATEXMATH:
    case MD_SPAN_LATEXMATH_DISPLAY:
        g_string_assign(d->math, type == MD_SPAN_LATEXMATH ? "$" : "$$");
        break;
    default:
        break;
    }
    return 0;
}

static int leave_span(MD_SPANTYPE type, void *detail, void *data) {
    Document *d = data;
    d->bracket = NULL;
    if (d->in_image) {
        if (type == MD_SPAN_IMG && --d->in_image == 0) {
            if (g_array_index(d->ranges, Range, d->stack[d->depth - 1]).start == d->chars)
                append(d, "▧", -1);
            end(d);
        }
        return 0;
    }
    switch (type) {
    case MD_SPAN_EM:
    case MD_SPAN_STRONG:
    case MD_SPAN_DEL:
    case MD_SPAN_CODE:
    case MD_SPAN_A:
        end(d);
        break;
    case MD_SPAN_LATEXMATH:
    case MD_SPAN_LATEXMATH_DISPLAY: {
        gboolean display = type == MD_SPAN_LATEXMATH_DISPLAY;
        gboolean currency = !display && (g_ascii_isspace(d->math->str[1]) ||
                                         g_ascii_isspace(d->math->str[d->math->len - 1]));
        g_string_append(d->math, display ? "$$" : "$");
        if (currency)
            append(d, d->math->str, d->math->len);
        else
            return equation(d, d->math->str);
        break;
    }
    default:
        break;
    }
    return 0;
}

static int text(MD_TEXTTYPE type, const char *s, MD_SIZE size, void *data) {
    Document *d = data;
    if (g_cancellable_is_cancelled(d->cancel)) return 1;
    if (d->in_image) {
        append(d, s, size);
        return 0;
    }
    // MD4C reports escaped punctuation as a separate character from the
    // input. Recognize \[...\] in ordinary text only, never inside code.
    if (type == MD_TEXT_NORMAL && size == 1 && (*s == '[' || *s == ']') && s != d->input &&
        s[-1] == '\\') {
        if (*s == '[') {
            d->bracket = s - 1;
            d->bracket_bytes = d->text->len;
            d->bracket_chars = d->chars;
        } else if (d->bracket && s - d->bracket <= 32767) {
            g_autofree char *tex = g_strndup(d->bracket, s - d->bracket + 1);
            d->bracket = NULL;
            g_string_truncate(d->text, d->bracket_bytes);
            d->chars = d->bracket_chars;
            return equation(d, tex);
        }
    }
    switch (type) {
    case MD_TEXT_BR:
    case MD_TEXT_SOFTBR:
        append(d, "\n", 1);
        break;
    case MD_TEXT_LATEXMATH:
        g_string_append_len(d->math, s, size);
        break;
    default:
        append(d, s, size);
        break;
    }
    return 0;
}

static void parse(GTask *task, gpointer source, gpointer data, GCancellable *cancel) {
    Document *d = data;
    if (g_task_return_error_if_cancelled(task)) return;
    if (!d->formula) {
        // Build a private map off the GTK thread. The view takes over after
        // table measurement, without changing the terminal's font fallback.
        g_autoptr(GError) error = NULL;
        g_autofree char *exe = g_file_read_link("/proc/self/exe", &error);
        if (!exe) {
            g_task_return_error(task, g_steal_pointer(&error));
            return;
        }
        g_autofree char *bin = g_path_get_dirname(exe);
        g_autofree char *path =
            g_build_filename(bin, "..", "share", "ghostty", "fonts", "NotoSansSC.ttf", NULL);
        d->fonts = pango_cairo_font_map_new();
        if (!pango_font_map_add_font_file(d->fonts, path, &error)) {
            g_task_return_error(task, g_steal_pointer(&error));
            return;
        }
    }
    const MD_PARSER parser = {
        .flags = MD_FLAG_NOHTML | MD_FLAG_TABLES | MD_FLAG_STRIKETHROUGH | MD_FLAG_LATEXMATHSPANS,
        .enter_block = enter_block,
        .leave_block = leave_block,
        .enter_span = enter_span,
        .leave_span = leave_span,
        .text = text,
    };
    int rc = d->formula ? equation(d, d->input) : md_parse(d->input, strlen(d->input), &parser, d);
    g_clear_object(&d->measure);
    g_clear_pointer(&d->input, g_free);
    g_string_free(d->math, TRUE);
    d->math = NULL;
    if (g_task_return_error_if_cancelled(task)) return;
    if (rc)
        g_task_return_new_error(task, G_IO_ERROR, G_IO_ERROR_FAILED, "Markdown exceeds preview limits");
    else
        g_task_return_boolean(task, TRUE);
}

// Only explicit HTTP(S) links in expanded previews invoke a desktop action.
static void open_link(GtkGestureClick *gesture, int n, double x, double y, GtkTextView *view) {
    if (n != 1 || gtk_text_buffer_get_has_selection(gtk_text_view_get_buffer(view))) return;
    GtkRoot *root = gtk_widget_get_root(GTK_WIDGET(view));
    if (!GTK_IS_WINDOW(root) || !gtk_window_get_transient_for(GTK_WINDOW(root))) return;
    int bx, by;
    GtkTextIter iter;
    gtk_text_view_window_to_buffer_coords(view, GTK_TEXT_WINDOW_WIDGET, x, y, &bx, &by);
    if (!gtk_text_view_get_iter_at_location(view, &iter, bx, by)) return;
    g_autoptr(GSList) tags = gtk_text_iter_get_tags(&iter);
    for (GSList *item = tags; item; item = item->next) {
        const char *uri = g_object_get_data(item->data, "href");
        if (!uri) continue;
        g_autoptr(GtkUriLauncher) launcher = gtk_uri_launcher_new(uri);
        gtk_uri_launcher_launch(launcher, GTK_WINDOW(root), NULL, NULL, NULL);
        break;
    }
}

// Marks keep offsets valid as images replace their alternative text. The
// original source remains visible until decoding or typesetting succeeds.
static void highlight(Document *d, GtkTextBuffer *buffer, Range *r, GtkTextIter a, GtkTextIter b) {
    GtkSourceLanguageManager *manager = gtk_source_language_manager_get_default();
    const char *name = r->detail;
    if (g_str_equal(name, "python"))
        name = "python3";
    else if (g_str_equal(name, "bash"))
        name = "sh";
    else if (g_str_equal(name, "javascript"))
        name = "js";
    GtkSourceLanguage *lang = gtk_source_language_manager_get_language(manager, name);
    if (!lang) return;
    g_autofree char *code = gtk_text_buffer_get_text(buffer, &a, &b, TRUE);
    gsize size = strlen(code);
    if (size > 32768 || d->highlights + size > 256 * 1024) return;
    d->highlights += size;
    if (!d->languages) {
        d->languages = g_hash_table_new_full(NULL, NULL, NULL, g_object_unref);
    }
    GtkSourceBuffer *syntax = g_hash_table_lookup(d->languages, lang);
    if (!syntax) {
        syntax = gtk_source_buffer_new(gtk_text_buffer_get_tag_table(buffer));
        g_hash_table_insert(d->languages, lang, syntax);
        gtk_text_buffer_set_enable_undo(GTK_TEXT_BUFFER(syntax), FALSE);
        gtk_source_buffer_set_language(syntax, lang);
        gtk_source_buffer_set_style_scheme(syntax, gtk_source_style_scheme_manager_get_scheme(
                                                       gtk_source_style_scheme_manager_get_default(),
                                                       d->dark ? "Adwaita-dark" : "Adwaita"));
    }
    gtk_text_buffer_set_text(GTK_TEXT_BUFFER(syntax), code, size);
    GtkTextIter start, finish;
    gtk_text_buffer_get_bounds(GTK_TEXT_BUFFER(syntax), &start, &finish);
    gtk_source_buffer_ensure_highlight(syntax, &start, &finish);

    // Transfer styles without changing the selection or the underlying text.
    int base = gtk_text_iter_get_offset(&a);
    while (!gtk_text_iter_is_end(&start)) {
        GtkTextIter next = start;
        gtk_text_iter_forward_to_tag_toggle(&next, NULL);
        g_autoptr(GSList) tags = gtk_text_iter_get_tags(&start);
        if (tags) {
            gtk_text_buffer_get_iter_at_offset(buffer, &a, base + gtk_text_iter_get_offset(&start));
            gtk_text_buffer_get_iter_at_offset(buffer, &b, base + gtk_text_iter_get_offset(&next));
            for (GSList *t = tags; t; t = t->next)
                gtk_text_buffer_apply_tag(buffer, t->data, &a, &b);
        }
        start = next;
    }
}

static void schedule(EmbodiedDocument *self);

static void decode(GTask *task, gpointer source, gpointer data, GCancellable *cancel) {
    Document *d = g_task_get_task_data(G_TASK(source));
    Range *r = data;
    g_autoptr(GError) error = NULL;
    GdkTexture *texture =
        r->style == MATH ? typeset(d, r->detail)
                         : picture_load(r->detail, d->directory, d->session, 1200, 900, cancel, &error);
    if (error)
        g_task_return_error(task, g_steal_pointer(&error));
    else
        g_task_return_pointer(task, texture, texture ? g_object_unref : NULL);
}

static guint pixel_count(GdkTexture *texture) {
    return gdk_texture_get_width(texture) * gdk_texture_get_height(texture);
}

static gboolean reserve_picture(Document *d, guint pixels) {
    while (d->image_pixels + pixels > PIXEL_LIMIT) {
        GList *oldest = NULL;
        for (GList *it = d->resident.head; it; it = it->next) {
            Range *r = it->data;
            if (r->seen == d->pass) continue;
            if (!oldest || r->seen < ((Range *)oldest->data)->seen) oldest = it;
        }
        if (!oldest) return FALSE;
        Range *r = oldest->data;
        g_queue_delete_link(&d->resident, oldest);
        d->image_pixels -= pixel_count(r->picture->texture);
        g_clear_object(&r->picture->texture);
        gdk_paintable_invalidate_contents(GDK_PAINTABLE(r->picture));
        r->ready = FALSE;
    }
    d->image_pixels += pixels;
    return TRUE;
}

static void decoded(GObject *source, GAsyncResult *result, gpointer data) {
    Document *d = g_task_get_task_data(G_TASK(source));
    g_autoptr(GtkTextView) view = g_weak_ref_get(&d->view);
    if (!view || g_cancellable_is_cancelled(d->cancel)) return;
    Range *r = data;
    d->pending--;
    g_autoptr(GError) error = NULL;
    g_autoptr(GdkTexture) texture = g_task_propagate_pointer(G_TASK(result), &error);
    r->loading = FALSE;
    if (texture && r->style == MATH) {
        r->image = g_steal_pointer(&texture);
    } else if (texture && reserve_picture(d, pixel_count(texture))) {
        if (!r->picture) r->picture = g_object_new(inline_picture_get_type(), NULL);
        r->picture->texture = g_steal_pointer(&texture);
        g_queue_push_tail(&d->resident, r);
        gdk_paintable_invalidate_contents(GDK_PAINTABLE(r->picture));
    }
    if (error) g_debug("Markdown image: %s", error->message);
    r->ready = TRUE;
    schedule((EmbodiedDocument *)view);
}

static GdkPaintable *fit(GdkTexture *texture, int width) {
    int w = gdk_texture_get_width(texture), h = gdk_texture_get_height(texture);
    if (w <= width) return GDK_PAINTABLE(g_object_ref(texture));
    float height = (float)h * width / w;
    GtkSnapshot *s = gtk_snapshot_new();
    gtk_snapshot_append_texture(s, texture, &GRAPHENE_RECT_INIT(0, 0, width, height));
    return gtk_snapshot_free_to_paintable(s, &GRAPHENE_SIZE_INIT(width, height));
}

// GtkTextView is scrollable, so its natural height can be just one line.
// Use the laid-out document height. Only tall tables need vertical scrolling.
static void table_height(GtkAdjustment *adjustment, GtkScrolledWindow *scroll) {
    double content = gtk_adjustment_get_upper(adjustment);
    if (content <= gtk_adjustment_get_page_size(adjustment)) return;
    int bar = 0;
    gtk_widget_measure(gtk_scrolled_window_get_hscrollbar(scroll), GTK_ORIENTATION_VERTICAL, -1, &bar,
                       NULL, NULL, NULL);
    int height = MIN(480, (int)ceil(content) + bar);
    if (height > gtk_scrolled_window_get_min_content_height(scroll))
        gtk_scrolled_window_set_min_content_height(scroll, height);
}

static void reader_fonts(GtkTextView *view, PangoFontMap *fonts) {
    gtk_widget_set_font_map(GTK_WIDGET(view), fonts);
    // A mapped GtkTextView already has two separate layout contexts.
    // Changing the widget map alone only updates its default context.
    pango_context_set_font_map(gtk_text_view_get_ltr_context(view), fonts);
    pango_context_set_font_map(gtk_text_view_get_rtl_context(view), fonts);
}

// Wide tables get one selectable GtkTextView, never a widget per cell.
// GTK lays out the visible rows and owns horizontal scrolling.
static void scroll_table(GtkTextView *view, Range *r, GtkTextIter *a, GtkTextIter *b, int width) {
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    g_autoptr(GtkTextBuffer) copy = gtk_text_buffer_new(gtk_text_buffer_get_tag_table(buffer));
    gtk_text_buffer_set_enable_undo(copy, FALSE);
    GtkTextIter start;
    gtk_text_buffer_get_start_iter(copy, &start);
    gtk_text_iter_backward_char(b);
    gtk_text_buffer_insert_range(copy, &start, a, b);
    GtkWidget *grid = gtk_text_view_new_with_buffer(copy);
    reader_fonts(GTK_TEXT_VIEW(grid), gtk_widget_get_font_map(GTK_WIDGET(view)));
    gtk_text_view_set_editable(GTK_TEXT_VIEW(grid), FALSE);
    gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(grid), FALSE);
    GtkGesture *click = gtk_gesture_click_new();
    g_signal_connect(click, "released", G_CALLBACK(open_link), grid);
    gtk_widget_add_controller(grid, GTK_EVENT_CONTROLLER(click));
    r->scroll = gtk_scrolled_window_new();
    GtkScrolledWindow *scroll = GTK_SCROLLED_WINDOW(r->scroll);
    gtk_scrolled_window_set_policy(scroll, GTK_POLICY_AUTOMATIC, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_has_frame(scroll, TRUE);
    gtk_scrolled_window_set_overlay_scrolling(scroll, FALSE);
    g_signal_connect_object(gtk_scrolled_window_get_vadjustment(scroll), "changed",
                            G_CALLBACK(table_height), scroll, 0);
    gtk_scrolled_window_set_child(scroll, grid);
    gtk_widget_set_size_request(r->scroll, width, -1);
    gtk_text_buffer_delete(buffer, a, b);
    GtkTextChildAnchor *anchor = gtk_text_buffer_create_child_anchor(buffer, a);
    gtk_text_view_add_child_at_anchor(view, r->scroll, anchor);
}

// The same view moves between the compact card and the reading window.
// Once a table fits, put it back into the main selection and copy range.
static void inline_table(GtkTextBuffer *buffer, Range *r, GtkTextIter *anchor) {
    GtkWidget *grid = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(r->scroll));
    GtkTextBuffer *copy = gtk_text_view_get_buffer(GTK_TEXT_VIEW(grid));
    GtkTextIter start, end, after = *anchor;
    gtk_text_iter_forward_char(&after);
    gtk_text_buffer_get_bounds(copy, &start, &end);
    gtk_text_buffer_insert_range(buffer, &after, &start, &end);
    gtk_text_buffer_get_iter_at_mark(buffer, anchor, r->mark);
    after = *anchor;
    gtk_text_iter_forward_char(&after);
    gtk_text_buffer_delete(buffer, anchor, &after);
    r->scroll = NULL;
}

static gboolean visible_work(gpointer data) {
    EmbodiedDocument *self = data;
    self->idle = 0;
    if (!gtk_widget_get_mapped(GTK_WIDGET(self))) return G_SOURCE_REMOVE;
    Document *d = g_task_get_task_data(self->document);
    GtkTextView *view = GTK_TEXT_VIEW(self);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    GdkRectangle rect;
    gtk_text_view_get_visible_rect(view, &rect);
    int width = rect.width - gtk_text_view_get_left_margin(view) -
                gtk_text_view_get_right_margin(view) - 4;
    if (width < 12 || rect.height < 2) return G_SOURCE_REMOVE;
    GtkTextIter top, bottom;
    gtk_text_view_get_line_at_y(view, &top, MAX(0, rect.y - 128), NULL);
    gtk_text_view_get_line_at_y(view, &bottom, rect.y + rect.height + 128, NULL);
    gtk_text_iter_forward_line(&bottom);
    // Deferred ranges never overlap and are ordered by their start marks.
    guint lo = 0, hi = d->deferred->len;
    while (lo < hi) {
        guint mid = lo + (hi - lo) / 2;
        Range *r = g_ptr_array_index(d->deferred, mid);
        GtkTextIter start;
        gtk_text_buffer_get_iter_at_mark(buffer, &start, r->mark);
        if (gtk_text_iter_compare(&start, &top) < 0)
            lo = mid + 1;
        else
            hi = mid;
    }
    d->pass++;
    gboolean highlighted = FALSE;
    for (guint i = lo ? lo - 1 : 0; i < d->deferred->len; i++) {
        Range *r = g_ptr_array_index(d->deferred, i);
        GtkTextIter a, b;
        gtk_text_buffer_get_iter_at_mark(buffer, &a, r->mark);
        if (gtk_text_iter_compare(&a, &bottom) > 0) break;
        if (r->scroll) {
            if (r->table_width <= width) {
                inline_table(buffer, r, &a);
                schedule(self);
                break;
            }
            gtk_widget_set_size_request(r->scroll, width, -1);
            continue;
        }
        if (r->done && r->style != PICTURE) continue;
        b = a;
        gtk_text_iter_forward_chars(&b, r->done ? 1 : r->end - r->start);
        if (gtk_text_iter_compare(&b, &top) < 0) continue;
        if (r->style == TABLE) {
            if (r->table_width > width) {
                scroll_table(view, r, &a, &b, width);
                schedule(self);
                break;
            }
            continue;
        }
        if (r->style == CODE_BLOCK) {
            if (highlighted) {
                schedule(self);
                break;
            }
            highlight(d, buffer, r, a, b);
            r->done = highlighted = TRUE;
            continue;
        }
        if (!d->resources) d->resources = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
        g_autofree char *key = g_strconcat(r->style == MATH ? "m" : "p", r->detail, NULL);
        Range *cached = g_hash_table_lookup(d->resources, key);
        if (!cached) {
            g_hash_table_insert(d->resources, g_steal_pointer(&key), r);
            cached = r;
        }
        cached->seen = d->pass;
        if (!cached->ready) {
            if (cached->loading || d->pending >= 3) continue;
            cached->loading = TRUE;
            g_autoptr(GTask) task = g_task_new(self->document, d->cancel, decoded, cached);
            g_task_set_task_data(task, cached, NULL);
            ++d->pending;
            g_task_run_in_thread(task, decode);
        } else {
            if (cached->picture) fit_picture(cached->picture, width);
            if (r->done) continue;
            r->done = TRUE;
            if (cached->image || cached->picture) {
                g_autoptr(GdkPaintable) paint = cached->image
                                                    ? fit(cached->image, width)
                                                    : GDK_PAINTABLE(g_object_ref(cached->picture));
                // Insert first so adjacent marks remain on the correct side.
                gtk_text_buffer_insert_paintable(buffer, &b, paint);
                gtk_text_buffer_get_iter_at_mark(buffer, &a, r->mark);
                b = a;
                gtk_text_iter_forward_chars(&b, r->end - r->start);
                gtk_text_buffer_delete(buffer, &a, &b);
                // Insertion invalidates all iters and may change the visible region.
                schedule(self);
                break;
            }
        }
    }
    return G_SOURCE_REMOVE;
}

static void schedule(EmbodiedDocument *self) {
    if (self->document && !self->idle && gtk_widget_get_mapped(GTK_WIDGET(self)))
        self->idle = g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, visible_work, self, NULL);
}

static void mapped(GtkWidget *widget) {
    GTK_WIDGET_CLASS(embodied_document_parent_class)->map(widget);
    EmbodiedDocument *self = (EmbodiedDocument *)widget;
    GtkAdjustment *adjustment = gtk_scrollable_get_vadjustment(GTK_SCROLLABLE(widget));
    if (adjustment) {
        g_signal_handlers_disconnect_by_func(adjustment, schedule, self);
        g_signal_connect_object(adjustment, "value-changed", G_CALLBACK(schedule), self,
                                G_CONNECT_SWAPPED);
        g_signal_connect_object(adjustment, "changed", G_CALLBACK(schedule), self, G_CONNECT_SWAPPED);
    }
    schedule(self);
}

static GtkTextTag *code_font(GtkTextView *view, GtkTextBuffer *buffer) {
    // Resolve the generic alias first. Otherwise Fontconfig can prefer
    // the explicit proportional fallback even for ASCII code.
    PangoContext *context = gtk_widget_get_pango_context(GTK_WIDGET(view));
    g_autoptr(PangoFontDescription) request =
        pango_font_description_copy(pango_context_get_font_description(context));
    pango_font_description_set_family(request, "monospace");
    g_autoptr(PangoFont) font = pango_context_load_font(context, request);
    g_autoptr(PangoFontDescription) actual = pango_font_describe(font);
    g_autofree char *families =
        g_strconcat(pango_font_description_get_family(actual), ", " READER_FONT, NULL);
    return gtk_text_buffer_create_tag(buffer, NULL, "family", families, NULL);
}

static void display(GObject *source, GAsyncResult *result, gpointer data) {
    GTask *task = G_TASK(result);
    Document *d = g_task_get_task_data(task);
    g_autoptr(GtkTextView) view = g_weak_ref_get(&d->view);
    if (!view || g_cancellable_is_cancelled(d->cancel)) return;
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    g_autoptr(GError) error = NULL;
    if (!g_task_propagate_boolean(task, &error)) {
        gtk_text_buffer_set_text(buffer, error->message, -1);
        return;
    }
    if (d->fonts) reader_fonts(view, d->fonts);
    gtk_text_buffer_set_text(buffer, d->text->str, d->text->len);
    if (d->fonts) {
        GtkTextTag *body = gtk_text_buffer_create_tag(buffer, NULL, "font-desc", d->font, NULL);
        GtkTextIter start, end;
        gtk_text_buffer_get_bounds(buffer, &start, &end);
        gtk_text_buffer_apply_tag(buffer, body, &start, &end);
    }
    GtkTextTag *tags[N_STYLES] = {
        [BOLD] = gtk_text_buffer_create_tag(buffer, NULL, "weight", PANGO_WEIGHT_BOLD, NULL),
        [ITALIC] = gtk_text_buffer_create_tag(buffer, NULL, "style", PANGO_STYLE_ITALIC, NULL),
        [STRIKE] = gtk_text_buffer_create_tag(buffer, NULL, "strikethrough", TRUE, NULL),
        [QUOTE] = gtk_text_buffer_create_tag(buffer, NULL, "left-margin", 28, "style",
                                             PANGO_STYLE_ITALIC, NULL),
    };
    // Keep the macOS reader's hierarchy relative to its 14pt body text.
    const double sizes[] = {23, 20, 17, 15};
    GtkTextTag *headings[G_N_ELEMENTS(sizes)] = {0};
    GtkTextTag *header = NULL, *alternate = NULL;
    g_string_free(d->text, TRUE);
    d->text = NULL;
    for (guint i = 0; i < d->ranges->len; ++i) {
        Range *r = &g_array_index(d->ranges, Range, i);
        GtkTextIter a, b;
        gtk_text_buffer_get_iter_at_offset(buffer, &a, r->start);
        gtk_text_buffer_get_iter_at_offset(buffer, &b, r->end);
        if ((r->style == MONO || r->style == CODE_BLOCK) && !tags[MONO])
            tags[MONO] = code_font(view, buffer);
        GtkTextTag *tag = tags[r->style];
        switch (r->style) {
        case HEADING: {
            guint level = MIN(r->level, G_N_ELEMENTS(headings)) - 1;
            if (!headings[level])
                headings[level] = gtk_text_buffer_create_tag(
                    buffer, NULL, "scale", sizes[level] / 14, "weight", PANGO_WEIGHT_SEMIBOLD,
                    "pixels-above-lines", 9, "pixels-below-lines", 6, NULL);
            tag = headings[level];
            break;
        }
        case MATH:
        case PICTURE:
        case CODE_BLOCK:
            if (r->detail && (r->style != CODE_BLOCK || r->end - r->start <= 32768)) {
                if (!d->deferred) d->deferred = g_ptr_array_new();
                r->mark = gtk_text_buffer_create_mark(buffer, NULL, &a, FALSE);
                g_ptr_array_add(d->deferred, r);
            }
            if (r->style == CODE_BLOCK) {
                tag = tags[MONO];
                break;
            }
            if (r->image) {
                gtk_text_iter_forward_char(&b);
                gtk_text_buffer_delete(buffer, &a, &b);
                gtk_text_buffer_insert_paintable(buffer, &a, GDK_PAINTABLE(r->image));
            }
            continue;
        case LINK:
            if (!r->detail ||
                !(g_str_has_prefix(r->detail, "https://") || g_str_has_prefix(r->detail, "http://")) ||
                !g_uri_is_valid(r->detail, G_URI_FLAGS_NONE, NULL))
                continue;
            tag = gtk_text_buffer_create_tag(buffer, NULL, "underline", PANGO_UNDERLINE_SINGLE,
                                             "foreground", d->dark ? "#8ac4ff" : "#175398", NULL);
            g_object_set_data_full(G_OBJECT(tag), "href", g_strdup(r->detail), g_free);
            break;
        case TABLE: {
            if (!header) {
                GdkRGBA tint = d->dark ? (GdkRGBA){1, 1, 1, .13} : (GdkRGBA){0, 0, 0, .085};
                header =
                    gtk_text_buffer_create_tag(buffer, NULL, "paragraph-background-rgba", &tint, NULL);
                tint.alpha *= .4;
                alternate =
                    gtk_text_buffer_create_tag(buffer, NULL, "paragraph-background-rgba", &tint, NULL);
            }
            tag = gtk_text_buffer_create_tag(buffer, NULL, "tabs", r->tabs,
                                             "pixels-above-lines", 4, "pixels-below-lines", 4,
                                             "wrap-mode", GTK_WRAP_NONE, NULL);
            GtkTextIter row = a;
            for (int line = 0; line < 512 && gtk_text_iter_compare(&row, &b) < 0; line++) {
                GtkTextIter next = row;
                gtk_text_iter_forward_line(&next);
                if (!(line % 2))
                    gtk_text_buffer_apply_tag(buffer, line ? alternate : header, &row, &next);
                row = next;
            }
            if (r->table_width > 0) {
                if (!d->deferred) d->deferred = g_ptr_array_new();
                r->mark = gtk_text_buffer_create_mark(buffer, NULL, &a, TRUE);
                g_ptr_array_add(d->deferred, r);
            }
            break;
        }
        default:
            break;
        }
        if (tag) gtk_text_buffer_apply_tag(buffer, tag, &a, &b);
    }
    GtkTextIter first;
    gtk_text_buffer_get_start_iter(buffer, &first);
    gtk_text_buffer_place_cursor(buffer, &first);
    if (d->deferred) {
        EmbodiedDocument *self = (EmbodiedDocument *)view;
        self->document = g_object_ref(task);
        schedule(self);
    }
}

static void set_source(GObject *object, guint id, const GValue *value, GParamSpec *spec) {
    EmbodiedDocument *self = (EmbodiedDocument *)object;
    const char *input = g_value_get_string(value);
    if (!input) return;
    if (self->cancel) g_cancellable_cancel(self->cancel);
    g_clear_handle_id(&self->idle, g_source_remove);
    g_clear_object(&self->document);
    g_clear_object(&self->cancel);
    // Plain text needs neither a syntax engine nor a document worker.
    if (id == PROP_TEXT) {
        GtkTextView *view = GTK_TEXT_VIEW(self);
        gtk_text_view_set_monospace(view, TRUE);
        GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
        gtk_text_buffer_set_text(buffer, input, -1);
        GtkTextIter first;
        gtk_text_buffer_get_start_iter(buffer, &first);
        gtk_text_buffer_place_cursor(buffer, &first);
        return;
    }
    self->cancel = g_cancellable_new();
    Document *d = g_new0(Document, 1);
    g_weak_ref_init(&d->view, self);
    d->cancel = self->cancel;
    d->session = g_steal_pointer(&self->session);
    d->directory = g_steal_pointer(&self->directory);
    d->input = g_strdup(input);
    if (id == PROP_MARKDOWN) {
        PangoContext *context = gtk_widget_get_pango_context(GTK_WIDGET(self));
        d->font = pango_font_description_copy(pango_context_get_font_description(context));
        pango_font_description_set_family(d->font, READER_FONT);
        gtk_text_view_set_pixels_inside_wrap(GTK_TEXT_VIEW(self), 2);
        gtk_text_view_set_pixels_below_lines(GTK_TEXT_VIEW(self), 6);
    }
    d->dark = adw_style_manager_get_dark(adw_style_manager_get_default());
    d->formula = id == PROP_FORMULA;
    d->text = g_string_new(NULL);
    d->math = g_string_new(NULL);
    d->ranges = g_array_new(FALSE, FALSE, sizeof(Range));
    d->pixels = 4 * 1024 * 1024;
    if (d->formula) {
        gtk_text_view_set_justification(GTK_TEXT_VIEW(self), GTK_JUSTIFY_CENTER);
        gtk_widget_set_valign(GTK_WIDGET(self), GTK_ALIGN_CENTER);
    }
    g_autoptr(GTask) task = g_task_new(NULL, self->cancel, display, NULL);
    g_task_set_task_data(task, d, free_document);
    g_task_run_in_thread(task, parse);
}

static void dispose(GObject *object) {
    EmbodiedDocument *self = (EmbodiedDocument *)object;
    if (self->cancel) g_cancellable_cancel(self->cancel);
    g_clear_handle_id(&self->idle, g_source_remove);
    g_clear_object(&self->document);
    g_clear_object(&self->cancel);
    G_OBJECT_CLASS(embodied_document_parent_class)->dispose(object);
}

static void embodied_document_class_init(EmbodiedDocumentClass *klass) {
    GObjectClass *object = G_OBJECT_CLASS(klass);
    GTK_WIDGET_CLASS(klass)->map = mapped;
    object->set_property = set_source;
    object->dispose = dispose;
    g_object_class_install_property(object, PROP_MARKDOWN,
                                    g_param_spec_string("markdown", NULL, NULL, NULL, G_PARAM_WRITABLE));
    g_object_class_install_property(object, PROP_FORMULA,
                                    g_param_spec_string("formula", NULL, NULL, NULL, G_PARAM_WRITABLE));
    g_object_class_install_property(object, PROP_TEXT,
                                    g_param_spec_string("text", NULL, NULL, NULL, G_PARAM_WRITABLE));
}

static void embodied_document_init(EmbodiedDocument *self) {
    GtkTextView *view = GTK_TEXT_VIEW(self);
    gtk_text_view_set_editable(view, FALSE);
    gtk_text_view_set_cursor_visible(view, FALSE);
    gtk_text_view_set_wrap_mode(view, GTK_WRAP_WORD_CHAR);
    gtk_text_view_set_left_margin(view, 14);
    gtk_text_view_set_right_margin(view, 14);
    gtk_text_view_set_top_margin(view, 12);
    gtk_text_view_set_bottom_margin(view, 12);
    gtk_text_view_set_pixels_below_lines(view, 4);
    gtk_text_buffer_set_enable_undo(gtk_text_view_get_buffer(view), FALSE);
    GtkGesture *click = gtk_gesture_click_new();
    g_signal_connect(click, "released", G_CALLBACK(open_link), self);
    gtk_widget_add_controller(GTK_WIDGET(view), GTK_EVENT_CONTROLLER(click));
}

GtkWidget *document_view(const char *kind, const char *text, const char *path, const Session *session) {
    EmbodiedDocument *self = g_object_new(embodied_document_get_type(), NULL);
    if (path && g_str_equal(kind, "markdown")) {
        self->directory = g_path_get_dirname(path);
        if (session && *session->alias) {
            self->session = g_new(Session, 1);
            *self->session = session_copy(session);
        }
    }
    g_object_set(self, kind, text, NULL);
    return GTK_WIDGET(self);
}
