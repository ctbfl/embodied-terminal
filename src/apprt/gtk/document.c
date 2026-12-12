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
} EmbodiedDocument;
typedef GtkTextViewClass EmbodiedDocumentClass;
G_DEFINE_FINAL_TYPE(EmbodiedDocument, embodied_document, GTK_TYPE_TEXT_VIEW)

enum { PROP_MARKDOWN = 1, PROP_FORMULA, PROP_TEXT };

typedef enum {
    BOLD, ITALIC, STRIKE, MONO, QUOTE, HEADING, LINK, TABLE, CODE_BLOCK, MATH, N_STYLES
} Style;

typedef struct {
    Style style;
    int start, end;
    char *detail;
    GdkTexture *image;
    PangoTabArray *tabs;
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
    int widths[128];
    MD_ALIGN align[128];
    int cell_start, columns;
    guint pixels, formulas;
} Document;

static void free_document(gpointer data) {
    Document *doc = data;
    g_weak_ref_clear(&doc->view);
    g_free(doc->input);
    g_string_free(doc->text, TRUE);
    g_string_free(doc->math, TRUE);
    for (guint i = 0; i < doc->ranges->len; i++) {
        Range *r = &g_array_index(doc->ranges, Range, i);
        g_free(r->detail);
        g_clear_object(&r->image);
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
    if (detail && detail->size && detail->size <= 4096)
        r.detail = g_strndup(detail->text, detail->size);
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
    if (d->formulas++ >= 128 || strlen(tex) > 32768 || !d->pixels) return NULL;
    g_mutex_lock(&lock);
    GdkTexture *texture = NULL;
    if (g_cancellable_is_cancelled(d->cancel)) goto out;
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
    Range *range = end(d);
    range->image = typeset(d, tex);
    if (range->image) append(d, "\xef\xbf\xbc", 3);
    else append(d, tex, -1);
    return 0;
}

static int enter_block(MD_BLOCKTYPE type, void *detail, void *data) {
    Document *d = data;
    d->bracket = NULL;
    if (g_cancellable_is_cancelled(d->cancel)) return 1;
    switch (type) {
    case MD_BLOCK_H: return begin(d, HEADING, NULL);
    case MD_BLOCK_QUOTE: return begin(d, QUOTE, NULL);
    case MD_BLOCK_CODE: return begin(d, CODE_BLOCK, &((MD_BLOCK_CODE_DETAIL *)detail)->lang);
    case MD_BLOCK_OL:
    case MD_BLOCK_UL:
        if (d->list_depth == G_N_ELEMENTS(d->lists)) return 1;
        d->lists[d->list_depth++] = type == MD_BLOCK_UL ? 0 : ((MD_BLOCK_OL_DETAIL *)detail)->start;
        break;
    case MD_BLOCK_LI: {
        newline(d);
        for (int i = 1; i < d->list_depth; ++i) append(d, "  ", 2);
        guint *n = &d->lists[d->list_depth - 1];
        char prefix[24];
        if (*n) append(d, prefix, g_snprintf(prefix, sizeof prefix, "%u. ", (*n)++));
        else append(d, "• ", -1);
        break;
    }
    case MD_BLOCK_HR: append(d, "────────────\n", -1); break;
    case MD_BLOCK_TABLE:
        d->columns = ((MD_BLOCK_TABLE_DETAIL *)detail)->col_count;
        if (d->columns <= 0 || d->columns > (int)G_N_ELEMENTS(d->widths)) return 1;
        memset(d->widths, 0, sizeof d->widths);
        return begin(d, TABLE, NULL);
    case MD_BLOCK_TR: d->column = 0; break;
    case MD_BLOCK_TH:
    case MD_BLOCK_TD:
        if (d->column >= (guint)d->columns) return 1;
        d->align[d->column] = ((MD_BLOCK_TD_DETAIL *)detail)->align;
        append(d, "\t", 1);
        d->cell_start = d->text->len;
        if (type == MD_BLOCK_TH) return begin(d, BOLD, NULL);
        break;
    default: break;
    }
    return 0;
}

static int leave_block(MD_BLOCKTYPE type, void *detail, void *data) {
    Document *d = data;
    switch (type) {
    case MD_BLOCK_OL: case MD_BLOCK_UL: d->list_depth--; break;
    case MD_BLOCK_QUOTE: case MD_BLOCK_H: case MD_BLOCK_CODE: end(d); newline(d); break;
    case MD_BLOCK_LI: case MD_BLOCK_P: case MD_BLOCK_TR: newline(d); break;
    case MD_BLOCK_TH: case MD_BLOCK_TD: {
        if (type == MD_BLOCK_TH) end(d);
        int width = 0;
        for (const char *p = d->text->str + d->cell_start; *p; p = g_utf8_next_char(p))
            width += g_unichar_iswide(g_utf8_get_char(p)) ? 2 : 1;
        d->widths[d->column] = MAX(width, d->widths[d->column]);
        d->column++;
        break;
    }
    case MD_BLOCK_TABLE: {
        Range *table = end(d);
        table->tabs = pango_tab_array_new(d->columns, TRUE);
        int x = 2;
        for (int i = 0; i < d->columns; ++i) {
            int width = CLAMP(d->widths[i] * 11, 44, 4096);
            PangoTabAlign align = PANGO_TAB_LEFT;
            int pos = x;
            if (d->align[i] == MD_ALIGN_CENTER) { align = PANGO_TAB_CENTER; pos += width / 2; }
            if (d->align[i] == MD_ALIGN_RIGHT) { align = PANGO_TAB_RIGHT; pos += width; }
            pango_tab_array_set_tab(table->tabs, i, align, pos);
            x += width + 22;
        }
        break;
    }
    default: break;
    }
    return 0;
}

static int enter_span(MD_SPANTYPE type, void *detail, void *data) {
    Document *d = data;
    d->bracket = NULL;
    switch (type) {
    case MD_SPAN_EM: return begin(d, ITALIC, NULL);
    case MD_SPAN_STRONG: return begin(d, BOLD, NULL);
    case MD_SPAN_DEL: return begin(d, STRIKE, NULL);
    case MD_SPAN_CODE: return begin(d, MONO, NULL);
    case MD_SPAN_A: return begin(d, LINK, &((MD_SPAN_A_DETAIL *)detail)->href);
    case MD_SPAN_LATEXMATH: case MD_SPAN_LATEXMATH_DISPLAY:
        g_string_assign(d->math, type == MD_SPAN_LATEXMATH ? "$" : "$$");
        break;
    default: break;
    }
    return 0;
}

static int leave_span(MD_SPANTYPE type, void *detail, void *data) {
    Document *d = data;
    d->bracket = NULL;
    switch (type) {
    case MD_SPAN_EM: case MD_SPAN_STRONG: case MD_SPAN_DEL: case MD_SPAN_CODE: case MD_SPAN_A:
        end(d);
        break;
    case MD_SPAN_LATEXMATH: case MD_SPAN_LATEXMATH_DISPLAY: {
        gboolean display = type == MD_SPAN_LATEXMATH_DISPLAY;
        gboolean currency = !display && (g_ascii_isspace(d->math->str[1]) ||
            g_ascii_isspace(d->math->str[d->math->len - 1]));
        g_string_append(d->math, display ? "$$" : "$");
        if (currency) append(d, d->math->str, d->math->len);
        else return equation(d, d->math->str);
        break;
    }
    default: break;
    }
    return 0;
}

static int text(MD_TEXTTYPE type, const char *s, MD_SIZE size, void *data) {
    Document *d = data;
    if (g_cancellable_is_cancelled(d->cancel)) return 1;
    // MD4C reports escaped punctuation as a separate character from the
    // input. Recognize \[...\] in ordinary text only, never inside code.
    if (type == MD_TEXT_NORMAL && size == 1 && (*s == '[' || *s == ']') &&
        s != d->input && s[-1] == '\\') {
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
    case MD_TEXT_BR: case MD_TEXT_SOFTBR: append(d, "\n", 1); break;
    case MD_TEXT_LATEXMATH: g_string_append_len(d->math, s, size); break;
    default: append(d, s, size); break;
    }
    return 0;
}

static void parse(GTask *task, gpointer source, gpointer data, GCancellable *cancel) {
    Document *d = data;
    const MD_PARSER parser = {
        .flags = MD_FLAG_NOHTML | MD_FLAG_TABLES | MD_FLAG_STRIKETHROUGH | MD_FLAG_LATEXMATHSPANS,
        .enter_block = enter_block, .leave_block = leave_block,
        .enter_span = enter_span, .leave_span = leave_span, .text = text,
    };
    int rc = d->formula ? equation(d, d->input) : md_parse(d->input, strlen(d->input), &parser, d);
    if (g_task_return_error_if_cancelled(task)) return;
    if (rc) g_task_return_new_error(task, G_IO_ERROR, G_IO_ERROR_FAILED, "Markdown exceeds preview limits");
    else g_task_return_boolean(task, TRUE);
}

// Only expose explicit HTTP(S) links. Raw HTML, images and other URI
// schemes never trigger a fetch or a desktop action.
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
    gtk_text_buffer_set_text(buffer, d->text->str, d->text->len);
    GtkTextTag *tags[N_STYLES] = {
        [BOLD] = gtk_text_buffer_create_tag(buffer, NULL, "weight", PANGO_WEIGHT_BOLD, NULL),
        [ITALIC] = gtk_text_buffer_create_tag(buffer, NULL, "style", PANGO_STYLE_ITALIC, NULL),
        [STRIKE] = gtk_text_buffer_create_tag(buffer, NULL, "strikethrough", TRUE, NULL),
        [MONO] = gtk_text_buffer_create_tag(buffer, NULL, "family", "monospace", NULL),
        [QUOTE] = gtk_text_buffer_create_tag(buffer, NULL, "left-margin", 28, "style", PANGO_STYLE_ITALIC, NULL),
        [HEADING] = gtk_text_buffer_create_tag(buffer, NULL, "scale", 1.35, "weight", PANGO_WEIGHT_BOLD,
                                               "pixels-above-lines", 8, "pixels-below-lines", 6, NULL),
    };
    guint blocks = 32, budget = 128 * 1024;
    // SourceView removes its tags from the shared table when its buffer
    // is destroyed. Keep one highlighter per language until the view closes.
    GHashTable *languages = NULL;
    for (guint i = 0; i < d->ranges->len; ++i) {
        Range *r = &g_array_index(d->ranges, Range, i);
        GtkTextIter a, b;
        gtk_text_buffer_get_iter_at_offset(buffer, &a, r->start);
        gtk_text_buffer_get_iter_at_offset(buffer, &b, r->end);
        GtkTextTag *tag = tags[r->style];
        switch (r->style) {
        case MATH:
            if (r->image) {
                gtk_text_iter_forward_char(&b);
                gtk_text_buffer_delete(buffer, &a, &b);
                gtk_text_buffer_insert_paintable(buffer, &a, GDK_PAINTABLE(r->image));
            }
            continue;
        case LINK:
            if (!r->detail || !(g_str_has_prefix(r->detail, "https://") || g_str_has_prefix(r->detail, "http://"))
                || !g_uri_is_valid(r->detail, G_URI_FLAGS_NONE, NULL)) continue;
            tag = gtk_text_buffer_create_tag(buffer, NULL, "underline", PANGO_UNDERLINE_SINGLE,
                                              "foreground", d->dark ? "#8ac4ff" : "#175398", NULL);
            g_object_set_data_full(G_OBJECT(tag), "href", g_strdup(r->detail), g_free);
            break;
        case TABLE:
            tag = gtk_text_buffer_create_tag(buffer, NULL, "tabs", r->tabs, "family", "monospace",
                                              "wrap-mode", GTK_WRAP_NONE, NULL);
            break;
        case CODE_BLOCK: {
            tag = tags[MONO];
            if (!blocks || !budget || !r->detail || r->end - r->start > 32768) break;
            GtkSourceLanguageManager *manager = gtk_source_language_manager_get_default();
            const char *name = r->detail;
            if (g_str_equal(name, "python")) name = "python3";
            else if (g_str_equal(name, "bash")) name = "sh";
            else if (g_str_equal(name, "javascript")) name = "js";
            GtkSourceLanguage *lang = gtk_source_language_manager_get_language(manager, name);
            if (!lang) break;
            g_autofree char *code = gtk_text_buffer_get_text(buffer, &a, &b, TRUE);
            gsize size = strlen(code);
            if (size > 32768 || size > budget) break;
            blocks--;
            budget -= size;
            // Copy the syntax tags and the text in a single operation so
            // the whole document stays selectable, including fenced code.
            if (!languages) {
                languages = g_hash_table_new_full(NULL, NULL, NULL, g_object_unref);
                g_object_set_data_full(G_OBJECT(view), "syntax", languages, (GDestroyNotify)g_hash_table_unref);
            }
            GtkSourceBuffer *syntax = g_hash_table_lookup(languages, lang);
            if (!syntax) {
                syntax = gtk_source_buffer_new(gtk_text_buffer_get_tag_table(buffer));
                g_hash_table_insert(languages, lang, syntax);
                gtk_text_buffer_set_enable_undo(GTK_TEXT_BUFFER(syntax), FALSE);
                gtk_source_buffer_set_language(syntax, lang);
                gtk_source_buffer_set_style_scheme(syntax, gtk_source_style_scheme_manager_get_scheme(
                    gtk_source_style_scheme_manager_get_default(), d->dark ? "Adwaita-dark" : "Adwaita"));
            }
            gtk_text_buffer_set_text(GTK_TEXT_BUFFER(syntax), code, size);
            GtkTextIter start, finish;
            gtk_text_buffer_get_bounds(GTK_TEXT_BUFFER(syntax), &start, &finish);
            gtk_source_buffer_ensure_highlight(syntax, &start, &finish);
            gtk_text_buffer_delete(buffer, &a, &b);
            gtk_text_buffer_insert_range(buffer, &a, &start, &finish);
            b = a;
            gtk_text_buffer_get_iter_at_offset(buffer, &a, r->start);
            break;
        }
        default: break;
        }
        if (tag) gtk_text_buffer_apply_tag(buffer, tag, &a, &b);
    }
    GtkTextIter first;
    gtk_text_buffer_get_start_iter(buffer, &first);
    gtk_text_buffer_place_cursor(buffer, &first);
}

