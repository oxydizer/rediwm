// Standalone neutral projection proof (no GPU or wlroots required):
// cc -std=c11 -O2 -Wall -Wextra -Werror tests/sector_device_projection.c -lm -o /tmp/sector-device
// /tmp/sector-device
#include "../src/scene_sector_device.h"
#include <assert.h>
#include <stdio.h>

// All eight inverse output-transform bases. These are the possible axis
// samples from Classic's unchanged one-pixel wlr_box_transform probe.
static const int basis[8][2][2] = {
    {{1, 0}, {0, 1}}, {{0, -1}, {1, 0}}, {{-1, 0}, {0, -1}},
    {{0, 1}, {-1, 0}}, {{-1, 0}, {0, 1}}, {{0, 1}, {1, 0}},
    {{1, 0}, {0, -1}}, {{0, -1}, {-1, 0}},
};

// The old Classic formula after the unchanged basis probe.
static struct rediwm_pass_sector previous(const struct rediwm_sector *in,
        const int origin[2], const int ex[2], const int ey[2],
        int lx, int ly, float scale, int width, int height) {
    struct rediwm_pass_sector out = {0};
    if (in->radii[1] <= 0) return out;
    const double x = (in->center[0] - lx) * scale;
    const double y = (in->center[1] - ly) * scale;
    for (int i = 0; i < 2; i++) {
        const double shift = (ex[i] < 0 ? width : 0) + (ey[i] < 0 ? height : 0);
        out.center[i] = (float)(ex[i] * x + ey[i] * y + shift - origin[i]);
        out.axis[i] = (float)(ex[i] * in->axis[0] + ey[i] * in->axis[1]);
        out.radii[i] = (float)(in->radii[i] * scale);
        out.half_angle[i] = (float)in->half_angle[i];
    }
    return out;
}

static void point(double out[2], double x, double y,
        const int origin[2], const struct rediwm_sector_device_view *v) {
    // Independent position transform: use the complete signed cardinal axis,
    // then express it in local device coordinates rather than the full output.
    const double px = (x - v->logical_x) * v->scale;
    const double py = (y - v->logical_y) * v->scale;
    for (int i = 0; i < 2; i++) {
        out[i] = -origin[i];
        if (v->ex[i] == 1) out[i] += px;
        if (v->ex[i] == -1) out[i] += v->trans_width - px;
        if (v->ey[i] == 1) out[i] += py;
        if (v->ey[i] == -1) out[i] += v->trans_height - py;
    }
}

int main(void) {
    const float scales[] = {1.f, 1.25f, 1.5f, 1.75f, 2.f};
    unsigned projections = 0, distances = 0, polar_samples = 0;
    for (int transform = 0; transform < 8; transform++)
    for (unsigned i = 0; i < sizeof(scales) / sizeof(scales[0]); i++)
    for (int direction = 0; direction < 8; direction++)
    for (int layout = 0; layout < 3; layout++) {
        const float scale = scales[i];
        const int lx = layout == 0 ? 0 : layout == 1 ? -801 : 1277;
        const int ly = layout == 0 ? 0 : layout == 1 ? 251 : -391;
        const int origin[2] = {layout * 19 + 23, layout * 57 + 37};
        const struct rediwm_sector_device_view view = {
            .logical_x = lx, .logical_y = ly,
            .scale = scale, .trans_width = 1641, .trans_height = 967,
            .ex = {basis[transform][0][0], basis[transform][0][1]},
            .ey = {basis[transform][1][0], basis[transform][1][1]},
        };
        const double angle = direction * .7853981633974483 + .137;
        const double half = .7;
        const double texture_height = 81.23;
        const struct rediwm_sector logical = {
            .center = {lx + 334.53, ly + 128.17}, .radii = {32.35, 101.75},
            .axis = {sin(angle), -cos(angle)}, .half_angle = {cos(half), sin(half)},
        };
        const struct rediwm_sector_device_projection p =
            rediwm_sector_device_project(&logical, texture_height, origin, &view);
        const struct rediwm_pass_sector want = previous(&logical, origin,
            view.ex, view.ey, lx, ly, scale, view.trans_width, view.trans_height);
        for (int j = 0; j < 2; j++) {
            assert(p.sector.center[j] == want.center[j]);
            assert(p.sector.axis[j] == want.axis[j]);
            assert(p.sector.radii[j] == want.radii[j]);
            assert(p.sector.half_angle[j] == want.half_angle[j]);
        }
        assert(p.texture_height == (float)(texture_height * scale));
        assert(p.texture_flip == (transform >= 4 ? -1.f : 1.f));
        projections++;
        const struct rediwm_sector device = {
            .center = {p.sector.center[0], p.sector.center[1]},
            .axis = {p.sector.axis[0], p.sector.axis[1]},
            .radii = {p.sector.radii[0], p.sector.radii[1]},
            .half_angle = {p.sector.half_angle[0], p.sector.half_angle[1]},
        };
        // Signed distance preserves the metric and winding under reflection.
        for (int qy = -120; qy <= 120; qy += 15)
        for (int qx = -120; qx <= 120; qx += 15) {
            const double x = logical.center[0] + qx + .27;
            const double y = logical.center[1] + qy + .36;
            double xy[2];
            point(xy, x, y, origin, &view);
            const double a = rediwm_sd_sector(x, y, &logical) * scale;
            const double b = rediwm_sd_sector(xy[0], xy[1], &device);
            assert(fabs(a - b) < .00015);
            distances++;
        }
        // Match the same polar UV convention as gate_sector_texture: a
        // reflection flips the tangent, never the rows or the source crop.
        for (int across = -3; across <= 3; across++)
        for (int row = 0; row < 5; row++) {
            const double theta = across * .18, radius = 99 - row * 19;
            const double ax = logical.axis[0], ay = logical.axis[1];
            double xy[2];
            point(xy, logical.center[0] + radius * (ax * cos(theta) - ay * sin(theta)),
                logical.center[1] + radius * (ay * cos(theta) + ax * sin(theta)), origin, &view);
            const double dx = xy[0] - device.center[0], dy = xy[1] - device.center[1];
            const double tx = -device.axis[1] * p.texture_flip;
            const double ty = device.axis[0] * p.texture_flip;
            const double u = .5 + atan2(dx * tx + dy * ty,
                dx * device.axis[0] + dy * device.axis[1]) / (2 * half);
            const double v = (device.radii[1] - hypot(dx, dy)) / p.texture_height;
            const double want_u = .5 + theta / (2 * half);
            const double want_v = (logical.radii[1] - radius) / texture_height;
            // Cropped 96x80 source at (16,24); including out-of-range rows
            // preserves their exclusion rather than squeezing the texture.
            assert(fabs((16 + 96 * u) - (16 + 96 * want_u)) < .001);
            assert(fabs((24 + 80 * v) - (24 + 80 * want_v)) < .001);
            assert((v >= 0 && v <= 1) == (want_v >= 0 && want_v <= 1));
            polar_samples++;
        }
        const struct rediwm_sector zero = {0};
        const struct rediwm_sector_device_projection disabled =
            rediwm_sector_device_project(&zero, 0, origin, &view);
        assert(disabled.sector.radii[1] == 0 && disabled.texture_height == 0);
        assert(disabled.texture_flip == p.texture_flip);
    }
    printf("PASS: %u exact old/new projections, %u mapped signed distances, %u polar crop samples\n",
        projections, distances, polar_samples);
}
