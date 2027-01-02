#pragma once
#include "../surface_layout.h"
#include "../scene_sector_device.h"
#include "popup.h"
#include "output.h"
#include "layer.h"
#include "color.h"
#include "lock.h"
#include "capture.h"
#include "desktop.h"
#include "../ribbon.h"
#include "../scene_card_projection.h"
enum row_stage {
    ROW_DRAWN, /* the frame has the last row; on every head */
    ROW_SUBMITTED, /* the display was given the drawn frame */
    ROW_SHOWN, /* the display shows the submitted frame */
};
struct native_card_row {
    struct card_geometry cards[64];
    uint64_t ids[64];
    uint8_t order[64];
    unsigned used, selected;
    float backing[4], shade[4];
    struct rediwm_snap area; /* what the row covers of its head */
    unsigned head;
    const struct desktop_window *label; /* the selected window, for this call only */
    struct rediwm_snap label_area;
};
#include "workspace.h"
#include <stdbool.h>
#include <wayland-server-core.h>

struct graphics;
struct dma_formats;
struct gpu_image;
struct desktop_idle_sample;
struct desktop_output_info;
struct desktop_gamma;
struct desktop_input_device;
struct desktop_window;

enum { WIDTH = 320, HEIGHT = 240, MAX_SIDE = 4096 };
struct server;
struct surface;
// Borrowed from the KMS backend. Only numeric identities, no seat fd.
struct native_vulkan_nodes {
  int64_t primary_major, primary_minor, render_major, render_minor;
  uint64_t render_dev;
};
struct native_output {
  const char *model, *description;
  // The nested backend owns exactly one logical output for its lifetime.
  // This is not a physical connector ID and does not alter output membership.
  bool single_nested_output;
  void *data;
  bool (*start)(struct server *);
  void (*finish)(struct server *);
  bool (*paint_cursor)(struct server *, unsigned head, struct surface *window, pixman_image_t *);
  // Optional. Displays that are off are only known to the backend.
  size_t (*outputs)(struct server *, struct desktop_output_info *, size_t capacity);
  int (*apply_outputs)(struct server *, bool restoring);
  void (*refresh_gamma)(struct server *);
  bool (*gamma_state)(struct server *, const char *name, struct desktop_gamma *);
  struct native_vulkan_nodes *vulkan_nodes;
};

/* A workspace that a bar from outside asked for, and when: neither a lock, a
 * press nor another choice may have come since. No ID: nothing. */
struct workspace_request {
  uint32_t id, presses;
  uint64_t lock, selection;
};

/* What docks and bars from outside follow. See native_docks.zig. */
struct dock_hooks {
  void (*sync)(struct server *);
  void (*output_bound)(struct output_head *, struct wl_resource *);
  void (*output_gone)(struct output_head *);
};

struct move_perimeter {
  uint64_t map_id, layout;
  int32_t tree_x, tree_y;
  struct rediwm_snap box;
  struct rediwm_ribbon mesh;
};

struct workspace_smoke {
  void *context;
  void (*notify)(void *, bool retire);
  struct scene_view *owner;
  pixman_image_t *controls;
  struct rediwm_ribbon mesh;
};

