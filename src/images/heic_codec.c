// Decode only the primary HEVC still from a HEIF container. All pointers and
// decoder state are local to one call. No path or descriptor goes to libheif.
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include <libheif/heif.h>
#include <libheif/heif_version.h>

typedef struct {
    uint32_t *pixels;
    int width, height, source_width, source_height;
} rediwm_heic_image;

int rediwm_heic_enabled(void) {
#if LIBHEIF_HAVE_VERSION(1, 22, 0)
    return heif_have_decoder_for_format(heif_compression_HEVC);
#else
    return 0;
#endif
}

#if LIBHEIF_HAVE_VERSION(1, 22, 0)
#include <libheif/heif_items.h>
// libheif 1.22.0 references this tag without a typedef in its C header.
typedef struct heif_bad_pixel heif_bad_pixel;
#include <libheif/heif_properties.h>
#include <libheif/heif_sequences.h>

enum { max_heic_input_bytes = 64 * 1024 * 1024, max_heic_edge = 16384 };
enum { max_heic_memory_bytes = 384 * 1024 * 1024, max_heic_pixels = 24 * 1024 * 1024 };

static uint32_t read_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | p[3];
}

// Do not route generic HEIF (mif1) or AVIF to this codec without a HEVC
// still brand. Treat sequence and multiview brands as unsupported.
static int hevc_still(const uint8_t *data, size_t size) {
    if (size < 16 || size > max_heic_input_bytes || memcmp(data + 4, "ftyp", 4)) return 0;
    size_t box_size = read_be32(data);
    if (box_size < 16 || box_size > size || box_size > 4096 || (box_size % 4)) return 0;
    int still = 0;
    for (size_t p = 8; p < box_size; p += 4) {
        if (p == 12) continue; // ftyp minor version
        if (!memcmp(data + p, "heic", 4) || !memcmp(data + p, "heix", 4)) still = 1;
        if ((p == 8 && (!memcmp(data + p, "hevc", 4) || !memcmp(data + p, "hevx", 4))) ||
            !memcmp(data + p, "heis", 4) || !memcmp(data + p, "heim", 4) ||
            !memcmp(data + p, "hevm", 4) || !memcmp(data + p, "hevs", 4) ||
            !memcmp(data + p, "msf1", 4) || !memcmp(data + p, "avif", 4) ||
            !memcmp(data + p, "avis", 4)) return 0;
    }
    return still;
}

static int fits(int w, int h, int64_t limit) {
    return w > 0 && h > 0 && w <= max_heic_edge && h <= max_heic_edge && (int64_t)w * h <= limit;
}

static int fit_axis(int axis, int other, int limit) {
    const int fitted = (int)(((int64_t)axis * limit + other / 2) / other);
    return fitted > 0 ? fitted : 1;
}

static uint32_t pack_rgba(const uint8_t *pixel, int premultiplied) {
    const uint32_t alpha = pixel[3];
    if (alpha == 0) return 0;
    const uint32_t r = premultiplied ? pixel[0] : (pixel[0] * alpha + 127) / 255;
    const uint32_t g = premultiplied ? pixel[1] : (pixel[1] * alpha + 127) / 255;
    const uint32_t b = premultiplied ? pixel[2] : (pixel[2] * alpha + 127) / 255;
    return alpha << 24 | r << 16 | g << 8 | b;
}
#endif

