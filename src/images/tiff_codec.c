/* First-page, 8-bit contiguous RGB TIFF decoding for Images and Files. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <tiffio.h>
#include <tiffvers.h>

typedef struct { uint32_t *pixels; int w, h, src_w, src_h; } raster;
enum { OK, FALLBACK, TOO_LARGE, INVALID, NOMEM };

/* 4.5 introduced TIFFClientOpenExt and per-open allocation limits. */
#if TIFFLIB_VERSION >= 20221213
int rediwm_has_native_tiff(void) { return 1; }
typedef struct { const uint8_t *data; size_t len, pos; } source;

static tmsize_t read_bytes(thandle_t arg, void *out, tmsize_t size) {
    source *s = arg;
    if (size < 0) return -1;
    size_t n = (size_t)size;
    if (n > s->len - s->pos) n = s->len - s->pos;
    memcpy(out, s->data + s->pos, n);
    s->pos += n;
    return (tmsize_t)n;
}

static tmsize_t no_write(thandle_t arg, void *data, tmsize_t size) {
    (void)arg; (void)data; (void)size;
    return -1;
}

static toff_t seek_bytes(thandle_t arg, toff_t distance, int whence) {
    source *s = arg;
    size_t base;
    if (whence == SEEK_SET) base = 0;
    else if (whence == SEEK_CUR) base = s->pos;
    else if (whence == SEEK_END) base = s->len;
    else return (toff_t)-1;
    // libtiff's seek argument is unsigned. Relative negative offsets are
    // encoded by wrapping; absolute offsets always stay nonnegative.
    if (whence != SEEK_SET && distance > INT64_MAX) {
        toff_t backwards = (toff_t)0 - distance;
        if (backwards > base) return (toff_t)-1;
        s->pos = base - (size_t)backwards;
    } else {
        if (distance > s->len - base) return (toff_t)-1;
        s->pos = base + (size_t)distance;
    }
    return s->pos;
}

static int no_close(thandle_t arg) { (void)arg; return 0; }
static toff_t file_size(thandle_t arg) { return ((source *)arg)->len; }

static int quiet(TIFF *tif, void *context, const char *module,
                 const char *fmt, va_list args) {
    (void)tif; (void)context; (void)module; (void)fmt; (void)args;
    return 1;
}

static TIFF *open_tiff(source *s, tmsize_t max_alloc) {
    TIFFOpenOptions *opts = TIFFOpenOptionsAlloc();
    if (!opts) return NULL;
    TIFFOpenOptionsSetMaxSingleMemAlloc(opts, max_alloc);
    TIFFOpenOptionsSetErrorHandlerExtR(opts, quiet, NULL);
    TIFFOpenOptionsSetWarningHandlerExtR(opts, quiet, NULL);
    TIFF *tif = TIFFClientOpenExt("RediWM TIFF", "rm", s, read_bytes, no_write,
                                  seek_bytes, no_close, file_size, NULL, NULL, opts);
    TIFFOpenOptionsFree(opts);
    return tif;
}

/* The first page of any TIFF libtiff can turn into RGBA, whole and in the
 * file's own direction. `icc` is malloc'd, or NULL. */
