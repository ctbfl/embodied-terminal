// Exercise the actual transport against the two host sshd fixtures in ssh.py.
#include "../../src/apprt/gtk/embodied/ssh.c"
#include <signal.h>
static void cancel_upload(guint64 sent, guint64 size, gpointer data) {
    g_assert_cmpuint(sent, <, size);
    g_cancellable_cancel(data);
}
int main(int argc, char **argv) {
    g_assert_cmpint(argc, >=, 6);
    signal(SIGPIPE, SIG_IGN);
    g_auto(Session) s = {.directory = g_strdup(argv[1]), .tty = g_strdup(argv[2])};
    g_autofree char *id = g_strconcat(argv[3], "@", argv[4], NULL);
    g_autofree char *cwd = g_strconcat(argv[3], "/home", NULL);
    g_autofree char *bad = g_strconcat(argv[3], "/bad\n", NULL);
    g_assert_false(session_report(&s, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa@3"));
    g_assert_false(session_report(&s, cwd));
    g_assert_true(session_report(&s, id));
    g_assert_false(session_report(&s, bad));
    g_assert_true(session_report(&s, cwd));
    g_autoptr(GError) err = NULL;
    g_autoptr(GCancellable) stop = g_cancellable_new();
    session_resolve(&s, FALSE, stop, &err);
    g_assert_no_error(err);
    g_assert_cmpstr(s.cwd, ==, "/home");
    const char *cmd = argv[5];
    if (!strcmp(cmd, "busy")) {
        g_autoptr(Remote) r = remote_open(&s, "saved.txt", stop, &err);
        g_assert_no_error(err);
        g_assert_nonnull(r);
        g_assert_cmpstr(remote_path(r), ==, argv[6]);
        g_assert_cmpuint(remote_size(r), ==, CHUNK + 17);
        return 0;
    }
    g_autoptr(Channel) c = channel_open(&s, FALSE, stop, &err);
    if (!strcmp(cmd, "unavailable")) {
        g_assert_null(c);
        g_assert_nonnull(err);
        g_assert_nonnull(strstr(err->message, "SFTP is unavailable"));
        return 0;
    }
    g_assert_no_error(err);
    g_autofree char *dir = channel_cwd(c, &err);
    g_assert_no_error(err);
    g_assert_cmpstr(dir, ==, argv[6]);
    const char *src = argv[7];
    if (!strcmp(cmd, "upload")) {
        g_autofree char *dest = channel_upload(c, src, dir, NULL, NULL, &err);
        g_assert_no_error(err);
        fputs(dest, stdout);
        return 0;
    }
    if (!strcmp(cmd, "cancel")) {
        g_autoptr(GPtrArray) matches = channel_complete(c, "", dir, &err);
        g_assert_no_error(err);
        g_assert_cmpuint(matches->len, ==, 1);
        g_assert_cmpstr(matches->pdata[0], ==, "link/");
        g_autoptr(GPtrArray) hidden = channel_complete(c, ".", dir, &err);
        g_assert_no_error(err);
        g_assert_cmpuint(hidden->len, ==, 1);
        g_assert_cmpstr(hidden->pdata[0], ==, ".hidden/");
        g_assert_null(channel_upload(c, src, dir, cancel_upload, stop, &err));
        g_assert_error(err, G_IO_ERROR, G_IO_ERROR_CANCELLED);
        return 0;
    }
    g_autofree char *name = g_path_get_basename(src);
    g_autoptr(Remote) r = remote_open(&s, name, stop, &err);
    g_assert_no_error(err);
    g_autofree char *moved = g_build_filename(dir, "moved", NULL);
    guint8 buf[100];
    g_assert_cmpint(rename(src, moved), ==, 0);
    if (!strcmp(cmd, "video")) {
        g_assert_cmpint(remote_read(r, remote_size(r) - 3, buf, 5, &err), ==, 3);
        g_assert_cmpmem(buf, 3, "end", 3);
        for (int i = 0; i < 17; i++) {
            g_assert_cmpint(remote_read(r, i * CHUNK, buf, 1, &err), ==, 1);
            g_assert_cmpint(buf[0], ==, 0);
        }
        for (int i = 0; i < CACHE; i++)
            g_assert_nonnull(r->pages[i].data);
        g_cancellable_cancel(stop);
        g_assert_cmpint(remote_read(r, 0, buf, 1, &err), ==, -1);
        g_assert_error(err, G_IO_ERROR, G_IO_ERROR_CANCELLED);
    } else {
        g_assert_true(g_file_set_contents(src, "replacement", -1, &err));
        g_assert_cmpint(remote_read(r, CHUNK - 12, buf, 100, &err), ==, 29);
        g_autofree char *data = g_malloc(CHUNK + 17);
        g_assert_cmpint(remote_read(r, 0, data, CHUNK + 17, &err), ==, CHUNK + 17);
        g_assert_cmpmem(data + CHUNK - 12, 29, buf, 29);
        g_autofree char *saved = g_build_filename(dir, "saved.txt", NULL);
        g_assert_true(g_file_set_contents(saved, data, CHUNK + 17, &err));
    }
    return 0;
}
