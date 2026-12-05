// Shared validation and draw geometry. Coordinates are in buffer pixels.
#pragma once
// The shape's uniforms. A degenerate or non-finite shape is the caller's bug;
// it fails the pass at submit like any other bad draw.
static inline bool shape_usable(const struct rediwm_pass_shape *s) {
    if (!isfinite(s->border) || s->border < 0) return false;
    for (int i = 0; i < 4; i++) if (!isfinite(s->radii[i]) || s->radii[i] < 0) return false;
    if (s->poly_count < 0 || s->poly_count == 1 || s->poly_count == 2 || s->poly_count > REDIWM_PASS_POLY_MAX) return false;
    for (int i = 0; i < s->poly_count; i++) {
        const float *a = s->poly[i], *b = s->poly[i + 1 < s->poly_count ? i + 1 : 0];
        if (!isfinite(a[0]) || !isfinite(a[1]) || (a[0] == b[0] && a[1] == b[1])) return false;
    }
    const struct rediwm_pass_sector *a = &s->sector;
    for (int i = 0; i < 2; i++) {
        if (!isfinite(a->center[i]) || !isfinite(a->radii[i]) ||
            !isfinite(a->axis[i]) || !isfinite(a->half_angle[i])) return false;
    }
    if (a->radii[1] < 0) return false;
    if (a->radii[1] > 0 && (s->poly_count || a->radii[0] < 0 || a->radii[0] >= a->radii[1] ||
        fabsf(a->axis[0] * a->axis[0] + a->axis[1] * a->axis[1] - 1.f) > 1e-4f ||
        a->half_angle[0] < 0 || a->half_angle[1] <= 0 ||
        fabsf(a->half_angle[0] * a->half_angle[0] + a->half_angle[1] * a->half_angle[1] - 1.f) > 1e-4f)) return false;
    if (!isfinite(s->sector_texture_height) || s->sector_texture_height < 0) return false;
    if (s->sector_texture_height > 0 && (a->radii[1] <= 0 ||
        (s->sector_texture_flip != 1 && s->sector_texture_flip != -1) ||
        s->sector_texture_transform < WL_OUTPUT_TRANSFORM_NORMAL ||
        s->sector_texture_transform > WL_OUTPUT_TRANSFORM_FLIPPED_270)) return false;
    for (int i = 0; i < 4; i++) if (!isfinite(s->sector_texture_rect[i])) return false;
    if (s->sector_texture_rect[2] < 0 || s->sector_texture_rect[3] < 0 ||
        (s->sector_texture_rect[2] > 0 && s->sector_texture_rect[3] <= 0)) return false;
    for (int i = 0; i < 4; i++) if (!isfinite(s->border_color[i]) || !isfinite(s->glow_color[i])) return false;
    return isfinite(s->glow_radius) && isfinite(s->glow_depth) && s->glow_radius >= 0 && s->glow_depth >= 0 &&
        isfinite(s->glow_center[0]) && isfinite(s->glow_center[1]);
}

static inline bool scene_texture_coords(const struct wlr_render_texture_options *o, const struct wlr_fbox *src,
        const struct rediwm_pass_shape *shape, float uv[8]) {
    const bool polar = shape && shape->sector_texture_height > 0;
    // Sector coordinates already follow the output's rotation/reflection.
    // Remove that part from the source transform before applying its UV crop.
    const enum wl_output_transform source_transform = polar ?
        wlr_output_transform_compose(o->transform,
            wlr_output_transform_invert(shape->sector_texture_transform)) : o->transform;
    for (int i = 0; i < 4; i++) {
        double x = positions[2 * i], y = positions[2 * i + 1], u, v;
        // Map destination corners back to the untransformed source rectangle.
        switch (source_transform) {
        case WL_OUTPUT_TRANSFORM_NORMAL: u = x; v = y; break;
        case WL_OUTPUT_TRANSFORM_90: u = 1 - y; v = x; break;
        case WL_OUTPUT_TRANSFORM_180: u = 1 - x; v = 1 - y; break;
        case WL_OUTPUT_TRANSFORM_270: u = y; v = 1 - x; break;
        case WL_OUTPUT_TRANSFORM_FLIPPED: u = 1 - x; v = y; break;
        case WL_OUTPUT_TRANSFORM_FLIPPED_90: u = y; v = x; break;
        case WL_OUTPUT_TRANSFORM_FLIPPED_180: u = x; v = 1 - y; break;
        case WL_OUTPUT_TRANSFORM_FLIPPED_270: u = 1 - y; v = 1 - x; break;
        default: return false;
        }
        uv[2 * i] = (src->x + u * src->width) / o->texture->width;
        uv[2 * i + 1] = (src->y + v * src->height) / o->texture->height;
    }
    return true;
}

static inline struct wlr_box scene_pass_scissor(const struct pass *p, pixman_box32_t box) {
    if (!p->redirected) return (struct wlr_box){box.x1, box.y1, box.x2 - box.x1, box.y2 - box.y1};
    // Round outwards so that every covered device pixel contributes to the reduced image.
    const int left = floorf((box.x1 - p->region.x) / p->factor);
    const int top = floorf((box.y1 - p->region.y) / p->factor);
    const int right = ceilf((box.x2 - p->region.x) / p->factor);
    const int bottom = ceilf((box.y2 - p->region.y) / p->factor);
    return (struct wlr_box){left, top, right - left, bottom - top};
}
