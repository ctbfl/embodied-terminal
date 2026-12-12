#define _GNU_SOURCE
#include "preview.h"
#include <libsoup/soup.h>
#include <fcntl.h>
#include <glib/gstdio.h>
#include <gio/gunixoutputstream.h>
#include <gmodule.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static gpointer invalid(GError **error, const char *reason) {
    g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_INVALID_DATA, reason);
    return NULL;
}
static int open_regular(const char *path, guint64 *size, GError **error) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) {
        invalid(error, g_strerror(errno));
        return -1;
    }
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size < 0) {
        close(fd);
        invalid(error, "Choose a regular file");
        return -1;
    }
    if (size) *size = st.st_size;
    return fd;
}
GBytes *read_file(const char *path, const Session *session, gsize limit, gboolean partial,
                  gboolean *truncated, GCancellable *stop, GError **error) {
    g_autoptr(Remote) remote = NULL;
    int fd = -1;
    guint64 size;
    if (session && *session->alias) {
        remote = remote_open(session, path, stop, error);
        if (!remote) return NULL;
        size = remote_size(remote);
    } else {
        fd = open_regular(path, &size, error);
        if (fd < 0) return NULL;
    }
    if (size > limit && !partial) {
        if (fd >= 0) close(fd);
        return invalid(error, "File exceeds preview size limit");
    }
    if (truncated) *truncated = size > limit;
    gsize length = MIN(size, limit);
    g_autofree guint8 *data = g_malloc(length + 1);
    gsize pos = 0;
    while (pos < length) {
        if (g_cancellable_set_error_if_cancelled(stop, error)) break;
        gsize count = MIN(512 * 1024, length - pos);
        gssize n =
            remote ? remote_read(remote, pos, data + pos, count, error) : read(fd, data + pos, count);
        if (n <= 0) {
            if (!remote && n < 0 && errno == EINTR) continue;
            if (!*error) invalid(error, n < 0 ? g_strerror(errno) : "File changed while reading");
            break;
        }
        pos += n;
    }
    if (fd >= 0) close(fd);
    if (*error) return NULL;
    data[length] = 0;
    return g_bytes_new_take(g_steal_pointer(&data), length);
}
static void interrupt(GCancellable *stop, gpointer data) {
    g_subprocess_force_exit(G_SUBPROCESS(data));
}
static char *helper_path(const char *name, GError **error) {
    g_autofree char *exe = g_file_read_link("/proc/self/exe", error);
    if (!exe) return NULL;
    g_autofree char *bin = g_path_get_dirname(exe);
    return g_build_filename(bin, "..", "libexec", name, NULL);
}

// SFTP has already returned the bytes. Give Papers a private, seekable
// read-only descriptor without leaving the remote document on disk.
static int pdf_fd(Preview *v, GError **error) {
    if (!v->bytes) return open_regular(v->path, NULL, error);
    g_autofd int fd = memfd_create("embodied-pdf", MFD_CLOEXEC);
    if (fd < 0) {
        g_set_error_literal(error, G_IO_ERROR, g_io_error_from_errno(errno), g_strerror(errno));
        return -1;
    }
    g_autoptr(GOutputStream) out = g_unix_output_stream_new(fd, FALSE);
    if (!g_output_stream_write_all(out, g_bytes_get_data(v->bytes, NULL), g_bytes_get_size(v->bytes),
                                   NULL, v->stop, error))
        return -1;
    g_autofree char *path = g_strdup_printf("/proc/self/fd/%d", fd);
    return open_regular(path, NULL, error);
}

gboolean pdf_open(Preview *v, GError **error) {
    g_autofd int fd = pdf_fd(v, error);
    if (fd < 0 || g_cancellable_set_error_if_cancelled(v->stop, error)) return FALSE;
    g_autofree char *path = helper_path("libembodied-pdf.so", error);
    if (!path) return FALSE;
    GModule *module = g_module_open_full(path, G_MODULE_BIND_LOCAL, error);
    if (!module) return FALSE;
    gpointer api;
    if (!g_module_symbol(module, "embodied_pdf", &api)) {
        g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED, g_module_error());
        g_module_close(module);
        return FALSE;
    }
    // Registered GTK types keep class pointers into the module.
    g_module_make_resident(module);
    g_module_close(module);
    v->pdf = api;
    v->document = v->pdf->open(fd, v->stop, error);
    return v->document != NULL;
}

