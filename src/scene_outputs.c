// Per-output state, targets and views: see scene_outputs.h.
#define WLR_USE_UNSTABLE
#define WLR_PRIVATE private
#include "scene_outputs.h"
#include <string.h>
#include <assert.h>
#include <math.h>
#include <stdlib.h>
#include <time.h>
#include <wlr/backend.h>
#include <wlr/backend/drm.h>
#include <wlr/render/drm_syncobj.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/types/wlr_color_management_v1.h>
#include <wlr/types/wlr_output.h>
#include <wlr/types/wlr_output_layout.h>
#include <wlr/util/region.h>
#include <wlr/util/transform.h>
#include <wlr/version.h>

#ifdef REDIWM_FRAME_TRACE
static struct {
  struct wlr_output *output;
  uint64_t first_ns, last_ns;
} trace_slots[8];

static uint64_t trace_now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

void rediwm_trace_damage(struct wlr_output *output) {
  for (size_t i = 0; i < 8; i++) {
    if (trace_slots[i].output != output && trace_slots[i].output != NULL) continue;
    trace_slots[i].output = output;
    trace_slots[i].last_ns = trace_now_ns();
    if (trace_slots[i].first_ns == 0) trace_slots[i].first_ns = trace_slots[i].last_ns;
    return;
  }
}

uint64_t rediwm_trace_take_damage(struct wlr_output *output, uint64_t *last_ns) {
  for (size_t i = 0; i < 8; i++) {
    if (trace_slots[i].output != output) continue;
    uint64_t first = trace_slots[i].first_ns;
    *last_ns = trace_slots[i].last_ns;
    trace_slots[i].first_ns = trace_slots[i].last_ns = 0;
    return first;
  }
  *last_ns = 0;
  return 0;
}
#endif

// Targets: the display's buffer and the damage it has not yet shown.

void rediwm_scene_target_damage(struct rediwm_scene_target *target, const pixman_region32_t *damage) {
  struct wlr_output *output = target->output;

  pixman_region32_t clipped;
  pixman_region32_init(&clipped);
  pixman_region32_intersect_rect(&clipped, damage, 0, 0, output->width, output->height);

  if (!pixman_region32_empty(&clipped)) {
    rediwm_trace_damage(output);
    wlr_output_schedule_frame(output);
    wlr_damage_ring_add(&target->damage_ring, &clipped);
    pixman_region32_union(&target->pending_commit_damage, &target->pending_commit_damage, &clipped);
  }

  pixman_region32_fini(&clipped);
}

void rediwm_scene_target_damage_whole(struct rediwm_scene_target *target) {
  wlr_damage_ring_add_whole(&target->damage_ring);
  pixman_region32_union_rect(&target->pending_commit_damage, &target->pending_commit_damage, 0, 0,
                             target->output->width, target->output->height);
  rediwm_trace_damage(target->output);
  wlr_output_schedule_frame(target->output);
}

bool rediwm_scene_target_needs_frame(const struct rediwm_scene_target *target) {
  return target->output->needs_frame || rediwm_scene_target_has_pending_damage(target);
}

bool rediwm_scene_target_has_pending_damage(const struct rediwm_scene_target *target) {
  const struct rediwm_scene_output *out;
  wl_list_for_each(out, &target->views, target_link) {
    if (!out->hold_glass && out->glass_deferred) return true;
  }
  return !pixman_region32_empty((pixman_region32_t *)&target->pending_commit_damage);
}

bool rediwm_scene_target_direct_scanout(const struct rediwm_scene_target *target) {
  return target->prev_scanout;
}

void rediwm_scene_target_set_tearing_buffers(struct rediwm_scene_target *target, bool wanted) {
  if (target->tearing_buffers == wanted) return;
  target->tearing_buffers = wanted;
  if (!wanted) target->async_unavailable = false;
}

bool rediwm_scene_target_async_swapchain(const struct rediwm_scene_target *target) {
  return target->async_swapchain;
}

