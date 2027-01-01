/* Compile the real renderer with local accounting for its staged copies
 * and a trace of the exact HarfBuzz glyphs passed to the painter. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <hb-ft.h>
#include <pango/pangocairo.h>

enum { payload_size = 8 * 1024 * 1024, max_glyphs = 128 };
static void *live[2];
static void *tracked_malloc(size_t size) {
    assert(size == payload_size);
    unsigned slot = live[0] != NULL;
    assert(!live[slot]);
    return live[slot] = malloc(size);
}
static void tracked_free(void *ptr) {
    for (unsigned i = 0; i < 2; ++i)
        if (live[i] == ptr) live[i] = NULL;
    free(ptr);
}

struct trace {
    unsigned count;
    hb_codepoint_t ids[max_glyphs];
};
static struct trace shaped;
static void trace_shape(hb_font_t *font, hb_buffer_t *buffer, const hb_feature_t *features, unsigned count) {
    hb_shape(font, buffer, features, count);
    const hb_glyph_info_t *info = hb_buffer_get_glyph_infos(buffer, &count);
    for (unsigned i = 0; i < count; ++i) {
        assert(shaped.count < max_glyphs && info[i].codepoint);
        shaped.ids[shaped.count++] = info[i].codepoint;
    }
}
#define malloc tracked_malloc
#define free tracked_free
#define hb_shape trace_shape
#include "../src/fonts/preview.c"
#undef hb_shape
#undef free
#undef malloc

static struct trace line(cairo_t *cr, struct face_data *face, const char *sample, const char *part) {
    redifonts_sample(face, sample, strlen(sample));
    int start = strstr(sample, part) - sample;
    shaped = (struct trace){0};
    double width = redifonts_shape(cr, face, 32, start, strlen(part), 0, 40, false);
    struct trace measured = shaped;
    shaped = (struct trace){0};
    assert(width > 0 && width == redifonts_shape(cr, face, 32, start, strlen(part), 0, 40, true));
    assert(!memcmp(&measured, &shaped, sizeof(shaped)));
    return shaped;
}

int main(int argc, char **argv) {
    assert(argc == 2);
    FILE *file = fopen(argv[1], "rb");
    unsigned char *bytes = calloc(1, payload_size);
    assert(file && bytes && fread(bytes, 1, payload_size, file) && feof(file));
    fclose(file);
    cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_A8, 512, 64);
    cairo_t *cr = cairo_create(surface);
    struct face_data *face = NULL;
    for (int i = 0; i < 12; ++i) {
        bytes[payload_size - 1] = i;
        struct face_data *next = redifonts_face(NULL, 0, bytes, payload_size);
        assert(next);
        if (face) redifonts_release(face);
        face = next;
        assert(!!live[0] + !!live[1] == 1);
        struct trace latin = line(cr, face, "ABC", "ABC");
        struct trace arabic = line(cr, face, "سلام", "سلام");
        assert(latin.count == 3 && arabic.count == 3); /* DejaVu lam-alef */
        /* Both orders display ABC on the left and joined Arabic on the right.
         * Repeat on line slices with a preceding and following wrap. */
        const char *samples[] = {"ABC سلام", "سلام ABC", "start ABC سلام end", "قبل سلام ABC بعد"};
        for (int j = 0; j < 4; ++j) {
            struct trace mixed = line(cr, face, samples[j], samples[j % 2]);
            assert(mixed.count == 7);
            assert(!memcmp(mixed.ids, latin.ids, 3 * sizeof(*latin.ids)));
            assert(!memcmp(mixed.ids + 4, arabic.ids, 3 * sizeof(*arabic.ids)));
        }
    }
    redifonts_release(face);
    assert(!live[0] && !live[1]);
    cairo_destroy(cr);
    cairo_surface_destroy(surface);
    free(bytes);
}
