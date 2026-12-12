// A viewport-sized GTK surface. Even a very long document has one widget
// and one outstanding decoder request. Only visible pages enter the scene.
#include "preview.h"
#include <math.h>

enum { GAP = 12, MAX_WIDTH = 880 };
typedef struct {
    GtkWidget parent;
    GtkAdjustment *x, *y;
    GtkScrollablePolicy horizontal, vertical;
    GtkWidget *previous, *number, *next;
    GCancellable *stop;
    Pdf pdf;
    GHashTable *textures;
    double width, estimate, *corrections;
    guint current, first, last, pending, pixels;
    gboolean failed;
} PdfView;
typedef GtkWidgetClass PdfViewClass;
G_DEFINE_TYPE_WITH_CODE(PdfView, pdf_view, GTK_TYPE_WIDGET,
                        G_IMPLEMENT_INTERFACE(GTK_TYPE_SCROLLABLE, NULL))

// Unseen pages use the cover's aspect ratio. A Fenwick tree of differences
// lets us correct mixed paper sizes without scanning or loading other pages.
// Page numbers are one-based. The gap above a page belongs to that page.
static double offset(PdfView *v, guint page) {
    double units = (page - 1) * v->estimate;
    for (guint i = page - 1; i; i &= i - 1) units += v->corrections[i];
    return units * v->width + (page - 1) * GAP;
}

static guint page_at(PdfView *v, double y) {
    guint lo = 1, hi = v->pdf.pages;
    while (lo < hi) {
        guint mid = lo + (hi - lo + 1) / 2;
        if (offset(v, mid) <= y)
            lo = mid;
        else
            hi = mid - 1;
    }
    return lo;
}

static double aspect(GdkTexture *texture) {
    return CLAMP((double)gdk_texture_get_height(texture) / gdk_texture_get_width(texture), .25, 4.);
}

static void update(PdfView *v);
static void layout(PdfView *v, int width, int height, guint page, double ratio) {
    // Keep the top of the viewport anchored when expanding or learning
    // the size of an earlier page. Keep End pinned to the document bottom.
    double y = gtk_adjustment_get_value(v->y);
    gboolean end = y > 0 && y + gtk_adjustment_get_page_size(v->y) >=
                                gtk_adjustment_get_upper(v->y) - .5;
    guint anchor = page_at(v, y);
    double fraction = (y - offset(v, anchor)) / (offset(v, anchor + 1) - offset(v, anchor));
    if (page) {
        double delta = ratio - (offset(v, page + 1) - offset(v, page) - GAP) / v->width;
        for (guint i = page; i <= v->pdf.pages; i += i & -i) v->corrections[i] += delta;
    }
    v->width = CLAMP(width - 2 * GAP, 1, MAX_WIDTH);
    double total = MAX(height, offset(v, v->pdf.pages + 1) + GAP);
    double start = offset(v, anchor);
    y = end ? total - height : start + fraction * (offset(v, anchor + 1) - start);
    gtk_adjustment_configure(v->y, y, 0, total, 44, height * .9, height);
    update(v);
}

static void allocate(GtkWidget *widget, int width, int height, int baseline) {
    PdfView *v = (PdfView *)widget;
    gtk_adjustment_configure(v->x, 0, 0, width, 0, width, width);
    layout(v, width, height, 0, 0);
}

static void snapshot(GtkWidget *widget, GtkSnapshot *snapshot) {
    PdfView *v = (PdfView *)widget;
    int width = gtk_widget_get_width(widget), height = gtk_widget_get_height(widget);
    double y = gtk_adjustment_get_value(v->y);
    gtk_snapshot_append_color(snapshot, &(GdkRGBA){0, 0, 0, .09},
                              &GRAPHENE_RECT_INIT(0, 0, width, height));
    for (guint i = v->first; i && i <= v->last; i++) {
        GdkTexture *texture = g_hash_table_lookup(v->textures, GUINT_TO_POINTER(i));
        double top = offset(v, i) + GAP;
        double w = v->width, h = offset(v, i + 1) - top;
        if (texture) {
            double tw = gdk_texture_get_width(texture), th = gdk_texture_get_height(texture);
            double scale = MIN(w / tw, h / th);
            w = tw * scale;
            top += (h - th * scale) / 2;
            h = th * scale;
        }
        graphene_rect_t rect = GRAPHENE_RECT_INIT(round((width - w) / 2), round(top - y),
                                                  round(w), round(h));
        if (texture)
            gtk_snapshot_append_texture(snapshot, texture, &rect);
        else
            gtk_snapshot_append_color(snapshot, &(GdkRGBA){1, 1, 1, .8}, &rect);
    }
}