static GdkTexture *render(GSubprocess *child, GBytes *bytes, guint width, guint height, gboolean jpeg,
                          GCancellable *stop, GError **error) {
    GOutputStream *input = g_subprocess_get_stdin_pipe(child);
    GInputStream *output = g_subprocess_get_stdout_pipe(child);
    guint32 length = g_bytes_get_size(bytes), req[] = {width, height}, header[2];
    gsize n;
    if (!g_output_stream_write_all(input, &length, sizeof length, NULL, stop, error) ||
        !g_output_stream_write_all(input, g_bytes_get_data(bytes, NULL), length, NULL, stop, error) ||
        !g_output_stream_write_all(input, req, sizeof req, NULL, stop, error) ||
        !g_input_stream_read_all(output, header, sizeof header, &n, stop, error))
        return NULL;
    if (n != sizeof header || !header[0] || !header[1] ||
        (guint64)header[0] * header[1] > PIXEL_LIMIT)
        return invalid(error, "Image could not be decoded within the preview limits");
    guint stride = header[0] * (jpeg ? 3 : 4);
    gsize size = stride * header[1];
    g_autofree guint8 *pixels = g_malloc(size);
    if (!g_input_stream_read_all(output, pixels, size, &n, stop, error)) return NULL;
    if (n != size) return invalid(error, "Incomplete image data");
    g_autoptr(GBytes) data = g_bytes_new_take(g_steal_pointer(&pixels), size);
    return gdk_memory_texture_new(header[0], header[1], jpeg ? GDK_MEMORY_R8G8B8 : GDK_MEMORY_DEFAULT,
                                  data, stride);
}

void image_clear(Image *img) {
    g_clear_object(&img->texture);
    g_clear_object(&img->animation);
}

// JPEGs carrying orientation or color profiles use the color-managed loader.
static gboolean simple_jpeg(const guint8 *buf, gsize n, Image *img) {
    if (n < 4 || buf[0] != 0xff || buf[1] != 0xd8) return FALSE;
    for (gsize p = 2; p + 4 < n;) {
        if (buf[p] != 0xff) return FALSE;
        guint marker = buf[p + 1];
        gsize len = buf[p + 2] * 256 + buf[p + 3];
        if (marker == 0xda) return img->width && img->height;
        if (len < 2 || p + 2 + len > n || marker == 0xe1 || marker == 0xe2 || marker == 0xee)
            return FALSE;
        if (marker == 0xc0 || marker == 0xc2) {
            if (len < 8 || buf[p + 9] != 3 || buf[p + 4] != 8) return FALSE;
            img->width = buf[p + 7] * 256 + buf[p + 8];
            img->height = buf[p + 5] * 256 + buf[p + 6];
        }
        p += 2 + len;
    }
    return FALSE;
}

static guint32 png_uint(const guint8 *p) {
    guint32 n;
    memcpy(&n, p, sizeof n);
    return GUINT32_FROM_BE(n);
}

