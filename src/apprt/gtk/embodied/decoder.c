// Separate PDF and image decoder. Only the requested pixels cross the pipe.
// Reuse the Poppler document for all page changes in this preview.
#include <poppler.h>
#include <turbojpeg.h>
#include <stdio.h>
#include <sys/resource.h>
#include <sys/prctl.h>
#include <math.h>

static gboolean write_pixels(guint32 width, guint32 height, guint32 pages, guint8 *pixels,
                             int channels) {
    guint32 header[] = {width, height, pages};
    return fwrite(header, sizeof header, 1, stdout) == 1 &&
           fwrite(pixels, width * height * channels, 1, stdout) == 1 && fflush(stdout) == 0;
}
static int pdf(GBytes *bytes) {
    g_autoptr(GError) error = NULL;
    PopplerDocument *doc = bytes ? poppler_document_new_from_bytes(bytes, NULL, &error)
                                 : poppler_document_new_from_fd(3, NULL, &error);
    if (!doc) {
        g_printerr("Cannot open PDF: %s\n", error->message);
        return 1;
    }
    int pages = poppler_document_get_n_pages(doc);
    guint32 req[3];
    while (fread(req, sizeof req, 1, stdin) == 1) {
        if (!req[0] || req[0] > (guint)pages || !req[1] || req[1] > 4096 ||
            !req[2] || req[2] > 4096)
            return 1;
        PopplerPage *page = poppler_document_get_page(doc, req[0] - 1);
        if (!page) return 1;
        double w, h;
        poppler_page_get_size(page, &w, &h);
        if (!isfinite(w) || !isfinite(h) || w < 1 || h < 1) return 1;
        double factor = MIN(req[1] / w, req[2] / h);
        int width = MIN(req[1], ceil(w * factor)), height = MIN(req[2], ceil(h * factor));
        cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, width, height);
        cairo_t *cr = cairo_create(surface);
        cairo_set_source_rgb(cr, 1, 1, 1);
        cairo_paint(cr);
        cairo_scale(cr, factor, factor);
        poppler_page_render(page, cr);
        g_object_unref(page);
        cairo_surface_flush(surface);
        if (cairo_status(cr) != CAIRO_STATUS_SUCCESS ||
            !write_pixels(width, height, pages, cairo_image_surface_get_data(surface), 4))
            return 1;
        cairo_destroy(cr);
        cairo_surface_destroy(surface);
    }
    g_object_unref(doc);
    return 0;
}
static int jpeg(GBytes *bytes) {
    guint32 req[2];
    if (fread(req, sizeof req, 1, stdin) != 1 || !req[0] || !req[1]) return 1;
    gsize size;
    const guint8 *input = g_bytes_get_data(bytes, &size);
    tjhandle decoder = tjInitDecompress();
    int w, h, sub, color, count;
    if (!decoder || tjDecompressHeader3(decoder, input, size, &w, &h, &sub, &color) < 0 || w <= 0 ||
        h <= 0)
        return 1;
    tjscalingfactor *scales = tjGetScalingFactors(&count);
    double target = MIN(1.0, MIN((double)req[0] / w, (double)req[1] / h));
    int width = 0, height = 0;
    for (int i = 0; i < count; i++) {
        double factor = (double)scales[i].num / scales[i].denom;
        int sw = TJSCALED(w, scales[i]), sh = TJSCALED(h, scales[i]);
        if (factor > 1 || (guint64)sw * sh > 16 * 1024 * 1024) continue;
        // TurboJPEG returns sizes in descending order. Keep the largest
        // safe one if a full-resolution request exceeds our pixel budget.
        if (!width || factor >= target) {
            width = sw;
            height = sh;
        }
    }
    if (!width) return 1;
    g_autofree guint8 *pixels = g_malloc_n(width * height, 3);
    if (tjDecompress2(decoder, input, size, pixels, width, 0, height, TJPF_RGB, 0) < 0) return 1;
    tjDestroy(decoder);
    return write_pixels(width, height, 1, pixels, 3) ? 0 : 1;
}

typedef struct {
    const guint8 *data;
    gsize remaining;
} PngInput;

static cairo_status_t read_png(void *closure, unsigned char *out, unsigned length) {
    PngInput *input = closure;
    if (length > input->remaining) return CAIRO_STATUS_READ_ERROR;
    memcpy(out, input->data, length);
    input->data += length;
    input->remaining -= length;
    return CAIRO_STATUS_SUCCESS;
}

static int png(GBytes *bytes) {
    guint32 req[2];
    if (fread(req, sizeof req, 1, stdin) != 1 || !req[0] || !req[1]) return 1;
    PngInput input;
    input.data = g_bytes_get_data(bytes, &input.remaining);
    cairo_surface_t *source = cairo_image_surface_create_from_png_stream(read_png, &input);
    int w = cairo_image_surface_get_width(source), h = cairo_image_surface_get_height(source);
    if (cairo_surface_status(source) || w <= 0 || h <= 0 || (guint64)w * h > 16 * 1024 * 1024) return 1;
    double factor = MIN(1., MIN((double)req[0] / w, (double)req[1] / h));
    int width = MAX(1, (int)round(w * factor)), height = MAX(1, (int)round(h * factor));
    // Convert both RGB24 and transparent PNGs to native premultiplied ARGB.
    cairo_surface_t *result = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, width, height);
    cairo_t *cr = cairo_create(result);
    cairo_scale(cr, (double)width / w, (double)height / h);
    cairo_set_source_surface(cr, source, 0, 0);
    cairo_pattern_set_extend(cairo_get_source(cr), CAIRO_EXTEND_PAD);
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_paint(cr);
    cairo_surface_flush(result);
    gboolean ok =
        !cairo_status(cr) && write_pixels(width, height, 1, cairo_image_surface_get_data(result), 4);
    cairo_destroy(cr);
    cairo_surface_destroy(result);
    cairo_surface_destroy(source);
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    const struct rlimit memory = {1024ul * 1024 * 1024, 1024ul * 1024 * 1024};
    if (setrlimit(RLIMIT_AS, &memory) || prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) return 1;
    if (!strcmp(argv[1], "pdf-fd")) return pdf(NULL);
    guint32 size;
    if (fread(&size, 4, 1, stdin) != 1 || !size || size > 100 * 1024 * 1024) return 1;
    g_autoptr(GBytes) bytes = g_bytes_new_take(g_malloc(size), size);
    if (fread((void *)g_bytes_get_data(bytes, NULL), size, 1, stdin) != 1) return 1;
    if (!strcmp(argv[1], "pdf")) return pdf(bytes);
    if (!strcmp(argv[1], "jpeg")) return jpeg(bytes);
    if (!strcmp(argv[1], "png")) return png(bytes);
    return 1;
}
