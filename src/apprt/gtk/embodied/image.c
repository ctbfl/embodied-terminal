#define _GNU_SOURCE
#include "preview.h"
#include <libsoup/soup.h>
#include <fcntl.h>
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
void pdf_close(Pdf *pdf, GCancellable *stop) {
    if (pdf->cancel_id) g_cancellable_disconnect(stop, pdf->cancel_id);
    pdf->cancel_id = 0;
    pdf->pages = 0;
    if (pdf->child) {
        g_output_stream_close(g_subprocess_get_stdin_pipe(pdf->child), NULL, NULL);
        g_clear_object(&pdf->child);
    }
}

static gboolean start_decoder(Pdf *pdf, const char *format, const char *path, GCancellable *stop,
                              GError **error) {
    g_autofree char *exe = g_file_read_link("/proc/self/exe", error);
    if (!exe) return FALSE;
    g_autofree char *bin = g_path_get_dirname(exe);
    g_autofree char *helper = g_build_filename(bin, "..", "libexec", "embodied-decoder", NULL);
    g_autoptr(GSubprocessLauncher) launcher = g_subprocess_launcher_new(
        G_SUBPROCESS_FLAGS_STDIN_PIPE | G_SUBPROCESS_FLAGS_STDOUT_PIPE);
    if (path) {
        int fd = open_regular(path, NULL, error);
        if (fd < 0) return FALSE;
        // Let Poppler seek on this exact file without copying it through the terminal.
        g_subprocess_launcher_take_fd(launcher, fd, 3);
    }
    pdf->child = g_subprocess_launcher_spawn(launcher, error, helper, format, NULL);
    if (!pdf->child) return FALSE;
    pdf->cancel_id = g_cancellable_connect(stop, G_CALLBACK(interrupt), pdf->child, NULL);
    return TRUE;
}

static GdkTexture *render(Pdf *pdf, GBytes *bytes, guint32 first, guint32 second, const char *format,
                          GCancellable *stop, GError **error) {
    if (!pdf->child) {
        if (!start_decoder(pdf, format, NULL, stop, error)) return NULL;
        GOutputStream *input = g_subprocess_get_stdin_pipe(pdf->child);
        guint32 length = g_bytes_get_size(bytes);
        if (!g_output_stream_write_all(input, &length, 4, NULL, stop, error) ||
            !g_output_stream_write_all(input, g_bytes_get_data(bytes, NULL), length, NULL, stop, error))
            return NULL;
    }
    // Images request a size. PDF requests carry page, target width and
    // height limit so the decoder can fit unfamiliar paper in one pass.
    guint32 req[] = {first, second, PDF_MAX_EDGE}, header[3];
    gsize length = !strcmp(format, "pdf") ? sizeof req : 2 * sizeof *req;
    GInputStream *output = g_subprocess_get_stdout_pipe(pdf->child);
    gsize n;
    if (!g_output_stream_write_all(g_subprocess_get_stdin_pipe(pdf->child), req, length, NULL, stop,
                                   error) ||
        !g_input_stream_read_all(output, header, sizeof header, &n, stop, error))
        return NULL;
    // Bound the PDF layout index to 8 MB even for a corrupt page count.
    if (n != sizeof header || !header[0] || !header[1] || !header[2] || header[2] > 1000000 ||
        (guint64)header[0] * header[1] > PIXEL_LIMIT)
        return invalid(error, "Document or image could not be decoded within the preview limits");
    gboolean jpeg = !strcmp(format, "jpeg");
    guint stride = header[0] * (jpeg ? 3 : 4);
    gsize size = stride * header[1];
    g_autofree guint8 *pixels = g_malloc(size);
    if (!g_input_stream_read_all(output, pixels, size, &n, stop, error)) return NULL;
    if (n != size) return invalid(error, "Incomplete image data");
    if (!pdf->pages) pdf->pages = header[2];
    g_autoptr(GBytes) data = g_bytes_new_take(g_steal_pointer(&pixels), size);
    return gdk_memory_texture_new(header[0], header[1], jpeg ? GDK_MEMORY_R8G8B8 : GDK_MEMORY_DEFAULT,
                                  data, stride);
}
GdkTexture *pdf_open(Pdf *pdf, const char *path, GBytes *bytes, guint width, GCancellable *stop,
                     GError **error) {
    if (!bytes && !start_decoder(pdf, "pdf-fd", path, stop, error)) return NULL;
    return render(pdf, bytes, 1, width, "pdf", stop, error);
}
GdkTexture *pdf_render(Pdf *pdf, guint page, guint width, GCancellable *stop, GError **error) {
    return render(pdf, NULL, page, width, "pdf", stop, error);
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
        Pdf job = {0};
        img->texture = render(&job, bytes, w, h, format, stop, error);
        pdf_close(&job, stop);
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
GdkTexture *picture_load(const char *source, const char *directory, const Session *session, int width,
                         int height, GCancellable *stop, GError **error) {
    g_autoptr(GBytes) bytes = NULL;
    if (!g_ascii_strncasecmp(source, "https://", 8) || !g_ascii_strncasecmp(source, "http://", 7))
        bytes = http_image(source, stop, error);
    else {
        if (!directory || g_uri_peek_scheme(source) || g_str_has_prefix(source, "//"))
            return invalid(error, "Unsupported image location");
        g_autofree char *plain = g_uri_unescape_segment(source, source + strcspn(source, "?#"), NULL);
        if (!valid_path(plain)) return invalid(error, "Invalid image path");
        g_autofree char *path =
            g_path_is_absolute(plain) ? g_strdup(plain) : g_build_filename(directory, plain, NULL);
        bytes = read_file(path, session, 32 * 1024 * 1024, FALSE, NULL, stop, error);
    }
    if (!bytes) return NULL;
    Image img = {0};
    if (!image_decode(&img, bytes, width, height, stop, error)) return NULL;
    g_clear_object(&img.animation);
    return img.texture;
}