// Only route ordinary 8-bit stills to Cairo. Keep animation, orientation
// and color management with Glycin. Chunk lengths exclude type and CRC.
static gboolean simple_png(const guint8 *buf, gsize n, Image *img) {
    if (n < 33 || memcmp(buf, "\x89PNG\r\n\x1a\n", 8) || png_uint(buf + 8) != 13 ||
        memcmp(buf + 12, "IHDR", 4) || buf[24] != 8)
        return FALSE;
    guint32 width = png_uint(buf + 16), height = png_uint(buf + 20);
    if (!width || !height || width > 32767 || height > 32767 || (guint64)width * height > PIXEL_LIMIT)
        return FALSE;
    // EXIF may follow the image data. Skip payloads without copying them.
    gboolean data = FALSE;
    for (gsize p = 33; n - p >= 12;) {
        gsize len = png_uint(buf + p);
        if (len > n - p - 12) return FALSE;
        const guint8 *type = buf + p + 4;
        if (!memcmp(type, "IDAT", 4)) data = TRUE;
        if (!memcmp(type, "IEND", 4) && data && !len) {
            img->width = width;
            img->height = height;
            return TRUE;
        }
        if (!memcmp(type, "acTL", 4) || !memcmp(type, "iCCP", 4) || !memcmp(type, "eXIf", 4) ||
            !memcmp(type, "gAMA", 4) || !memcmp(type, "cHRM", 4) || !memcmp(type, "cICP", 4))
            return FALSE;
        p += 12 + len;
    }
    return FALSE;
}

gboolean image_decode(Image *img, GBytes *bytes, int w, int h, GCancellable *stop, GError **error) {
    if (g_cancellable_set_error_if_cancelled(stop, error)) return FALSE;
    gsize n;
    const guint8 *buf = g_bytes_get_data(bytes, &n);
    const char *format = simple_jpeg(buf, n, img) ? "jpeg" : simple_png(buf, n, img) ? "png" : NULL;
    if (format) {
        g_autofree char *path = helper_path("embodied-decoder", error);
        if (!path) return FALSE;
        g_autoptr(GSubprocess) child = g_subprocess_new(
            G_SUBPROCESS_FLAGS_STDIN_PIPE | G_SUBPROCESS_FLAGS_STDOUT_PIPE, error, path, format, NULL);
        if (!child) return FALSE;
        gulong cancel = g_cancellable_connect(stop, G_CALLBACK(interrupt), child, NULL);
        img->texture = render(child, bytes, w, h, !strcmp(format, "jpeg"), stop, error);
        g_cancellable_disconnect(stop, cancel);
        return img->texture != NULL;
    }
    g_autoptr(GlyLoader) loader = gly_loader_new_for_bytes(bytes);
    g_autoptr(GlyImage) image = gly_loader_load(loader, error);
    if (!image || g_cancellable_set_error_if_cancelled(stop, error)) return FALSE;
    img->width = gly_image_get_width(image);
    img->height = gly_image_get_height(image);
    if ((guint64)img->width * img->height > PIXEL_LIMIT) {
        invalid(error, "Image exceeds the decoded pixel limit");
        return FALSE;
    }
    g_autoptr(GlyFrameRequest) request = gly_frame_request_new();
    gly_frame_request_set_scale(request, w, h);
    g_autoptr(GlyFrame) frame = gly_image_get_specific_frame(image, request, error);
    if (!frame || g_cancellable_set_error_if_cancelled(stop, error)) return FALSE;
    img->texture = gly_gtk_frame_get_texture(frame);
    gint64 delay = gly_frame_get_delay(frame);
    if (delay > 0) {
        img->animation = g_steal_pointer(&image);
        img->delay = CLAMP(delay / 1000, 20, 60000);
    }
    return TRUE;
}

