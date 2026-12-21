// Paint's C boundary for libjpeg and libwebp. All codec allocations remain
// with their original allocator; the Zig caller copies the finished output.
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <setjmp.h>
#include <jpeglib.h>
#include <webp/encode.h>

struct paint_jpeg {
    struct jpeg_compress_struct codec;
    struct jpeg_error_mgr errors;
    jmp_buf recovery;
    struct jpeg_destination_mgr destination;
    unsigned char *output;
    size_t capacity;
    size_t length;
};

static void paint_jpeg_error(j_common_ptr codec)
{
    struct paint_jpeg *state = (struct paint_jpeg *)codec->client_data;
    longjmp(state->recovery, 1);
}

// Own the destination explicitly: libjpeg's mem_dest can replace its buffer
// internally before finish, which complicates recovery after a codec error.
static void paint_jpeg_init(j_compress_ptr codec)
{
    struct paint_jpeg *state = (struct paint_jpeg *)codec->client_data;
    state->capacity = 4096;
    state->output = malloc(state->capacity);
    if (!state->output) paint_jpeg_error((j_common_ptr)codec);
    codec->dest->next_output_byte = state->output;
    codec->dest->free_in_buffer = state->capacity;
}

static boolean paint_jpeg_grow(j_compress_ptr codec)
{
    struct paint_jpeg *state = (struct paint_jpeg *)codec->client_data;
    // More than 32 bytes per pixel at Paint's maximum dimensions is ample
    // for even highly noisy JPEGs; never allocate an unbounded output.
    if (state->capacity >= 128u * 1024u * 1024u)
        paint_jpeg_error((j_common_ptr)codec);
    size_t old_capacity = state->capacity;
    uint8_t *grown = realloc(state->output, old_capacity * 2);
    if (!grown) paint_jpeg_error((j_common_ptr)codec);
    state->output = grown;
    state->capacity = old_capacity * 2;
    codec->dest->next_output_byte = grown + old_capacity;
    codec->dest->free_in_buffer = old_capacity;
    return TRUE;
}

static void paint_jpeg_finish(j_compress_ptr codec)
{
    struct paint_jpeg *state = (struct paint_jpeg *)codec->client_data;
    state->length = state->capacity - codec->dest->free_in_buffer;
}

size_t paint_encode_jpeg(const uint8_t *rgb, unsigned int width,
                         unsigned int height, unsigned int quality,
                         uint8_t **out)
{
    *out = NULL;
    // Keep all mutable state outside the function's automatic variables:
    // longjmp leaves modified non-volatile locals indeterminate.
    struct paint_jpeg *state = calloc(1, sizeof(*state));
    if (!state) return 0;
    state->codec.err = jpeg_std_error(&state->errors);
    state->codec.client_data = state;
    state->errors.error_exit = paint_jpeg_error;
    if (setjmp(state->recovery)) {
        jpeg_destroy_compress(&state->codec);
        free(state->output);
        free(state);
        return 0;
    }

    jpeg_create_compress(&state->codec);
    state->destination.init_destination = paint_jpeg_init;
    state->destination.empty_output_buffer = paint_jpeg_grow;
    state->destination.term_destination = paint_jpeg_finish;
    state->codec.dest = &state->destination;
    state->codec.image_width = width;
    state->codec.image_height = height;
    state->codec.input_components = 3;
    state->codec.in_color_space = JCS_RGB;
    jpeg_set_defaults(&state->codec);
    jpeg_set_quality(&state->codec, quality, TRUE);
    // Paint documents often contain thin colored lines and text. Preserve
    // chroma resolution instead of blurring such edges with 4:2:0 sampling.
    state->codec.comp_info[0].h_samp_factor = 1;
    state->codec.comp_info[0].v_samp_factor = 1;
    jpeg_start_compress(&state->codec, TRUE);
    while (state->codec.next_scanline < height) {
        JSAMPROW row = (JSAMPROW)(rgb + (size_t)state->codec.next_scanline * width * 3);
        if (jpeg_write_scanlines(&state->codec, &row, 1) != 1)
            paint_jpeg_error((j_common_ptr)&state->codec);
    }
    jpeg_finish_compress(&state->codec);
    jpeg_destroy_compress(&state->codec);

    *out = state->output;
    size_t length = state->length;
    free(state);
    return length;
}

size_t paint_encode_webp(const uint8_t *rgba, unsigned int width,
                         unsigned int height, unsigned int quality,
                         uint8_t **out)
{
    *out = NULL;
    return WebPEncodeRGBA(rgba, width, height, width * 4, (float)quality, out);
}

void paint_free_jpeg(uint8_t *data) { free(data); }
void paint_free_webp(uint8_t *data) { WebPFree(data); }
