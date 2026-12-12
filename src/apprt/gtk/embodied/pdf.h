#pragma once
#include <gtk/gtk.h>

// The terminal loads this module on the first PDF request. Only open runs
// on a worker. GTK widgets and their input stay on the main thread.
typedef struct {
    GObject *(*open)(int fd, GCancellable *stop, GError **error);
    GtkWidget *(*reader)(GObject *document, GtkWidget *controls);
    gboolean (*key)(GtkWidget *reader, guint key, GdkModifierType state);
} PdfModule;