struct server {
  struct wl_display *display;
  struct xwm *xwm;
  double x11_scale;
  bool awaiting_x11;
  struct wl_client *xwayland;
  struct wl_global *xwayland_shell;
  struct rediwm_scene *scene;
  struct wl_list surfaces, popups, stack, output_bindings, transactions;
  struct wl_array draws, draw_history;
  uint64_t image_serial;
  bool full_repaint;
  struct rediwm_snap damage;
  struct rediwm_snap logical;
  struct wl_list contexts, subscriptions, handles;
  uint64_t generation, description_id;
  struct wl_list captures;
  uint64_t capture_epoch, capture_ticket, capture_clipboard_sequence;
  bool capture_suspended;
  // Enabled only for a physical benchmark with KMS timing.
  bool (*idle_probe)(struct server *, struct desktop_idle_sample *);
  bool (*move_probe)(struct server *, bool changed, uint64_t request_ns);
  bool (*benchmark_grab)(struct server *, struct surface *, uint64_t, unsigned, int, int);
  void (*cursor_motion_probe)(struct server *, uint64_t event_ns, uint64_t dispatch_ns);
  uint64_t idle_repaints, idle_renders, idle_damaged;
  uint64_t idle_shell_updates, idle_shell_changes, idle_shell_timers;
  uint64_t idle_shell_workers, idle_shell_idles, idle_short_arms;
  // Optional physical GLES capture. Only the private recorder negotiates it.
  bool (*capture_gpu_offer)(struct server *, unsigned, struct wl_resource *);
  bool (*capture_gpu_valid)(struct server *, unsigned, struct wl_resource *, int, int);
  bool (*capture_gpu_copy)(struct server *, unsigned, struct wl_resource *, struct gpu_image *,
                           pixman_image_t *, struct rediwm_snap, int, int);
  /* Private simulated KMS only: read an already presented software front.
   * No render, flip, capture request, client buffer or real DRM access. */
  /* Private qualification: revalidate the actual managed fake-card FD. */
  bool (*test_fixture_card)(struct server *);
  bool (*test_sample_presented)(struct server *, unsigned head, int x, int y,
                                uint32_t width, uint32_t height, uint32_t *pixels,
                                size_t capacity, uint64_t epoch, uint64_t layout);
  uint64_t capture_layout_revision;
  void *desktop_capture_pending;
  pixman_image_t *output;
  const char *socket;
  char path[128], temporary[128];
  int failed;
  bool retiring_clients;
  const struct native_output *backend;
  struct output_head heads[MAX_HEADS];
  unsigned head_count, layer_count;
  struct graphics *graphics;
  /* Non-owning feedback handle until renderer teardown, even if rendering is disabled. */
  struct dma_formats *dma_feedback;
  struct desktop *desktop;
  bool smoke_submitted;
  bool (*move_ready)(struct server *);
  const struct move_perimeter *move_perimeter; /* shell-owned, current frame only */
  const struct workspace_smoke *workspace_smoke; /* borrowed from the shell */
  struct scene_view *guard_view;
  const struct tab_host *tab_host;
  struct scene_view *osd_view; // noninteractive, never a pointer target
  struct scene_view *tooltip_view; // noninteractive, never a pointer target
  struct scene_view *snap_preview_view;
  uint64_t joining_window; // moved over a strip it would join, and faded; a map ID
  struct scene_view *tab_ghost; // a tab dragged out of its window, under the pointer
  struct edge_snap snap_preview;
  struct pair_presentation pair_presentation;
  bool (*snap_preview_target)(struct server *, struct edge_snap *);
  const struct desktop_host *desktop_input;
  bool desktop_selected;
  float desktop_gone; /* the taskbar's peek at the desktop: 0 shows every window, 1 none */
  bool desktop_peek_ended; /* a key or a touch came since the taskbar's last step */
  bool workspace_enabled, automatic_layout, automatic_scrolling;
  void *automatic_layout_state;
  void *layout_undo; /* native_layout_undo.zig */
  void *chip_order; /* native_chip_order.zig */
  uint32_t workspace_id, workspace_existing, automatic_suspended;
  uint32_t automatic_split, automatic_strip; /* workspaces with this layout of their own */
  uint64_t workspace_focus[NATIVE_WORKSPACE_COUNT];
  bool workspace_desktop[NATIVE_WORKSPACE_COUNT];
  uint64_t newest_window, windows_revision, focused_window, pending_focus;
  uint64_t map_focus; // set by native_pending_focus.zig, like pending_focus
  uint64_t focus_sequence;
  struct rediwm_snap work_area;
  struct lock guard, *locker;
  uint64_t lock_epoch;
  bool presentation_available;
  struct seat *seat;
  void (*reset_input)(struct seat *);
  /* The scene type deliberately treats the seat as opaque. */
  bool (*polkit_seat_ready)(struct seat *);
  // Virtual pointers. A button from anywhere else; false: ignore it.
  bool (*other_button)(struct seat *, bool pressed);
  // Before the seat forgets the buttons that are down.
  void (*forget_virtual_buttons)(struct seat *);
  void (*virtual_output_gone)(struct output_head *);
  // Something about a display may have changed, also one that is off.
  void (*outputs_changed)(struct server *);
  // Set while somebody waits for a frame with the current layout.
  void (*output_presented)(struct server *, unsigned head);
  // Of clients. The seat has those devices for them, too.
  int32_t virtual_pointers, virtual_keyboards;
  void (*devices_changed)(void *direct_input_owner);
  // Typing from outside, which brings its own layout.
  void (*create_outside_keyboard)(struct seat *, struct wl_client *, uint32_t id);
  // Lets go of its keys. False if the real layout is the one in use.
  bool (*leave_outside_layout)(struct seat *);
  // Before the seat forgets the keys that are down.
  void (*forget_outside_keys)(struct seat *);
  void (*own_layout)(void *direct_input_owner);
  bool (*keys_down)(void *direct_input_owner); // on real keyboards
  void (*clipboard_access_changed)(struct seat *);
  void (*forget_grab)(struct seat *, struct surface *);
  // Set only by the physical input backend; a nested seat observes its parent.
  void *direct_input_owner;
  bool (*change_keyboard_group)(void *, uint32_t);
  void (*refresh_pointer_settings)(void *);
  bool (*refresh_keyboard)(void *);
  // Installed only while private simulated input owns a keyboard chord.
  void (*cancel_test_keys)(void *, bool reset);
  void (*cancel_test_buttons)(void *, bool reset);
  void (*cancel_test_scroll)(void *, bool reset);
  /* Optional physical-only Start scroll experiment, never a private IPC lease. */
  void (*cancel_kinetic_scroll)(void *);
  size_t (*input_devices)(void *, struct desktop_input_device *, size_t capacity);
  bool settings_waiting; // for held keys or buttons, to change what they mean
  uint32_t direct_keyboard_group; // confirmed locked layout across seat pauses
  struct surface *drag_icon;
  void (*sync_focus)(struct seat *);
  bool (*polar_ready)(struct server *, pixman_image_t *);
  bool (*switcher_fallback)(struct seat *);
  // A complete row as one image, or NULL: then nothing was changed. The deck
  // is the caller's. Unset for renderers that cannot draw one; without a row
  // it frees what it holds.
  pixman_image_t *(*card_row)(struct server *, void *deck, const struct native_card_row *);
  // Optional atomic presenter: failure publishes nothing.
  bool (*switcher_row)(struct server *, const struct native_card_row *);
  // Set while a row shows. A window in it may have new content.
  void (*switcher_refresh)(struct seat *);
  // Where the frame with a row is: the pointer sees only a row on the display.
  void (*switcher_frame)(struct seat *, enum row_stage, unsigned head);
  // The renderer failed: the row must go before anything is shown.
  void (*switcher_lost)(struct seat *);
  bool (*switcher_tick)(struct seat *);
  // Whether an outside dock may change windows now, and bring one up with the
  // keyboard, from its workspace if need be.
  bool (*dock_allowed)(struct seat *, struct wl_client *);
  void (*show_window)(struct seat *, struct surface *, struct wl_client *);
  struct workspace_request (*ask_workspace)(struct seat *, uint32_t id, struct wl_client *);
  void (*show_workspace)(struct seat *, struct workspace_request, struct wl_client *);
  const struct dock_hooks *docks; // null until a client asks for windows or workspaces
  bool (*switcher_valid)(struct seat *);
  // Seat-owned IME overlay ordering, absent from headless/nested backends.
  bool (*ime_order)(struct server *);
  struct wl_event_source *ime_refresh_idle;
  bool ime_dirty;
  void (*show_window_menu)(struct surface *, struct wl_client *, struct wl_resource *, uint32_t serial, int x, int y);
  bool (*allow_popup)(struct surface *, struct wl_resource *, uint32_t);
  void (*begin_grab)(struct surface *, struct wl_resource *, uint32_t serial, uint32_t edges);
  /* The same for an X11 window, whose request names no press; or ends it. */
  void (*x11_grab)(struct surface *surface, uint32_t edges, bool cancel);
  bool (*publish)(struct server *);
  void (*causal_repaint)(struct server *); // opt-in applied-scene entry timestamp
  void (*causal_origin)(struct server *, uint32_t site, uint32_t detail);
  uint32_t causal_origin_site, causal_origin_detail; /* consumed at repaint entry */
  void (*causal_transaction)(struct server *, uint64_t ready_ns);
  bool (*request_frame)(struct server *);
  bool (*defer_render)(struct server *);
  bool (*render_direct)(struct server *);
  void (*gpu_ready)(struct server *);
  bool gpu_pending;
  struct wl_event_source *frame_timer, *render_idle;
  bool (*sample_ready)(pixman_image_t *image);
  uint32_t frame_pending; // Output bits awaiting callback pacing.
  bool batch_frames;
  uint32_t presentation_clock;
  struct wl_event_source *pacing_timer;
  uint64_t pacing_deadline, barrier_serial;
};

