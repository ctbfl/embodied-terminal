// OpenSSH owns the transport. Never start a second connection on a stale master.
#define _GNU_SOURCE
#include "ssh.h"
#include <errno.h>
#include <fcntl.h>
#include <gio/gunixinputstream.h>
#include <gio/gunixoutputstream.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

static gboolean fail(GError **error, const char *message) {
    g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED, message);
    return FALSE;
}

static gboolean unconfirmed(GError **error) {
    return fail(
        error,
        "SSH destination could not be confirmed. Open a new pane with the final host’s SSH alias.");
}

gboolean valid_path(const char *path) {
    if (!path || !*path || strlen(path) > 4096 || !g_utf8_validate(path, -1, NULL)) return FALSE;
    for (const char *p = path; *p; p = g_utf8_next_char(p)) {
        gunichar c = g_utf8_get_char(p);
        if (!g_unichar_isprint(c) || (c != ' ' && g_unichar_isspace(c)) ||
            g_unichar_type(c) == G_UNICODE_FORMAT)
            return FALSE;
    }
    return TRUE;
}

void session_clear(Session *s) {
    g_free(s->directory);
    g_free(s->tty);
    g_free(s->cwd);
}

Session session_copy(const Session *s) {
    Session copy = *s;
    copy.directory = g_strdup(s->directory);
    copy.tty = g_strdup(s->tty);
    copy.cwd = g_strdup(s->cwd);
    return copy;
}

const char *session_host(const Session *s) {
    return *s->relay ? s->relay : s->alias;
}

static GSubprocess *host_spawn(const char *const *argv, GSubprocessFlags flags, GError **error) {
    if (!g_file_test("/.flatpak-info", G_FILE_TEST_EXISTS)) return g_subprocess_newv(argv, flags, error);
    g_autoptr(GPtrArray) a = g_ptr_array_new();
    g_ptr_array_add(a, "/usr/bin/flatpak-spawn");
    g_ptr_array_add(a, "--host");
    for (int i = 0; argv[i]; i++)
        g_ptr_array_add(a, (char *)argv[i]);
    g_ptr_array_add(a, NULL);
    return g_subprocess_newv((const char *const *)a->pdata, flags, error);
}

char *host_command(const char *const *argv, GCancellable *cancel, GError **error) {
    g_autoptr(GSubprocess) child =
        host_spawn(argv, G_SUBPROCESS_FLAGS_STDOUT_PIPE | G_SUBPROCESS_FLAGS_STDERR_PIPE, error);
    if (!child) return NULL;
    g_autofree char *out = NULL, *err = NULL;
    if (!g_subprocess_communicate_utf8(child, NULL, cancel, &out, &err, error)) {
        g_subprocess_force_exit(child);
        return NULL;
    }
    if (!g_subprocess_get_successful(child)) {
        g_set_error(error, G_IO_ERROR, G_IO_ERROR_FAILED, "%s failed: %s", argv[0], g_strstrip(err));
        return NULL;
    }
    return g_steal_pointer(&out);
}

static gboolean alias_valid(const char *alias) {
    if (!g_ascii_isalnum(*alias)) return FALSE;
    gboolean at = FALSE;
    for (const char *p = alias; *p; p++) {
        if (*p == '@' && !at && g_ascii_isalnum(p[1])) {
            at = TRUE;
            continue;
        }
        if (!g_ascii_isalnum(*p) && !strchr("_-.", *p)) return FALSE;
    }
    return TRUE;
}

static char **registration(const Session *s, const char *name, gint64 earliest) {
    g_autofree char *path = g_build_filename(s->directory, name, NULL);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return NULL;
    struct stat st;
    char buf[1025];
    ssize_t len = -1;
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == getuid() && st.st_mtime >= earliest &&
        st.st_size > 0 && st.st_size <= 1024)
        len = read(fd, buf, sizeof buf);
    close(fd);
    if (len < 1 || len != st.st_size || memchr(buf, 0, len)) return NULL;
    buf[len] = 0;
    g_auto(GStrv) row = g_strsplit(buf, "\n", -1);
    if (g_strv_length(row) != 4 || !alias_valid(row[1]) || (*row[3] && !alias_valid(row[3])) ||
        strlen(row[2]) != 32 || strspn(row[2], "0123456789abcdef") != 32)
        return NULL;
    return g_steal_pointer(&row);
}