static void render(GTask *task, gpointer source, gpointer data, GCancellable *stop) {
    PdfView *v = source;
    g_autoptr(GError) error = NULL;
    GdkTexture *texture = pdf_render(&v->pdf, v->pending, v->pixels, stop, &error);
    if (texture)
        g_task_return_pointer(task, texture, g_object_unref);
    else
        g_task_return_error(task, g_steal_pointer(&error));
}

static void ready(GObject *obj, GAsyncResult *res, gpointer data) {
    PdfView *v = (PdfView *)obj;
    g_autoptr(GError) error = NULL;
    g_autoptr(GdkTexture) texture = g_task_propagate_pointer(G_TASK(res), &error);
    guint page = v->pending;
    v->pending = 0;
    if (g_cancellable_is_cancelled(v->stop)) return;
    if (!texture) {
        v->failed = TRUE;
        gtk_label_set_text(GTK_LABEL(v->number), error->message);
        return;
    }
    if (page + 1 >= v->first && page <= v->last + 1) {
        double ratio = aspect(texture);
        g_hash_table_replace(v->textures, GUINT_TO_POINTER(page), g_steal_pointer(&texture));
        // Subpixel differences from raster rounding must not interrupt a fling.
        double h = offset(v, page + 1) - offset(v, page) - GAP;
        if (fabs(ratio * v->width - h) > 1) {
            GtkWidget *view = GTK_WIDGET(v);
            layout(v, gtk_widget_get_width(view), gtk_widget_get_height(view), page, ratio);
            return;
        }
    }
    update(v);
}

static gboolean request(PdfView *v, guint page, gboolean refine) {
    GdkTexture *texture = g_hash_table_lookup(v->textures, GUINT_TO_POINTER(page));
    if (texture && !refine) return FALSE;
    guint width = v->width * gtk_widget_get_scale_factor(GTK_WIDGET(v));
    if (texture && ((guint)gdk_texture_get_width(texture) >= width ||
                    texture_edge(texture) >= PDF_MAX_EDGE))
        return FALSE;
    v->pending = page;
    v->pixels = MIN(width, PDF_MAX_EDGE);
    g_autoptr(GTask) task = g_task_new(v, v->stop, ready, NULL);
    g_task_run_in_thread(task, render);
    return TRUE;
}

static void update(PdfView *v) {
    if (!v->width || g_cancellable_is_cancelled(v->stop)) return;
    double y = gtk_adjustment_get_value(v->y), height = gtk_adjustment_get_page_size(v->y);
    v->first = page_at(v, y);
    v->last = page_at(v, y + height);
    guint page = page_at(v, y + MIN(height / 2, v->width / 4));
    if (y > 0 && y + height >= gtk_adjustment_get_upper(v->y) - .5) page = v->pdf.pages;
    if (page != v->current && !v->failed) {
        v->current = page;
        char text[48];
        g_snprintf(text, sizeof text, "Page %u of %u", page, v->pdf.pages);
        gtk_label_set_text(GTK_LABEL(v->number), text);
        // Disabling a focused button would leave the card without a key target.
        if ((page == 1 && gtk_widget_has_focus(v->previous)) ||
            (page == v->pdf.pages && gtk_widget_has_focus(v->next)))
            gtk_widget_grab_focus(GTK_WIDGET(v));
        gtk_widget_set_sensitive(v->previous, page > 1);
        gtk_widget_set_sensitive(v->next, page < v->pdf.pages);
    }
    gtk_widget_queue_draw(GTK_WIDGET(v));
    GHashTableIter it;
    gpointer key;
    g_hash_table_iter_init(&it, v->textures);
    while (g_hash_table_iter_next(&it, &key, NULL)) {
        guint i = GPOINTER_TO_UINT(key);
        if (i + 1 < v->first || i > v->last + 1) g_hash_table_iter_remove(&it);
    }
    // Re-evaluate the latest viewport after each completion. A fling or
    // scrollbar jump cannot build up a queue of obsolete page requests.
    if (v->pending || v->failed) return;
    for (guint i = v->first; i <= v->last; i++)
        if (request(v, i, FALSE)) return;
    for (guint i = v->first; i <= v->last; i++)
        if (request(v, i, TRUE)) return;
    if (v->last < v->pdf.pages && request(v, v->last + 1, FALSE)) return;
    if (v->first > 1) request(v, v->first - 1, FALSE);
}