bool compose_window(struct surface *, pixman_image_t *, struct rediwm_snap);
uint32_t frame_time_ms(void);
void ready(struct server *server);
void repaint(struct server *server);
bool desktop_switcher_draw(struct server *, struct rediwm_snap, const struct desktop_window *,
                           size_t count, size_t total, size_t selected);
void desktop_switcher_hide(struct server *);
void desktop_switcher_label_changed(struct server *);
void desktop_layout_finish(struct server *server);
void desktop_layout_sync(struct server *server);
void software_frame(struct server *server);
bool render_layout_scene(struct server *);
void snap_preview_sync(struct server *);
void snap_preview_finish(struct server *);
int run_server(const char *socket, const struct native_output *backend);

// Region and position hints travel with the commit that captures them.
struct pointer_rules {
  unsigned refs;
  uint64_t generation;
  bool limited, hint;
  wl_fixed_t x, y;
  pixman_region32_t region;
};

struct pointer_rules *rules_ref(struct pointer_rules *);
void rules_drop(struct pointer_rules *);

// A synchronized commit owns all the state it captured, including the
// child updates that were queued at the time of that commit.
struct pacing {
  uint64_t target;
  bool timed, set, wait;
};

struct surface_hints {
  bool tearing;
  uint32_t content; /* enum wp_content_type_v1_type */
};

