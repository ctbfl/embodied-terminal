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
    Preview *clip;
    struct Range *active;
    guint idle;
    gboolean markdown;
    GtkTextTag *body;
    gboolean compact;
    char *directory;
    Session *session;
} EmbodiedDocument;
typedef GtkTextViewClass EmbodiedDocumentClass;
G_DEFINE_FINAL_TYPE(EmbodiedDocument, embodied_document, GTK_TYPE_TEXT_VIEW)

enum { PROP_MARKDOWN = 1, PROP_FORMULA, PROP_TEXT };

#define READER_FONT "Noto Sans SC"
enum { READER_MARGIN = 22, COMPACT_WIDTH = 520, BLOCK_GAP = 14 };

typedef enum {
    BOLD,
    ITALIC,
    STRIKE,
    MONO,
    QUOTE,
    HEADING,
    RULE,
    ITEM,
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
    int width, height, scale;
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
    pic->scale = 1;
}

static void fit_picture(InlinePicture *pic, int width) {
    if (!pic->texture) return;
    int w = gdk_texture_get_width(pic->texture);
    int h = gdk_texture_get_height(pic->texture);
    int new_width = MIN(width, (w + pic->scale - 1) / pic->scale);
    int new_height = MAX(1, (int)round((double)h * new_width / w));
    if (pic->width == new_width && pic->height == new_height) return;
    pic->width = new_width;
    pic->height = new_height;
    gdk_paintable_invalidate_size(GDK_PAINTABLE(pic));
}

typedef struct Range {
    Style style;
    int start, end;
    guint level;
    char *detail;
    GdkTexture *image;
    PangoTabArray *tabs;
    int table_width;
    GtkWidget *scroll, *load_button;
    char *video;
    GtkWidget *frame, *poster, *caption;
    guint columns;
    gboolean video_link;
    GtkTextMark *mark;
    gboolean done, ready, loading, manual;
    struct Range *cached;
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
    int bracket_bytes, bracket_chars, display_end;
    gsize soft_break;
    GtkTextTag *center;
    int scale;
    GArray *ranges;
    int chars, depth, list_depth;
    guint stack[128], lists[64], column;
    int widths[128], row_widths[128], row_char;
    guint row_ranges, cells;
    gsize row_byte;
    PangoFontMap *fonts;
    PangoFontDescription *font;
    double dpi;
    PangoLayout *measure;
    MD_ALIGN align[128];
    int cell_start, columns;
    guint pixels, formulas, in_image;
    guint pending, image_pixels, highlights;
    GPtrArray *deferred;
    GQueue resident;
    guint64 pass;
    GHashTable *languages;
    gboolean web_images;
    guint embedded_bytes, video_tag;
    char *video_link;
    char *directory;
    Session *session;
} Document;

static void free_document(gpointer data) {
    Document *doc = data;
    g_weak_ref_clear(&doc->view);
    g_free(doc->input);
    g_free(doc->video_link);
    g_clear_pointer(&doc->font, pango_font_description_free);
    g_clear_object(&doc->measure);
    g_clear_object(&doc->fonts);
    if (doc->text) g_string_free(doc->text, TRUE);
    if (doc->math) g_string_free(doc->math, TRUE);
    g_clear_pointer(&doc->deferred, g_ptr_array_unref);
    g_queue_clear(&doc->resident);
    g_clear_pointer(&doc->languages, g_hash_table_unref);
    g_free(doc->directory);
    if (doc->session) {
        session_clear(doc->session);
        g_free(doc->session);
    }
    for (guint i = 0; i < doc->ranges->len; i++) {
        Range *r = &g_array_index(doc->ranges, Range, i);
        g_free(r->detail);
        g_free(r->video);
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
    Range r = {.style = style, .start = d->chars, .columns = d->columns};
    if (detail && detail->size) {
        if (detail->size <= 4096)
            r.detail = g_strndup(detail->text, detail->size);
        else if (style == PICTURE && detail->size <= 4 * 1024 * 1024 - d->embedded_bytes &&
                 !g_ascii_strncasecmp(detail->text, "data:image/", 11)) {
            d->embedded_bytes += detail->size;
            r.detail = g_strndup(detail->text, detail->size);
        }
    }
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
    // Keep logical sizes stable on HiDPI displays within the same pixel budget.
    double scale = d->formula ? 2.0 : 1.3 * d->scale;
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
        gboolean display = !d->columns && (tex[0] == '\\' || tex[1] == '$');
        if (display && d->soft_break && d->text->len == d->soft_break)
            d->text->str[d->soft_break - 1] = '\n';
        gboolean block = display && (!d->text->len || d->text->str[d->text->len - 1] == '\n');
        append(d, tex, -1);
        end(d)->detail = g_strdup(tex);
        if (block) d->display_end = d->chars;
    }
    return 0;
}

