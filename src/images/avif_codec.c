/* Optional still AVIF codec for the isolated image worker. Unsupported input
 * falls back in the host; this codec never opens any files or sockets. */
#include <avif/avif.h>
#include <stdint.h>
#include <stdlib.h>

struct rediwm_avif_raster {
    uint32_t *pixels;
    int w, h, src_w, src_h;
};

/* 0: decoded, 1: unsupported, 2: allocation failed, 3: invalid, 4: over budget. */
int rediwm_avif_decode(const uint8_t *bytes, size_t len, int box_w, int box_h,
                       int64_t max_pixels, struct rediwm_avif_raster *out) {
#if AVIF_VERSION >= 1020000
    /* Limit compressed bytes, decoded planes and codec threads independently. */
    const uint32_t native_max_pixels = 8 * 1024 * 1024;
    const avifROData data = { bytes, len };
    if (len > 16 * 1024 * 1024 || max_pixels < 1) return 4;
    if (!avifPeekCompatibleFileType(&data)) return 1;
    avifDecoder *decoder = avifDecoderCreate();
    if (!decoder) return 2;
    decoder->maxThreads = 1;
    decoder->imageSizeLimit = max_pixels < native_max_pixels ? (uint32_t)max_pixels : native_max_pixels;
    decoder->imageDimensionLimit = 16384;
    decoder->imageCountLimit = 1;
    int result = 1;

    avifResult status = avifDecoderSetIOMemory(decoder, bytes, len);
    if (status == AVIF_RESULT_OK) status = avifDecoderParse(decoder);
    if (status != AVIF_RESULT_OK) {
        result = status == AVIF_RESULT_OUT_OF_MEMORY ? 2 : 3;
        goto finish;
    }
    if (decoder->imageCount != 1 || decoder->imageSequenceTrackPresent) goto finish;

    avifImage *image = decoder->image;
    const uint32_t src_w = image->width, src_h = image->height;
    if (!src_w || !src_h) { result = 3; goto finish; }
    if (src_w > decoder->imageDimensionLimit || src_h > decoder->imageDimensionLimit ||
        (uint64_t)src_w * src_h > decoder->imageSizeLimit) { result = 4; goto finish; }
    if (image->depth != 8 || image->icc.size || image->exif.size || image->gainMap ||
        image->transformFlags != AVIF_TRANSFORM_NONE) goto finish;

    status = avifDecoderNextImage(decoder);
    if (status != AVIF_RESULT_OK) {
        result = status == AVIF_RESULT_NO_CODEC_AVAILABLE ? 1 :
                 (status == AVIF_RESULT_OUT_OF_MEMORY ? 2 : 3);
        goto finish;
    }
    if (image->width != src_w || image->height != src_h || image->depth != 8) {
        result = 3;
        goto finish;
    }
    if ((image->colorPrimaries != AVIF_COLOR_PRIMARIES_BT709 &&
         image->colorPrimaries != AVIF_COLOR_PRIMARIES_UNSPECIFIED) ||
        (image->transferCharacteristics != AVIF_TRANSFER_CHARACTERISTICS_BT709 &&
         image->transferCharacteristics != AVIF_TRANSFER_CHARACTERISTICS_SRGB &&
         image->transferCharacteristics != AVIF_TRANSFER_CHARACTERISTICS_UNSPECIFIED))
        goto finish;

    uint32_t w = src_w, h = src_h;
    if (box_w > 0 && box_h > 0 && ((uint32_t)box_w < w || (uint32_t)box_h < h)) {
        if ((uint64_t)box_w * src_h <= (uint64_t)box_h * src_w) {
            w = (uint32_t)box_w;
            h = (uint32_t)(((uint64_t)src_h * w + src_w / 2) / src_w);
        } else {
            h = (uint32_t)box_h;
            w = (uint32_t)(((uint64_t)src_w * h + src_h / 2) / src_h);
        }
        if (!w) w = 1;
        if (!h) h = 1;
    }

    avifRGBImage rgb;
    avifRGBImageSetDefaults(&rgb, image);
    rgb.format = AVIF_RGB_FORMAT_RGBA;
    rgb.alphaPremultiplied = AVIF_TRUE;
    rgb.rowBytes = src_w * 4;
    rgb.pixels = malloc((size_t)rgb.rowBytes * src_h);
    if (!rgb.pixels) {
        result = 2;
        goto finish;
    }
    status = avifImageYUVToRGB(image, &rgb);
    if (status != AVIF_RESULT_OK) {
        result = status == AVIF_RESULT_OUT_OF_MEMORY ? 2 : 3;
        free(rgb.pixels);
        goto finish;
    }

    const int scaled = w != src_w || h != src_h;
    uint32_t *pixels = scaled ? malloc((size_t)w * h * sizeof(*pixels)) : (uint32_t *)rgb.pixels;
    if (!pixels) {
        free(rgb.pixels);
        result = 2;
        goto finish;
    }
    for (uint32_t y = 0; y < h; ++y) {
        const uint8_t *row = rgb.pixels + (size_t)(y * src_h / h) * rgb.rowBytes;
        for (uint32_t x = 0; x < w; ++x) {
            const uint8_t *rgba = row + (x * src_w / w) * 4;
            pixels[(size_t)y * w + x] = (uint32_t)rgba[3] << 24 | (uint32_t)rgba[0] << 16 |
                                       (uint32_t)rgba[1] << 8 | rgba[2];
        }
    }
    if (scaled) free(rgb.pixels);
    *out = (struct rediwm_avif_raster){ pixels, (int)w, (int)h, (int)src_w, (int)src_h };
    result = 0;

finish:
    avifDecoderDestroy(decoder);
    return result;
#else
    (void)bytes; (void)len; (void)box_w; (void)box_h; (void)max_pixels; (void)out;
    return 1;
#endif
}
