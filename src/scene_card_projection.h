#pragma once
#include <stdbool.h>
#include <math.h>

struct rediwm_pass_card {
    float corners[4][2]; // device pixels of the drawn quad: top left, top right, bottom left, bottom right
    float weights[2];    // homogeneous weights of its left and right sides
    float uv_rect[4];    // card coordinates at its corners: u0, v0, u1, v1; the card is [0, 1]²
    float vanish;        // card row at eye level
    float radius[2];     // corner radii in card coordinates
    float reflection[3]; // opacity at the floor (0: none), gap and fade depth in card heights
    float opacity;
    float fold;          // signed side of the shared edge on a cube face
    float accent[4];     // hover ring or cube shade, straight color and strength
};

// One flat, composed card. The host maps layout corners to its output only
// after projection, so rotated and fractional outputs keep their own basis.
struct card_geometry {
    double left, right, left_top, left_bottom, right_top, right_bottom;
    int width, height;
    float vanish, radius, opacity, fold, strength;
    float reflection, reflection_gap, reflection_depth, accent[4];
};
struct card_projection {
    int width, height;
    double layout[4][2];
    struct rediwm_pass_card pass;
};

// A vertical line across the card at card coordinate `u` (0 left, 1 right, or
// beyond for the edge's margin), in layout space: where it is, the top of the
// card there and the card's height. The card is a perspective view, so equal
// steps of `u` shrink toward the farther side.
struct card_side_line { double x, top, height; };
static inline bool card_side(const struct card_geometry *c, double u, struct card_side_line *out) {
    const double lh = c->left_bottom - c->left_top, rh = c->right_bottom - c->right_top;
    const double den = rh + (lh - rh) * u;
    if (den <= 0) return false;
    const double t = u * lh / den;
    out->x = c->left + (c->right - c->left) * t;
    out->top = c->left_top + (c->right_top - c->left_top) * t;
    out->height = lh + (rh - lh) * t;
    return out->height > 0;
}

static inline bool project_card(const struct card_geometry *c, double scale, struct card_projection *result) {
    const double lh = c->left_bottom - c->left_top, rh = c->right_bottom - c->right_top;
    const double width_px = (c->right - c->left) * scale;
    const double shortest = fmin(lh, rh) * scale;
    if (!(lh > 0) || !(rh > 0) || width_px < 1 || shortest < 1) return false;
    // The quad reaches 1.5 device pixels past the card on every side, so the
    // shader can blend each edge pixel by how much of it the card covers. Across,
    // a unit of `u` is narrowest at the shorter side. The margin stays short of
    // the vanishing point.
    double pad_u = 1.5 * fmax(lh, rh) / (width_px * fmin(lh, rh));
    if (lh != rh) pad_u = fmin(pad_u, .5 * fmin(lh, rh) / fabs(lh - rh));
    pad_u = fmin(pad_u, .5);
    const double pad_v = fmin(.5, 1.5 / shortest);
    const bool mirrored = c->reflection > 0 && c->reflection_depth > 0;
    const double u0 = -pad_u, u1 = 1 + pad_u, v0 = -pad_v;
    const double v1 = (mirrored ? 1 + c->reflection_gap + c->reflection_depth : 1) + pad_v;
    struct card_side_line a, b;
    if (!card_side(c, u0, &a) || !card_side(c, u1, &b)) return false;

    const int w = (int)fmax(1, round(c->width * scale));
    const int h = (int)fmax(1, round(c->height * scale));
    *result = (struct card_projection){
        .width = w, .height = h,
        .layout = {{a.x, a.top + v0 * a.height}, {b.x, b.top + v0 * b.height},
                   {a.x, a.top + v1 * a.height}, {b.x, b.top + v1 * b.height}},
    };
    result->pass = (struct rediwm_pass_card) {
        .weights = {1, (float)(a.height / b.height)},
        .uv_rect = {(float)u0, (float)v0, (float)u1, (float)v1},
        .vanish = c->vanish,
        .radius = {(float)(c->radius / c->width), (float)(c->radius / c->height)},
        .reflection = {mirrored ? c->reflection : 0, c->reflection_gap, c->reflection_depth},
        .opacity = c->opacity,
        .fold = c->fold,
        .accent = {c->accent[0], c->accent[1], c->accent[2], c->accent[3] * c->strength},
    };
    return true;
}

// Deepest first. Equal depths retain the input order on both hosts.
static inline void card_insert(unsigned char *order, const float *depths,
        unsigned n, unsigned index) {
    while (n > 0 && depths[order[n - 1]] < depths[index]) {
        order[n] = order[n - 1];
        --n;
    }
    order[n] = (unsigned char)index;
}
