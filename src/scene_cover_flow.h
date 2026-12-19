#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <wlr/util/box.h>

// Cover flow (the window switcher's cover-flow style): each card is a window
// laid out flat in its own `capture` box, rendered into a texture and drawn
// as a quad turned about its vertical axis, like a Panorama pane. Card `i`'s
// subtree has pane `REDIWM_PANE_CARD + i`; the cards are drawn, deepest first,
// where the `REDIWM_PANE_CARDS` group (the shade behind them) is in the paint
// order. Values continue the panes of scene_panorama.h.
enum {
    REDIWM_PANE_CARDS = 6,
    REDIWM_PANE_CARD = 8,
    REDIWM_CARDS_MAX = 64,
};

// Layout space. The left and right sides are vertical; a side's top and bottom
// lie on lines through the vanishing point, so the card is a perspective view
// of a flat rectangle. `vanish` is where eye level crosses the card, in its own
// height (0 top, 1 bottom): along that line the texture does not shear.
struct rediwm_card {
    double left, right;
    double left_top, left_bottom, right_top, right_bottom;
    struct wlr_box capture;
    float vanish;
    float opacity;
    float depth;  // paint order: the deepest card is drawn first
    float radius; // corner radius, layout pixels of the flat card
    float accent; // strength of the hover ring
    float fold; // cube seam on the left (-1) or right (+1), zero for standalone cards
};
struct rediwm_cover_flow {
    struct wlr_box source; // the area the cards and their reflections can reach
    uint32_t count;
    // A mirror image below each card on a glossy floor: its opacity at the
    // floor line, the gap above it and how far down it fades out, both in
    // the card's own height.
    float reflection, reflection_gap, reflection_depth;
    float accent[4];
    struct rediwm_card cards[REDIWM_CARDS_MAX];
};

static inline bool rediwm_pane_is_card(unsigned pane) {
    return pane >= REDIWM_PANE_CARD && pane < REDIWM_PANE_CARD + REDIWM_CARDS_MAX;
}