static void set_source(GObject *object, guint id, const GValue *value, GParamSpec *spec) {
    EmbodiedDocument *self = (EmbodiedDocument *)object;
    const char *input = g_value_get_string(value);
    if (!input) return;
    if (self->cancel) g_cancellable_cancel(self->cancel);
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
    d->input = g_strdup(input);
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
    g_clear_object(&self->cancel);
    G_OBJECT_CLASS(embodied_document_parent_class)->dispose(object);
}

static void embodied_document_class_init(EmbodiedDocumentClass *klass) {
    GObjectClass *object = G_OBJECT_CLASS(klass);
    object->set_property = set_source;
    object->dispose = dispose;
    g_object_class_install_property(object, PROP_MARKDOWN, g_param_spec_string("markdown", NULL, NULL, NULL, G_PARAM_WRITABLE));
    g_object_class_install_property(object, PROP_FORMULA, g_param_spec_string("formula", NULL, NULL, NULL, G_PARAM_WRITABLE));
    g_object_class_install_property(object, PROP_TEXT, g_param_spec_string("text", NULL, NULL, NULL, G_PARAM_WRITABLE));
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

GtkWidget *document_view(const char *kind,const char *text,const char *path,const Session *session){
    return g_object_new(embodied_document_get_type(),kind,text,NULL);
}