#if WLR_VERSION_NUM < ((0 << 16) | (21 << 8))
// wlroots 0.20's wp_color_management_output_v1, private to
// types/wlr_color_management_v1.c (the same in 0.20.2 and on the 0.20 branch).
struct cm_output_v020 {
  struct wl_resource *resource;
  struct wlr_output *output;
  struct wlr_color_manager_v1 *manager;
  struct wl_list link;
  struct wl_listener output_destroy;
};
// Its only event (no generated server header here).
#define CM_OUTPUT_IMAGE_DESCRIPTION_CHANGED 0
#endif

// A client that asked for the output's image description must hear that it
// changed, then wl_output.done: otherwise it keeps the SDR description it got
// before HDR came on (or the reverse). Surfaces' preferred descriptions follow
// color_serial. wlroots 0.20 sends neither; upstream sends the event since
// 75932662 ("color_management_v1: send image description output updates").
static void announce_image_description(struct rediwm_scene_output *out) {
#if WLR_VERSION_NUM < ((0 << 16) | (21 << 8))
  struct wlr_color_manager_v1 *manager = out->outputs->color_manager_v1;
  if (!manager) return;
  bool sent = false;
  struct cm_output_v020 *cm;
  wl_list_for_each(cm, &manager->private.outputs, link) {
    // The layout is wlroots' private one: stop if it is not what we expect.
    if (cm->manager != manager || wl_resource_get_user_data(cm->resource) != cm) return;
    if (cm->output != out->output) continue;
    wl_resource_post_event(cm->resource, CM_OUTPUT_IMAGE_DESCRIPTION_CHANGED);
    sent = true;
  }
  if (sent) wlr_output_schedule_done(out->output);
#else
  (void)out;
#endif
}

static void output_commit(struct wl_listener *listener, void *data) {
  struct rediwm_scene_target *target = wl_container_of(listener, target, output_commit);
  struct wlr_output_event_commit *event = data;
  const struct wlr_output_state *state = event->state;

  // If the output has been committed with a certain damage, we know that region will be
  // acknowledged by the backend so we don't need to keep track of it anymore.
  if (state->committed & WLR_OUTPUT_STATE_BUFFER) {
    if (state->committed & WLR_OUTPUT_STATE_DAMAGE) {
      pixman_region32_subtract(&target->pending_commit_damage, &target->pending_commit_damage, &state->damage);
    } else {
      pixman_region32_fini(&target->pending_commit_damage);
      pixman_region32_init(&target->pending_commit_damage);
    }
  }

  if (state->committed & WLR_OUTPUT_STATE_IMAGE_DESCRIPTION) {
    target->color_serial++;
    struct rediwm_scene_output *out;
    wl_list_for_each(out, &target->views, target_link) announce_image_description(out);
  }

  // A new mode, or the output coming on, changes what every pixel shows. (Which surfaces
  // are on it is the projection's to work out each frame.)
  if (state->committed & (WLR_OUTPUT_STATE_TRANSFORM | WLR_OUTPUT_STATE_SCALE |
                          WLR_OUTPUT_STATE_IMAGE_DESCRIPTION | WLR_OUTPUT_STATE_SUBPIXEL | WLR_OUTPUT_STATE_MODE | WLR_OUTPUT_STATE_ENABLED))
    rediwm_scene_target_damage_whole(target);
}

static void output_damage(struct wl_listener *listener, void *data) {
  struct rediwm_scene_target *target = wl_container_of(listener, target, output_damage);
  struct wlr_output *output = target->output;
  struct wlr_output_event_damage *event = data;

  int width, height;
  wlr_output_transformed_resolution(output, &width, &height);

  pixman_region32_t damage;
  pixman_region32_init(&damage);
  pixman_region32_copy(&damage, event->damage);
  wlr_region_transform(&damage, &damage, wlr_output_transform_invert(output->transform), width, height);
  rediwm_scene_target_damage(target, &damage);
  pixman_region32_fini(&damage);
}

