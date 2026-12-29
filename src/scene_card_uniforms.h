#pragma once
#include "scene_card_projection.h"
#include "scene_pass_uniform.h"

// Both passes bind the composed texture and handle output color separately.
static inline void card_uniforms(struct program *g, const struct rediwm_pass_card *card,
        float tw, float th, float uw, float uh) {
    uniform_2fv(g, g->loc.corners, 4, &card->corners[0][0]);
    uniform_2fv(g, g->loc.weights, 1, card->weights);
    uniform_1i(g, g->loc.sharpen, 0);
    uniform_3f(g, g->loc.borderGrowth, 0, 0, 0);
    uniform_4f(g, g->loc.sampleRect, 0, 0, uw / tw, uh / th);
    // Half a texel in from the composed part: linear filtering must not reach
    // what an earlier, larger card left in the rest of the storage.
    uniform_4f(g, g->loc.clampRect, .5f / tw, .5f / th, (uw - .5f) / tw, (uh - .5f) / th);
    uniform_4fv(g, g->loc.uvRect, 1, card->uv_rect);
    uniform_1f(g, g->loc.vanish, card->vanish);
    uniform_4f(g, g->loc.card, 1, card->reflection[0], card->reflection[1], fmaxf(card->reflection[2], 1e-3f));
    uniform_2fv(g, g->loc.radius, 1, card->radius);
    uniform_1f(g, g->loc.opacity, card->opacity);
    uniform_1f(g, g->loc.fold, card->fold);
}