static gboolean registered(const Session *s, const char *id) {
    if (!s->directory || !*s->directory) return FALSE;
    g_autoptr(GDir) dir = g_dir_open(s->directory, 0, NULL);
    if (!dir) return FALSE;
    const char *name;
    while ((name = g_dir_read_name(dir))) {
        if (strspn(name, "0123456789") != strlen(name)) continue;
        if (!id) return TRUE;
        g_auto(GStrv) row = registration(s, name, 0);
        if (row && !strcmp(row[2], id)) return TRUE;
    }
    return FALSE;
}
gboolean session_registered(const Session *s) {
    return registered(s, NULL);
}

gboolean session_report(Session *s, const char *text) {
    if (strlen(text) < 34 || strspn(text, "0123456789abcdef") != 32) return FALSE;
    char id[33];
    memcpy(id, text, 32);
    id[32] = 0;
    const char *tail = text + 32;
    if (*tail == '@') {
        guint64 pid;
        if (!g_ascii_string_to_unsigned(tail + 1, 10, 2, G_MAXUINT32, &pid, NULL) || !registered(s, id))
            return FALSE;
        if (!strcmp(id, s->id)) return pid == s->pid;
        strcpy(s->id, id);
        s->pid = pid;
        g_clear_pointer(&s->cwd, g_free);
        return TRUE;
    }
    if (*tail != '/' || strcmp(id, s->id) || !valid_path(tail) || !registered(s, id)) return FALSE;
    g_free(s->cwd);
    s->cwd = g_strdup(tail);
    return TRUE;
}

// Run only before operations that need a trusted target. SSH badges use file events.
gboolean session_resolve(Session *s, gboolean need_cwd, GCancellable *cancel, GError **error) {
    if (!s->tty || !g_str_has_prefix(s->tty, "/dev/pts/")) return unconfirmed(error);
    const char *argv[] = {
        "/usr/bin/ps", "-t", s->tty, "-o", "pid=,pgid=,tpgid=,euid=,etimes=,comm=", NULL};
    g_autofree char *result = host_command(argv, cancel, error);
    if (!result) return FALSE;
    g_auto(GStrv) lines = g_strsplit(result, "\n", -1);
    int jobs = 0, found = 0, pid = 0, pg, fg, age;
    guint uid;
    gboolean unmanaged = FALSE;
    char comm[128] = {0}, number[32];
    s->alias[0] = s->relay[0] = 0;
    for (char **line = lines; *line; line++) {
        char name[128];
        int current;
        if (sscanf(*line, "%d %d %d %u %d %127s", &current, &pg, &fg, &uid, &age, name) != 6 ||
            pg != fg || pg <= 0 || uid != getuid())
            continue;
        jobs++;
        pid = current;
        g_strlcpy(comm, name, sizeof comm);
        if (!strcmp(name, "ssh") || !strcmp(name, "ghostty") || !strcmp(name, "mosh-client"))
            unmanaged = TRUE;
        if (!s->directory || !*s->directory) continue;
        g_snprintf(number, sizeof number, "%d", pid);
        g_auto(GStrv) row = registration(s, number, g_get_real_time() / G_USEC_PER_SEC - age - 2);
        if (!row) continue;
        if (++found != 1 || strcmp(row[2], s->id) || !s->pid) return unconfirmed(error);
        g_strlcpy(s->alias, row[1], sizeof s->alias);
        g_strlcpy(s->relay, row[3], sizeof s->relay);
    }
    if (found) return TRUE;
    if (!jobs || unmanaged) return unconfirmed(error);
    g_clear_pointer(&s->cwd, g_free);
    const char *shells[] = {"ash", "bash", "csh", "dash", "elvish", "fish", "ksh",
                            "nu",  "pwsh", "sh",  "tcsh", "zsh",    NULL};
    if (need_cwd && jobs == 1 && g_strv_contains(shells, comm)) {
        g_autofree char *link = g_strdup_printf("/proc/%d/cwd", pid);
        const char *readlink[] = {"/usr/bin/readlink", "-n", link, NULL};
        s->cwd = host_command(readlink, cancel, error);
        if (!s->cwd) return FALSE;
        if (!valid_path(s->cwd) || *s->cwd != '/') return unconfirmed(error);
    }
    return TRUE;
}