static void output_needs_frame(struct wl_listener *listener, void *data) {
  (void)data;
  struct rediwm_scene_target *target = wl_container_of(listener, target, output_needs_frame);
  rediwm_trace_damage(target->output);
  wlr_output_schedule_frame(target->output);
}

static void target_addon_destroyed(struct wlr_addon *addon) {
  struct rediwm_scene_target *target = wl_container_of(addon, target, addon);
  rediwm_scene_target_destroy(target);
}

static const struct wlr_addon_interface target_addon_impl = {
    .name = "rediwm_scene_target",
    .destroy = target_addon_destroyed,
};

struct rediwm_scene_target *rediwm_scene_target_create(struct rediwm_scene_outputs *outputs,
                                                       struct wlr_output *output) {
  struct rediwm_scene_target *target = calloc(1, sizeof(*target));
  if (!target) return NULL;

  target->output = output;
  target->outputs = outputs;
  wl_list_init(&target->views);

  int drm_fd = wlr_backend_get_drm_fd(output->backend);
  if (drm_fd >= 0 && output->backend->features.timeline && output->renderer != NULL &&
      output->renderer->features.timeline) {
    target->in_timeline = wlr_drm_syncobj_timeline_create(drm_fd);
    target->out_timeline = wlr_drm_syncobj_timeline_create(drm_fd);
    if (target->in_timeline == NULL || target->out_timeline == NULL) {
      wlr_drm_syncobj_timeline_unref(target->in_timeline);
      wlr_drm_syncobj_timeline_unref(target->out_timeline);
      free(target);
      return NULL;
    }
  }

  wlr_damage_ring_init(&target->damage_ring);
  pixman_region32_init(&target->pending_commit_damage);
  wl_list_insert(&outputs->targets, &target->link);
  wlr_addon_init(&target->addon, &output->addons, outputs, &target_addon_impl);

  target->output_commit.notify = output_commit;
  wl_signal_add(&output->events.commit, &target->output_commit);
  target->output_damage.notify = output_damage;
  wl_signal_add(&output->events.damage, &target->output_damage);
  target->output_needs_frame.notify = output_needs_frame;
  wl_signal_add(&output->events.needs_frame, &target->output_needs_frame);
  return target;
}

void rediwm_scene_target_destroy(struct rediwm_scene_target *target) {
  if (!target) return;
  struct rediwm_scene_output *out, *tmp;
  wl_list_for_each_safe(out, tmp, &target->views, target_link) rediwm_scene_output_destroy(out);

  wlr_addon_finish(&target->addon);
  wlr_damage_ring_finish(&target->damage_ring);
  pixman_region32_fini(&target->pending_commit_damage);
  wl_list_remove(&target->link);
  wl_list_remove(&target->output_commit.link);
  wl_list_remove(&target->output_damage.link);
  wl_list_remove(&target->output_needs_frame.link);
  if (target->in_timeline != NULL) {
    wlr_drm_syncobj_timeline_signal(target->in_timeline, UINT64_MAX);
    wlr_drm_syncobj_timeline_unref(target->in_timeline);
  }
  if (target->out_timeline != NULL) {
    wlr_drm_syncobj_timeline_signal(target->out_timeline, UINT64_MAX);
    wlr_drm_syncobj_timeline_unref(target->out_timeline);
  }
  free(target);
}

// Views: a monitor's place in the layout, drawn into its target.

static void damage_view_whole(struct rediwm_scene_output *out);

void rediwm_scene_output_damage(struct rediwm_scene_output *out, const pixman_region32_t *damage) {
  rediwm_scene_target_damage(out->target, damage);
}

void rediwm_scene_output_damage_whole(struct rediwm_scene_output *out) {
  damage_view_whole(out);
}

void rediwm_scene_output_hold_glass(struct rediwm_scene_output *out, bool held) {
  out->hold_glass = held;
}

