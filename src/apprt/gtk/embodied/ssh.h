#pragma once
#include <gio/gio.h>

// Snapshots are copied to workers. No worker ever dereferences a GTK pane.
typedef struct {
    char *directory, *tty, *cwd;
    char id[33], alias[1025], relay[1025];
    guint32 pid;
} Session;
typedef struct Channel Channel;
typedef struct Remote Remote;
typedef void (*Progress)(guint64 sent, guint64 size, gpointer data);

gboolean valid_path(const char *path);
gboolean session_report(Session *s, const char *text);
gboolean session_registered(const Session *s);
void session_clear(Session *s);
Session session_copy(const Session *s);
gboolean session_resolve(Session *s, gboolean need_cwd, GCancellable *cancel, GError **error);
gboolean session_check(const Session *s, GCancellable *cancel, GError **error);
const char *session_host(const Session *s);
char *host_command(const char *const *argv, GCancellable *cancel, GError **error);

Channel *channel_open(const Session *s, gboolean preview, GCancellable *cancel, GError **error);
void channel_free(Channel *c);
char *channel_cwd(Channel *c, GError **error);
char *channel_folder(Channel *c, const char *path, const char *base, GError **error);
GPtrArray *channel_complete(Channel *c, const char *path, const char *base, GError **error);
char *channel_upload(Channel *c, const char *source, const char *folder, Progress progress,
                     gpointer data, GError **error);

Remote *remote_open(const Session *s, const char *path, GCancellable *cancel, GError **error);
guint64 remote_size(Remote *file);
const char *remote_path(Remote *file);
gssize remote_read(Remote *file, guint64 offset, void *buffer, gsize count, GError **error);
void remote_free(Remote *file);

G_DEFINE_AUTO_CLEANUP_CLEAR_FUNC(Session, session_clear)
G_DEFINE_AUTOPTR_CLEANUP_FUNC(Channel, channel_free)
G_DEFINE_AUTOPTR_CLEANUP_FUNC(Remote, remote_free)
