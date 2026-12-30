#pragma once
#include "server.h"

#include "cursor.h"
#include "touch.h"
#include "text_input.h"
#include "clipboard.h"
#include "activation.h"
#include "pointer.h"

enum { INPUT_HISTORY = 32 };
enum serial_use { INPUT_ACTION, PRIMARY_SELECTION };
struct grab {
  struct surface *target, *peer;
  struct rediwm_snap initial, requested;
  struct half_placement half, peer_half;
  struct rediwm_snap peer_initial;
  uint32_t edges;
  bool restore_mode, restore_started, interactive, moved, pair_sent, pair_visual_refused;
  bool divider; /* between automatic tiles; the layout holds the split */
  bool paired; /* that divider is the handle between two tiles of a strip */
  bool arrange; /* a tile or column on its way to another place */
  bool x11_asked; /* begun by the window's X11 client, which may cancel it */
  uint32_t rim_button; /* a Border segment is held, not yet a move: its button */
  struct move_seam_state seam;
};

/* A press that a client got, and where the pointer went while it was held. */
struct press_track {
  uint64_t window; /* map ID of its root */
  uint32_t button; /* 0 once it is up */
  wl_fixed_t left, top, right, bottom;
};

enum { NATIVE_SWITCHER_MAX_WINDOWS = 128 };
struct native_switcher {
  uint64_t ids[NATIVE_SWITCHER_MAX_WINDOWS];
  uint64_t origin_id, layout_revision;
  uint32_t count, selected, trigger, workspace, head, scale;
  struct rediwm_snap area, work;
  int32_t offset;
  bool origin_desktop, circle_stale;
  void *circle, *flow;
};

struct seat {
  struct server *server;
  struct wl_seat *parent;
  struct wl_pointer *pointer;
  struct wl_keyboard *keyboard;
  uint32_t name, capabilities, observed;
  struct wl_list bindings, pointers, keyboards;
  struct surface *hover, *focus, *selected;
  bool inside, active, desktop_grab, desktop_focus, panel_hover, panel_grab;
  wl_fixed_t x, y, sx, sy;
  unsigned buttons;
  uint32_t presses; /* so far, of any button; also moves on with resetInput */
  uint32_t press_serial;
  uint32_t menu_press_serial, menu_release_serial, menu_release_press_serial;
  uint64_t menu_release_target, xdg_menu_target, xdg_menu_layout_revision;
  uint32_t xdg_menu_head;
  struct rediwm_snap xdg_menu_area, xdg_menu_work;
  uint64_t xdg_menu_keys[12];
  bool xdg_menu_opener_grab;
  struct native_switcher switcher;
  uint64_t switcher_keys[12];
  bool switcher_pointer_grab;
  wl_fixed_t press_x, press_y;
  struct press_track press, last_press;
  struct grab grab;
  /* While queued input is read, a held seam waits for its last motion. */
  bool gather_motion, motion_waiting;
  struct data_drag *transfer;
  bool consumed_escape;
  // Scoped only to synchronous dispatch of a clean menu-owned Enter press.
  bool launcher_enter_dispatch;
  /* Physical left panel press and one synchronous action receipt. */
  bool notification_press, notification_dispatch, notification_hardware;
  int keymap;
  uint32_t format, size, depressed, latched, locked, group;
  int32_t rate, delay;
  struct wl_array keys;
  /* Physical key gestures are independent of delivered client keys. */
  uint64_t gesture_keys[12];
  uint32_t start_tap; /* keycode + 1, zero when cancelled */
  struct clipboard clipboard, primary;
  struct wl_list watches, inhibitors;
  bool inhibited; /* idle, not shortcuts */
  struct wl_list shortcut_inhibitors;
  /* Revoked is only ever an inhibitor of the focused surface. */
  void *shortcuts_active, *shortcuts_revoked;
  /* Asked for over D-Bus, without a surface. */
  bool held_awake;
  struct activation activation;
  struct pointer_protocols protocols;
  struct wl_list gestures; /* clients' objects for them */
  struct cursor cursor;
  struct touch touch;
  struct text_relay text;
  uint32_t input_serials[INPUT_HISTORY];
  unsigned input_next, input_count, primary_count;
  /* One normal-selection grant from an actual same-owner pointer enter. */
  uint32_t selection_enter_serial;
  bool dismiss_grab, band_buttons, scrolling;
  int32_t wheel_remainder[2];
  int32_t panel_v120;
  uint64_t selection_id, selection_generation;
};

extern const struct wl_pointer_listener seat_pointer_events;
extern const struct wl_keyboard_listener seat_keyboard_events;
extern const struct wl_touch_listener seat_touch_events;
void seat_capabilities(struct seat *, uint32_t flags);
void seat_activate_window(struct seat *, struct surface *);
/* 1 handled, 0 unavailable (active grab etc.), -1 absent mapping. */
int seat_focus_window_id(struct seat *, uint64_t id);
void seat_motion(void *, struct wl_pointer *, uint32_t, wl_fixed_t, wl_fixed_t);
void seat_button(void *, struct wl_pointer *, uint32_t, uint32_t, uint32_t, uint32_t);
/* An authorized fixture click is paired within one dispatch. */
bool seat_test_click(struct seat *, uint32_t time, uint32_t code);
void seat_cancel_test_button(struct seat *);
void seat_physical_key(struct seat *, uint32_t time, uint32_t code, uint32_t state, bool genuine);
void seat_reset_scroll(struct seat *);
/* Private fixture axis frame; caller owns authorization and gesture lifetime. */
void seat_test_scroll(struct seat *, uint32_t time, wl_fixed_t dx, wl_fixed_t dy, bool finger, bool stop);
void seat_reset_serials(struct seat *);
bool seat_take_serial(struct seat *, struct wl_client *, uint32_t serial, enum serial_use);
void remember_selection_enter(struct seat *, struct wl_resource *, uint32_t serial);
bool seat_take_selection_enter(struct seat *, struct wl_client *, uint32_t serial);
enum seat_gesture { GESTURE_SWIPE, GESTURE_PINCH, GESTURE_HOLD };
bool gestures_init(struct seat *);
void gestures_leave(struct seat *, struct surface *target);
void gesture_begin(struct seat *, enum seat_gesture, uint32_t time, uint32_t fingers);
void gesture_update(struct seat *, uint32_t time, wl_fixed_t dx, wl_fixed_t dy, wl_fixed_t scale, wl_fixed_t rotation);
void gesture_end(struct seat *, uint32_t time, bool cancelled);
bool idle_init(struct seat *);
bool virtual_pointer_init(struct seat *);
void seat_cancel_buttons(struct seat *);
void idle_activity(struct seat *);
void idle_sync(struct seat *);
bool shortcuts_init(struct seat *);
void shortcuts_sync(struct seat *);
bool shortcuts_revoke(struct seat *);
bool seat_init(struct server *server);
void seat_bind_parent(struct seat *seat, struct wl_registry *registry, uint32_t name, uint32_t version);
void seat_remove_parent(struct seat *seat, uint32_t name);
void seat_desktop_ready(struct seat *seat);
void seat_finish(struct seat *seat);
