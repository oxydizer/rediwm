// Shared layout-to-device sector projection. No wlroots or GPU dependency.
#pragma once
#include "scene_sector.h"

// Basis of the output's layout-to-device transform (inverse output transform).
// Each axis is a signed cardinal vector supplied by the backend's box mapping.
// Dimensions are the pre-transform device extent, not the sector's snapped quad.
struct rediwm_sector_device_view {
    double logical_x, logical_y;
    double scale;
    int trans_width, trans_height;
    int ex[2], ey[2];
};

struct rediwm_pass_sector {
    float center[2]; // device pixels from the shape box's corner
    float radii[2]; // inner, outer; outer 0 disables the sector
    float axis[2]; // unit direction of the sector's center line
    float half_angle[2]; // cosine, sine of half its span (0 < span <= pi)
};

struct rediwm_sector_device_projection {
    struct rediwm_pass_sector sector;
    float texture_height, texture_flip;
};

static inline struct rediwm_sector_device_projection rediwm_sector_device_metadata(
        double texture_height, double scale, bool reflected) {
    return (struct rediwm_sector_device_projection){
        .texture_height = (float)(texture_height * scale),
        .texture_flip = reflected ? -1.f : 1.f,
    };
}

// Circles retain one uniform scale even when snapping leaves a quad one
// pixel wider than it is tall. The exact center and axes stay in layout space
// until the output transform applies; origin is the already snapped device box.
// The polar texture's reflection is the determinant of that same basis.
static inline struct rediwm_sector_device_projection rediwm_sector_device_project(
        const struct rediwm_sector *in, double texture_height,
        const int origin[2], const struct rediwm_sector_device_view *v) {
    struct rediwm_sector_device_projection out = rediwm_sector_device_metadata(
        texture_height, v->scale, v->ex[0] * v->ey[1] - v->ex[1] * v->ey[0] < 0);
    if (in->radii[1] <= 0) return out;
    const double x = (in->center[0] - v->logical_x) * v->scale;
    const double y = (in->center[1] - v->logical_y) * v->scale;
    for (int i = 0; i < 2; i++) {
        const double shift = (v->ex[i] < 0 ? v->trans_width : 0) + (v->ey[i] < 0 ? v->trans_height : 0);
        out.sector.center[i] = (float)(v->ex[i] * x + v->ey[i] * y + shift - origin[i]);
        out.sector.axis[i] = (float)(v->ex[i] * in->axis[0] + v->ey[i] * in->axis[1]);
        out.sector.radii[i] = (float)(in->radii[i] * v->scale);
        out.sector.half_angle[i] = (float)in->half_angle[i];
    }
    return out;
}