void rediwm_scene_output_view(const struct rediwm_scene_output *out, int width, int height, float scale,
                              enum wl_output_transform transform, struct output_view *v) {
  const bool proxy = out->output != out->target->output;
  *v = (struct output_view){.width = width, .height = height, .scale = proxy ? out->output->scale : scale,
      .transform = transform, .device_x = out->device_x, .device_y = out->device_y};
  v->trans_width = width;
  v->trans_height = height;
  wlr_output_transform_coords(transform, &v->trans_width, &v->trans_height);
  int view_width = v->trans_width, view_height = v->trans_height;
  if (proxy) wlr_output_transformed_resolution(out->output, &view_width, &view_height);
  v->area = (struct wlr_box){.x = out->x, .y = out->y};
  v->area.width = view_width / v->scale;
  v->area.height = view_height / v->scale;
  if (proxy) {
    v->tail_x = view_width - (int)roundf(v->area.width * v->scale);
    v->tail_y = view_height - (int)roundf(v->area.height * v->scale);
  }
  const struct wlr_box rect = {out->device_x, out->device_y, view_width, view_height};
  wlr_box_transform(&v->clip, &rect, wlr_output_transform_invert(transform), v->trans_width, v->trans_height);
  wlr_box_intersection(&v->clip, &v->clip, &(struct wlr_box){0, 0, width, height});
}

void rediwm_scene_output_device_rect(const struct rediwm_scene_output *out, struct wlr_box *box) {
  const struct wlr_output *output = out->target->output;
  struct output_view v;
  rediwm_scene_output_view(out, output->width, output->height, output->scale, output->transform, &v);
  *box = v.clip;
}

// The view's rectangle of the target, for damage that covers all of it.
static void damage_view_whole(struct rediwm_scene_output *out) {
  struct rediwm_scene_target *target = out->target;
  if (out->output == target->output) {
    rediwm_scene_target_damage_whole(target);
    return;
  }
  struct wlr_output *output = target->output;
  struct output_view v;
  rediwm_scene_output_view(out, output->width, output->height, output->scale, output->transform, &v);
  pixman_region32_t region;
  pixman_region32_init_rect(&region, v.clip.x, v.clip.y, v.clip.width, v.clip.height);
  rediwm_scene_target_damage(target, &region);
  pixman_region32_fini(&region);
}

void rediwm_scene_output_set_device_origin(struct rediwm_scene_output *out, int x, int y) {
  if (out->device_x == x && out->device_y == y) return;
  damage_view_whole(out);
  out->device_x = x;
  out->device_y = y;
  damage_view_whole(out);
}

// A proxy's damage (its software cursor) is in its layout-oriented pixels, as
// wlroots reports any output's: moved to its place in the target, then into the
// target's buffer.
static void view_output_damage(struct wl_listener *listener, void *data) {
  struct rediwm_scene_output *out = wl_container_of(listener, out, output_damage);
  struct wlr_output_event_damage *event = data;
  struct wlr_output *target_output = out->target->output;
  int target_width, target_height;
  wlr_output_transformed_resolution(target_output, &target_width, &target_height);
  pixman_region32_t damage;
  pixman_region32_init(&damage);
  pixman_region32_copy(&damage, event->damage);
  pixman_region32_translate(&damage, out->device_x, out->device_y);
  wlr_region_transform(&damage, &damage, wlr_output_transform_invert(target_output->transform), target_width,
                       target_height);
  rediwm_scene_target_damage(out->target, &damage);
  pixman_region32_fini(&damage);
}

static void layout_output_destroyed(struct wl_listener *listener, void *data) {
  (void)data;
  struct rediwm_scene_output *out = wl_container_of(listener, out, layout_output_destroy);
  wl_list_remove(&out->layout_output_destroy.link);
  wl_list_init(&out->layout_output_destroy.link);
  out->layout_output = NULL;
}

static void set_position(struct rediwm_scene_output *out, int x, int y) {
  if (out->x == x && out->y == y) return;
  out->x = x;
  out->y = y;
  rediwm_scene_output_damage_whole(out);
}