// The parser owns this Pango layout. Only rows that need wrapping are
// split, and rich cells retain their original Markdown ranges.
#define CELL_WIDTH 288
static int measure_cell(Document *d, const char *text) {
    if (!d->measure) {
        PangoContext *context = pango_font_map_create_context(d->fonts);
        pango_cairo_context_set_resolution(context, d->dpi);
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
    d->video_tag = 0;
    g_clear_pointer(&d->video_link, g_free);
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
        if (begin(d, ITEM, NULL)) return 1;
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
        if (begin(d, RULE, NULL)) return 1;
        append(d, "\n", 1);
        end(d);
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
        end(d);
        newline(d);
        break;
    case MD_BLOCK_P:
        newline(d);
        break;
    case MD_BLOCK_TH:
    case MD_BLOCK_TD: {
        if (type == MD_BLOCK_TH) end(d);
        if (d->text->len - d->cell_start > 32768) return 1;
        char *value = d->text->str + d->cell_start;
        g_strdelimit(value, "\t\n\r", ' ');
        int width = measure_cell(d, value);
        int first = d->chars - g_utf8_strlen(value, -1);
        for (guint i = d->ranges->len; i > d->row_ranges; i--) {
            Range *r = &g_array_index(d->ranges, Range, i - 1);
            if (r->start < first) break;
            if (r->style == PICTURE) {
                width = MAX(width, MIN(240, 640 / d->columns - 32));
                break;
            }
        }
        d->row_widths[d->column++] = width;
        break;
    }
    case MD_BLOCK_TABLE: {
        Range *table = end(d);
        table->tabs = pango_tab_array_new(d->columns, TRUE);
        int x = 13;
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
            x += width + 26;
        }
        table->table_width = x - 13;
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

// Only the decoded path decides whether a source is a video. Never
// probe an extensionless URL or infer the type from its query string.
static gboolean is_mp4(const char *source) {
    if (!source || !g_ascii_strncasecmp(source, "data:", 5)) return FALSE;
    g_autofree char *web_path = NULL;
    if (web_source(source)) {
        g_autoptr(GUri) uri = g_uri_parse(source, G_URI_FLAGS_NONE, NULL);
        if (!uri) return FALSE;
        web_path = g_strdup(g_uri_get_path(uri));
        source = web_path;
    }
    gsize n = strlen(source);
    return n >= 4 && !g_ascii_strcasecmp(source + n - 4, ".mp4");
}

static char *video_source(Document *d, const char *src) {
    if (!src || !g_ascii_strncasecmp(src, "data:", 5)) return NULL;
    g_autofree char *source = media_source(src, d->directory, d->session != NULL);
    return is_mp4(source) ? g_steal_pointer(&source) : NULL;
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
        end(d);
        break;
    case MD_SPAN_A: {
        Range *link = end(d);
        g_autofree char *video = video_source(d, link->detail);
        if (!video || link->start == link->end) break;
        guint next = d->stack[d->depth] + 1;
        if (next == d->ranges->len) {
            link->style = PICTURE;
            link->video = g_steal_pointer(&video);
            link->video_link = TRUE;
            g_clear_pointer(&link->detail, g_free);
        } else if (next + 1 == d->ranges->len) {
            Range *poster = &g_array_index(d->ranges, Range, next);
            if (poster->style == PICTURE && !poster->video && poster->start == link->start &&
                poster->end == link->end) {
                poster->video = g_steal_pointer(&video);
                g_clear_pointer(&link->detail, g_free);
            }
        }
        break;
    }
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

// MD4C supplies complete inline tags outside code spans and fences. Only
// recognize the attributes of supported media, never interpret other HTML.
static char *attribute(const char *tag, gsize size, const char *name) {
    static GRegex *attrs;
    if (g_once_init_enter_pointer(&attrs)) {
        GRegex *pattern = g_regex_new("\\s+([\\w:-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))",
                                      G_REGEX_OPTIMIZE, 0, NULL);
        g_once_init_leave_pointer(&attrs, pattern);
    }
    g_autoptr(GMatchInfo) match = NULL;
    g_regex_match_full(attrs, tag, size, 0, 0, &match, NULL);
    while (g_match_info_matches(match)) {
        g_autofree char *key = g_match_info_fetch(match, 1);
        if (!g_ascii_strcasecmp(key, name)) {
            g_autofree char *value = g_match_info_fetch(match, g_match_info_get_match_count(match) - 1);
            if (!value || !*value) return NULL;
            g_autoptr(GString) result = g_string_new(value);
            g_string_replace(result, "&amp;", "&", 0);
            return g_string_free(g_steal_pointer(&result), FALSE);
        }
        g_match_info_next(match, NULL);
    }
    return NULL;
}

static gboolean tag_is(const char *s, gsize size, const char *tag) {
    gsize len = strlen(tag);
    return size > len && !g_ascii_strncasecmp(s, tag, len) &&
           (g_ascii_isspace(s[len]) || s[len] == '/' || s[len] == '>');
}

static int text(MD_TEXTTYPE type, const char *s, MD_SIZE size, void *data) {
    Document *d = data;
    if (g_cancellable_is_cancelled(d->cancel)) return 1;
    if (d->in_image) {
        append(d, s, size);
        return 0;
    }
    if (type == MD_TEXT_HTML && size <= 8192) {
        if (tag_is(s, size, "<video")) {
            g_autofree char *src = attribute(s, size, "src");
            if (begin(d, PICTURE, NULL)) return 1;
            append(d, "Video", -1);
            Range *r = end(d);
            r->video = video_source(d, src);
            r->detail = attribute(s, size, "poster");
            d->video_tag = s[size - 2] == '/' ? 0 : d->ranges->len;
            return 0;
        }
        if (tag_is(s, size, "</video")) {
            d->video_tag = 0;
            return 0;
        }
        if (d->video_tag && tag_is(s, size, "<source")) {
            Range *r = &g_array_index(d->ranges, Range, d->video_tag - 1);
            if (!r->video) {
                g_autofree char *src = attribute(s, size, "src");
                r->video = video_source(d, src);
            }
            return 0;
        }
        if (tag_is(s, size, "<a")) {
            g_clear_pointer(&d->video_link, g_free);
            g_autofree char *href = attribute(s, size, "href");
            d->video_link = video_source(d, href);
            if (d->video_link) return 0;
        }
        if (tag_is(s, size, "</a") && d->video_link) {
            g_clear_pointer(&d->video_link, g_free);
            return 0;
        }
        if (tag_is(s, size, "<img")) {
            g_autofree char *src = attribute(s, size, "src");
            if (src) {
                g_autofree char *alt = attribute(s, size, "alt");
                if (begin(d, PICTURE, NULL)) return 1;
                append(d, alt ? alt : "▧", -1);
                Range *r = end(d);
                r->detail = g_steal_pointer(&src);
                r->video = g_strdup(d->video_link);
                return 0;
            }
        }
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
        append(d, "\n", 1);
        break;
    case MD_TEXT_SOFTBR:
        append(d, d->display_end == d->chars ? "\n" : " ", 1);
        if (!d->bracket) d->soft_break = d->text->len;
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

// The range array is now stable. Intern sources off the GTK thread so
// repeated references (including large data URIs) cost no work on scroll.
static void index_resources(Document *d) {
    g_autoptr(GHashTable) resources = g_hash_table_new(g_str_hash, g_str_equal);
    guint images = 0, unique = 0;
    for (guint i = 0; i < d->ranges->len; i++) {
        Range *r = &g_array_index(d->ranges, Range, i);
        if (r->style != PICTURE && r->style != MATH) continue;
        if (r->style == PICTURE && ++images > 256) {
            g_clear_pointer(&r->video, g_free);
            g_clear_pointer(&r->detail, g_free);
            continue;
        }
        if (!r->detail) continue;
        if (r->style == PICTURE) {
            g_autofree char *raw = g_steal_pointer(&r->detail);
            r->detail = media_source(raw, d->directory, d->session != NULL);
            if (!r->detail) continue;
            if (is_mp4(r->detail)) {
                if (!r->video) r->video = g_steal_pointer(&r->detail);
                continue;
            }
        }
        r->cached = g_hash_table_lookup(resources, r->detail);
        if (r->cached) {
            g_clear_pointer(&r->detail, g_free);
            continue;
        }
        if (r->style == PICTURE && ++unique > 64) {
            g_clear_pointer(&r->detail, g_free);
            continue;
        }
        r->cached = r;
        r->manual = !d->web_images && web_source(r->detail);
        g_hash_table_insert(resources, r->detail, r);
    }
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
        .flags = MD_FLAG_NOHTMLBLOCKS | MD_FLAG_TABLES | MD_FLAG_STRIKETHROUGH | MD_FLAG_LATEXMATHSPANS,
        .enter_block = enter_block,
        .leave_block = leave_block,
        .enter_span = enter_span,
        .leave_span = leave_span,
        .text = text,
    };
    int rc = d->formula ? equation(d, d->input) : md_parse(d->input, strlen(d->input), &parser, d);
    if (!rc && !d->formula) index_resources(d);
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

static void play_video(EmbodiedDocument *self, Range *r);

// Only explicit HTTP(S) links in expanded previews invoke a desktop action.
static void open_link(GtkGestureClick *gesture, int n, double x, double y, GtkTextView *view) {
    if (n != 1 || gtk_text_buffer_get_has_selection(gtk_text_view_get_buffer(view))) return;
    GtkRoot *root = gtk_widget_get_root(GTK_WIDGET(view));
    int bx, by;
    GtkTextIter iter;
    gtk_text_view_window_to_buffer_coords(view, GTK_TEXT_WINDOW_WIDGET, x, y, &bx, &by);
    if (!gtk_text_view_get_iter_at_location(view, &iter, bx, by)) return;
    g_autoptr(GSList) tags = gtk_text_iter_get_tags(&iter);
    for (GSList *item = tags; item; item = item->next) {
        Range *video = g_object_get_data(item->data, "video");
        if (video) {
            play_video((EmbodiedDocument *)view, video);
            return;
        }
        if (!GTK_IS_WINDOW(root) || !gtk_window_get_transient_for(GTK_WINDOW(root))) continue;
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
                         : picture_load(r->detail, d->session, 1200, 900, cancel, &error);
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
    if (texture && (r->style == MATH || reserve_picture(d, pixel_count(texture)))) {
        if (!r->picture) r->picture = g_object_new(inline_picture_get_type(), NULL);
        r->picture->texture = g_steal_pointer(&texture);
        if (r->style == MATH)
            r->picture->scale = d->scale;
        else
            g_queue_push_tail(&d->resident, r);
        fit_picture(r->picture, 1200);
        gdk_paintable_invalidate_contents(GDK_PAINTABLE(r->picture));
    }
    if (error) {
        g_debug("Markdown image: %s", error->message);
        if (!d->web_images && web_source(r->detail)) {
            r->manual = TRUE;
            schedule((EmbodiedDocument *)view);
            return;
        }
    }
    r->ready = TRUE;
    schedule((EmbodiedDocument *)view);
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
    ((EmbodiedDocument *)view)->markdown = TRUE;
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
    GtkWidget *grid = g_object_new(embodied_document_get_type(), "buffer", copy, NULL);
    reader_fonts(GTK_TEXT_VIEW(grid), gtk_widget_get_font_map(GTK_WIDGET(view)));
    gtk_text_view_set_left_margin(GTK_TEXT_VIEW(grid), 0);
    gtk_text_view_set_right_margin(GTK_TEXT_VIEW(grid), 0);
    gtk_text_view_set_top_margin(GTK_TEXT_VIEW(grid), 0);
    gtk_text_view_set_bottom_margin(GTK_TEXT_VIEW(grid), 0);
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

static void load_image(GtkButton *button, EmbodiedDocument *self) {
    Range *cached = g_object_get_data(G_OBJECT(button), "resource");
    cached->manual = FALSE;
    gtk_button_set_label(button, "Loading…");
    gtk_widget_set_sensitive(GTK_WIDGET(button), FALSE);
    schedule(self);
}

static void insert_widget(GtkTextView *view, Range *r, GtkTextIter *end, GtkWidget *widget) {
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    GtkTextChildAnchor *anchor = gtk_text_buffer_create_child_anchor(buffer, end);
    GtkTextIter a, b;
    gtk_text_buffer_get_iter_at_mark(buffer, &a, r->mark);
    gtk_text_buffer_get_iter_at_child_anchor(buffer, &b, anchor);
    gtk_text_buffer_delete(buffer, &a, &b);
    gtk_text_view_add_child_at_anchor(view, widget, anchor);
    r->done = TRUE;
}

static void stop_video(EmbodiedDocument *self) {
    if (self->clip) clip_close(g_steal_pointer(&self->clip));
    self->active = NULL;
}

static void video_failed(gpointer data, const char *message) {
    EmbodiedDocument *self = data;
    Range *r = self->active;
    gtk_label_set_text(GTK_LABEL(r->caption), "Could not play · Click to retry");
    gtk_widget_set_tooltip_text(r->frame, message);
    stop_video(self);
}

static void play_video(EmbodiedDocument *self, Range *r) {
    stop_video(self);
    self->active = r;
    if (!r->frame) {
        r->video_link = FALSE;
        schedule(self);
        return;
    }
    Document *d = g_task_get_task_data(self->document);
    self->clip = clip_open(GTK_OVERLAY(r->frame), r->video, d->session, video_failed, self);
}

static void play_clicked(GtkButton *button, EmbodiedDocument *self) {
    play_video(self, g_object_get_data(G_OBJECT(button), "video"));
}

static void video_frame(EmbodiedDocument *self, Range *r, GtkTextIter *end, int width) {
    if (!r->frame) {
        r->frame = gtk_overlay_new();
        gtk_widget_add_css_class(r->frame, "markdown-video");
        gtk_widget_set_overflow(r->frame, GTK_OVERFLOW_HIDDEN);
        GtkOverlay *frame = GTK_OVERLAY(r->frame);
        r->poster = gtk_picture_new();
        gtk_picture_set_content_fit(GTK_PICTURE(r->poster), GTK_CONTENT_FIT_CONTAIN);
        gtk_overlay_add_overlay(frame, r->poster);
        g_autofree char *name = g_path_get_basename(r->video);
        if (web_source(r->video)) name[strcspn(name, "?")] = 0;
        r->caption = gtk_label_new(name);
        gtk_label_set_ellipsize(GTK_LABEL(r->caption), PANGO_ELLIPSIZE_MIDDLE);
        gtk_widget_set_halign(r->caption, GTK_ALIGN_CENTER);
        gtk_widget_set_valign(r->caption, GTK_ALIGN_END);
        gtk_widget_add_css_class(r->caption, "osd");
        gtk_widget_add_css_class(r->caption, "caption");
        gtk_widget_set_margin_bottom(r->caption, 6);
        gtk_overlay_add_overlay(frame, r->caption);
        GtkWidget *button = gtk_button_new_from_icon_name("media-playback-start-symbolic");
        g_autofree char *title = g_strconcat("Play ", name, NULL);
        gtk_accessible_update_property(GTK_ACCESSIBLE(button), GTK_ACCESSIBLE_PROPERTY_LABEL, title, -1);
        gtk_widget_add_css_class(button, "osd");
        gtk_widget_add_css_class(button, "circular");
        gtk_widget_set_halign(button, GTK_ALIGN_CENTER);
        gtk_widget_set_valign(button, GTK_ALIGN_CENTER);
        g_object_set_data(G_OBJECT(button), "video", r);
        g_signal_connect_object(button, "clicked", G_CALLBACK(play_clicked), self, 0);
        gtk_overlay_add_overlay(frame, button);
        insert_widget(GTK_TEXT_VIEW(self), r, end, r->frame);
        if (r == self->active) play_video(self, r);
    }
    width = r->columns ? CLAMP(width / (int)r->columns - 32, 80, 240) : MIN(width, 800);
    gtk_widget_set_size_request(r->frame, width, width * 9 / 16);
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
    if (self->clip) {
        graphene_rect_t bounds;
        if (gtk_widget_compute_bounds(self->active->frame, GTK_WIDGET(view), &bounds) &&
            bounds.size.height > 0 &&
            (bounds.origin.y >= rect.height || bounds.origin.y + bounds.size.height <= 0))
            media_pause(self->clip);
    }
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
        if (r->done && r->style == CODE_BLOCK) continue;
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
        if (r->video_link) continue;
        if (r->video) {
            gboolean created = !r->frame;
            video_frame(self, r, &b, width);
            if (created) {
                schedule(self);
                break;
            }
            if (!r->cached) continue;
        }
        Range *cached = r->cached;
        if (cached->manual) {
            if (r->load_button && !gtk_widget_get_sensitive(r->load_button)) {
                gtk_button_set_label(GTK_BUTTON(r->load_button), "Retry image");
                gtk_widget_set_sensitive(r->load_button, TRUE);
            }
            if (!r->load_button && (!r->done || r->frame)) {
                GtkWidget *button = r->load_button = gtk_button_new_with_label("Load image");
                gtk_widget_set_tooltip_text(button, cached->detail);
                g_object_set_data(G_OBJECT(button), "resource", cached);
                g_signal_connect_object(button, "clicked", G_CALLBACK(load_image), self, 0);
                if (r->frame) {
                    gtk_widget_add_css_class(button, "osd");
                    gtk_widget_set_halign(button, GTK_ALIGN_END);
                    gtk_widget_set_valign(button, GTK_ALIGN_START);
                    gtk_overlay_add_overlay(GTK_OVERLAY(r->frame), button);
                    continue;
                }
                insert_widget(view, r, &b, button);
                schedule(self);
                break;
            }
            continue;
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
            if (r->frame) {
                if (r->load_button) {
                    gtk_overlay_remove_overlay(GTK_OVERLAY(r->frame), r->load_button);
                    r->load_button = NULL;
                }
                if (cached->picture)
                    gtk_picture_set_paintable(GTK_PICTURE(r->poster), GDK_PAINTABLE(cached->picture));
                continue;
            }
            if (cached->picture) fit_picture(cached->picture, width);
            if (r->done && !r->load_button) continue;
            int length = r->done ? 1 : r->end - r->start;
            r->done = TRUE;
            if (cached->picture) {
                gboolean center = r->style == MATH && !r->columns && gtk_text_iter_starts_line(&a) &&
                                  gtk_text_iter_ends_line(&b) &&
                                  (cached->detail[0] == '\\' || cached->detail[1] == '$');
                r->load_button = NULL;
                // Insert first so adjacent marks remain on the correct side.
                gtk_text_buffer_insert_paintable(buffer, &b, GDK_PAINTABLE(cached->picture));
                gtk_text_buffer_get_iter_at_mark(buffer, &a, r->mark);
                b = a;
                gtk_text_iter_forward_chars(&b, length);
                gtk_text_buffer_delete(buffer, &a, &b);
                if (center) {
                    if (!d->center)
                        d->center = gtk_text_buffer_create_tag(buffer, NULL, "justification",
                                                               GTK_JUSTIFY_CENTER, NULL);
                    gtk_text_iter_forward_char(&b);
                    gtk_text_buffer_apply_tag(buffer, d->center, &a, &b);
                }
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

static void size_allocate(GtkWidget *widget, int width, int height, int baseline) {
    EmbodiedDocument *self = (EmbodiedDocument *)widget;
    gboolean compact = width < COMPACT_WIDTH;
    if (self->body && compact != self->compact) {
        self->compact = compact;
        g_object_set(self->body, "scale", compact ? .875 : 1., NULL);
    }
    GTK_WIDGET_CLASS(embodied_document_parent_class)->size_allocate(widget, width, height, baseline);
    schedule(self);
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

// Keep decoration out of the text buffer. GTK supplies the actual visible
// paragraph bounds after wrapping, zoom, font substitution and inline media.
static void snapshot_layer(GtkTextView *view, GtkTextViewLayer layer, GtkSnapshot *snapshot) {
    if (layer != GTK_TEXT_VIEW_LAYER_BELOW_TEXT || !((EmbodiedDocument *)view)->markdown) return;
    GdkRectangle rect;
    gtk_text_view_get_visible_rect(view, &rect);
    int left = gtk_text_view_get_left_margin(view);
    int width = rect.width - left - gtk_text_view_get_right_margin(view);
    if (width <= 0) return;
    GdkRGBA ink;
    gtk_widget_get_color(GTK_WIDGET(view), &ink);
    GdkRGBA edge = ink, fill = ink;
    edge.alpha = .16;
    fill.alpha = .06;
    GdkRGBA code = {0, 0, 0, ink.red > .5 ? .25 : .045};
    GtkTextIter row;
    gtk_text_view_get_line_at_y(view, &row, rect.y, NULL);
    while (!gtk_text_iter_is_end(&row)) {
        int y, h;
        gtk_text_view_get_line_yrange(view, &row, &y, &h);
        if (h <= 0 || y >= rect.y + rect.height) break;
        GtkTextIter next = row;
        gtk_text_iter_forward_line(&next);
        g_autoptr(GSList) tags = gtk_text_iter_get_tags(&row);
        for (GSList *t = tags; t; t = t->next) {
            GtkTextTag *tag = t->data;
            switch (GPOINTER_TO_INT(g_object_get_data(G_OBJECT(tag), "decoration"))) {
            case HEADING:
            case RULE:
                gtk_snapshot_append_color(snapshot, &edge,
                                          &GRAPHENE_RECT_INIT(left, y + h - 16, width, 1));
                break;
            case QUOTE:
                gtk_snapshot_append_color(snapshot, &edge,
                                          &GRAPHENE_RECT_INIT(left, y, 4, h - 4));
                break;
            case TABLE: {
                int w = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(tag), "table-width"));
                int row_height = h - (gtk_text_iter_has_tag(&next, tag) ? 0 : BLOCK_GAP);
                if (gtk_text_iter_starts_tag(&row, tag))
                    gtk_snapshot_append_color(snapshot, &fill,
                                              &GRAPHENE_RECT_INIT(left, y, w, row_height));
                gtk_snapshot_append_color(snapshot, &edge,
                                          &GRAPHENE_RECT_INIT(left, y + row_height - 1, w, 1));
                break;
            }
            case CODE_BLOCK: {
                gboolean first = gtk_text_iter_starts_tag(&row, tag);
                gboolean last = !gtk_text_iter_has_tag(&next, tag);
                graphene_rect_t box = GRAPHENE_RECT_INIT(left, y, width, h - (last ? BLOCK_GAP : 0));
                GskRoundedRect clip;
                graphene_size_t radius = GRAPHENE_SIZE_INIT(7, 7), flat = GRAPHENE_SIZE_INIT(0, 0);
                graphene_size_t *top = first ? &radius : &flat, *bottom = last ? &radius : &flat;
                gsk_rounded_rect_init(&clip, &box, top, top, bottom, bottom);
                gtk_snapshot_push_rounded_clip(snapshot, &clip);
                gtk_snapshot_append_color(snapshot, &code, &box);
                gtk_snapshot_pop(snapshot);
                break;
            }
            }
        }
        row = next;
    }
}

static char *code_font(GtkTextView *view) {
    // Resolve the generic alias first. Otherwise Fontconfig can prefer
    // the explicit proportional fallback even for ASCII code.
    PangoContext *context = gtk_widget_get_pango_context(GTK_WIDGET(view));
    g_autoptr(PangoFontDescription) request =
        pango_font_description_copy(pango_context_get_font_description(context));
    pango_font_description_set_family(request, "monospace");
    g_autoptr(PangoFont) font = pango_context_load_font(context, request);
    g_autoptr(PangoFontDescription) actual = pango_font_describe(font);
    return g_strconcat(pango_font_description_get_family(actual), ", " READER_FONT, NULL);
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
        EmbodiedDocument *self = (EmbodiedDocument *)view;
        self->compact = gtk_widget_get_width(GTK_WIDGET(view)) < COMPACT_WIDTH;
        self->body = gtk_text_buffer_create_tag(buffer, NULL, "font-desc", d->font,
                                               "scale", self->compact ? .875 : 1., NULL);
        GtkTextIter start, end;
        gtk_text_buffer_get_bounds(buffer, &start, &end);
        gtk_text_buffer_apply_tag(buffer, self->body, &start, &end);
    }
    GtkTextTag *tags[N_STYLES] = {
        [BOLD] = gtk_text_buffer_create_tag(buffer, NULL, "weight", PANGO_WEIGHT_BOLD, NULL),
        [ITALIC] = gtk_text_buffer_create_tag(buffer, NULL, "style", PANGO_STYLE_ITALIC, NULL),
        [STRIKE] = gtk_text_buffer_create_tag(buffer, NULL, "strikethrough", TRUE, NULL),
        [QUOTE] = gtk_text_buffer_create_tag(buffer, NULL, "left-margin", READER_MARGIN + 20,
                                             "pixels-below-lines", 6, "foreground",
                                             d->dark ? "#b3b9c3" : "#59636e", NULL),
        [RULE] = gtk_text_buffer_create_tag(buffer, NULL, "scale", .6, NULL),
        [ITEM] = gtk_text_buffer_create_tag(buffer, NULL, "left-margin", READER_MARGIN + 24,
                                            "indent", -18, "pixels-below-lines", 5, NULL),
    };
    g_object_set_data(G_OBJECT(tags[QUOTE]), "decoration", GINT_TO_POINTER(QUOTE));
    g_object_set_data(G_OBJECT(tags[RULE]), "decoration", GINT_TO_POINTER(RULE));
    const double sizes[] = {2, 1.5, 1.25, 1, .9, .85};
    GtkTextTag *headings[G_N_ELEMENTS(sizes)] = {0};
    GtkTextTag *code_top = NULL, *code_bottom = NULL;
    g_string_free(d->text, TRUE);
    d->text = NULL;
    for (guint i = 0; i < d->ranges->len; ++i) {
        Range *r = &g_array_index(d->ranges, Range, i);
        GtkTextIter a, b;
        gtk_text_buffer_get_iter_at_offset(buffer, &a, r->start);
        gtk_text_buffer_get_iter_at_offset(buffer, &b, r->end);
        if ((r->style == MONO || r->style == CODE_BLOCK) && !tags[MONO]) {
            g_autofree char *family = code_font(view);
            GdkRGBA tint = d->dark ? (GdkRGBA){1, 1, 1, .10} : (GdkRGBA){0, 0, 0, .07};
            tags[MONO] = gtk_text_buffer_create_tag(buffer, NULL, "family", family, "scale", .9,
                                                     "background-rgba", &tint, NULL);
            tags[CODE_BLOCK] = gtk_text_buffer_create_tag(
                buffer, NULL, "family", family, "scale", .875, "left-margin", READER_MARGIN + 16,
                "right-margin", READER_MARGIN + 16, "pixels-above-lines", 1,
                "pixels-below-lines", 1, "pixels-inside-wrap", 2, NULL);
            g_object_set_data(G_OBJECT(tags[CODE_BLOCK]), "decoration", GINT_TO_POINTER(CODE_BLOCK));
            code_top = gtk_text_buffer_create_tag(buffer, NULL, "pixels-above-lines", 13, NULL);
            code_bottom =
                gtk_text_buffer_create_tag(buffer, NULL, "pixels-below-lines", 13 + BLOCK_GAP, NULL);
        }
        GtkTextTag *tag = tags[r->style];
        switch (r->style) {
        case HEADING: {
            guint level = MIN(r->level, G_N_ELEMENTS(headings)) - 1;
            if (!headings[level]) {
                headings[level] = gtk_text_buffer_create_tag(
                    buffer, NULL, "scale", sizes[level], "weight", PANGO_WEIGHT_SEMIBOLD,
                    "pixels-above-lines", 10, "pixels-below-lines", level < 2 ? 22 : 12, NULL);
                if (level < 2)
                    g_object_set_data(G_OBJECT(headings[level]), "decoration", GINT_TO_POINTER(HEADING));
            }
            tag = headings[level];
            if (!r->start)
                gtk_text_buffer_apply_tag(
                    buffer, gtk_text_buffer_create_tag(buffer, NULL, "pixels-above-lines", 0, NULL),
                    &a, &b);
            break;
        }
        case MATH:
        case PICTURE:
        case CODE_BLOCK:
            if (r->cached || r->video || (r->style == CODE_BLOCK && r->detail && r->end - r->start <= 32768)) {
                if (!d->deferred) d->deferred = g_ptr_array_new();
                r->mark = gtk_text_buffer_create_mark(buffer, NULL, &a, FALSE);
                g_ptr_array_add(d->deferred, r);
            }
            if (r->video_link && r->video) {
                tag = gtk_text_buffer_create_tag(buffer, NULL, "underline", PANGO_UNDERLINE_SINGLE,
                                                 "foreground", d->dark ? "#8ac4ff" : "#175398", NULL);
                g_object_set_data(G_OBJECT(tag), "video", r);
                break;
            }
            if (r->style == CODE_BLOCK) {
                if (r->start == r->end) continue;
                GtkTextIter first_end = a, last = b;
                gtk_text_iter_forward_line(&first_end);
                gtk_text_iter_backward_line(&last);
                gtk_text_buffer_apply_tag(buffer, code_top, &a, &first_end);
                gtk_text_buffer_apply_tag(buffer, code_bottom, &last, &b);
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
            tag = gtk_text_buffer_create_tag(buffer, NULL, "tabs", r->tabs,
                                             "pixels-above-lines", 6, "pixels-below-lines", 6,
                                             "wrap-mode", GTK_WRAP_NONE, NULL);
            if (r->table_width > 0) {
                GtkTextIter last = b;
                gtk_text_iter_backward_line(&last);
                gtk_text_buffer_apply_tag(
                    buffer, gtk_text_buffer_create_tag(buffer, NULL, "pixels-below-lines",
                                                       6 + BLOCK_GAP, NULL),
                    &last, &b);
                g_object_set_data(G_OBJECT(tag), "decoration", GINT_TO_POINTER(TABLE));
                g_object_set_data(G_OBJECT(tag), "table-width", GINT_TO_POINTER(r->table_width));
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
    stop_video(self);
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
        d->web_images = rules_web_images();
        d->scale = CLAMP(gtk_widget_get_scale_factor(GTK_WIDGET(self)), 1, 2);
        PangoContext *context = gtk_widget_get_pango_context(GTK_WIDGET(self));
        d->font = pango_font_description_copy(pango_context_get_font_description(context));
        pango_font_description_set_family(d->font, READER_FONT);
        d->dpi = pango_cairo_context_get_resolution(context);
        // Scale the desktop text size, including its accessibility settings.
        double size = pango_font_description_get_size(d->font) * 1.2;
        if (pango_font_description_get_size_is_absolute(d->font))
            pango_font_description_set_absolute_size(d->font, size);
        else
            pango_font_description_set_size(d->font, (int)round(size));
        GtkTextView *view = GTK_TEXT_VIEW(self);
        gtk_text_view_set_left_margin(view, READER_MARGIN);
        gtk_text_view_set_right_margin(view, READER_MARGIN);
        gtk_text_view_set_top_margin(view, 18);
        gtk_text_view_set_bottom_margin(view, 28);
        gtk_text_view_set_pixels_inside_wrap(view, 3);
        gtk_text_view_set_pixels_below_lines(view, BLOCK_GAP);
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
    stop_video(self);
    if (self->cancel) g_cancellable_cancel(self->cancel);
    g_clear_handle_id(&self->idle, g_source_remove);
    g_clear_object(&self->document);
    g_clear_object(&self->cancel);
    G_OBJECT_CLASS(embodied_document_parent_class)->dispose(object);
}

static void embodied_document_class_init(EmbodiedDocumentClass *klass) {
    GObjectClass *object = G_OBJECT_CLASS(klass);
    GTK_WIDGET_CLASS(klass)->map = mapped;
    GTK_WIDGET_CLASS(klass)->size_allocate = size_allocate;
    GTK_TEXT_VIEW_CLASS(klass)->snapshot_layer = snapshot_layer;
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