gboolean session_check(const Session *s, GCancellable *cancel, GError **error) {
    g_auto(Session) now = session_copy(s);
    if (!session_resolve(&now, FALSE, cancel, error)) return FALSE;
    if (!*s->alias || strcmp(s->alias, now.alias) || strcmp(s->relay, now.relay))
        return unconfirmed(error);
    return TRUE;
}

enum {
    INIT = 1,
    VERSION,
    OPEN,
    CLOSE,
    READ,
    WRITE,
    LSTAT,
    FSTAT,
    OPENDIR = 11,
    READDIR,
    REMOVE,
    REALPATH = 16,
    STAT,
    RENAME,
    READLINK,
    STATUS = 101,
    HANDLE,
    DATA,
    NAME,
    ATTRS
};
enum { BLOCK = 32768, WINDOW = 16, CHUNK = BLOCK * WINDOW, CACHE = 16 };
struct Channel {
    const Session *session;
    GCancellable *cancel;
    GSubprocess *child;
    int in, out;
    guint32 seq;
    GByteArray *send, *recv;
    gsize pos;
    gboolean malformed;
};
typedef struct {
    guint64 size;
    guint mode;
} Attr;
typedef struct {
    guint64 offset;
    guint8 *data;
    guint64 used;
} Page;
struct Remote {
    Channel *channel;
    char *path;
    guint64 size, tick;
    GBytes *handle;
    GMutex mutex;
    Page pages[CACHE];
};

void channel_free(Channel *c) {
    if (c->child) {
        g_output_stream_close(g_subprocess_get_stdin_pipe(c->child), NULL, NULL);
        g_input_stream_close(g_subprocess_get_stdout_pipe(c->child), NULL, NULL);
        g_object_unref(c->child);
    }
    g_byte_array_unref(c->send);
    g_byte_array_unref(c->recv);
    g_free(c);
}

