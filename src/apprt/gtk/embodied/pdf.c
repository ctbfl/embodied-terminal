// Papers' GTK API is unstable. Keep it private to this on-demand module.
#define I_KNOW_THE_PAPERS_LIBS_ARE_UNSTABLE_AND_HAVE_TALKED_WITH_THE_AUTHORS
#include "pdf.h"
#include <gmodule.h>
#include <papers-view.h>

typedef struct {
    PpsView *view;
    PpsDocumentModel *model;
    GtkWidget *back, *page, *next, *minus, *plus;
    int pages;
} Reader;

static GObject *open_pdf(int fd, GCancellable *stop, GError **error) {
    // The Papers backend registry is process-global and not thread-safe.
    static GMutex lock;
    static gboolean initialized, ready;
    g_autoptr(GMutexLocker) guard = g_mutex_locker_new(&lock);
    if (g_cancellable_set_error_if_cancelled(stop, error)) return NULL;
    if (!initialized) {
        ready = pps_init();
        initialized = TRUE;
    }
    if (!ready) {
        g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED, "No Papers PDF backend");
        return NULL;
    }
    g_autoptr(PpsJob) job = pps_job_load_new();
    if (!pps_job_load_set_fd(PPS_JOB_LOAD(job), fd, "application/pdf", error)) return NULL;
    pps_job_run(job);
    if (!pps_job_is_succeeded(job, error)) return NULL;
    PpsDocument *doc = pps_job_load_get_loaded_document(PPS_JOB_LOAD(job));
    if (!doc || pps_document_get_n_pages(doc) < 1 || !pps_document_check_dimensions(doc)) {
        g_clear_object(&doc);
        g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_INVALID_DATA, "Invalid PDF page dimensions");
        return NULL;
    }
    return G_OBJECT(doc);
}

// Losing the last focused button would also lose the card's Esc handler.
static void enable(Reader *r, GtkWidget *button, gboolean enabled) {
    if (!enabled && gtk_widget_is_focus(button)) gtk_widget_grab_focus(GTK_WIDGET(r->view));
    gtk_widget_set_sensitive(button, enabled);
}

static void update(PpsDocumentModel *model, GParamSpec *property, Reader *r) {
    int page = pps_document_model_get_page(model) + 1;
    g_autofree char *label = g_strdup_printf("Page %d of %d", page, r->pages);
    gtk_label_set_text(GTK_LABEL(r->page), label);
    enable(r, r->back, page > 1);
    enable(r, r->next, page < r->pages);
    enable(r, r->minus, pps_view_can_zoom_out(r->view));
    enable(r, r->plus, pps_view_can_zoom_in(r->view));
}

static void zoom_in(Reader *r) {
    pps_document_model_set_sizing_mode(r->model, PPS_SIZING_FREE);
    pps_view_zoom_in(r->view);
}
static void zoom_out(Reader *r) {
    pps_document_model_set_sizing_mode(r->model, PPS_SIZING_FREE);
    pps_view_zoom_out(r->view);
}
static void fit(Reader *r) {
    pps_document_model_set_sizing_mode(r->model, PPS_SIZING_FIT_WIDTH);
}

static gboolean key(GtkWidget *scroll, guint key, GdkModifierType state) {
    Reader *r = g_object_get_data(G_OBJECT(scroll), "reader");
    if (state & GDK_CONTROL_MASK) {
        switch (gdk_keyval_to_lower(key)) {
        case GDK_KEY_plus:
        case GDK_KEY_equal:
        case GDK_KEY_KP_Add: zoom_in(r); return TRUE;
        case GDK_KEY_minus:
        case GDK_KEY_KP_Subtract: zoom_out(r); return TRUE;
        case GDK_KEY_0:
        case GDK_KEY_KP_0: fit(r); return TRUE;
        case GDK_KEY_a: pps_view_select_all(r->view); return TRUE;
        case GDK_KEY_c:
            if (pps_view_has_selection(r->view)) pps_view_copy(r->view);
            return TRUE;
        }
    }
    GtkAdjustment *y = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll));
    double pos = gtk_adjustment_get_value(y);
    switch (key) {
    case GDK_KEY_Home: pos = 0; break;
    case GDK_KEY_End: pos = gtk_adjustment_get_upper(y); break;
    case GDK_KEY_Up: pos -= gtk_adjustment_get_step_increment(y); break;
    case GDK_KEY_Down: pos += gtk_adjustment_get_step_increment(y); break;
    case GDK_KEY_Page_Up: pos -= gtk_adjustment_get_page_increment(y); break;
    case GDK_KEY_Page_Down: pos += gtk_adjustment_get_page_increment(y); break;
    default: return FALSE;
    }
    gtk_adjustment_set_value(y, pos);
    return TRUE;
}

