/* Shape the exact face in the catalog. Cairo's family lookup would
 * silently substitute a different weight, style or collection member. */
#include <cairo-ft.h>
#include <hb-ft.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>

struct face_data {
    FT_Library library;
    FT_Face face;
    unsigned char *copy;
};

static void release_face(void *value) {
    struct face_data *data = value;
    if (data->face) FT_Done_Face(data->face);
    if (data->library) FT_Done_FreeType(data->library);
    free(data->copy);
    free(data);
}

/* A scaled font can outlive the caller in Cairo's cache. Keep FreeType and
 * the optional in-memory preview attached until the last reference goes. */
cairo_font_face_t *redifonts_face(const char *path, int index, const void *bytes, size_t length) {
    static cairo_user_data_key_t key;
    struct face_data *data = calloc(1, sizeof(*data));
    if (!data) return NULL;
    if (FT_Init_FreeType(&data->library)) goto fail;
    if (bytes) {
        data->copy = malloc(length);
        if (!data->copy) goto fail;
        memcpy(data->copy, bytes, length);
        if (FT_New_Memory_Face(data->library, data->copy, length, index, &data->face)) goto fail;
    } else if (FT_New_Face(data->library, path, index, &data->face)) goto fail;
    cairo_font_face_t *font = cairo_ft_font_face_create_for_ft_face(data->face, 0);
    if (cairo_font_face_set_user_data(font, &key, data, release_face) == CAIRO_STATUS_SUCCESS) return font;
    cairo_font_face_destroy(font);
fail:
    release_face(data);
    return NULL;
}

double redifonts_shape(cairo_t *cr, cairo_font_face_t *face, double size,
                    const char *text, int length, double x, double baseline, bool draw) {
    cairo_set_font_face(cr, face);
    cairo_set_font_size(cr, size);
    cairo_scaled_font_t *scaled = cairo_get_scaled_font(cr);
    FT_Face ft = cairo_ft_scaled_font_lock_face(scaled);
    if (!ft) return -1;
    hb_font_t *font = hb_ft_font_create_referenced(ft);
    hb_buffer_t *buffer = hb_buffer_create();
    hb_buffer_add_utf8(buffer, text, length, 0, length);
    hb_buffer_guess_segment_properties(buffer);
    hb_shape(font, buffer, NULL, 0);
    unsigned count;
    const hb_glyph_info_t *info = hb_buffer_get_glyph_infos(buffer, &count);
    const hb_glyph_position_t *positions = hb_buffer_get_glyph_positions(buffer, NULL);
    cairo_glyph_t *glyphs = count && draw ? cairo_glyph_allocate(count) : NULL;
    double origin = x;
    double unit = size / (64.0 * (ft->size->metrics.y_ppem ? ft->size->metrics.y_ppem : 1));
    for (unsigned i = 0; i < count; ++i) {
        if (glyphs) glyphs[i] = (cairo_glyph_t){info[i].codepoint, x + positions[i].x_offset * unit,
                                                baseline - positions[i].y_offset * unit};
        x += positions[i].x_advance * unit;
        baseline -= positions[i].y_advance * unit;
    }
    hb_buffer_destroy(buffer);
    hb_font_destroy(font);
    cairo_ft_scaled_font_unlock_face(scaled);
    if (draw && count && !glyphs) return -1;
    if (glyphs) {
        cairo_show_glyphs(cr, glyphs, count);
        cairo_glyph_free(glyphs);
    }
    return cairo_status(cr) == CAIRO_STATUS_SUCCESS ? x - origin : -1;
}