struct update {
  struct pacing pacing;
  struct wl_list frames, placements, feedback, queue;
  struct surface *owner;
  struct pointer_rules *rules;
  struct window_state window;
  struct layer_state layer;
  struct color_signal color;
  uint64_t xserial;
  int32_t dx, dy;
  bool attached;
  pixman_image_t *image;
  pixman_transform_t matrix;
  struct rediwm_source_box source;
  enum wl_output_transform transform;
  pixman_region32_t input;
  pixman_region32_t *opaque_region; /* owned snapshot of the committed opaque-region request */
  int width, height;
  int client_width, client_height;
  int32_t buffer_scale;
  uint32_t opacity;
  struct surface_hints hints;
  bool limited, dirty;
};

// Scene leaves may belong to a client or to the compositor itself.
struct scene_view {
  uint64_t image_serial, compared_serial;
  float smoke_phase; /* zero absent, otherwise 1 + drift angle */
  struct rediwm_snap changed_pixels;
  // The immediate predecessor had a successful owned GLES upload. Evidence
  // only: this does not grant ownership or authorize mutating that texture.
  bool upload_predecessor;
  /* A compositor-owned menu image has physical pixels, not logical pixels. */
  bool physical_raster;
  /* A shell menu on its way out: a picture that takes no input. */
  bool passive;
  struct wl_list link;
  struct surface *surface;
  // Shell preview leaves are not client surfaces. The retained preview slot
  // owns a source-destroy listener and its own committed-image reference.
  bool preview_layer;
  struct surface *preview_source;
  pixman_transform_t preview_matrix;
  struct rediwm_buffer *buffer;
  struct rediwm_item item;
  /* Optional clip owned by a compositor leaf's presenter; never a client
   * request. The owner retains it through collection/render and clears it
   * before destruction. It is ignored while the session is locked. */
  const struct rediwm_clip *shell_clip;
  struct native_backdrop backdrop; /* logical pixels */
  struct rediwm_snap box;
  pixman_image_t *mask;
  uint32_t outputs, visible_outputs;
  unsigned primary;
  /* Drawn away for a peek at the desktop; a capture of the window goes on. */
  bool peeked;
  float own_opacity;
};

/* Output-pixel projection of the shared frame clip. A positive sector
 * outer radius selects analytic annular coverage instead of rounded corners. */
struct native_frame_clip {
  struct rediwm_snap box;
  float radius;
  struct rediwm_pass_sector sector;
  float sector_height, sector_border, sector_color[4];
  /* Owned, relative to box. History must not borrow a live frame's points. */
  int poly_count;
  float poly[REDIWM_POLY_MAX + 1][2]; /* shader closing vertex */
};

