/* Converts decoded pixels from an embedded RGB profile to sRGB. Only the
 * isolated image worker runs this: a profile is foreign data. */
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <lcms2.h>

/* Whether the transform moves no color by more than one step: most photos
 * carry an sRGB profile, and then the pixels are better left alone. */
static int is_identity(cmsHTRANSFORM transform) {
    static const uint8_t levels[] = {0, 32, 64, 128, 192, 255};
    enum { N = sizeof levels };
    uint8_t in[N * N * N][4], out[N * N * N][4];
    size_t n = 0;
    for (size_t r = 0; r < N; r++)
        for (size_t g = 0; g < N; g++)
            for (size_t b = 0; b < N; b++, n++) {
                in[n][0] = levels[b];
                in[n][1] = levels[g];
                in[n][2] = levels[r];
                in[n][3] = 255;
            }
    memcpy(out, in, sizeof out);
    cmsDoTransform(transform, in, out, (cmsUInt32Number)n);
    for (size_t i = 0; i < n; i++)
        for (int c = 0; c < 3; c++)
            if (abs(in[i][c] - out[i][c]) > 1) return 0;
    return 1;
}

/* `pixels` is premultiplied ARGB32, changed in place. A profile that cannot
 * be used (gray, CMYK, damaged) leaves the pixels as they are. */
void rediwm_image_icc_to_srgb(uint32_t *pixels, size_t w, size_t h, const uint8_t *icc, size_t icc_len) {
    if (w == 0 || w > INT32_MAX / 4 || icc_len > INT32_MAX) return;
    cmsHPROFILE source = cmsOpenProfileFromMem(icc, (cmsUInt32Number)icc_len);
    if (!source) return;
    cmsHPROFILE srgb = NULL;
    cmsHTRANSFORM transform = NULL;
    if (cmsGetColorSpace(source) == cmsSigRgbData && (srgb = cmsCreate_sRGBProfile()))
        transform = cmsCreateTransform(source, TYPE_BGRA_8, srgb, TYPE_BGRA_8, cmsGetHeaderRenderingIntent(source), cmsFLAGS_COPY_ALPHA);
    cmsCloseProfile(source);
    if (srgb) cmsCloseProfile(srgb);
    if (!transform) return;
    if (!is_identity(transform)) {
        for (size_t y = 0; y < h; y++) {
            uint32_t *row = pixels + y * w;
            int translucent = 0;
            for (size_t x = 0; x < w; x++) {
                uint32_t p = row[x], a = p >> 24;
                if (a == 255) continue;
                translucent = 1;
                if (a == 0) continue;
                uint32_t r = (((p >> 16) & 0xff) * 255 + a / 2) / a, g = (((p >> 8) & 0xff) * 255 + a / 2) / a, b = ((p & 0xff) * 255 + a / 2) / a;
                row[x] = a << 24 | (r > 255 ? 255 : r) << 16 | (g > 255 ? 255 : g) << 8 | (b > 255 ? 255 : b);
            }
            cmsDoTransform(transform, row, row, (cmsUInt32Number)w);
            if (!translucent) continue;
            for (size_t x = 0; x < w; x++) {
                uint32_t p = row[x], a = p >> 24;
                if (a == 255) continue;
                row[x] = a << 24 | (((p >> 16) & 0xff) * a + 127) / 255 << 16 | (((p >> 8) & 0xff) * a + 127) / 255 << 8 | ((p & 0xff) * a + 127) / 255;
            }
        }
    }
    cmsDeleteTransform(transform);
}
