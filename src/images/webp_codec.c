/* Shared still-WebP decode for Images and Files. libwebp handles scaling
 * before output; the caller owns the returned premultiplied ARGB32 pixels. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <webp/decode.h>
#include <webp/demux.h>

enum {
    IMAGE_WEBP_OK,
    IMAGE_WEBP_FALLBACK,
    IMAGE_WEBP_TOO_LARGE,
    IMAGE_WEBP_INVALID,
    IMAGE_WEBP_NOMEM,
};

typedef struct {
    uint32_t *pixels;
    int w, h, src_w, src_h;
} image_webp_result;

int rediwm_image_webp_decode(const uint8_t *data, size_t len, int box_w, int box_h,
                            int64_t max_pixels, image_webp_result *out) {
    memset(out, 0, sizeof *out);
    if (len < 12 || memcmp(data, "RIFF", 4) || memcmp(data + 8, "WEBP", 4))
        return IMAGE_WEBP_FALLBACK;

    WebPDecoderConfig config;
    if (!WebPInitDecoderConfig(&config)) return IMAGE_WEBP_INVALID;
    const VP8StatusCode header = WebPGetFeatures(data, len, &config.input);
    if (header == VP8_STATUS_UNSUPPORTED_FEATURE) return IMAGE_WEBP_FALLBACK;
    if (header != VP8_STATUS_OK) return IMAGE_WEBP_INVALID;
    const int src_w = config.input.width, src_h = config.input.height;
    if (src_w <= 0 || src_h <= 0) return IMAGE_WEBP_INVALID;
    if ((int64_t)src_w * src_h > max_pixels) return IMAGE_WEBP_TOO_LARGE;

    // VP8X metadata flags: ICC profile (0x20), EXIF (0x08). Keep the existing
    // loader for color profiles, orientation, and the animation's static frame.
    if (config.input.has_animation ||
        (len >= 30 && !memcmp(data + 12, "VP8X", 4) && (data[20] & 0x28)))
        return IMAGE_WEBP_FALLBACK;

    int w = src_w, h = src_h;
    if (box_w > 0 && box_h > 0 && (w > box_w || h > box_h)) {
        if ((int64_t)box_w * src_h <= (int64_t)box_h * src_w) {
            w = box_w;
            h = (int)(((int64_t)src_h * w + src_w / 2) / src_w);
            if (!h) h = 1;
        } else {
            h = box_h;
            w = (int)(((int64_t)src_w * h + src_h / 2) / src_h);
            if (!w) w = 1;
        }
        config.options.use_scaling = 1;
        config.options.scaled_width = w;
        config.options.scaled_height = h;
    }

    const size_t count = (size_t)w * h;
    uint32_t *pixels = malloc(count * sizeof *pixels);
    if (!pixels) return IMAGE_WEBP_NOMEM;
    config.output.colorspace = MODE_BGRA;
    config.output.is_external_memory = 1;
    config.output.u.RGBA.rgba = (uint8_t *)pixels;
    config.output.u.RGBA.stride = w * 4;
    config.output.u.RGBA.size = count * sizeof *pixels;
    const VP8StatusCode status = WebPDecode(data, len, &config);
    WebPFreeDecBuffer(&config.output);
    if (status != VP8_STATUS_OK) {
        free(pixels);
        return status == VP8_STATUS_OUT_OF_MEMORY ? IMAGE_WEBP_NOMEM : IMAGE_WEBP_INVALID;
    }
    for (size_t i = 0; i < count; ++i) {
        const uint8_t *pixel = (const uint8_t *)&pixels[i];
        const uint32_t a = pixel[3];
        const uint32_t r = (pixel[2] * a + 127) / 255;
        const uint32_t g = (pixel[1] * a + 127) / 255;
        const uint32_t b = (pixel[0] * a + 127) / 255;
        pixels[i] = a << 24 | r << 16 | g << 8 | b;
    }
    *out = (image_webp_result){ .pixels = pixels, .w = w, .h = h, .src_w = src_w, .src_h = src_h };
    return IMAGE_WEBP_OK;
}

/* The first frame of an animation on its canvas, premultiplied. `out` is a
 * malloc'd canvas of the size WebPGetFeatures reports. */
int rediwm_image_webp_first_frame(const uint8_t *data, size_t len, int64_t max_pixels, image_webp_result *out) {
    memset(out, 0, sizeof *out);
    WebPBitstreamFeatures features;
    if (WebPGetFeatures(data, len, &features) != VP8_STATUS_OK || features.width <= 0 || features.height <= 0)
        return IMAGE_WEBP_INVALID;
    if ((int64_t)features.width * features.height > max_pixels) return IMAGE_WEBP_TOO_LARGE;
    WebPAnimDecoderOptions options;
    if (!WebPAnimDecoderOptionsInit(&options)) return IMAGE_WEBP_INVALID;
    options.color_mode = MODE_bgrA;
    options.use_threads = 0;
    const WebPData input = { data, len };
    WebPAnimDecoder *decoder = WebPAnimDecoderNew(&input, &options);
    if (!decoder) return IMAGE_WEBP_INVALID;
    WebPAnimInfo info;
    uint8_t *canvas = NULL;
    int timestamp = 0, status = IMAGE_WEBP_INVALID;
    if (WebPAnimDecoderGetInfo(decoder, &info) && info.canvas_width == (uint32_t)features.width &&
        info.canvas_height == (uint32_t)features.height && WebPAnimDecoderGetNext(decoder, &canvas, &timestamp)) {
        const size_t size = (size_t)features.width * features.height * sizeof(uint32_t);
        uint32_t *pixels = malloc(size);
        if (pixels) memcpy(pixels, canvas, size);
        *out = (image_webp_result){ .pixels = pixels, .w = features.width, .h = features.height, .src_w = features.width, .src_h = features.height };
        status = pixels ? IMAGE_WEBP_OK : IMAGE_WEBP_NOMEM;
    }
    WebPAnimDecoderDelete(decoder);
    return status;
}