static void turn(PdfView *v, GtkWidget *button) {
    guint page = button == v->next ? v->current + 1 : v->current - 1;
    if (page && page <= v->pdf.pages) gtk_adjustment_set_value(v->y, offset(v, page));
}

enum { HADJ = 1, VADJ, HPOLICY, VPOLICY };
static void set_property(GObject *obj, guint id, const GValue *value, GParamSpec *spec) {
    PdfView *v = (PdfView *)obj;
    switch (id) {
    case HADJ:
    case VADJ: {
        GtkAdjustment **slot = id == HADJ ? &v->x : &v->y;
        if (*slot) g_signal_handlers_disconnect_by_data(*slot, v);
        GtkAdjustment *a = g_value_get_object(value);
        if (!a) a = gtk_adjustment_new(0, 0, 0, 0, 0, 0);
        g_object_ref_sink(a);
        g_clear_object(slot);
        *slot = a;
        if (id == VADJ) g_signal_connect_swapped(a, "value-changed", G_CALLBACK(update), v);
        break;
    }
    case HPOLICY: v->horizontal = g_value_get_enum(value); break;
    case VPOLICY: v->vertical = g_value_get_enum(value); break;
    default: G_OBJECT_WARN_INVALID_PROPERTY_ID(obj, id, spec);
    }
}
static void get_property(GObject *obj, guint id, GValue *value, GParamSpec *spec) {
    PdfView *v = (PdfView *)obj;
    switch (id) {
    case HADJ: g_value_set_object(value, v->x); break;
    case VADJ: g_value_set_object(value, v->y); break;
    case HPOLICY: g_value_set_enum(value, v->horizontal); break;
    case VPOLICY: g_value_set_enum(value, v->vertical); break;
    default: G_OBJECT_WARN_INVALID_PROPERTY_ID(obj, id, spec);
    }
}

static void dispose(GObject *obj) {
    PdfView *v = (PdfView *)obj;
    if (v->y) g_signal_handlers_disconnect_by_data(v->y, v);
    g_clear_object(&v->x);
    g_clear_object(&v->y);
    g_clear_pointer(&v->corrections, g_free);
    g_clear_pointer(&v->textures, g_hash_table_unref);
    pdf_close(&v->pdf, v->stop);
    g_clear_object(&v->stop);
    G_OBJECT_CLASS(pdf_view_parent_class)->dispose(obj);
}
static void pdf_view_class_init(PdfViewClass *klass) {
    GObjectClass *obj = G_OBJECT_CLASS(klass);
    obj->dispose = dispose;
    obj->set_property = set_property;
    obj->get_property = get_property;
    g_object_class_override_property(obj, HADJ, "hadjustment");
    g_object_class_override_property(obj, VADJ, "vadjustment");
    g_object_class_override_property(obj, HPOLICY, "hscroll-policy");
    g_object_class_override_property(obj, VPOLICY, "vscroll-policy");
    klass->size_allocate = allocate;
    klass->snapshot = snapshot;
    gtk_widget_class_set_accessible_role(klass, GTK_ACCESSIBLE_ROLE_DOCUMENT);
}
static void pdf_view_init(PdfView *v) {
    gtk_widget_set_focusable(GTK_WIDGET(v), TRUE);
    gtk_widget_set_overflow(GTK_WIDGET(v), GTK_OVERFLOW_HIDDEN);
}

GtkWidget *pdf_reader(Preview *preview) {
    PdfView *v = g_object_new(pdf_view_get_type(), NULL);
    v->stop = g_object_ref(preview->stop);
    v->pdf = preview->pdf;
    preview->pdf = (Pdf){0};
    v->corrections = g_new0(double, v->pdf.pages + 1);
    v->estimate = aspect(preview->image.texture);
    v->textures = g_hash_table_new_full(g_direct_hash, g_direct_equal, NULL, g_object_unref);
    g_hash_table_insert(v->textures, GUINT_TO_POINTER(1), g_steal_pointer(&preview->image.texture));
    GtkWidget *bar = preview->controls;
    v->previous = icon_button(bar, "go-previous-symbolic", "Previous page", G_CALLBACK(turn), v);
    v->number = gtk_label_new("");
    gtk_box_append(GTK_BOX(bar), v->number);
    v->next = icon_button(bar, "go-next-symbolic", "Next page", G_CALLBACK(turn), v);
    return scroller(GTK_WIDGET(v));
}
