// Private to scene_output*.c: what the output pass keeps per output and builds
// per frame, and the device-space helpers every part uses (`static inline`, so a
// file boundary costs them no inlining). Everyone else uses scene_output.h.
#ifndef REDIWM_SCENE_OUTPUT_INTERNAL_H
#define REDIWM_SCENE_OUTPUT_INTERNAL_H

#define WLR_USE_UNSTABLE
#define WLR_PRIVATE private
#include "scene_output.h"
#include "scene_outputs.h"
#include "scene_view.h"
#include "scene_pass.h"
#include "scene_graph.h"
#include "projection.h"
#include "glass.h"
#include "ribbon.h"
#include "node.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#ifdef REDIWM_DAMAGE_AUDIT
#include <drm_fourcc.h>
#include <wlr/render/allocator.h>
#include <wlr/render/wlr_renderer.h>
#endif
#include <drm_fourcc.h>
#include <wlr/render/allocator.h>
#include <wlr/render/drm_syncobj.h>
#include <wlr/render/swapchain.h>
#include <wlr/render/wlr_texture.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_damage_ring.h>
#include <wlr/types/wlr_output.h>
#include "node.h"
#include <wlr/util/log.h>
#include <wlr/util/region.h>
#include <wlr/util/transform.h>

// Stage 5c: a glass effect's blur, kept per effect and output between frames
// (D1, D3 of docs/plans/scene-graph-stage5.md) and re-taken only when something
// below the effect changed in the region it reads.
struct effect_cache {
    struct wl_list link;
    uint64_t serial;               // rediwm_glass_info.serial
    struct rediwm_backdrop *backdrop;
    struct wlr_box region;         // device pixels the blur covers
    float sigma;                   // device pixels
    bool valid, seen;
    // The blur or its backdrop changed during a hold: refresh on release.
    bool carried;
};
struct output_state {
    struct wl_list link;
    struct rediwm_output_renderer *renderer;
    struct wlr_output *output;
    struct wl_listener destroy, frame_available;
    uint64_t cursor;               // into the projection's damage events
    bool started;
    // Software cursors drawn last frame (device pixels), whose damage now is old.
    struct wlr_box cursors[4];
    int ncursors;
    struct wl_list caches;
    // rediwm_scene_output_set_veil: black over the frame (0 to 1), and whether it
    // changed since the last frame was built, so that change re-blurs no glass.
    float veil;
    bool veil_changed;
    // rediwm_scene_output_set_linear: this output
    // blends in linear light into `linear`, an FP16 image of its buffer kept
    // between frames, and encodes into each swapchain buffer what that buffer
    // lacks. `linear_valid`: the image holds the last frame everywhere, so only
    // new damage is drawn into it.
    bool linear_wanted, linear_valid, linear_failed;
    struct rediwm_linear_target *linear;
    // rediwm_scene_output_set_encode: how the linear image reaches the buffer
    // (PQ for an HDR signal, night light there).
    struct rediwm_pass_encode encode;
    // rediwm_scene_output_sdr_copy: an sRGB encode of `linear` for captures,
    // once per requested depth per build. Slot 1 is for 10-bit shm readers.
    struct {
        struct wlr_buffer *buffer;
        uint32_t format;
        bool current;
    } sdr[2];
    bool hdr_content;
    int linear_width, linear_height;
};
struct entry {
    struct rediwm_item item;
    struct rediwm_node *transport;
    struct wlr_box box; // snap of item edges in layout space
    pixman_region32_t visible, opaque;
    bool sampled;
    const struct rediwm_backdrop *wallpaper_blur; // main wallpaper on the Panorama output
    // Effects only: what glass registered, the box the blur reads (layout, the
    // target's grown by three sigma), the surface drawn over it, and whether
    // this frame takes a new blur.
    struct rediwm_glass_info glass;
    struct wlr_box padded;
    float sigma; // layout pixels
    struct rediwm_node *front;
    struct effect_cache *cache;
    bool reblur;
};
struct prompt_gpu;
struct rediwm_output_renderer {
    // The server owns the allocator and backend. This renderer must quiesce
    // before either goes away. Counts include active and quarantined leases.
    struct wlr_allocator *prompt_allocator;
    struct prompt_gpu *prompt_retired;
    size_t prompt_pixels, prompt_count;
    bool prompt_closing, prompt_sweeping;
    struct wlr_renderer *wlr_renderer;
    struct rediwm_scene_renderer *pass;
    struct wl_array entries; // reusable scratch; no retained resource references
    struct wl_list outputs;  // output_state
    struct rediwm_projection *projection; // of the frame being built
    bool has_backdrops;
    // Only one output can show Panorama. Wallpaper nodes are replaced on reload,
    // so a leaf ID and its mapping identify the pixels across pane animations.
    struct {
        struct rediwm_backdrop *image;
        uint64_t leaf;
        struct wlr_box dst, region;
        struct wlr_fbox crop;
        float scale;
        enum wl_output_transform transform;
        bool linear;
    } panorama_wallpaper;
};
static inline bool scene_desktop_layer(const struct rediwm_node *node, const struct rediwm_node *const *layers) {
    while (node->parent && node->parent->node.parent) node = &node->parent->node;
    return node == layers[0] || node == layers[1] || node == layers[2];
}
static inline struct wlr_box scene_output_box(struct rediwm_snap snap) {
    return (struct wlr_box){snap.x, snap.y, snap.width, snap.height};
}
// Stage 3 parity deliberately retains the legacy layout snap, then snaps
// output-scaled edges. Removing that first snap is a geometry change, not a
// renderer switch. No view node position/size is consulted here.
static inline struct wlr_box device_box(struct wlr_box box, const struct output_view *v) {
    box.x -= v->logical.x;
    box.y -= v->logical.y;
    int x2 = round((box.x + box.width) * v->scale);
    int y2 = round((box.y + box.height) * v->scale);
    box.x = round(box.x * v->scale);
    box.y = round(box.y * v->scale);
    box.width = x2 - box.x;
    box.height = y2 - box.y;
    wlr_box_transform(&box, &box, wlr_output_transform_invert(v->transform),
        v->trans_width, v->trans_height);
    return box;
}
static inline void device_region(pixman_region32_t *region, const struct output_view *v, bool expand) {
    output_view_region(region, v, expand);
}
// Shared between the parts (scene_output_*.c).
void scene_output_render_ribbon(struct entry *, struct wlr_render_pass *,
    const struct output_view *, struct wlr_box, const pixman_region32_t *);