static GBytes *http_image(const char *url, GCancellable *stop, GError **error) {
    // Shared connections, no cookie jar, credentials or referrer.
    static SoupSession *client;
    if (g_once_init_enter_pointer(&client)) {
        SoupSession *session =
            soup_session_new_with_options("timeout", 12, "max-conns", 4, "max-conns-per-host", 2, NULL);
        g_once_init_leave_pointer(&client, session);
    }
    g_autoptr(SoupMessage) msg = soup_message_new("GET", url);
    if (!msg) return invalid(error, "Invalid image URL");
    soup_message_headers_replace(soup_message_get_request_headers(msg), "Accept", "image/*");
    g_autoptr(GInputStream) stream = soup_session_send(client, msg, stop, error);
    if (!stream) return NULL;
    if (!SOUP_STATUS_IS_SUCCESSFUL(soup_message_get_status(msg))) {
        g_set_error(error, G_IO_ERROR, G_IO_ERROR_FAILED, "Image request failed (HTTP %u)",
                    soup_message_get_status(msg));
        return NULL;
    }
    g_autoptr(GByteArray) buffer = g_byte_array_new();
    guint8 block[32768];
    while (TRUE) {
        gssize n = g_input_stream_read(stream, block, sizeof block, stop, error);
        if (n < 0) return NULL;
        if (!n) break;
        if (buffer->len + n > 32 * 1024 * 1024) return invalid(error, "Markdown image exceeds 32 MiB");
        g_byte_array_append(buffer, block, n);
    }
    return g_byte_array_free_to_bytes(g_steal_pointer(&buffer));
}
gboolean web_source(const char *source) {
    return !g_ascii_strncasecmp(source, "https://", 8) || !g_ascii_strncasecmp(source, "http://", 7);
}

// Resolve once on the parser thread. Even an absolute file: URI belongs
// to the document's host, never to the directory used for a download.
char *media_source(const char *source, const char *directory, gboolean remote) {
    if (!source || !*source) return NULL;
    if (!g_ascii_strncasecmp(source, "data:image/", 11)) return g_strdup(source);
    if (strlen(source) > 4096) return NULL;
    if (web_source(source)) {
        g_autoptr(GUri) url = g_uri_parse(source, G_URI_FLAGS_ENCODED, NULL);
        if (!url || !g_uri_get_host(url) || !*g_uri_get_host(url) || g_uri_get_userinfo(url))
            return NULL;
        return g_uri_to_string_partial(url, G_URI_HIDE_FRAGMENT);
    }
    if (!directory) return NULL;
    g_autofree char *raw = g_strndup(source, strcspn(source, "?#"));
    g_autofree char *path = NULL;
    if (g_uri_peek_scheme(raw))
        path = file_url(raw, FALSE);
    else
        path = g_uri_unescape_string(raw, NULL);
    if (!valid_path(path) || g_str_has_prefix(path, "//") || g_str_has_suffix(path, "/"))
        return NULL;
    if (*path == '/') return g_steal_pointer(&path);
    gboolean home = g_str_has_prefix(path, "~/");
    if (home && remote) return g_steal_pointer(&path);
    g_autofree char *joined = home ? g_build_filename(g_get_home_dir(), path + 2, NULL)
                                   : g_build_filename(directory, path, NULL);
    if (*joined != '/' || !valid_path(joined)) return NULL;
    return g_steal_pointer(&joined);
}

GdkTexture *picture_load(const char *source, const Session *session, int width, int height,
                         GCancellable *stop, GError **error) {
    g_autoptr(GBytes) bytes = NULL;
    if (web_source(source))
        bytes = http_image(source, stop, error);
    else if (!g_ascii_strncasecmp(source, "data:image/", 11)) {
        const char *comma = strchr(source, ',');
        if (!comma || comma - source <= 18 || g_ascii_strncasecmp(comma - 7, ";base64", 7))
            return invalid(error, "Expected a base64 image");
        const char *data = comma + 1;
        gsize len = strlen(data);
        if (!len || len % 4 || len > 4 * 1024 * 1024)
            return invalid(error, "Invalid embedded image length");
        gsize pad = (data[len - 1] == '=') + (data[len - 2] == '=');
        for (gsize i = 0; i < len - pad; i++)
            if (!g_ascii_isalnum(data[i]) && data[i] != '+' && data[i] != '/')
                return invalid(error, "Invalid base64 image");
        guint8 *decoded = g_base64_decode(data, &len);
        bytes = g_bytes_new_take(decoded, len);
    } else {
        bytes = read_file(source, session, 32 * 1024 * 1024, FALSE, NULL, stop, error);
    }
    if (!bytes) return NULL;
    Image img = {0};
    if (!image_decode(&img, bytes, width, height, stop, error)) return NULL;
    g_clear_object(&img.animation);
    return img.texture;
}
