/* Base64 assembly and PNG/RGB decode for kitty graphics.
 * The returned image is not on the terminal's list; the caller adopts it.
 */
#include "graphics_internal.h"
#include "wallpaper_codec.h"

#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* graphics_inflate.zig returns a malloc-owned buffer on success. */
extern int ft_graphics_inflate(const uint8_t *src, size_t len, size_t room,
                               uint8_t **data, size_t *size);

static int b64_value(int ch) {
    if (ch >= 'A' && ch <= 'Z') return ch - 'A';
    if (ch >= 'a' && ch <= 'z') return ch - 'a' + 26;
    if (ch >= '0' && ch <= '9') return ch - '0' + 52;
    if (ch == '+') return 62;
    if (ch == '/') return 63;
    return -1;
}

static int emit_quantum(struct ft_graphics *g) {
    int v[4], pad = 0;
    for (int i = 0; i < 4; i++) {
        if (g->apc.quad[i] == '=') {
            if (i < 2) return ERR_INVAL;
            v[i] = 0;
            pad++;
        } else {
            if (pad) return ERR_INVAL;
            v[i] = b64_value((unsigned char)g->apc.quad[i]);
            if (v[i] < 0) return ERR_INVAL;
        }
    }
    uint8_t bytes[3];
    bytes[0] = (uint8_t)((v[0] << 2) | (v[1] >> 4));
    bytes[1] = (uint8_t)(((v[1] & 0x0f) << 4) | (v[2] >> 2));
    bytes[2] = (uint8_t)(((v[2] & 0x03) << 6) | v[3]);
    int n = 3 - pad;
    if (n < 1) return ERR_INVAL;
    if (gfx_reserve(g, &g->apc.data, g->apc.data.len + (size_t)n)) return ERR_NOMEM;
    memcpy(g->apc.data.data + g->apc.data.len, bytes, (size_t)n);
    g->apc.data.len += (size_t)n;
    return ERR_OK;
}

int gfx_b64_append(struct ft_graphics *g, const char *s, size_t n, bool final) {
    for (size_t i = 0; i < n; i++) {
        unsigned char ch = (unsigned char)s[i];
        if (ch == ' ' || ch == '\n' || ch == '\r' || ch == '\t') continue;
        if (ch == '=') {
            if (g->apc.quad_len < 2) return ERR_INVAL;
            g->apc.quad[g->apc.quad_len++] = '=';
            g->apc.padded = true;
        } else {
            if (g->apc.padded || b64_value(ch) < 0) return ERR_INVAL;
            g->apc.quad[g->apc.quad_len++] = (char)ch;
        }
        if (g->apc.quad_len == 4) {
            int err = emit_quantum(g);
            g->apc.quad_len = 0;
            if (err) return err;
        }
    }
    if (!final) return ERR_OK;
    if (g->apc.quad_len == 0) return ERR_OK;
    if (g->apc.quad_len == 1) return ERR_INVAL;
    while (g->apc.quad_len < 4) g->apc.quad[g->apc.quad_len++] = '=';
    int err = emit_quantum(g);
    g->apc.quad_len = 0;
    return err;
}

static int check_wh(uint32_t w, uint32_t h, size_t *bytes) {
    if (!w || !h || w > MAX_EDGE || h > MAX_EDGE) return ERR_INVAL;
    if (h > SIZE_MAX / 4 / w) return ERR_INVAL;
    *bytes = (size_t)w * (size_t)h * 4;
    return ERR_OK;
}

static uint32_t premul(uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    if (a == 255) return 0xFF000000u | ((uint32_t)r << 16) | ((uint32_t)g << 8) | b;
    if (a == 0) return 0;
    uint32_t R = ((uint32_t)r * a + 127) / 255;
    uint32_t G = ((uint32_t)g * a + 127) / 255;
    uint32_t B = ((uint32_t)b * a + 127) / 255;
    return ((uint32_t)a << 24) | (R << 16) | (G << 8) | B;
}