// A scene leaf contributes one clipped draw per intersected physical
// output. Input, popup geometry and the scene itself stay logical.
struct scene_draw {
  struct scene_view *view;
  unsigned head;
  struct surface_layout source;
  struct rediwm_snap target;
  struct native_frame_clip frame_clip;
  struct native_backdrop backdrop; /* output pixels */
};

void cull_covered(struct server *);
unsigned pacing_head(const struct scene_view *);
void replace_image(struct scene_view *, pixman_image_t *);
struct rediwm_snap shell_physical_source(struct rediwm_snap clip, int logical_width, int logical_height, int physical_width, int physical_height);
void image_changed(void *, struct rediwm_buffer *, const pixman_region32_t *);
struct rediwm_snap full_frame(const struct server *);
struct rediwm_snap frame_damage(struct server *);
bool backdrop_supported(const struct server *);
bool draw_intersects(const struct scene_draw *, struct rediwm_snap area);

/* What a window does as part of a tab group. Null without a titlebar host. */
struct tab_host {
  const struct surface *(*front)(const struct surface *); /* the shown window of a hidden member's group */
  void (*orphan)(struct surface *); /* the surface is being destroyed */
  void (*unmapped)(struct surface *); /* before its role is reset */
  bool (*place)(struct surface *); /* a new window; false if not a torn-off tab's */
  void (*mapped)(struct surface *);
  void (*show)(struct surface *); /* a hidden member is activated */
  bool (*close)(struct surface *); /* false if it is in no group */
  void (*on_top_changed)(struct surface *);
  void (*committed)(struct surface *); /* a hidden member has new content */
};

/* The strip segment a window was snapped into, and the column it left for it.
 * Classic's strip_slot and strip_column_return. Holds only on `workspace` and
 * `output`; keys are strip keys, which a tab group keeps. */
struct strip_return {
  uint32_t slot; /* snap_model.Tile + 1, or 0 */
  uint32_t workspace, output;
  bool column, vertical, after; /* the rest is set for a column only */
  double width;
  uint64_t previous, next, partner; /* 0 is none */
};

