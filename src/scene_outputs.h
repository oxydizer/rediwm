// What the compositor keeps per output besides the output itself (stage 7c of
// scene-graph work). It replaces wlr_scene_output, wlr_scene_output_layout and
// the parts of wlr_scene that registered outputs (wlroots 0.20, MIT licensed; the
// handlers follow types/wlr_scene.c and types/scene/output_layout.c).
//
// Two halves (docs/plans/virtual-monitors.md):
// * a **target** per physical display (a Head): the buffer the pass draws into,
//   its damage ring, the damage the backend has not yet taken, scan-out and
//   asynchronous-flip state and the explicit-sync timelines;
// * a **view** per monitor shown on it (an Output; `rediwm_scene_output`): where
//   it sits in the layout, its bit in the projection's masks, and its glass hold.
// An unsplit display has one view on its own wlr_output, like its target.
//
// The output pass (scene_output.c) draws from the projection and asks this for
// the damage to repaint; the frame loop asks the target `needs_frame`.
#pragma once
#include "scene_cover_flow.h"
#include "scene_panorama.h"
#include "scene_pass.h"
#include <pixman.h>
#include <stdbool.h>
#include <stdint.h>
#include <time.h>
#include <wayland-server-core.h>
#include <wlr/types/wlr_damage_ring.h>
#include <wlr/util/addon.h>
#include "scene_view.h"

struct wlr_output;
struct wlr_output_layout;
struct wlr_output_layout_output;
struct wlr_color_manager_v1;
struct wlr_drm_syncobj_timeline;
struct rediwm_scene_outputs;

struct rediwm_scene_target {
  struct wlr_output *output; // the display's own
  struct wl_list link; // rediwm_scene_outputs.targets
  struct rediwm_scene_outputs *outputs;
  struct wl_list views; // rediwm_scene_output.target_link
  struct wlr_addon addon;
  struct wlr_damage_ring damage_ring;
  // What was damaged and not yet committed with a buffer.
  pixman_region32_t pending_commit_damage;
  uint64_t color_serial; // incremented after a committed image description change
  bool prev_scanout;
  // Tearing (scene_output_async.c): a game wants asynchronous flips, so the
  // swapchain should use only modifiers the primary plane flips asynchronously.
  bool tearing_buffers;
  bool async_swapchain; // output->swapchain is that restricted swapchain
  bool async_unavailable; // tried while wanted and failed; retried once unwanted
  // Explicit sync: the pass signals `in` when it has drawn, the scanout signals `out`.
  struct wlr_drm_syncobj_timeline *in_timeline, *out_timeline;
  uint64_t in_point, out_point;
  struct wl_listener output_commit, output_damage, output_needs_frame;
};

struct rediwm_scene_output {
  struct rediwm_panorama panorama;
  struct rediwm_cover_flow cover_flow;
  const struct rediwm_node *fog_wallpaper;
  struct rediwm_wallpaper_fog wallpaper_fog;
  bool fog_visible;
  struct wlr_output *output; // the monitor's
  struct rediwm_scene_target *target; // the display that draws it
  struct wl_list target_link; // rediwm_scene_target.views
  struct wl_list link; // rediwm_scene_outputs.outputs, by index
  struct rediwm_scene_outputs *outputs;
  struct wlr_addon addon;
  int x, y; // in the layout
  // Where the view starts in its target's buffer, in device pixels after the
  // target's transform (layout orientation). 0, 0 unsplit.
  int device_x, device_y;
  // Stable across position changes and unique even if a disconnected output's slot is reused.
  uint64_t serial;
  pixman_region32_t projection_damage; // scoped layout damage until the end of a sync
  int index; // below 64: a bit in the projection's masks
  struct {
    struct wl_signal destroy;
  } events;
  // A strip or camera pan holds every blur on this output. Any postponed
  // refresh needs a final build even if geometry settled on the last frame.
  bool hold_glass, glass_deferred;
  struct wlr_output_layout_output *layout_output; // NULL once the layout dropped it
  // A proxy's own damage (its software cursor), moved onto the target. Unset
  // when the view shows the target's own output.
  struct wl_listener layout_output_destroy, output_damage;
};

void rediwm_scene_output_set_wallpaper_fog(struct rediwm_scene_output *,
    const struct rediwm_node *, const struct rediwm_wallpaper_fog *);
bool rediwm_scene_output_wallpaper_fog_visible(const struct rediwm_scene_output *);

struct rediwm_scene_outputs {
  struct wl_list outputs; // rediwm_scene_output.link
  struct wl_list targets; // rediwm_scene_target.link
  // Scanning a client buffer out directly; WLR_SCENE_DISABLE_DIRECT_SCANOUT turns it off.
  bool direct_scanout;
  uint64_t next_serial;
  // For the preferred image description of surfaces; NULL until set.
  struct wlr_color_manager_v1 *color_manager_v1;
  struct rediwm_color_feedback *feedback;
  struct wlr_output_layout *layout;
  struct wl_listener color_manager_destroy, layout_change, layout_destroy;
};

