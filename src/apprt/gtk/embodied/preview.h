#pragma once
#include "desktop.h"
#include <glycin-gtk4.h>
#include <gtksourceview/gtksource.h>

#define MEDIA_LIMIT (100u * 1024 * 1024)
#define PDF_MAX_EDGE 2048u
#define PIXEL_LIMIT (16u * 1024 * 1024)

typedef struct {
    GdkTexture *texture;
    GlyImage *animation;
    guint delay;
    guint width, height;
} Image;
static inline guint texture_edge(GdkTexture *texture) {
    return MAX(gdk_texture_get_width(texture), gdk_texture_get_height(texture));
}
void image_clear(Image *image);
gboolean image_decode(Image *image, GBytes *bytes, int w, int h, GCancellable *stop, GError **error);
GBytes *read_file(const char *path, const Session *session, gsize limit, gboolean partial,
                  gboolean *truncated, GCancellable *stop, GError **error);
GdkTexture *picture_load(const char *source, const char *directory, const Session *session, int width,
                         int height, GCancellable *stop, GError **error);

typedef struct Playback Playback;
typedef struct {
    GSubprocess *child;
    gulong cancel_id;
    guint pages;
} Pdf;
GdkTexture *pdf_open(Pdf *pdf, const char *path, GBytes *bytes, guint width, GCancellable *stop,
                     GError **error);
GdkTexture *pdf_render(Pdf *pdf, guint page, guint width, GCancellable *stop, GError **error);
void pdf_close(Pdf *pdf, GCancellable *stop);

struct Preview {
    Pane *pane;
    Session session;
    GCancellable *stop;
    Kind kind;
    char *input, *name, *path, *pwd;
    gboolean local, explicit_link, closed, loaded, truncated, changing;
    GtkWidget *card, *content, *controls, *expand, *save, *subtitle, *view, *notice;
    GtkWidget *popup, *handle;
    GdkRectangle anchor, compact, large;
    gboolean expanded;
    Image image;
    GtkWidget *picture, *zoom_label;
    double zoom, initial_zoom, drag_x, drag_y, anchor_x, anchor_y;
    guint timer, adjust, decode_width, decode_height;
    gboolean decoding;
    Pdf pdf;
    Playback *playback;
    Remote *remote;
    GBytes *bytes;
};
Preview *preview_ref(Preview *v);
void preview_unref(gpointer v);
void preview_error(Preview *v, const char *message);
void preview_replace(Preview *v, GtkWidget *child);
GtkWidget *pdf_reader(Preview *v);
void preview_media(Preview *v);
void media_toggle(Preview *v);
gboolean media_key(Preview *v, guint key, GdkModifierType mods);
void media_stop(Preview *v);
GtkWidget *document_view(const char *kind, const char *text, const char *path, const Session *session);
