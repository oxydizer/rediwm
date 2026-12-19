#pragma once
#include <stdbool.h>
#include <wayland-server-protocol.h>

static inline enum wl_output_transform surface_inverse(enum wl_output_transform transform) {
    if (transform == WL_OUTPUT_TRANSFORM_90) return WL_OUTPUT_TRANSFORM_270;
    if (transform == WL_OUTPUT_TRANSFORM_270) return WL_OUTPUT_TRANSFORM_90;
    return transform;
}

static inline bool surface_source_uv(enum wl_output_transform source_transform,
                                     double x, double y, double *u, double *v) {
    // Map destination corners back to the untransformed source rectangle.
    switch (source_transform) {
    case WL_OUTPUT_TRANSFORM_NORMAL: *u = x; *v = y; break;
    case WL_OUTPUT_TRANSFORM_90: *u = 1 - y; *v = x; break;
    case WL_OUTPUT_TRANSFORM_180: *u = 1 - x; *v = 1 - y; break;
    case WL_OUTPUT_TRANSFORM_270: *u = y; *v = 1 - x; break;
    case WL_OUTPUT_TRANSFORM_FLIPPED: *u = 1 - x; *v = y; break;
    case WL_OUTPUT_TRANSFORM_FLIPPED_90: *u = y; *v = x; break;
    case WL_OUTPUT_TRANSFORM_FLIPPED_180: *u = x; *v = 1 - y; break;
    case WL_OUTPUT_TRANSFORM_FLIPPED_270: *u = 1 - y; *v = 1 - x; break;
    default: return false;
    }
    return true;
}