static void layout_changed(struct wl_listener *listener, void *data) {
  (void)data;
  struct rediwm_scene_outputs *outputs = wl_container_of(listener, outputs, layout_change);
  struct rediwm_scene_output *out;
  wl_list_for_each(out, &outputs->outputs, link) {
    if (out->layout_output) set_position(out, out->layout_output->x, out->layout_output->y);
  }
}

static void layout_destroyed(struct wl_listener *listener, void *data) {
  (void)data;
  struct rediwm_scene_outputs *outputs = wl_container_of(listener, outputs, layout_destroy);
  wl_list_remove(&outputs->layout_change.link);
  wl_list_init(&outputs->layout_change.link);
  wl_list_remove(&outputs->layout_destroy.link);
  wl_list_init(&outputs->layout_destroy.link);
  outputs->layout = NULL;
}

static void color_manager_destroyed(struct wl_listener *listener, void *data) {
  (void)data;
  struct rediwm_scene_outputs *outputs = wl_container_of(listener, outputs, color_manager_destroy);
  wl_list_remove(&outputs->color_manager_destroy.link);
  wl_list_init(&outputs->color_manager_destroy.link);
  outputs->color_manager_v1 = NULL;
}

static bool env_enabled(const char *name) {
  const char *value = getenv(name);
  return value && value[0] && value[0] != '0';
}

struct rediwm_scene_outputs *rediwm_scene_outputs_create(struct wlr_output_layout *layout) {
  struct rediwm_scene_outputs *outputs = calloc(1, sizeof(*outputs));
  if (!outputs) return NULL;
  wl_list_init(&outputs->outputs);
  wl_list_init(&outputs->targets);
  outputs->direct_scanout = !env_enabled("WLR_SCENE_DISABLE_DIRECT_SCANOUT");
  wl_list_init(&outputs->color_manager_destroy.link);
  outputs->layout = layout;
  outputs->layout_change.notify = layout_changed;
  wl_signal_add(&layout->events.change, &outputs->layout_change);
  outputs->layout_destroy.notify = layout_destroyed;
  wl_signal_add(&layout->events.destroy, &outputs->layout_destroy);
  return outputs;
}

void rediwm_scene_outputs_destroy(struct rediwm_scene_outputs *outputs) {
  if (!outputs) return;
  struct rediwm_scene_target *target, *tmp;
  wl_list_for_each_safe(target, tmp, &outputs->targets, link) rediwm_scene_target_destroy(target);
  assert(wl_list_empty(&outputs->outputs));
  if (outputs->layout) {
    wl_list_remove(&outputs->layout_change.link);
    wl_list_remove(&outputs->layout_destroy.link);
  }
  // The manager outlives this and would walk a freed listener when the display goes.
  wl_list_remove(&outputs->color_manager_destroy.link);
  free(outputs);
}

void rediwm_scene_outputs_set_color_manager(struct rediwm_scene_outputs *outputs,
                                            struct wlr_color_manager_v1 *manager) {
  wl_list_remove(&outputs->color_manager_destroy.link);
  wl_list_init(&outputs->color_manager_destroy.link);
  outputs->color_manager_v1 = manager;
  if (!manager) return;
  outputs->color_manager_destroy.notify = color_manager_destroyed;
  wl_signal_add(&manager->events.destroy, &outputs->color_manager_destroy);
}

static void addon_destroyed(struct wlr_addon *addon) {
  struct rediwm_scene_output *out = wl_container_of(addon, out, addon);
  rediwm_scene_output_destroy(out);
}

static const struct wlr_addon_interface output_addon_impl = {
    .name = "rediwm_scene_output",
    .destroy = addon_destroyed,
};