static gboolean transfer(Channel *c, gboolean send, guint8 *buf, gsize n, GError **error) {
    int fd = send ? c->out : c->in;
    GPollFD fds[2] = {{fd, send ? G_IO_OUT : G_IO_IN, 0}};
    gboolean watch = c->cancel && g_cancellable_make_pollfd(c->cancel, &fds[1]);
    gint64 until = g_get_monotonic_time() + 15 * G_USEC_PER_SEC;
    while (n) {
        if (g_cancellable_set_error_if_cancelled(c->cancel, error)) break;
        gint64 left = until - g_get_monotonic_time();
        int ready = left <= 0 ? 0 : g_poll(fds, watch ? 2 : 1, (left + 999) / 1000);
        if (ready < 0 && errno == EINTR) continue;
        if (!ready) {
            fail(error, "SFTP operation timed out");
            break;
        }
        if (ready < 0) {
            fail(error, g_strerror(errno));
            break;
        }
        if (watch && fds[1].revents) continue;
        ssize_t k = send ? write(fd, buf, MIN(n, 4096)) : read(fd, buf, n);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) {
            fail(error, "SSH session ended or SFTP is unavailable");
            break;
        }
        n -= k;
        buf += k;
    }
    if (watch) g_cancellable_release_fd(c->cancel);
    return n == 0;
}
static void put(Channel *c, guint32 value) {
    guint32 be = GUINT32_TO_BE(value);
    g_byte_array_append(c->send, (guint8 *)&be, 4);
}
static void blob(Channel *c, const void *data, gsize len) {
    put(c, len);
    g_byte_array_append(c->send, data, len);
}
static void path_arg(Channel *c, const char *path) {
    blob(c, path, strlen(path));
}
static void handle_arg(Channel *c, GBytes *handle) {
    blob(c, g_bytes_get_data(handle, NULL), g_bytes_get_size(handle));
}
static guint32 request(Channel *c, guint8 op) {
    g_byte_array_set_size(c->send, 0);
    put(c, 0);
    g_byte_array_append(c->send, &op, 1);
    put(c, op == INIT ? 3 : ++c->seq);
    return c->seq;
}
static gboolean send_request(Channel *c, GError **error) {
    guint32 len = GUINT32_TO_BE(c->send->len - 4);
    memcpy(c->send->data, &len, 4);
    return transfer(c, TRUE, c->send->data, c->send->len, error);
}
static const guint8 *take(Channel *c, gsize n) {
    if (c->malformed || n > c->recv->len - c->pos) {
        c->malformed = TRUE;
        return NULL;
    }
    c->pos += n;
    return c->recv->data + c->pos - n;
}
static guint32 number(Channel *c) {
    guint32 v;
    const guint8 *p = take(c, 4);
    if (!p) return 0;
    memcpy(&v, p, 4);
    return GUINT32_FROM_BE(v);
}
static GBytes *bytes(Channel *c) {
    guint n = number(c);
    const guint8 *p = take(c, n);
    return p ? g_bytes_new(p, n) : NULL;
}
static char *string(Channel *c) {
    guint n = number(c);
    const guint8 *p = take(c, n);
    if (!p || memchr(p, 0, n)) return NULL;
    return g_strndup((const char *)p, n);
}
static gboolean attrs(Channel *c, Attr *a, GError **error) {
    guint flags = number(c);
    a->size = G_MAXUINT64;
    if (flags & 1) {
        guint64 high = number(c);
        a->size = (high << 32) | number(c);
    }
    if (flags & 2) take(c, 8);
    a->mode = flags & 4 ? number(c) : 0;
    if (flags & 8) take(c, 8);
    if (flags & 0x80000000)
        for (guint n = number(c); n && !c->malformed; n--) {
            take(c, number(c));
            take(c, number(c));
        }
    return !c->malformed || fail(error, "Malformed SFTP attributes");
}
#define SFTP_STATUS (g_quark_from_static_string("sftp-status"))
static gboolean response(Channel *c, guint8 expected, guint32 *seq, GError **error) {
    guint32 size;
    if (!transfer(c, FALSE, (guint8 *)&size, 4, error)) return FALSE;
    size = GUINT32_FROM_BE(size);
    if (size < 5 || size > 1024 * 1024) return fail(error, "Invalid SFTP packet length");
    g_byte_array_set_size(c->recv, size);
    if (!transfer(c, FALSE, c->recv->data, size, error)) return FALSE;
    c->malformed = FALSE;
    c->pos = 1;
    guint8 kind = c->recv->data[0];
    guint32 id = number(c);
    if (seq)
        *seq = id;
    else if (id != (expected == VERSION ? 3 : c->seq))
        return fail(error, "Unexpected SFTP response ID");
    if (kind == STATUS) {
        guint status = number(c);
        if (c->malformed) return fail(error, "Truncated SFTP status");
        if (status) {
            g_autofree char *msg = string(c);
            g_autofree char *safe = g_utf8_make_valid(msg ? msg : "Invalid status", -1);
            g_set_error(error, SFTP_STATUS, status, "SFTP %u — %s", status, safe);
            return FALSE;
        }
    }
    return kind == expected || fail(error, "Unexpected SFTP response type");
}
static gboolean call(Channel *c, guint8 expected, GError **error) {
    return send_request(c, error) && response(c, expected, NULL, error);
}
static gboolean stat_path(Channel *c, guint8 op, const char *name, Attr *a, GError **error) {
    request(c, op);
    path_arg(c, name);
    return call(c, ATTRS, error) && attrs(c, a, error);
}
static char *named(Channel *c, guint8 op, const char *path, GError **error) {
    if (!valid_path(path)) {
        fail(error, "Invalid remote path");
        return NULL;
    }
    request(c, op);
    path_arg(c, path);
    if (!call(c, NAME, error)) return NULL;
    g_autofree char *result = number(c) == 1 ? string(c) : NULL;
    if (!valid_path(result) || *result != '/') {
        fail(error, "Invalid remote name");
        return NULL;
    }
    return g_steal_pointer(&result);
}
static gboolean missing(GError *err) {
    return err && err->domain == SFTP_STATUS && (err->code == 2 || err->code == 3 || err->code == 8);
}
static GBytes *open_handle(Channel *c, const char *path, guint flags, GError **error) {
    if (!valid_path(path)) {
        fail(error, "Invalid remote path");
        return NULL;
    }
    if (flags == 1) {
        Attr a;
        if (!stat_path(c, STAT, path, &a, error)) return NULL;
        if (!S_ISREG(a.mode)) {
            fail(error, "Choose a regular file");
            return NULL;
        }
    }
    request(c, flags ? OPEN : OPENDIR);
    path_arg(c, path);
    if (flags) {
        put(c, flags);
        put(c, flags == 1 ? 0 : 4);
        if (flags != 1) put(c, 0600);
    }
    if (!call(c, HANDLE, error)) return NULL;
    GBytes *h = bytes(c);
    if (!h) fail(error, "Truncated SFTP handle");
    return h;
}
static gboolean close_handle(Channel *c, GBytes *handle, GError **error) {
    request(c, CLOSE);
    handle_arg(c, handle);
    return call(c, STATUS, error);
}
static gboolean read_request(Channel *c, GBytes *h, guint64 offset, guint n, GError **error) {
    request(c, READ);
    handle_arg(c, h);
    put(c, offset >> 32);
    put(c, offset);
    put(c, n);
    return send_request(c, error);
}
static char *proc_file(Channel *c, guint32 pid, const char *field, GError **error) {
    g_autofree char *name = g_strdup_printf("/proc/%u/%s", pid, field);
    g_autoptr(GBytes) h = open_handle(c, name, 1, error);
    if (!h) return NULL;
    if (!read_request(c, h, 0, 8192, error) || !response(c, DATA, NULL, error)) return NULL;
    g_autofree char *data = string(c);
    if (!data) {
        fail(error, "Invalid remote process record");
        return NULL;
    }
    if (!close_handle(c, h, error)) return NULL;
    return g_steal_pointer(&data);
}
static gboolean foreground(Channel *c, GError **error) {
    g_autoptr(GError) err = NULL;
    g_autofree char *stat = proc_file(c, c->session->pid, "stat", &err);
    if (!stat) {
        if (missing(err)) return TRUE;
        g_propagate_error(error, g_steal_pointer(&err));
        return FALSE;
    }
    int group, fg;
    const char *p = strrchr(stat, ')');
    if (!p || sscanf(p + 1, " %*s %*d %d %*d %*d %d", &group, &fg) != 2 || fg <= 0)
        return unconfirmed(error);
    if (group == fg) return TRUE;
    g_autofree char *job = proc_file(c, fg, "comm", error);
    if (!job) return FALSE;
    g_strchomp(job);
    return (strcmp(job, "ssh") && strcmp(job, "mosh-client")) || unconfirmed(error);
}