static void external_link(PpsView *view, PpsLinkAction *action) {
    if (pps_link_action_get_action_type(action) != PPS_LINK_ACTION_TYPE_EXTERNAL_URI) return;
    const char *uri = pps_link_action_get_uri(action);
    if (!uri || (g_ascii_strncasecmp(uri, "https://", 8) && g_ascii_strncasecmp(uri, "http://", 7)))
        return;
    g_autoptr(GtkUriLauncher) launcher = gtk_uri_launcher_new(uri);
    gtk_uri_launcher_launch(launcher, GTK_WINDOW(gtk_widget_get_root(GTK_WIDGET(view))), NULL, NULL, NULL);
}

static GtkWidget *button(GtkWidget *box, const char *icon, const char *label, GCallback cb, gpointer data) {
    GtkWidget *b = gtk_button_new_from_icon_name(icon);
    gtk_widget_set_tooltip_text(b, label);
    gtk_accessible_update_property(GTK_ACCESSIBLE(b), GTK_ACCESSIBLE_PROPERTY_LABEL, label, -1);
    gtk_widget_add_css_class(b, "flat");
    gtk_widget_set_focus_on_click(b, FALSE);
    g_signal_connect_swapped(b, "clicked", cb, data);
    gtk_box_append(GTK_BOX(box), b);
    return b;
}

static GtkWidget *reader(GObject *document, GtkWidget *controls) {
    Reader *r = g_new0(Reader, 1);
    GtkWidget *scroll = gtk_scrolled_window_new();
    g_object_set_data_full(G_OBJECT(scroll), "reader", r, g_free);
    // Papers expects an annotation context even for pointer motion. Keep
    // it empty in this read-only preview. Linking it to the live document
    // would start a separate annotation scan of every page on open.
    static PpsAnnotationModel *annotation;
    static PpsAnnotationsContext *empty;
    if (!empty) {
        annotation = pps_annotation_model_new();
        static PpsDocumentModel *blank;
        blank = g_object_new(PPS_TYPE_DOCUMENT_MODEL, "annotation-model", annotation, NULL);
        empty = pps_annotations_context_new(blank, NULL);
    }
    g_autoptr(PpsDocumentModel) model =
        g_object_new(PPS_TYPE_DOCUMENT_MODEL, "annotation-model", annotation, NULL);
    r->model = model;
    r->view = pps_view_new();
    gtk_widget_set_focusable(GTK_WIDGET(r->view), TRUE);
    r->pages = pps_document_get_n_pages(PPS_DOCUMENT(document));
    pps_view_set_page_cache_size(r->view, 48 * 1024 * 1024);
    pps_view_set_annotations_context(r->view, empty);
    pps_view_set_model(r->view, model);
    pps_document_model_set_continuous(model, TRUE);
    pps_document_model_set_page_layout(model, PPS_PAGE_LAYOUT_SINGLE);
    fit(r);
    pps_document_model_set_document(model, PPS_DOCUMENT(document));
    g_signal_connect(r->view, "external-link", G_CALLBACK(external_link), NULL);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), GTK_WIDGET(r->view));
    gtk_widget_set_vexpand(scroll, TRUE);

    r->back = button(controls, "go-previous-symbolic", "Previous page",
                     G_CALLBACK(pps_view_previous_page), r->view);
    r->page = gtk_label_new(NULL);
    gtk_box_append(GTK_BOX(controls), r->page);
    r->next = button(controls, "go-next-symbolic", "Next page", G_CALLBACK(pps_view_next_page), r->view);
    gtk_box_append(GTK_BOX(controls), gtk_separator_new(GTK_ORIENTATION_VERTICAL));
    r->minus = button(controls, "zoom-out-symbolic", "Zoom out", G_CALLBACK(zoom_out), r);
    button(controls, "zoom-fit-best-symbolic", "Fit width", G_CALLBACK(fit), r);
    r->plus = button(controls, "zoom-in-symbolic", "Zoom in", G_CALLBACK(zoom_in), r);
    g_signal_connect(model, "notify::page", G_CALLBACK(update), r);
    g_signal_connect(model, "notify::scale", G_CALLBACK(update), r);
    update(model, NULL, r);
    return scroll;
}

G_MODULE_EXPORT const PdfModule embodied_pdf = {open_pdf, reader, key};
