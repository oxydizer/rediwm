#pragma once
#include <stdint.h>
#include <stdbool.h>
#include "../scene_graph.h"

struct surface;
struct server;
struct update;
struct output_head;

struct size_limits {
  int32_t min_width, min_height, max_width, max_height;
};

/* An edge preview and its eventual drop refer to a live connector identity,
 * never the current largest window intersection or a reusable head slot. */
/* A place in an automatic layout. */
enum { EDGE_SNAP_LAYOUT = 0xff, EDGE_SNAP_STRIP = 0x100 /* + shared tile index */ };

struct edge_snap {
  uint64_t output_id;
  uint32_t kind; /* 0 none, 1 maximize, 2 + shared tile index, or EDGE_SNAP_ */
  struct rediwm_snap box;
};

/* Fixed placement and its rim must become visible on the same commit. */
struct window_rim {
  bool fixed;
  int outer, band, inner;
  int header; /* titlebar height below the rim */
  uint32_t backing;
  float outer_color[4], inner_color[4], fill[4], hover_color[4], active_color[4];
  uint32_t rest_relief, hover_relief;
  float relief_depth, light_angle, relief_dark[4], relief_light[4];
  float glow_reach, glow_radius, glow_depth, glow_color[4];
  float radius;
};

/* Geometry snapshots for a move-only logical seam lease. Pointer coordinates
 * remain untouched. side 0 means unarmed. */
struct move_seam_output {
  uint64_t id, revision;
  uint32_t density;
  struct rediwm_snap box, usable;
};
struct move_seam_state {
  struct move_seam_output origin, neighbor;
  double previous_x, previous_y;
  uint32_t side;
  bool has_previous;
};

/* Whether a window with a decoration object gets our frame. */
enum decoration { DECORATION_NONE, DECORATION_CLIENT, DECORATION_FRAME, DECORATION_TITLEBAR };

struct window_configure {
  struct window_rim rim;
  uint32_t decoration;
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
  int32_t rim_depth, header; /* box and base are outer geometry; configure is client geometry */
};

/* A desired two-window presentation is separate from the acquired states.
 * Identifiers, never borrowed surface pointers, survive release/settlement. */
struct pair_presentation {
  uint64_t ids[2];
  struct half_placement halves[2];
  bool settling;
  bool strip; /* some windows of a strip have a `staged_edge` */
};

struct window_state {
  struct rediwm_snap geometry;
  struct size_limits limits;
  struct window_configure ack;
  /* Only pending_window owns this watermark, even after ack capture. */
  int requested_depth, requested_header;
  uint32_t kde_decoration; /* no serial: every commit applies it */
};

bool init_dialogs(struct server *);
bool init_decorations(struct server *);
void window_send_close(struct surface *);
void window_take_place(struct surface *, struct surface *from);
void window_put(struct surface *, int32_t x, int32_t y);
bool init_xdg_foreign(struct server *);
bool init_system_bell(struct server *);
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
void window_reconfigure(struct surface *surface);
bool window_toggle_mode(struct surface *surface, bool fullscreen);
/* The head is where to be fullscreen, or null for where the window is. */
bool window_set_mode(struct surface *surface, bool fullscreen, bool enabled, struct output_head *head);
bool window_tile_step(struct surface *surface, int action);
bool window_toggle_floating(struct surface *);
struct desktop_window_state;
void window_floating_state(struct surface *, struct desktop_window_state *);
bool window_always_on_top(const struct surface *);
/* Marks a window that asks for the user, or no longer does. It moves, shows and
 * focuses nothing. A window with the focus never asks. */
void window_set_attention(struct surface *, bool wanted);
void window_toggle_always_on_top(struct surface *);
void window_force_close(struct surface *);
bool window_layout_action(struct surface *, int action);
/* One divider drag at a time, between tiles of the automatic layout. */
bool window_divider_begin(struct surface *, uint32_t edges);
bool window_divider_drag(struct surface *, double dx, double dy);
/* The handle between two tiles of a strip, at a point of their gutter. */
bool window_seam_begin(struct surface *, double x, double y);
void window_divider_end(struct server *, bool cancel);
/* Moving a tile or column. It stays where it is until the drop. */
bool window_arrange_can(struct surface *);
bool window_arrange_target(struct surface *, double x, double y, struct edge_snap *);
bool window_arrange_drop(struct surface *, double x, double y, const struct edge_snap *expected);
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
void window_move_seam(struct surface *, struct move_seam_state *, double, double, double *, double *);
bool window_edge_target_move(struct surface *, double, double, const struct move_seam_state *, struct edge_snap *);
bool window_edge_drop_move(struct surface *, double, double, const struct move_seam_state *, const struct edge_snap *, const struct rediwm_snap *);
bool window_drag_restore_can(struct surface *);
bool window_drag_restore_start(struct surface *, double press_x, double press_y, double x, double y);
void window_drag_restore_update(struct surface *, double x, double y);
void window_drag_restore_end(struct surface *, bool cancel);
/* For the X window manager, which has no part in frames: the area of a fixed
 * place, what a frame leaves of it, and that a client has taken its place. */
struct rediwm_snap window_x11_area(struct surface *);
struct rediwm_snap window_x11_fit(struct surface *, struct rediwm_snap box);
void window_x11_placed(struct surface *);
extern const struct xdg_toplevel_interface window_requests;