Channel *channel_open(const Session *s, gboolean preview, GCancellable *cancel, GError **error) {
    if (!session_check(s, cancel, error)) return NULL;
    const char *options[] = {"-T",
                             "-F",
                             "/dev/null",
                             "-o",
                             "BatchMode=yes",
                             "-o",
                             "StrictHostKeyChecking=yes",
                             "-o",
                             "ClearAllForwardings=yes",
                             "-o",
                             "ConnectTimeout=8",
                             "-o",
                             "ServerAliveInterval=5",
                             "-o",
                             "ServerAliveCountMax=2",
                             "-o",
                             "ControlMaster=no",
                             "-o",
                             "ProxyCommand=false",
                             NULL};
    g_autofree char *socket = g_strdup_printf("/tmp/embodied-ssh-%s/s", s->id);
    g_autofree char *opts = g_strjoinv(" ", (char **)options);
    g_autofree char *inner = g_strdup_printf("exec ssh %s -S /tmp/embodied-ssh-%s-relay/s -s -- %s sftp",
                                             opts, s->id, s->relay);
    const char *argv[32] = {"/usr/bin/ssh"};
    int k = 1;
    for (int i = 0; options[i]; i++)
        argv[k++] = options[i];
    argv[k++] = "-S";
    argv[k++] = socket;
    if (!*s->relay) argv[k++] = "-s";
    argv[k++] = "--";
    argv[k++] = s->alias;
    argv[k++] = *s->relay ? inner : "sftp";
    g_autoptr(Channel) c = g_new0(Channel, 1);
    c->session = s;
    c->cancel = cancel;
    c->send = g_byte_array_new();
    c->recv = g_byte_array_new();
    c->child = host_spawn(argv, G_SUBPROCESS_FLAGS_STDIN_PIPE | G_SUBPROCESS_FLAGS_STDOUT_PIPE, error);
    if (!c->child) return NULL;
    c->in = g_unix_input_stream_get_fd(G_UNIX_INPUT_STREAM(g_subprocess_get_stdout_pipe(c->child)));
    c->out = g_unix_output_stream_get_fd(G_UNIX_OUTPUT_STREAM(g_subprocess_get_stdin_pipe(c->child)));
    request(c, INIT);
    // Read previews stay on the registered route even while a remote
    // editor owns the PTY. Explicit transfers still check the shell.
    if (!call(c, VERSION, error) || (!preview && !foreground(c, error))) return NULL;
    return g_steal_pointer(&c);
}

