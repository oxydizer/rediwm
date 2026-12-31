/* Pango resolves paragraph direction, script and visual run order. Only
 * HarfBuzz and FreeType with the selected face supply specimen glyphs. */
#include <pango/pangocairo.h>
#include <hb-ft.h>
#include <math.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>

struct face_data {
    FT_Library library;
    FT_Face face;
    unsigned char *copy;
    PangoLayout *paragraphs;
};

void redifonts_release(struct face_data *data) {
    if (data->paragraphs) g_object_unref(data->paragraphs);
    if (data->face) FT_Done_Face(data->face);
    if (data->library) FT_Done_FreeType(data->library);
    free(data->copy);
    free(data);
}

/* Each of the two preview slots owns at most one staged copy. Cairo sees
 * only masks, so its scaled-font cache cannot retain retired SFNT data. */
struct face_data *redifonts_face(const char *path, int index, const void *bytes, size_t length) {
    struct face_data *data = calloc(1, sizeof(*data));
    if (!data) return NULL;
    if (FT_Init_FreeType(&data->library)) goto fail;
    if (bytes) {
        data->copy = malloc(length);
        if (!data->copy) goto fail;
        memcpy(data->copy, bytes, length);
        if (FT_New_Memory_Face(data->library, data->copy, length, index, &data->face)) goto fail;
    } else if (FT_New_Face(data->library, path, index, &data->face)) goto fail;
    PangoContext *context = pango_font_map_create_context(pango_cairo_font_map_get_default());
    data->paragraphs = pango_layout_new(context);
    g_object_unref(context);
    PangoAttrList *attrs = pango_attr_list_new();
    pango_attr_list_insert(attrs, pango_attr_fallback_new(FALSE));
    pango_layout_set_attributes(data->paragraphs, attrs);
    pango_attr_list_unref(attrs);
    return data;
fail:
    redifonts_release(data);
    return NULL;
}

void redifonts_sample(struct face_data *data, const char *text, int length) {
    const char *previous = pango_layout_get_text(data->paragraphs);
    if ((int)strlen(previous) != length || memcmp(previous, text, length))
        pango_layout_set_text(data->paragraphs, text, length);
}

static bool paint(cairo_t *cr, FT_Face face, unsigned glyph, double x, double baseline, double scale) {
    if (FT_Load_Glyph(face, glyph, FT_LOAD_NO_BITMAP) ||
        FT_Render_Glyph(face->glyph, FT_RENDER_MODE_NORMAL)) return false;
    FT_GlyphSlot slot = face->glyph;
    const FT_Bitmap *bitmap = &slot->bitmap;
    if (!bitmap->width || !bitmap->rows) return true;
    if (bitmap->pixel_mode != FT_PIXEL_MODE_GRAY) return false;
    cairo_surface_t *mask = cairo_image_surface_create(CAIRO_FORMAT_A8, bitmap->width, bitmap->rows);
    if (cairo_surface_status(mask) != CAIRO_STATUS_SUCCESS) {
        cairo_surface_destroy(mask);
        return false;
    }
    unsigned char *dest = cairo_image_surface_get_data(mask);
    for (unsigned row = 0; row < bitmap->rows; ++row)
        memcpy(dest + row * cairo_image_surface_get_stride(mask),
               bitmap->buffer + (ptrdiff_t)row * bitmap->pitch, bitmap->width);
    cairo_surface_mark_dirty(mask);
    cairo_surface_set_device_scale(mask, scale, scale);
    cairo_mask_surface(cr, mask, (round(x * scale) + slot->bitmap_left) / scale,
                       (round(baseline * scale) - slot->bitmap_top) / scale);
    cairo_surface_destroy(mask);
    return cairo_status(cr) == CAIRO_STATUS_SUCCESS;
}

/* Intersect visual runs with the same byte range for wrap probes and paint.
 * Resolve bidi levels on the whole paragraph, but shape at line boundaries
 * so Arabic letters do not join across a wrap. */
double redifonts_shape(cairo_t *cr, struct face_data *data, double size, int start, int length,
                       double x, double baseline, bool draw) {
    if (!length) return 0;
    double scale = 1, dy = 0;
    cairo_user_to_device_distance(cr, &scale, &dy);
    scale = hypot(scale, dy);
    if (scale <= 0 || FT_Set_Char_Size(data->face, 0, lround(size * scale * 64), 72, 72)) return -1;
    hb_font_t *font = hb_ft_font_create_referenced(data->face);
    hb_buffer_t *buffer = hb_buffer_create();
    const char *text = pango_layout_get_text(data->paragraphs);
    const double unit = 1.0 / (64.0 * scale);
    const double origin = x;
    for (GSList *line = pango_layout_get_lines_readonly(data->paragraphs); line; line = line->next) {
        PangoLayoutLine *paragraph = line->data;
        if (paragraph->start_index >= start + length) break;
        if (paragraph->start_index + paragraph->length <= start) continue;
        for (GSList *run = paragraph->runs; run; run = run->next) {
            const PangoItem *item = ((PangoGlyphItem *)run->data)->item;
            int left = MAX(item->offset, start);
            int right = MIN(item->offset + item->length, start + length);
            if (left >= right) continue;
            hb_buffer_reset(buffer);
            hb_buffer_set_direction(buffer, item->analysis.level & 1 ? HB_DIRECTION_RTL : HB_DIRECTION_LTR);
            hb_buffer_set_script(buffer, hb_script_from_iso15924_tag(g_unicode_script_to_iso15924(item->analysis.script)));
            hb_buffer_set_language(buffer, hb_language_from_string(pango_language_to_string(item->analysis.language), -1));
            hb_buffer_add_utf8(buffer, text + left, right - left, 0, right - left);
            hb_shape(font, buffer, NULL, 0);
            unsigned count;
            const hb_glyph_info_t *info = hb_buffer_get_glyph_infos(buffer, &count);
            const hb_glyph_position_t *positions = hb_buffer_get_glyph_positions(buffer, NULL);
            for (unsigned i = 0; i < count; ++i) {
                if (draw && !paint(cr, data->face, info[i].codepoint, x + positions[i].x_offset * unit,
                                   baseline - positions[i].y_offset * unit, scale)) goto fail;
                x += positions[i].x_advance * unit;
                baseline -= positions[i].y_advance * unit;
            }
        }
    }
    hb_buffer_destroy(buffer);
    hb_font_destroy(font);
    return x - origin;
fail:
    hb_buffer_destroy(buffer);
    hb_font_destroy(font);
    return -1;
}