// What a buffer node reports (the structs wlr_scene emitted, with our outputs).
struct rediwm_outputs_update_event {
  struct rediwm_scene_output **active;
  size_t size;
  struct rediwm_scene_output *primary;
};
struct rediwm_output_sample_event {
  struct rediwm_scene_output *output;
  bool direct_scanout;
  struct wlr_drm_syncobj_timeline *release_timeline;
  uint64_t release_point;
};
struct rediwm_frame_done_event {
  struct rediwm_scene_output *output;
  struct timespec when;
};

// Outputs follow `layout`: they take its positions as it changes.
struct rediwm_scene_outputs *rediwm_scene_outputs_create(struct wlr_output_layout *layout);
void rediwm_scene_outputs_destroy(struct rediwm_scene_outputs *);
void rediwm_scene_outputs_set_color_manager(struct rediwm_scene_outputs *, struct wlr_color_manager_v1 *);

// The target of a display. NULL on allocation failure (or failed timelines).
struct rediwm_scene_target *rediwm_scene_target_create(struct rediwm_scene_outputs *, struct wlr_output *);
struct rediwm_scene_target *rediwm_scene_targets_get(struct rediwm_scene_outputs *, struct wlr_output *);
// Destroys the views on it first.
void rediwm_scene_target_destroy(struct rediwm_scene_target *);
// Damage in the target's device pixels (a frame is requested if any is on the buffer).
void rediwm_scene_target_damage(struct rediwm_scene_target *, const pixman_region32_t *);
void rediwm_scene_target_damage_whole(struct rediwm_scene_target *);
// Whether anything asks for a frame: the output itself, or damage not yet committed.
bool rediwm_scene_target_needs_frame(const struct rediwm_scene_target *);
bool rediwm_scene_target_has_pending_damage(const struct rediwm_scene_target *);
// Whether the last built frame scanned a client buffer out directly.
bool rediwm_scene_target_direct_scanout(const struct rediwm_scene_target *);
// Whether the next frames should be drawn into buffers the display can flip
// asynchronously (a game on this output asks to tear).
void rediwm_scene_target_set_tearing_buffers(struct rediwm_scene_target *, bool);
// Whether the current swapchain was made for asynchronous flips.
bool rediwm_scene_target_async_swapchain(const struct rediwm_scene_target *);

// A view of `output` drawn into `target`. NULL on allocation failure.
// `layout_output` gives the position and keeps it current.
struct rediwm_scene_output *rediwm_scene_output_create(struct rediwm_scene_outputs *,
                                                       struct rediwm_scene_target *,
                                                       struct wlr_output *,
                                                       struct wlr_output_layout_output *layout_output);
void rediwm_scene_output_destroy(struct rediwm_scene_output *);
struct rediwm_scene_output *rediwm_scene_outputs_get(struct rediwm_scene_outputs *, struct wlr_output *);

void rediwm_scene_output_set_panorama(struct rediwm_scene_output *, const struct rediwm_panorama *);
// Null or no cards ends the cover flow on this output.
void rediwm_scene_output_set_cover_flow(struct rediwm_scene_output *, const struct rediwm_cover_flow *);

// Damage in the view's device pixels, onto its target.
void rediwm_scene_output_damage(struct rediwm_scene_output *, const pixman_region32_t *);
void rediwm_scene_output_damage_whole(struct rediwm_scene_output *);
void rediwm_scene_output_hold_glass(struct rediwm_scene_output *, bool);
// Moves the view within its target's buffer (see `device_x`) and repaints it.
void rediwm_scene_output_set_device_origin(struct rediwm_scene_output *, int x, int y);
// The view's rectangle in its target's buffer, now (for captures of one monitor).
void rediwm_scene_output_device_rect(const struct rediwm_scene_output *, struct wlr_box *);
// The geometry of a view for the output pass and damage, given its target's
// buffer size, scale and transform (current, or what a commit will set).
void rediwm_scene_output_view(const struct rediwm_scene_output *, int width, int height, float scale,
                              enum wl_output_transform transform, struct output_view *);

// Frame timing trace (-Dframe-trace, src/head/frame_trace.zig): when content last asked
// this output for a frame. A no-op in every other build.
#ifdef REDIWM_FRAME_TRACE
void rediwm_trace_damage(struct wlr_output *);
// The first damage since the last take (0 if none); `last_ns` gets the latest.
uint64_t rediwm_trace_take_damage(struct wlr_output *, uint64_t *last_ns);
#else
static inline void rediwm_trace_damage(struct wlr_output *output) { (void)output; }
#endif