static int decode_raw(struct ft_graphics *g, const uint8_t *src, size_t n, int format, int64_t sw, int64_t sh, struct image **out) {
    if (format != 24 && format != 32) return ERR_NOTSUP;
    if (sw < 1 || sh < 1 || sw > INT_MAX || sh > INT_MAX) return ERR_INVAL;
    size_t bytes = 0;
    int err = check_wh((uint32_t)sw, (uint32_t)sh, &bytes);
    if (err) return err;
    size_t bpp = format == 24 ? 3 : 4;
    if (sh > (int64_t)(SIZE_MAX / bpp) || (size_t)sw > SIZE_MAX / bpp / (size_t)sh) return ERR_INVAL;
    if (n != (size_t)sw * (size_t)sh * bpp) return ERR_INVAL;
    gfx_make_room(g, bytes);
    if (!gfx_fits(g, bytes)) return ERR_NOMEM;
    uint32_t *pixels = malloc(bytes);
    if (!pixels) return ERR_NOMEM;
    g->used += bytes;
    for (size_t i = 0, px = 0; px < bytes / 4; px++) {
        uint8_t r = src[i++], gc = src[i++], b = src[i++];
        uint8_t a = format == 32 ? src[i++] : 255;
        pixels[px] = premul(r, gc, b, a);
    }
    struct image *img = calloc(1, sizeof *img);
    if (!img) {
        gfx_release_bytes(g, bytes);
        free(pixels);
        return ERR_NOMEM;
    }
    img->pixels = pixels;
    img->bytes = bytes;
    img->w = (int)sw;
    img->h = (int)sh;
    img->seq = ++g->seq;
    *out = img;
    return ERR_OK;
}

static int png_signature(const uint8_t *d) {
    static const uint8_t sig[8] = {137, 80, 78, 71, 13, 10, 26, 10};
    return memcmp(d, sig, 8) != 0;
}

static int decode_png(struct ft_graphics *g, const uint8_t *src, size_t n, struct image **out) {
    if (n < 24 || png_signature(src) || memcmp(src + 12, "IHDR", 4)) return ERR_INVAL;
    uint32_t w = ((uint32_t)src[16] << 24) | ((uint32_t)src[17] << 16) | ((uint32_t)src[18] << 8) | src[19];
    uint32_t h = ((uint32_t)src[20] << 24) | ((uint32_t)src[21] << 16) | ((uint32_t)src[22] << 8) | src[23];
    size_t bytes = 0;
    int err = check_wh(w, h, &bytes);
    if (err) return err;
    gfx_make_room(g, bytes);
    if (!gfx_fits(g, bytes)) return ERR_NOMEM;
    uint32_t *pixels = malloc(bytes);
    if (!pixels) return ERR_NOMEM;
    g->used += bytes;
    int has_alpha;
    int rc = wc_decode(src, n, pixels, (int)w, (int)h, &has_alpha);
    if (rc != WC_OK) {
        gfx_release_bytes(g, bytes);
        free(pixels);
        return rc == WC_NOMEM ? ERR_NOMEM : ERR_INVAL;
    }
    struct image *img = calloc(1, sizeof *img);
    if (!img) {
        gfx_release_bytes(g, bytes);
        free(pixels);
        return ERR_NOMEM;
    }
    img->pixels = pixels;
    img->bytes = bytes;
    img->w = (int)w;
    img->h = (int)h;
    img->seq = ++g->seq;
    *out = img;
    return ERR_OK;
}

int gfx_decode(struct ft_graphics *g, const struct cmd *c, const uint8_t *src, size_t n, struct image **out) {
    *out = NULL;
    int format = c->format < 0 ? 32 : c->format;
    if (c->has_o && c->compression != 'z') return ERR_NOTSUP;
    if (c->has_t && c->medium != 'd') return ERR_NOTSUP;
    uint8_t *inflated = NULL;
    const uint8_t *data = src;
    size_t len = n;
    if (c->compression == 'z') {
        if (!n || n > UINT_MAX) return ERR_INVAL;
        if (!gfx_fits(g, 1)) return ERR_NOMEM;
        int status = ft_graphics_inflate(src, n, g->budget - g->used, &inflated, &len);
        if (status) return status == ENOMEM ? ERR_NOMEM : ERR_INVAL;
        g->used += len;
        data = inflated;
    }
    int err;
    if (format == 100) err = decode_png(g, data, len, out);
    else if (format == 24 || format == 32) err = decode_raw(g, data, len, format, c->width, c->height, out);
    else err = ERR_NOTSUP;
    if (inflated) {
        gfx_release_bytes(g, len);
        free(inflated);
    }
    return err;
}