int rediwm_decode_tiff_any(const uint8_t *data, size_t len, int64_t budget, raster *out,
                           int *orientation, uint8_t **icc, size_t *icc_len) {
    memset(out, 0, sizeof *out);
    *icc = NULL;
    *icc_len = 0;
    source s = { .data = data, .len = len };
    TIFF *tif = open_tiff(&s, 512 << 20);
    if (!tif) return INVALID;
    int result = INVALID;
    uint32_t w = 0, h = 0, profile_len = 0;
    uint16_t turned = ORIENTATION_TOPLEFT;
    void *profile = NULL;
    uint32_t *pixels = NULL;
    char message[1024];
    if (!TIFFGetField(tif, TIFFTAG_IMAGEWIDTH, &w) || !TIFFGetField(tif, TIFFTAG_IMAGELENGTH, &h) || !w || !h) goto done;
    if (w > 32768 || h > 32768 || (int64_t)w * h > budget) { result = TOO_LARGE; goto done; }
    if (!TIFFRGBAImageOK(tif, message)) { result = FALLBACK; goto done; }
    TIFFGetFieldDefaulted(tif, TIFFTAG_ORIENTATION, &turned);
    if (turned < 1 || turned > 8) turned = ORIENTATION_TOPLEFT;
    pixels = malloc((size_t)w * h * sizeof *pixels);
    if (!pixels) { result = NOMEM; goto done; }
    /* Asking for the file's own orientation makes libtiff flip nothing; it
     * cannot turn an image by a quarter anyway. */
    if (!TIFFReadRGBAImageOriented(tif, w, h, pixels, turned, 1)) goto done;
    for (size_t i = 0, n = (size_t)w * h; i < n; i++) {
        /* Premultiplied already, but a file can claim that of colors it did not. */
        uint32_t p = pixels[i], a = TIFFGetA(p), r = TIFFGetR(p), g = TIFFGetG(p), b = TIFFGetB(p);
        pixels[i] = a << 24 | (r > a ? a : r) << 16 | (g > a ? a : g) << 8 | (b > a ? a : b);
    }
    if (TIFFGetField(tif, TIFFTAG_ICCPROFILE, &profile_len, &profile) && profile && profile_len && profile_len <= (4u << 20)) {
        *icc = malloc(profile_len);
        if (*icc) {
            memcpy(*icc, profile, profile_len);
            *icc_len = profile_len;
        }
    }
    *orientation = turned;
    *out = (raster){ .pixels = pixels, .w = (int)w, .h = (int)h, .src_w = (int)w, .src_h = (int)h };
    pixels = NULL;
    result = OK;
done:
    free(pixels);
    TIFFClose(tif);
    return result;
}

