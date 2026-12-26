#define WLR_USE_UNSTABLE
#include "ribbon.h"
#include "node.h"
#include <stdlib.h>
#include <string.h>

struct ribbon_node {
    struct rediwm_attachment addon;
    struct rediwm_ribbon mesh;
    struct rediwm_ribbon_cutout *cutouts;
    size_t count, capacity;
    bool keep_tint;
};
static void destroy(struct rediwm_attachment *addon) {
    struct ribbon_node *r = wl_container_of(addon, r, addon);
    rediwm_attachment_finish(addon);
    free(r->cutouts);
    free(r);
}
static const struct rediwm_attachment_type impl = {"rediwm-ribbon", destroy};
static bool no_input(struct rediwm_buffer *b, double *x, double *y) {
    (void)b; (void)x; (void)y;
    return false;
}
struct rediwm_buffer *rediwm_ribbon_create(struct rediwm_tree *parent) {
    struct ribbon_node *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    struct rediwm_buffer *b = rediwm_buffer_create(parent, NULL);
    if (!b) { free(r); return NULL; }
    b->point_accepts_input = no_input;
    rediwm_attachment_init(&r->addon, &b->node.attachments, NULL, &impl);
    return b;
}
const struct rediwm_ribbon *rediwm_ribbon_get(struct rediwm_node *node) {
    struct rediwm_attachment *addon = rediwm_attachment_find(&node->attachments, NULL, &impl);
    struct ribbon_node *r;
    return addon ? (r = wl_container_of(addon, r, addon), &r->mesh) : NULL;
}
bool rediwm_ribbon_update_checked(struct rediwm_buffer *b, const struct rediwm_ribbon *mesh,
        int x, int y, int width, int height) {
    struct rediwm_ribbon *dst = (struct rediwm_ribbon *)rediwm_ribbon_get(&b->node);
    if (!dst || mesh->count > REDIWM_RIBBON_VERTICES) return false;
    *dst = *mesh;
    rediwm_node_set_position(&b->node, x, y);
    rediwm_buffer_set_dest_size(b, width, height);
    rediwm_node_set_enabled(&b->node, mesh->count >= 4);
    // Content can animate without moving the node. Attribute damage to this
    // painted leaf so retained glass above it sees the change.
    if (b->node.scene->buffer_damaged)
        b->node.scene->buffer_damaged(b->node.scene->changed_data, b, NULL);
    rediwm_node_touch(&b->node);
    return true;
}
void rediwm_ribbon_update(struct rediwm_buffer *b, const struct rediwm_ribbon *mesh,
        int x, int y, int width, int height) {
    (void)rediwm_ribbon_update_checked(b, mesh, x, y, width, height);
}

void rediwm_ribbon_set_cutouts(struct rediwm_buffer *b, const struct rediwm_ribbon_cutout *faces,
        size_t count, bool keep_tint) {
    struct rediwm_attachment *addon = rediwm_attachment_find(&b->node.attachments, NULL, &impl);
    if (!addon) return;
    struct ribbon_node *r = wl_container_of(addon, r, addon);
    if (count == r->count && keep_tint == r->keep_tint &&
            (!count || memcmp(r->cutouts, faces, count * sizeof(*faces)) == 0)) return;
    if (count > r->capacity) {
        struct rediwm_ribbon_cutout *next = realloc(r->cutouts, count * sizeof(*faces));
        if (!next) return;
        r->cutouts = next;
        r->capacity = count;
    }
    if (count) memcpy(r->cutouts, faces, count * sizeof(*faces));
    r->count = count;
    r->keep_tint = keep_tint;
    if (b->node.scene->buffer_damaged)
        b->node.scene->buffer_damaged(b->node.scene->changed_data, b, NULL);
    rediwm_node_touch(&b->node);
}

size_t rediwm_ribbon_cutouts(struct rediwm_node *node,
        const struct rediwm_ribbon_cutout **faces, bool *keep_tint) {
    struct rediwm_attachment *addon = rediwm_attachment_find(&node->attachments, NULL, &impl);
    if (!addon) return 0;
    struct ribbon_node *r = wl_container_of(addon, r, addon);
    *faces = r->cutouts;
    *keep_tint = r->keep_tint;
    return r->count;
}