static gboolean directory(Channel *c, const char *path, GError **error) {
    Attr a;
    if (!stat_path(c, STAT, path, &a, error)) return FALSE;
    return S_ISDIR(a.mode) || fail(error, "Choose a remote folder");
}
char *channel_cwd(Channel *c, GError **error) {
    g_autofree char *proc = g_strdup_printf("/proc/%u/cwd", c->session->pid);
    g_autoptr(GError) err = NULL;
    g_autofree char *dir = named(c, READLINK, proc, &err);
    if (!dir) {
        if (!missing(err)) {
            g_propagate_error(error, g_steal_pointer(&err));
            return NULL;
        }
        dir = g_strdup(c->session->cwd);
    }
    return dir && directory(c, dir, error) ? g_steal_pointer(&dir) : NULL;
}
static char *absolute(Channel *c, const char *path, const char *base, GError **error) {
    if (*path == '/') return g_strdup(path);
    if (!strcmp(path, "~") || g_str_has_prefix(path, "~/")) {
        g_autofree char *home = named(c, REALPATH, ".", error);
        return home ? g_build_filename(home, path[1] ? path + 2 : "", NULL) : NULL;
    }
    if (!base || !*base || *path == '~') {
        fail(error, "Enter an absolute path or a path starting with ~/");
        return NULL;
    }
    return g_build_filename(base, path, NULL);
}
char *channel_folder(Channel *c, const char *path, const char *base, GError **error) {
    g_autofree char *full = absolute(c, path, base, error);
    g_autofree char *canonical = full ? named(c, REALPATH, full, error) : NULL;
    return canonical && directory(c, canonical, error) ? g_steal_pointer(&canonical) : NULL;
}
GPtrArray *channel_complete(Channel *c, const char *path, const char *base, GError **error) {
    const char *p = strrchr(path, '/');
    g_autofree char *prefix = p ? g_strndup(path, p - path + 1) : g_strdup("");
    const char *partial = p ? p + 1 : path;
    g_autofree char *folder = absolute(c, p ? prefix : ".", base, error);
    g_autoptr(GBytes) h = folder ? open_handle(c, folder, 0, error) : NULL;
    if (!h) return NULL;
    g_autoptr(GPtrArray) found = g_ptr_array_new_with_free_func(g_free);
    g_autoptr(GPtrArray) links = g_ptr_array_new_with_free_func(g_free);
    for (guint scanned = 0; scanned < 20000;) {
        request(c, READDIR);
        handle_arg(c, h);
        g_autoptr(GError) err = NULL;
        if (!call(c, NAME, &err)) {
            if (g_error_matches(err, SFTP_STATUS, 1)) break;
            g_propagate_error(error, g_steal_pointer(&err));
            return NULL;
        }
        guint count = number(c);
        if (!count || c->malformed) {
            fail(error, "Empty directory response");
            return NULL;
        }
        for (guint i = 0; i < count && scanned < 20000; i++, scanned++) {
            g_autofree char *name = string(c);
            take(c, number(c));
            Attr a;
            if (!attrs(c, &a, error)) return NULL;
            if (!valid_path(name) || strchr(name, '/') || !strcmp(name, ".") || !strcmp(name, "..") ||
                !g_str_has_prefix(name, partial) || (*name == '.' && !*partial))
                continue;
            if (S_ISDIR(a.mode))
                g_ptr_array_add(found, g_strconcat(prefix, name, "/", NULL));
            else if (S_ISLNK(a.mode))
                g_ptr_array_add(links, g_steal_pointer(&name));
        }
    }
    if (!close_handle(c, h, error)) return NULL;
    // Resolve links after consuming the directory packet. A new request reuses its storage.
    for (guint i = 0; i < links->len; i++) {
        char *name = links->pdata[i];
        g_autofree char *full = g_build_filename(folder, name, NULL);
        g_autoptr(GError) err = NULL;
        Attr a;
        if (!stat_path(c, STAT, full, &a, &err)) {
            if (missing(err)) continue;
            g_propagate_error(error, g_steal_pointer(&err));
            return NULL;
        }
        if (S_ISDIR(a.mode)) g_ptr_array_add(found, g_strconcat(prefix, name, "/", NULL));
    }
    g_ptr_array_sort_values(found, (GCompareFunc)g_strcmp0);
    return g_steal_pointer(&found);
}

