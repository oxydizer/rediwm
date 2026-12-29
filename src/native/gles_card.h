#pragma once
#include "../scene_program_build.h"
#include "../scene_card_uniforms.h"

// Final SDR pass only, normal output basis. Caller owns the flat composition,
// texture unit zero (linear filtering), target, premultiplied blending, unit
// quad and damage scissor. Never draw individual client layers through this
// pass: the backing and all layers must already share one composed texture.
static inline bool gles_draw_card(struct program *pane, const struct card_geometry *card,
        double scale, double origin_x, double origin_y, int width, int height,
        int texture_width, int texture_height) {
    if (!pane->id || pane->packed || pane->family != SHADER_PANE || width <= 0 || height <= 0 ||
            card->width <= 0 || card->height <= 0 || !(scale > 0) || !(card->opacity > 0)) return false;
    struct card_projection p;
    if (!project_card(card, scale, &p) || p.width > texture_width || p.height > texture_height) return false;
    for (int i = 0; i < 4; ++i) {
        p.pass.corners[i][0] = (float)((p.layout[i][0] - origin_x) * scale);
        p.pass.corners[i][1] = (float)((p.layout[i][1] - origin_y) * scale);
    }
    glUseProgram(pane->id);
    uniform_2f(pane, pane->loc.target, width, height);
    uniform_2f(pane, pane->loc.size, texture_width, texture_height);
    card_uniforms(pane, &p.pass, texture_width, texture_height, p.width, p.height);
    uniform_4fv(pane, pane->loc.accent, 1, p.pass.accent);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    return true;
}