int rediwm_decode_tiff(const uint8_t *data, size_t len, int box_w, int box_h,
                       int64_t budget, raster *out) {
    memset(out, 0, sizeof *out);
    source s = { .data = data, .len = len };
    TIFF *tif = open_tiff(&s, 64 << 20);
    if (!tif) return INVALID;

    int result = FALLBACK;
    uint8_t *row = NULL;
    uint32_t *pixels = NULL;
    uint32_t sw = 0, sh = 0, strip_rows = 0;
    uint16_t bits, count, layout, photo, orientation, sample_format, compression;
    if (!TIFFGetField(tif, TIFFTAG_IMAGEWIDTH, &sw) ||
        !TIFFGetField(tif, TIFFTAG_IMAGELENGTH, &sh) || !sw || !sh) {
        result = INVALID;
        goto done;
    }
    if (sw > 32768 || sh > 32768 || (int64_t)sw * sh > budget) {
        result = TOO_LARGE;
        goto done;
    }
    TIFFGetFieldDefaulted(tif, TIFFTAG_BITSPERSAMPLE, &bits);
    TIFFGetFieldDefaulted(tif, TIFFTAG_SAMPLESPERPIXEL, &count);
    TIFFGetFieldDefaulted(tif, TIFFTAG_PLANARCONFIG, &layout);
    TIFFGetFieldDefaulted(tif, TIFFTAG_SAMPLEFORMAT, &sample_format);
    TIFFGetFieldDefaulted(tif, TIFFTAG_COMPRESSION, &compression);
    TIFFGetFieldDefaulted(tif, TIFFTAG_ORIENTATION, &orientation);
    TIFFGetFieldDefaulted(tif, TIFFTAG_ROWSPERSTRIP, &strip_rows);
    uint32_t profile_len;
    void *profile;
    if (!TIFFGetField(tif, TIFFTAG_PHOTOMETRIC, &photo) ||
        photo != PHOTOMETRIC_RGB || bits != 8 || sample_format != SAMPLEFORMAT_UINT ||
        (count != 3 && count != 4) || layout != PLANARCONFIG_CONTIG ||
        TIFFIsTiled(tif) || orientation < 1 || orientation > 8 ||
        TIFFGetField(tif, TIFFTAG_ICCPROFILE, &profile_len, &profile))
        goto done;
    if (compression != COMPRESSION_NONE && compression != COMPRESSION_PACKBITS &&
        compression != COMPRESSION_LZW && compression != COMPRESSION_ADOBE_DEFLATE &&
        compression != COMPRESSION_DEFLATE)
        goto done;
    if (!TIFFIsCODECConfigured(compression)) goto done;

    uint16_t extras = 0, *kinds = NULL;
    TIFFGetFieldDefaulted(tif, TIFFTAG_EXTRASAMPLES, &extras, &kinds);
    if ((count == 3 && extras != 0) ||
        (count == 4 && (extras != 1 || !kinds ||
                        (kinds[0] != EXTRASAMPLE_ASSOCALPHA && kinds[0] != EXTRASAMPLE_UNASSALPHA))))
        goto done;
    const int straight = count == 4 && kinds[0] == EXTRASAMPLE_UNASSALPHA;
    size_t row_size = (size_t)sw * count;
    if (!strip_rows || TIFFScanlineSize64(tif) != row_size) goto done;
    // Bound the decoded size of a single strip independently from the image.
    if (row_size * (strip_rows < sh ? strip_rows : sh) > (64u << 20)) goto done;

    const int transpose = orientation >= 5;
    if (transpose) { int tmp = box_w; box_w = box_h; box_h = tmp; }
    uint32_t w = sw, h = sh;
    if (box_w > 0 && box_h > 0 && (w > (uint32_t)box_w || h > (uint32_t)box_h)) {
        if ((uint64_t)box_w * sh <= (uint64_t)box_h * sw) {
            w = (uint32_t)box_w;
            h = (uint32_t)(((uint64_t)sh * w + sw / 2) / sw);
            if (!h) h = 1;
        } else {
            h = (uint32_t)box_h;
            w = (uint32_t)(((uint64_t)sw * h + sh / 2) / sh);
            if (!w) w = 1;
        }
    }
    row = malloc(row_size);
    pixels = malloc((size_t)w * h * sizeof *pixels);
    if (!row || !pixels) { result = NOMEM; goto done; }

    const uint32_t dw = transpose ? h : w;
    uint32_t output_y = 0;
    for (uint32_t y = 0; y < sh; ++y) {
        if (TIFFReadScanline(tif, row, y, 0) < 0) { result = INVALID; goto done; }
        // Read in order even if a row isn't sampled: compressed strips may
        // require earlier scanlines to be decoded before a later scanline.
        if (output_y == h || y != (uint32_t)(((uint64_t)(2 * output_y + 1) * sh) / (2 * h))) continue;
        for (uint32_t x = 0; x < w; ++x) {
            size_t sample = (size_t)(((uint64_t)(2 * x + 1) * sw) / (2 * w)) * count;
            const uint32_t a = count == 4 ? row[sample + 3] : 255;
            uint32_t r = row[sample], g = row[sample + 1], b = row[sample + 2];
            if (straight) {
                r = (r * a + 127) / 255;
                g = (g * a + 127) / 255;
                b = (b * a + 127) / 255;
            } else if (count == 4) {
                if (r > a) r = a;
                if (g > a) g = a;
                if (b > a) b = a;
            }
            uint32_t dx = x, dy = output_y;
            switch (orientation) {
                case 2: dx = w - 1 - x; break;
                case 3: dx = w - 1 - x; dy = h - 1 - output_y; break;
                case 4: dy = h - 1 - output_y; break;
                case 5: dx = output_y; dy = x; break;
                case 6: dx = h - 1 - output_y; dy = x; break;
                case 7: dx = h - 1 - output_y; dy = w - 1 - x; break;
                case 8: dx = output_y; dy = w - 1 - x; break;
                default: break;
            }
            pixels[(size_t)dy * dw + dx] = a << 24 | r << 16 | g << 8 | b;
        }
        ++output_y;
    }
    *out = (raster){ .pixels = pixels, .w = (int)dw, .h = (int)(transpose ? w : h),
                     .src_w = (int)(transpose ? sh : sw), .src_h = (int)(transpose ? sw : sh) };
    pixels = NULL;
    result = OK;

done:
    free(pixels);
    free(row);
    TIFFClose(tif);
    return result;
}
#else
int rediwm_has_native_tiff(void) { return 0; }

int rediwm_decode_tiff_any(const uint8_t *data, size_t len, int64_t budget, raster *out,
                           int *orientation, uint8_t **icc, size_t *icc_len) {
    (void)data; (void)len; (void)budget; (void)orientation;
    memset(out, 0, sizeof *out);
    *icc = NULL;
    *icc_len = 0;
    return FALLBACK;
}

int rediwm_decode_tiff(const uint8_t *data, size_t len, int box_w, int box_h,
                       int64_t budget, raster *out) {
    (void)data; (void)len; (void)box_w; (void)box_h; (void)budget;
    memset(out, 0, sizeof *out);
    return FALLBACK;
}
#endif
