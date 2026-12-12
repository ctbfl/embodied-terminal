#pragma once
#include "desktop.h"
#include "pdf.h"
#include <glycin-gtk4.h>
#include <gtksourceview/gtksource.h>

#define MEDIA_LIMIT (100u * 1024 * 1024)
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
char *media_source(const char *source, const char *directory, gboolean remote);
gboolean web_source(const char *source);
GdkTexture *picture_load(const char *source, const Session *session, int width,
                         int height, GCancellable *stop, GError **error);

typedef struct Playback Playback;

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
    const PdfModule *pdf;
    GObject *document;
    Playback *playback;
    void (*clip_error)(gpointer owner, const char *message);
    gpointer owner;
    Remote *remote;
    GBytes *bytes;
};
Preview *preview_ref(Preview *v);
void preview_unref(gpointer v);
void preview_error(Preview *v, const char *message);
void preview_replace(Preview *v, GtkWidget *child);
gboolean pdf_open(Preview *v, GError **error);
void preview_media(Preview *v);
void media_toggle(Preview *v);
gboolean media_key(Preview *v, guint key, GdkModifierType mods);
void media_stop(Preview *v);
void media_pause(Preview *v);
Preview *clip_open(GtkOverlay *frame, const char *source, const Session *session,
                   void (*error)(gpointer, const char *), gpointer owner);
void clip_close(Preview *v);
GtkWidget *document_view(const char *kind, const char *text, const char *path, const Session *session);
