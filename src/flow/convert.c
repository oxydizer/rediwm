#define _POSIX_C_SOURCE 200809L
#include <png.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <webp/encode.h>

/* libpng returns straight RGBA, as expected by the WebP lossless encoder. */
uint8_t *rediflow_webp(int fd, size_t *length) {
    int copy = dup(fd);
    if (copy < 0) return NULL;
    FILE *stream = fdopen(copy, "rb");
    if (!stream) {
        close(copy);
        return NULL;
    }
    png_image image = {.version = PNG_IMAGE_VERSION};
    uint8_t *pixels = NULL, *result = NULL;
    if (!png_image_begin_read_from_stdio(&image, stream)) goto done;
    if (image.width > WEBP_MAX_DIMENSION || image.height > WEBP_MAX_DIMENSION ||
        (uint64_t)image.width * image.height > 64000000) goto done;
    image.format = PNG_FORMAT_RGBA;
    pixels = malloc(PNG_IMAGE_SIZE(image));
    if (!pixels || !png_image_finish_read(&image, NULL, pixels, 0, NULL)) goto done;
    *length = WebPEncodeLosslessRGBA(pixels, image.width, image.height, 4 * image.width, &result);
done:
    png_image_free(&image);
    free(pixels);
    fclose(stream);
    return result;
}