extern uint64_t rediwm_scene_output_reblurs;
// D3.5d diagnostic experiments (REDIWM_D3_EXPERIMENT, docs/plans/
// taskbar-adaptive-contrast.md): independently selectable, off unless the
// variable names one, and never set outside a diagnostic run. Bits of the
// return value, read once per process (scene_output.c).
enum scene_output_experiment {
    EXPERIMENT_NONE = 0,
    EXPERIMENT_FULL_REPAINT = 1,    // A: the whole output is redrawn every frame
    EXPERIMENT_FORCED_REFRESH = 2,  // B: every non-held blur is re-taken every frame
};
unsigned scene_output_experiment(void);
// D3.5d: REDIWM_D3_HOLD_OVERRIDE=1 combines with EXPERIMENT_FORCED_REFRESH to
// re-take held blurs too, overriding the hold semantics on purpose (the hold
// exists to keep a dragged titlebar's blur cheap; the experiment asks what a
// held blur costs in fidelity). Without the forced refresh it does nothing.
bool scene_output_experiment_holds(void);
bool scene_output_collect_frame(struct rediwm_output_renderer *, struct rediwm_scene_output *,
    const struct output_view *, pixman_region32_t *covered);
void scene_output_clear_entries(struct rediwm_output_renderer *r);
bool scene_output_decide_effects(struct rediwm_output_renderer *r, struct output_state *os,
        struct rediwm_scene_output *out, const struct output_view *v, pixman_region32_t *changed);
// The primary swapchain, limited to asynchronous-flip modifiers while a game
// tears (scene_output_async.c).
bool scene_output_configure_swapchain(struct rediwm_scene_output *out, const struct wlr_output_state *state);
// The effect entry below `entries[at]` that its contrast_effect names, or NULL
// (scene_output_contrast.c).
const struct entry *scene_output_contrast_effect(const struct entry *entries, size_t len, size_t at);
// Adds the whole device box of every entry that names effect `serial` to
// `changed`: its color is chosen for the whole box, so any change to what it
// reads must redraw all of it.
void scene_output_contrast_damage(const struct entry *entries, size_t len, uint64_t serial,
    const struct output_view *v, pixman_region32_t *changed);
bool scene_output_render_entry(struct rediwm_output_renderer *r, struct entry *e, struct rediwm_scene_output *out,
    struct wlr_render_pass *pass, const struct output_view *v, pixman_region32_t *damage, bool backdrop);

bool scene_output_render_frame(struct rediwm_output_renderer *, struct rediwm_scene_output *,
    struct wlr_render_pass *, const struct output_view *, pixman_region32_t *damage);
bool scene_output_prepare_panorama_wallpaper(struct rediwm_output_renderer *, struct rediwm_scene_output *,
    struct wlr_render_pass *, const struct output_view *, const struct rediwm_node *, bool linear);
struct wlr_box scene_output_panorama_bounds(struct wlr_box source, const struct output_view *);
// A layout point in the output's device pixels, transform included (scene_output_panorama.c).
void scene_output_point(const struct output_view *v, double x, double y, float point[2]);
// The cover flow's cards, deepest first, at the place of the shade behind them
// in the paint order (scene_output_cover_flow.c).
bool scene_output_render_cards(struct rediwm_output_renderer *, struct rediwm_scene_output *,
    struct wlr_render_pass *, const struct output_view *, pixman_region32_t *damage);

#endif
