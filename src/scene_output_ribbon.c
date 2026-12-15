#include "scene_output_internal.h"
#include "ribbon.h"
#include <math.h>

// Rasterize a rounded face to the same device-space scissor region used
// for ordinary ribbon damage. Bands keep long straight edges cheap.
static void add_cutout(pixman_region32_t *holes, struct wlr_box dst,
        float x, float y, float w, float h, float rx, float ry) {
    const int first = (int)ceilf(fmaxf(dst.y, y - .5f));
    const int last = (int)ceilf(fminf(dst.y + dst.height, y + h - .5f));
    if (first >= last) return;
    rx = fminf(rx, w * .5f);
    ry = fminf(ry, h * .5f);
    for (int row = first; row < last;) {
        const float dist = fminf(row + .5f - y, y + h - row - .5f);
        float inset = 0;
        int next = row + 1;
        if (rx <= 0 || ry <= 0) {
            next = last;
        } else if (dist >= ry) {
            next = (int)floorf(y + h - ry - .5f) + 1;
            if (next > last) next = last;
            if (next <= row) next = row + 1;
        } else {
            const float q = (ry - dist) / ry;
            inset = rx * (1 - sqrtf(fmaxf(0, 1 - q * q)));
        }
        const int left = (int)ceilf(fmaxf(dst.x, x + inset - .5f));
        const int right = (int)ceilf(fminf(dst.x + dst.width, x + w - inset - .5f));
        if (right > left)
            pixman_region32_union_rect(holes, holes, left, row, right - left, next - row);
        row = next;
    }
}

void scene_output_render_ribbon(struct entry *e, struct wlr_render_pass *pass,
        const struct output_view *v, struct wlr_box dst, const pixman_region32_t *clip) {
    struct rediwm_ribbon mesh = *e->item.ribbon;
    // The same affine corner transform as shapes, preserving subpixel vertices.
    enum { W = 3, H = 5 };
    struct wlr_box px[3], at[3] = {{0, 0, 1, 1}, {1, 0, 1, 1}, {0, 1, 1, 1}};
    for (int i = 0; i < 3; i++) wlr_box_transform(&px[i], &at[i], wlr_output_transform_invert(v->transform), W, H);
    const int ex[2] = {px[1].x - px[0].x, px[1].y - px[0].y};
    const int ey[2] = {px[2].x - px[0].x, px[2].y - px[0].y};
    const float w = (v->transform & 1) ? dst.height : dst.width;
    const float h = (v->transform & 1) ? dst.width : dst.height;
    for (uint32_t j = 0; j < mesh.count; j++) {
        const float x = mesh.vertices[j][0] * w, y = mesh.vertices[j][1] * h;
        for (int i = 0; i < 2; i++)
            mesh.vertices[j][i] = ex[i] * x + ey[i] * y + (ex[i] < 0 ? w : 0) + (ey[i] < 0 ? h : 0);
    }
    struct rediwm_buffer *buffer = rediwm_buffer_from_node(e->transport);
    if (mesh.edge == 2) rediwm_scene_pass_set_source(pass, buffer);
    const struct rediwm_ribbon_cutout *faces = NULL;
    bool keep_tint = false;
    const size_t count = rediwm_ribbon_cutouts(e->transport, &faces, &keep_tint);
    if (!count) {
        rediwm_scene_pass_add_ribbon(pass, dst, &mesh, clip, e->item.content.opacity,
            mesh.edge == 2 ? buffer->texture : NULL);
    } else {
        pixman_region32_t holes, visible;
        pixman_region32_init(&holes);
        pixman_region32_init(&visible);
        for (size_t i = 0; i < count; i++) {
            const struct rediwm_ribbon_cutout f = faces[i];
            const float x = (f.x + f.w * .5f) * w, y = (f.y + f.h * .5f) * h;
            const float cx = dst.x + ex[0] * x + ey[0] * y + (ex[0] < 0 ? w : 0) + (ey[0] < 0 ? h : 0);
            const float cy = dst.y + ex[1] * x + ey[1] * y + (ex[1] < 0 ? w : 0) + (ey[1] < 0 ? h : 0);
            const float fw = ex[0] ? f.w * w : f.h * h, fh = ex[1] ? f.w * w : f.h * h;
            const float rx = ex[0] ? f.rx * w : f.ry * h, ry = ex[1] ? f.rx * w : f.ry * h;
            add_cutout(&holes, dst, cx - fw * .5f, cy - fh * .5f, fw, fh, rx, ry);
        }
        pixman_region32_subtract(&visible, (pixman_region32_t *)clip, &holes);
        rediwm_scene_pass_add_ribbon(pass, dst, &mesh, &visible, e->item.content.opacity, NULL);
        if (keep_tint) {
            // The material's tint is not part of its smoke. Draw it across
            // the cutout at the same opacity as when the smoke is disabled.
            mesh.core_color[3] = 0;
            pixman_region32_intersect(&holes, &holes, (pixman_region32_t *)clip);
            rediwm_scene_pass_add_ribbon(pass, dst, &mesh, &holes, e->item.content.opacity, NULL);
        }
        pixman_region32_fini(&visible);
        pixman_region32_fini(&holes);
    }
    if (mesh.edge == 2) rediwm_scene_pass_set_source(pass, NULL);
}
