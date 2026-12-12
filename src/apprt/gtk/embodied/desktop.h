#pragma once
#include <adwaita.h>
#include "ssh.h"

typedef enum { HIDDEN, TEXT, CODE, MARKDOWN, IMAGE, VIDEO, AUDIO, PDF, FORMULA } Kind;
typedef int (*Automation)(GtkWidget *, const char *, const char *, char **);
typedef struct Preview Preview;
typedef struct {
    GtkWidget *surface, *render, *indicator, *machine, *title, *hint;
    GtkIMContext *im;
    GdkClipboard *clipboard;
    GCancellable *read;
    GtkCssProvider *css;
    gboolean closed, secure, password;
    char *id, *link, *fg, *bg, *destination, *last_session;
    double x, y, start_x, start_y;
    Session session;
    Automation invoke;
    Preview *preview;
    GtkEventController *motion, *drop;
} Pane;

extern GList *panes;
Pane *pane_ref(Pane *p);
void pane_unref(gpointer p);
GtkWindow *pane_root(Pane *p);
GtkOverlay *pane_overlay(Pane *p);
gboolean pane_focused(Pane *p);
void pane_alert(Pane *p, const char *message);
void pane_reset(Pane *p);
void automation_start(void);
void automation_selection(Pane *p);
void updates_present(void);
void upload_files(Pane *p, GPtrArray *files);

GtkWidget *label_new(const char *text);
GtkWidget *scroller(GtkWidget *child);
GtkWidget *icon_button(GtkWidget *box, const char *icon, const char *label, GCallback action,
                       gpointer data);
void set_icon(GtkWidget *button, const char *icon, const char *label);
void margins(GtkWidget *widget, int x, int y);
gboolean rules_automatic(void);
gboolean rules_web_images(void);
Kind rules_kind(const char *path);
const char *rules_language(const char *language);
const char *file_language(const char *name);
char *file_url(const char *uri, gboolean link);
char *selection(char *value, gboolean *local);
gboolean formula(const char *value);
void settings_present(GtkWindow *parent);

void preview_open(Pane *p, const char *path, Kind kind, gboolean local, gboolean explicit_link);
void preview_close(Pane *p);
gboolean preview_expanded(Pane *p);