struct surface {
  struct wl_resource *fifo, *commit_timer;
  struct pacing pending_pacing;
  uint64_t barrier, armed_ns;
  struct server *server;
  struct wl_list link, frames, committed_frames, submitted_frames;
  unsigned submitted_head;
  // Preview-only frame pacing; never advertised as output membership.
  uint32_t preview_visible_outputs;
  struct scene_view visual;
  struct wl_list pending_feedback, feedback;
  struct wl_list children, pending_link, placements;
  struct rediwm_tree *tree;
  struct surface *parent, *root, *owner;
  void *foreign_parent; /* the xdg-foreign import that gave the owner */
  struct wl_resource *dialog;
  bool modal;
  struct wl_resource *decoration;
  /* xdg modes: what the client asked for and was last told, or zero. */
  uint32_t decoration_request, decoration_mode;
  uint32_t decoration_offered; /* enum decoration, of the last configure */
  struct wl_resource *kde_decoration;
  uint32_t kde_request, kde_mode;
  /* native_titlebar_tabs.Tabs and native_tab_group.TabGroup */
  void *titlebar_tabs, *tab_group;
  bool tab_hidden; /* behind another member of its tab group */
  uint64_t tile_key; /* its leaf in the automatic layout; zero until placed */
  struct popup popup;
  struct wl_resource *subsurface;
  struct sync_surface *sync;
  struct update *cached;
  int32_t pending_x, pending_y;
  bool synchronized, pending_above, was_child, children_dirty;
  struct wl_resource *base, *shell, *role, *top, *pending;
  struct wl_listener buffer_destroy;
  char *app_id, *title;
  uint64_t map_id, last_active, focus_order;
  uint8_t window_sound;
  uint32_t workspace_id;
  struct layer *layer;
  bool layer_role;
  struct color_signal color, pending_color;
  struct wl_resource *fractional;
  uint32_t preferred_scale;
  struct wl_resource *color_control;
  struct wl_list color_feedback;
  uint64_t preferred_color_id;
  pixman_image_t *converted;
  pixman_transform_t source_matrix;
  struct wl_resource *xrole;
  uint64_t pending_xserial, xserial;
  struct xwindow *xwindow;
  bool xwayland, x_unmanaged;
  bool x_frameless; /* its Motif hints ask for neither border nor title */
  int32_t x_pid; /* as the X11 client says, or zero */
  int client_width, client_height;
  bool attached, constructed, blocked, cursor_role, drag_role, lock_role, committed;
  bool ime_role, ime_visible;
  void *ime_popup;
  void (*ime_popup_gone)(struct surface *);
  struct wl_resource *lock_surface;
  struct output_head *lock_head;
  struct rediwm_snap lock_size;
  void (*cursor_commit)(struct surface *, int32_t dx, int32_t dy);
  enum { INITIAL, CONFIGURED, ACKED } phase;
  struct wl_array serials;
  struct window_state pending_window, window;
  uint32_t debug_configure_serial, debug_applied_ack_serial;
  struct rediwm_snap restore, automatic_box;
  struct window_restore_drag drag_restore;
  uint64_t manual_snap_output;
  struct half_placement manual_half;
  uint32_t automatic_edges, automatic_output;
  /* The side that the handle between two tiles moves: the frame is at
   * `automatic_box` before the client answers. 0 for none. */
  uint32_t staged_edge;
  bool staged_settling; /* released: until the client has answered */
  struct strip_return strip_return;
  bool automatic_floating, automatic_override;
  uint32_t strip_output; /* identity of the only display a strip window is on, or 0 */
  uint32_t window_rules, open_focus_rule;
  uint64_t appearance_id;
  void *dim_motion;
  float dim_target, frame_dim, frame_opacity;
  int8_t always_on_top; /* the user's choice over the rules: 1 on, -1 off */
  struct window_open_rules open_rules;
  bool maximized, fullscreen, minimized;
  bool desktop_hidden, desktop_focus; /* native_show_desktop.zig: hidden by it, and the keyboard was here */
  uint32_t tile; /* 0 is floating; otherwise snap_model.Tile + 1 */
  uint32_t maximize_tile; /* the tile a maximized window goes back to */
  struct output_head *fullscreen_head;
  int32_t dx, dy;
  pixman_image_t *latest;
  int32_t pending_scale, pending_transform, committed_buffer_scale;
  struct wl_resource *viewport, *alpha_modifier;
  uint32_t opacity, pending_opacity;
  struct wl_resource *tearing_control, *content_type;
  struct surface_hints hints, pending_hints;
  uint64_t pictures; /* new ones so far, on it and its subsurfaces */
  struct surface_layout view;
  bool geometry_dirty;
  struct constraint *constraint;
  uint64_t constraint_generation;
  struct pointer_rules *pointer_rules, *pending_rules;
  pixman_region32_t input, pending_input;
  pixman_region32_t *opaque_region, *pending_opaque_region; /* owned; NULL means empty */
  bool limited, pending_limited;
};

bool init_viewporter(struct server *server);
bool pixel_mapping(enum wl_output_transform transform, int width, int height,
                   struct rediwm_source_box view, int dest_width, int dest_height,
                   pixman_transform_t *matrix, struct rediwm_source_box *crop);
bool resolve_geometry(struct surface *surface, struct update *update);
bool init_subcompositor(struct server *server);