struct rediwm_scene_output *rediwm_scene_output_create(struct rediwm_scene_outputs *outputs,
                                                       struct rediwm_scene_target *target,
                                                       struct wlr_output *output,
                                                       struct wlr_output_layout_output *layout_output) {
  struct rediwm_scene_output *out = calloc(1, sizeof(*out));
  if (!out) return NULL;

  out->output = output;
  out->outputs = outputs;
  out->target = target;

  // The lowest free index, with the list kept in index order.
  int prev_index = -1;
  struct wl_list *prev_link = &outputs->outputs;
  struct rediwm_scene_output *current;
  wl_list_for_each(current, &outputs->outputs, link) {
    if (prev_index + 1 != current->index) break;
    prev_index = current->index;
    prev_link = &current->link;
  }

  out->serial = ++outputs->next_serial;
  pixman_region32_init(&out->projection_damage);
  out->index = prev_index + 1;
  assert(out->index < 64);
  wl_list_insert(prev_link, &out->link);
  wl_list_insert(target->views.prev, &out->target_link);
  wlr_addon_init(&out->addon, &output->addons, outputs, &output_addon_impl);
  wl_signal_init(&out->events.destroy);

  wl_list_init(&out->output_damage.link);
  if (output != target->output) {
    out->output_damage.notify = view_output_damage;
    wl_signal_add(&output->events.damage, &out->output_damage);
  }
  wl_list_init(&out->layout_output_destroy.link);
  if (layout_output) {
    out->layout_output = layout_output;
    out->layout_output_destroy.notify = layout_output_destroyed;
    wl_signal_add(&layout_output->events.destroy, &out->layout_output_destroy);
    out->x = layout_output->x;
    out->y = layout_output->y;
  }
  rediwm_scene_output_damage_whole(out);
  return out;
}

void rediwm_scene_output_destroy(struct rediwm_scene_output *out) {
  if (!out) return;
  wl_signal_emit_mutable(&out->events.destroy, NULL);

  wlr_addon_finish(&out->addon);
  pixman_region32_fini(&out->projection_damage);
  wl_list_remove(&out->link);
  wl_list_remove(&out->target_link);
  wl_list_remove(&out->layout_output_destroy.link);
  wl_list_remove(&out->output_damage.link);
  free(out);
}

struct rediwm_scene_target *rediwm_scene_targets_get(struct rediwm_scene_outputs *outputs,
                                                     struct wlr_output *output) {
  struct wlr_addon *addon = wlr_addon_find(&output->addons, outputs, &target_addon_impl);
  if (!addon) return NULL;
  struct rediwm_scene_target *target = wl_container_of(addon, target, addon);
  return target;
}

struct rediwm_scene_output *rediwm_scene_outputs_get(struct rediwm_scene_outputs *outputs,
                                                     struct wlr_output *output) {
  struct wlr_addon *addon = wlr_addon_find(&output->addons, outputs, &output_addon_impl);
  if (!addon) return NULL;
  struct rediwm_scene_output *out = wl_container_of(addon, out, addon);
  return out;
}

void rediwm_scene_output_set_panorama(struct rediwm_scene_output *out,
        const struct rediwm_panorama *panorama) {
    static const struct rediwm_panorama empty = {0};
    if (!panorama) panorama = &empty;
    if (!memcmp(&out->panorama, panorama, sizeof(*panorama))) return;
    out->panorama = *panorama;
    rediwm_scene_output_damage_whole(out);
}

void rediwm_scene_output_set_cover_flow(struct rediwm_scene_output *out,
        const struct rediwm_cover_flow *flow) {
    static const struct rediwm_cover_flow empty = {0};
    if (!flow || !flow->count) flow = &empty;
    if (!memcmp(&out->cover_flow, flow, sizeof(*flow))) return;
    out->cover_flow = *flow;
    rediwm_scene_output_damage_whole(out);
}

void rediwm_scene_output_set_wallpaper_fog(struct rediwm_scene_output *out,
        const struct rediwm_node *wallpaper, const struct rediwm_wallpaper_fog *fog) {
  if (out->fog_wallpaper != wallpaper)
    out->fog_visible = false;
  out->fog_wallpaper = wallpaper;
  if (fog)
    out->wallpaper_fog = *fog;
}

bool rediwm_scene_output_wallpaper_fog_visible(const struct rediwm_scene_output *out) {
  return out->fog_visible;
}