// A bounded window limits pending data to 512 KiB in either direction.
static gboolean read_range(Channel *c, GBytes *handle, guint64 offset, guint8 *data, guint count,
                           GError **error) {
    struct {
        guint32 id, start, len;
    } pending[WINDOW];
    int n = 0;
    for (guint pos = 0; pos < count; pos += BLOCK) {
        guint len = MIN(BLOCK, count - pos);
        if (!read_request(c, handle, offset + pos, len, error)) return FALSE;
        pending[n].id = c->seq;
        pending[n].start = pos;
        pending[n++].len = len;
    }
    while (n) {
        guint32 id;
        if (!response(c, DATA, &id, error)) return FALSE;
        int k = 0;
        while (k < n && pending[k].id != id)
            k++;
        guint len = number(c);
        if (k == n || !len || len > pending[k].len || !take(c, len))
            return fail(error, "Invalid SFTP read reply");
        memcpy(data + pending[k].start, c->recv->data + c->pos - len, len);
        if (len == pending[k].len) {
            pending[k] = pending[--n];
            continue;
        }
        pending[k].start += len;
        pending[k].len -= len;
        if (!read_request(c, handle, offset + pending[k].start, pending[k].len, error)) return FALSE;
        pending[k].id = c->seq;
    }
    return TRUE;
}

Remote *remote_open(const Session *s, const char *path, GCancellable *cancel, GError **error) {
    g_autoptr(Channel) c = channel_open(s, TRUE, cancel, error);
    if (!c) return NULL;
    g_autofree char *base = NULL;
    if (*path != '/' && !g_str_has_prefix(path, "~/")) {
        base = channel_cwd(c, error);
        if (!base) {
            if (!*error) fail(error, "Remote directory unavailable");
            return NULL;
        }
    }
    g_autofree char *full = absolute(c, path, base, error);
    g_autofree char *canonical = full ? named(c, REALPATH, full, error) : NULL;
    g_autoptr(GBytes) h = canonical ? open_handle(c, canonical, 1, error) : NULL;
    if (!h) return NULL;
    request(c, FSTAT);
    handle_arg(c, h);
    Attr a;
    if (!call(c, ATTRS, error) || !attrs(c, &a, error)) return NULL;
    if (!S_ISREG(a.mode) || a.size > G_MAXINT64) {
        fail(error, "Remote file size or type unavailable");
        return NULL;
    }
    Remote *r = g_new0(Remote, 1);
    r->size = a.size;
    r->handle = g_steal_pointer(&h);
    r->path = g_steal_pointer(&canonical);
    r->channel = g_steal_pointer(&c);
    return r;
}
guint64 remote_size(Remote *r) {
    return r->size;
}
const char *remote_path(Remote *r) {
    return r->path;
}
void remote_free(Remote *r) {
    channel_free(r->channel);
    g_bytes_unref(r->handle);
    g_free(r->path);
    for (int i = 0; i < CACHE; i++)
        g_free(r->pages[i].data);
    g_mutex_clear(&r->mutex);
    g_free(r);
}

gssize remote_read(Remote *r, guint64 offset, void *buffer, gsize count, GError **error) {
    g_autoptr(GMutexLocker) locker = g_mutex_locker_new(&r->mutex);
    gsize total = 0;
    while (total < count && offset < r->size) {
        if (g_cancellable_set_error_if_cancelled(r->channel->cancel, error)) return -1;
        guint start = offset % CHUNK;
        guint64 pos = offset - start;
        guint size = MIN(CHUNK, r->size - pos);
        Page *slot = r->pages;
        for (int i = 0; i < CACHE; i++) {
            Page *page = r->pages + i;
            if (page->used && page->offset == pos) {
                slot = page;
                break;
            }
            if (page->used < slot->used) slot = page;
        }
        if (!slot->used || slot->offset != pos) {
            slot->used = 0;
            slot->offset = pos;
            slot->data = g_realloc(slot->data, size);
            if (!read_range(r->channel, r->handle, pos, slot->data, size, error)) return -1;
        }
        slot->used = ++r->tick;
        gsize n = MIN(count - total, size - start);
        memcpy((guint8 *)buffer + total, slot->data + start, n);
        offset += n;
        total += n;
    }
    return total;
}