// 1 = decoded, 0 = legacy loader may try, -1 = exceeds caller's source budget.
int rediwm_heic_decode(const uint8_t *data, size_t size, int64_t max_pixels,
                      int box_w, int box_h, rediwm_heic_image *out) {
#if LIBHEIF_HAVE_VERSION(1, 22, 0)
    if (!hevc_still(data, size) || max_pixels <= 0) return 0;
    const int64_t limit = max_pixels < max_heic_pixels ? max_pixels : max_heic_pixels;
    struct heif_context *ctx = heif_context_alloc();
    if (!ctx) return 0;
    struct heif_image_handle *handle = NULL;
    struct heif_image *image = NULL;
    struct heif_decoding_options *opts = NULL;
    int status = 0;

    // Set explicit per-context bounds, independent of the library's
    // optional environment override for its global defaults.
    heif_security_limits *limits = heif_context_get_security_limits(ctx);
    limits->max_image_size_pixels = (uint64_t)limit;
    limits->max_number_of_tiles = 256;
    limits->max_items = 512;
    limits->max_color_profile_size = 4 * 1024 * 1024;
    limits->max_memory_block_size = 128 * 1024 * 1024;
    limits->max_components = 16;
    limits->max_iloc_extents_per_item = 128;
    limits->max_size_entity_group = 512;
    limits->max_children_per_box = 4096;
    limits->max_total_memory = max_heic_memory_bytes;
    limits->max_sample_description_box_entries = 32;
    limits->max_sample_group_description_box_entries = 32;
    limits->max_sequence_frames = 1;
    limits->max_number_of_file_brands = 128;
    limits->max_bad_pixels = 1024;
    limits->max_iso23001_17_pixel_size_bytes = 64;
    limits->max_bayer_pattern_pixels = 256;
    heif_context_set_max_decoding_threads(ctx, 1);
    if (heif_context_read_from_memory_without_copy(ctx, data, size, NULL).code != heif_error_Ok ||
        heif_context_has_sequence(ctx) ||
        heif_context_get_primary_image_handle(ctx, &handle).code != heif_error_Ok) goto done;
    const uint32_t hevc = heif_fourcc('h', 'v', 'c', '1');
    const heif_item_id primary = heif_image_handle_get_item_id(handle);
    const uint32_t type = heif_item_get_item_type(ctx, primary);
    if (type == heif_fourcc('g', 'r', 'i', 'd')) {
        struct heif_image_tiling tiling = {0};
        if (heif_image_handle_get_image_tiling(handle, 0, &tiling).code != heif_error_Ok ||
            !tiling.num_columns || !tiling.num_rows ||
            (uint64_t)tiling.num_columns * tiling.num_rows > limits->max_number_of_tiles) goto done;
        for (uint32_t y = 0; y < tiling.num_rows; ++y) {
            for (uint32_t x = 0; x < tiling.num_columns; ++x) {
                heif_item_id tile;
                if (heif_image_handle_get_grid_image_tile_id(handle, 0, x, y, &tile).code != heif_error_Ok ||
                    heif_item_get_item_type(ctx, tile) != hevc) goto done;
            }
        }
    } else if (type != hevc) {
        goto done;
    }

    const int coded_w = heif_image_handle_get_ispe_width(handle);
    const int coded_h = heif_image_handle_get_ispe_height(handle);
    int w = heif_image_handle_get_width(handle);
    int h = heif_image_handle_get_height(handle);
    if (coded_w <= 0 || coded_h <= 0 || w <= 0 || h <= 0) goto done;
    if ((int64_t)coded_w * coded_h > max_pixels || (int64_t)w * h > max_pixels) {
        status = -1;
        goto done;
    }
    if (!fits(w, h, limit) || !fits(coded_w, coded_h, limit)) goto done;
    // Container orientation takes precedence. Let the legacy loader handle
    // any EXIF-only orientation rather than silently displaying it incorrectly.
    if (heif_image_handle_get_number_of_metadata_blocks(handle, "Exif") > 0 &&
        heif_item_get_properties_of_type(ctx, primary, heif_item_property_type_transform_rotation, NULL, 0) == 0 &&
        heif_item_get_properties_of_type(ctx, primary, heif_item_property_type_transform_mirror, NULL, 0) == 0) goto done;
    // The native path renders SDR 8-bit images; leave profiles and HDR to the
    // existing loader. libheif applies container crop, rotation and mirroring.
    if (heif_image_handle_get_luma_bits_per_pixel(handle) != 8 ||
        heif_image_handle_get_raw_color_profile_size(handle) != 0) goto done;
    struct heif_color_profile_nclx *nclx = NULL;
    const struct heif_error profile = heif_image_handle_get_nclx_color_profile(handle, &nclx);
    if (profile.code != heif_error_Ok && profile.code != heif_error_Color_profile_does_not_exist) goto done;
    if (nclx) {
        const heif_color_primaries primaries = nclx->color_primaries;
        const heif_transfer_characteristics transfer = nclx->transfer_characteristics;
        heif_nclx_color_profile_free(nclx);
        // BT.709/sRGB/unspecified. Do not silently reinterpret wide gamut.
        if ((primaries != heif_color_primaries_ITU_R_BT_709_5 && primaries != heif_color_primaries_unspecified) ||
            (transfer != heif_transfer_characteristic_ITU_R_BT_709_5 &&
             transfer != heif_transfer_characteristic_unspecified &&
             transfer != heif_transfer_characteristic_IEC_61966_2_1)) goto done;
    }

    opts = heif_decoding_options_alloc();
    if (!opts) goto done;
    opts->strict_decoding = 1;
    if (heif_decode_image(handle, &image, heif_colorspace_RGB,
                          heif_chroma_interleaved_RGBA, opts).code != heif_error_Ok) goto done;
    const int decoded_w = heif_image_get_width(image, heif_channel_interleaved);
    const int decoded_h = heif_image_get_height(image, heif_channel_interleaved);
    int stride = 0;
    const uint8_t *plane = heif_image_get_plane_readonly(image, heif_channel_interleaved, &stride);
    if (!plane || !fits(decoded_w, decoded_h, limit) || stride < decoded_w * 4 ||
        (size_t)stride * decoded_h > max_heic_memory_bytes) goto done;
    if (decoded_w != w || decoded_h != h) goto done;
    if (box_w > 0 && box_h > 0 && (w > box_w || h > box_h)) {
        if ((int64_t)box_w * h <= (int64_t)box_h * w) {
            h = fit_axis(h, w, box_w);
            w = box_w;
        } else {
            w = fit_axis(w, h, box_h);
            h = box_h;
        }
    }

    uint32_t *pixels = malloc((size_t)w * h * sizeof(*pixels));
    if (!pixels) goto done;
    const int premultiplied = heif_image_is_premultiplied_alpha(image);
    for (int y = 0; y < h; ++y) {
        const uint8_t *row = plane + (size_t)((int64_t)y * decoded_h / h) * stride;
        for (int x = 0; x < w; ++x) {
            pixels[(size_t)y * w + x] = pack_rgba(row + ((int64_t)x * decoded_w / w) * 4, premultiplied);
        }
    }
    *out = (rediwm_heic_image){pixels, w, h, decoded_w, decoded_h};
    status = 1;

done:
    if (opts) heif_decoding_options_free(opts);
    if (image) heif_image_release(image);
    if (handle) heif_image_handle_release(handle);
    heif_context_free(ctx);
    return status;
#else
    (void)data; (void)size; (void)max_pixels; (void)box_w; (void)box_h; (void)out;
    return 0;
#endif
}
