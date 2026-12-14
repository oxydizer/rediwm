// Adaptive contrast (rediwm_buffer.contrast_effect): which glass effect an
// item reads, and the damage that keeps the item one colour. No GPU: the draw
// is rediwm_scene_pass_add_texture_contrast. Part of scene_output.c.
#include "scene_output_internal.h"

const struct entry *scene_output_contrast_effect(const struct entry *entries, size_t len, size_t at) {
    const uint64_t serial = entries[at].item.content.contrast_effect;
    if (!serial) return NULL;
    // Only below: those effects have drawn, so their blur is this frame's.
    for (size_t i = at + 1; i < len; i++)
        if (entries[i].item.kind == REDIWM_ITEM_EFFECT && entries[i].glass.serial == serial) return &entries[i];
    return NULL;
}

void scene_output_contrast_damage(const struct entry *entries, size_t len, uint64_t serial,
        const struct output_view *v, pixman_region32_t *changed) {
    if (!serial) return;
    for (size_t i = 0; i < len; i++) {
        const struct entry *e = &entries[i];
        if (e->item.kind == REDIWM_ITEM_EFFECT || e->item.content.contrast_effect != serial) continue;
        const struct wlr_box b = device_box(e->box, v);
        pixman_region32_union_rect(changed, changed, b.x, b.y, (unsigned)b.width, (unsigned)b.height);
    }
}