static gboolean upload_bytes(Channel *c, GBytes *h, int fd, guint64 size, Progress progress,
                             gpointer data, GError **error) {
    guint8 buf[BLOCK];
    guint64 sent = 0;
    while (sent < size) {
        guint32 first = c->seq + 1;
        guint window = 0, ack = 0;
        for (; window < WINDOW && sent < size; window++) {
            ssize_t n = read(fd, buf, MIN(sizeof buf, size - sent));
            if (n <= 0) return fail(error, n < 0 ? g_strerror(errno) : "File changed during upload");
            request(c, WRITE);
            handle_arg(c, h);
            put(c, sent >> 32);
            put(c, sent);
            blob(c, buf, n);
            if (!send_request(c, error)) return FALSE;
            sent += n;
        }
        for (guint i = 0; i < window; i++) {
            guint32 id;
            if (!response(c, STATUS, &id, error)) return FALSE;
            if (id - first >= window || (ack & (1u << (id - first))))
                return fail(error, "Unexpected SFTP write ID");
            ack |= 1u << (id - first);
        }
        if (progress) progress(sent, size, data);
    }
    if (read(fd, buf, 1) != 0) return fail(error, "File changed during upload");
    return !g_cancellable_set_error_if_cancelled(c->cancel, error);
}

static void remove_temporary(const Session *s, const char *name) {
    // The interrupted channel may still have outstanding requests. Use a fresh
    // channel on the same confirmed master, never a new SSH transport.
    g_autoptr(GError) error = NULL;
    g_autoptr(Channel) c = channel_open(s, FALSE, NULL, &error);
    if (c) {
        request(c, REMOVE);
        path_arg(c, name);
        if (call(c, STATUS, &error)) return;
    }
    g_warning("Unable to remove incomplete upload %s: %s", name, error->message);
}
char *channel_upload(Channel *c, const char *source, const char *folder, Progress progress,
                     gpointer data, GError **error) {
    if (!session_check(c->session, c->cancel, error) || !foreground(c, error) ||
        !directory(c, folder, error))
        return NULL;
    g_autofree char *name = g_path_get_basename(source);
    struct stat st;
    int fd = open(source, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) {
        fail(error, g_strerror(errno));
        return NULL;
    }
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || !valid_path(name)) {
        close(fd);
        fail(error, "Choose a regular file with a printable name");
        return NULL;
    }
    g_autofree char *uuid = g_uuid_string_random();
    g_autofree char *temp = g_strdup_printf("%s/.embodied-%s", folder, uuid);
    g_autoptr(GBytes) handle = open_handle(c, temp, 2 | 8 | 32, error);
    if (!handle) {
        close(fd);
        return NULL;
    }
    gboolean written = upload_bytes(c, handle, fd, st.st_size, progress, data, error);
    close(fd);
    if (written && close_handle(c, handle, error) && session_check(c->session, c->cancel, error) &&
        foreground(c, error)) {
        const char *dot = strrchr(name, '.');
        if (!dot || dot == name) dot = name + strlen(name);
        for (int i = 1; i <= 1000; i++) {
            g_autofree char *file =
                i == 1 ? g_strdup(name) : g_strdup_printf("%.*s %d%s", (int)(dot - name), name, i, dot);
            g_autofree char *dest = g_build_filename(folder, file, NULL);
            if (!valid_path(dest)) {
                fail(error, "Destination name is too long");
                break;
            }
            // SFTP v3 RENAME must fail if the destination exists.
            request(c, RENAME);
            path_arg(c, temp);
            path_arg(c, dest);
            g_autoptr(GError) err = NULL;
            if (call(c, STATUS, &err)) return g_steal_pointer(&dest);
            if (!g_error_matches(err, SFTP_STATUS, 4)) {
                g_propagate_error(error, g_steal_pointer(&err));
                break;
            }
            Attr attr;
            if (!stat_path(c, LSTAT, dest, &attr, error)) break;
        }
        if (!*error) fail(error, "No free destination name");
    }
    remove_temporary(c->session, temp);
    return NULL;
}
