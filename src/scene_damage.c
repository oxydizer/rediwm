// Damage for changes that move no view node. Needs only wlroots' scene, so the
// projection's tests can link it without the GL pass.
#define WLR_USE_UNSTABLE
#define WLR_PRIVATE private
#include "scene_damage.h"
#include "scene_view.h"
#include <wlr/types/wlr_damage_ring.h>
#include <wlr/types/wlr_output.h>
#include "scene_outputs.h"

// Damage a layout-space region on one output, as a node update
// would: the ring and the commit damage, in device pixels, and a frame request.
// For changes the graph shows only as a different clip (a border colour), which
// move no view node.
void rediwm_scene_damage_layout(struct rediwm_scene_output *out, const pixman_region32_t *region) {
    struct rediwm_scene_target *target = out->target;
    struct wlr_output *output = target->output;
    struct output_view v;
    rediwm_scene_output_view(out, output->width, output->height, output->scale, output->transform, &v);
    pixman_region32_t device;
    pixman_region32_init(&device);
    pixman_region32_intersect_rect(&device, (pixman_region32_t *)region, v.area.x, v.area.y,
        v.area.width, v.area.height);
    if (pixman_region32_not_empty(&device)) {
        output_view_region(&device, &v, true);
        pixman_region32_intersect_rect(&device, &device, v.clip.x, v.clip.y, v.clip.width, v.clip.height);
        wlr_damage_ring_add(&target->damage_ring, &device);
        pixman_region32_union(&target->pending_commit_damage,
            &target->pending_commit_damage, &device);
        rediwm_trace_damage(output);
        wlr_output_schedule_frame(output);
    }
    pixman_region32_fini(&device);
}
