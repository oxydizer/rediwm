#pragma once
#include <stdint.h>
#include <stdbool.h>
#include "../scene_graph.h"

struct surface;
struct server;
struct update;

struct size_limits {
  int32_t min_width, min_height, max_width, max_height;
};

/* An edge preview and its eventual drop refer to a live connector identity,
 * never the current largest window intersection or a reusable head slot. */
struct edge_snap {
  uint64_t output_id;
  uint32_t kind; /* 0 none, 1 maximize, 2 + shared tile index */
  struct rediwm_snap box;
};

struct window_configure {
  uint32_t serial, edges, state, tiled_edges, restore_drag;
  struct rediwm_snap box;
};

/* A manual fixed-layout drag waits for a tagged floating configure commit.
 * The anchor is in logical coordinates, independent of buffer scale. */
struct window_restore_drag {
  uint32_t generation, tile;
  bool pending, held, maximized, automatic_override, automatic_floating;
  uint64_t output_id, original_snap_output;
  struct rediwm_snap original_restore, initial;
  double fraction_x, offset_y, pointer_x, pointer_y;
};

/* Manual half intent is scoped to its exact connector, usable area,
 * configured gap and workspace. */
struct half_placement {
  struct rediwm_snap area, base, box;
  uint64_t output_id;
  uint32_t tile, workspace, gap;
};

struct window_state {
  struct rediwm_snap geometry;
  struct size_limits limits;
  struct window_configure ack;
};

bool init_dialogs(struct server *);
struct surface *window_owner(struct surface *);
struct surface *window_modal(struct surface *);
bool window_visible(struct surface *);
bool window_set_owner(struct surface *, struct surface *owner);
void window_parent(struct wl_client *, struct wl_resource *, struct wl_resource *);
void window_unparent(struct surface *);
void window_place_dialog(struct surface *);
void window_refresh(struct server *);
void window_raise(struct surface *);
void window_focus(struct server *, struct surface *);
void window_close(struct surface *);
bool window_fullscreen(const struct surface *surface);
void window_configure(struct surface *surface);
bool window_toggle_mode(struct surface *surface, bool fullscreen);
bool window_tile_step(struct surface *surface, int action);
bool window_toggle_floating(struct surface *);
bool window_layout_action(struct surface *, int action);
bool window_auto_place(struct surface *, struct rediwm_snap box, uint32_t edges);
bool window_take_configure(struct surface *, uint32_t serial);
void window_ack(struct wl_client *client, struct wl_resource *resource, uint32_t serial);
void window_geometry(struct wl_client *client, struct wl_resource *resource,
                     int32_t x, int32_t y, int32_t width, int32_t height);
void window_apply(struct surface *surface, struct update *update);
struct rediwm_snap window_bounds(struct surface *surface);
void window_resize(struct surface *surface, struct rediwm_snap box, uint32_t edges, bool active);
bool window_half_target(struct surface *, struct half_placement *, bool settled);
bool window_half_resize(struct surface *, const struct half_placement *, struct rediwm_snap, bool active);
bool window_edge_target(struct surface *, double x, double y, struct edge_snap *);
bool window_edge_drop(struct surface *, double x, double y, const struct edge_snap *, const struct rediwm_snap *floating_origin);
bool window_drag_restore_can(struct surface *);
bool window_drag_restore_start(struct surface *, double press_x, double press_y, double x, double y);
void window_drag_restore_update(struct surface *, double x, double y);
void window_drag_restore_end(struct surface *, bool cancel);
extern const struct xdg_toplevel_interface window_requests;