#ifdef REDIWM_NATIVE_XWAYLAND
extern void native_x11_geometry(struct rediwm_snap *box, double factor, bool to_x);
void xwm_refresh_scale(struct server *server);
bool xwm_init(struct server *server);
void xwm_finish(struct server *server);
void xwm_associate(struct surface *surface);
void xwm_mapped(struct surface *surface);
void xwm_set_minimized(struct surface *surface, bool minimized);
void xwm_commit_mode(struct surface *surface);
bool xwm_geometry_settled(struct surface *surface);
void xwm_reconfigure(struct surface *surface);
bool xwm_toggle_mode(struct surface *surface, bool fullscreen);
bool xwm_layout_blocked(struct surface *surface);
bool xwm_apply_snap(struct surface *surface, uint32_t tile, bool maximize);
/* A floating window's client box, in the layout. */
void xwm_move(struct surface *surface, int32_t x, int32_t y);
void xwm_resize(struct surface *surface, struct rediwm_snap box, uint32_t edges);
/* Where a window that is maximized or in a tile floats again. */
bool xwm_floating(struct surface *surface, struct rediwm_snap *box);
void xwm_set_floating(struct surface *surface, struct rediwm_snap box);
/* The client gave it a position before it was shown. */
bool xwm_position_asked(const struct surface *surface);
const char *xwm_instance(const struct surface *surface);
void xwm_forget(struct surface *surface);
void xwm_focus(struct server *server, struct surface *target);
void xwm_close(struct surface *surface);
void xwm_force_close(struct surface *surface);
#endif
void map_content(struct surface *surface);
bool tree_init(struct surface *surface);
void tree_resume(struct server *server);
uint64_t frame_time_ns(void);
bool pacing_init(struct server *);
void pacing_arm(struct surface *);
uint64_t pacing_target(struct update *, uint64_t now);
void pacing_schedule(struct server *, uint64_t deadline);
uint64_t pacing_ticket(struct server *, unsigned head);
void pacing_latched(struct server *, unsigned head, uint64_t serial);
void tree_cancel(struct surface *surface);
void tree_destroy(struct surface *surface);
void tree_commit(struct surface *surface, bool dirty);
bool tree_geometry_pending(struct surface *);
void tree_stack(struct server *server);
bool surface_local(struct surface *, wl_fixed_t, wl_fixed_t, bool, wl_fixed_t *, wl_fixed_t *);
struct scene_view *scene_view_at(struct server *, wl_fixed_t, wl_fixed_t, wl_fixed_t *, wl_fixed_t *);
struct surface *surface_at(struct server *, wl_fixed_t, wl_fixed_t, wl_fixed_t *, wl_fixed_t *);
void discard_frames(struct wl_list *frames);
void schedule_callbacks(struct server *server);
void submit_frames(struct server *server, unsigned head);
void complete_frames(struct server *server, unsigned head, bool presented);
void append_list(struct wl_list *destination, struct wl_list *source);
void frame_ready(struct server *server);

void resource_gone(struct wl_resource *resource);
struct wl_resource *create_version(struct wl_client *client, uint32_t id, uint32_t version,
                                   const struct wl_interface *interface,
                                   const void *requests, void *data, wl_resource_destroy_func_t gone);
struct wl_resource *create_resource(struct wl_client *client, uint32_t id,
                                    const struct wl_interface *interface,
                                    const void *requests, void *data, wl_resource_destroy_func_t gone);
void destroy_request(struct wl_client *client, struct wl_resource *resource);
bool init_pixels(struct server *server);
bool init_hints(struct server *server);
pixman_image_t *snapshot(struct wl_client *client, struct wl_resource *resource);
void apply_opacity(struct surface *surface, uint32_t opacity);

bool init_presentation(struct server *server, uint32_t clock);
void discard_feedback(struct wl_list *list);
void discard_samples(struct wl_list *list, bool resubmitting);
bool sample_feedback(struct server *server, struct wl_list *list, unsigned head);
void presented(struct server *server, struct wl_list *list, uint32_t seconds_hi, uint32_t seconds_lo,
               uint32_t ns, uint32_t refresh, uint32_t seq_hi, uint32_t seq_lo, uint32_t flags);
void snapshot_presented(struct server *server);

bool security_init(struct server *);
void security_finish(struct server *);
bool foreign_init(struct server *);
bool foreign_manager_init(struct server *);
bool workspace_manager_init(struct server *);
void foreign_sync(struct server *);

struct desktop_host;
bool desktop_configure(struct server *server, const struct desktop_host *host);
void desktop_motion(struct server *server, double x, double y, bool inside);
void desktop_changed(struct server *server);
void desktop_animation_presented(struct server *server, unsigned head);
void desktop_finish(struct server *server);

void desktop_windows_changed(struct server *server);
void desktop_order(struct server *server);
bool desktop_panel_motion(struct server *server, double x, double y, bool inside);
enum desktop_scene_hit_kind { DESKTOP_HIT_OTHER, DESKTOP_HIT_BACKGROUND, DESKTOP_HIT_PANEL, DESKTOP_HIT_MENU };
enum desktop_scene_hit_kind desktop_scene_hit_kind(const struct server *, const struct scene_view *);
void window_minimize(struct surface *surface);
