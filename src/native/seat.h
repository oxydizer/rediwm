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
  struct surface *target;
  struct rediwm_snap initial, requested;
  uint32_t edges;
  bool restore_mode, restore_started, interactive, moved;
};

enum { NATIVE_SWITCHER_MAX_WINDOWS = 128 };
struct native_switcher {
  uint64_t ids[NATIVE_SWITCHER_MAX_WINDOWS];
  uint64_t origin_id, layout_revision;
  uint32_t count, selected, trigger, workspace, head, scale;
  struct rediwm_snap area, work;
  bool origin_desktop;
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
  struct grab grab;
  struct data_drag *transfer;
  bool consumed_escape;
  int keymap;
  uint32_t format, size, depressed, latched, locked, group;
  int32_t rate, delay;
  struct wl_array keys;
  struct clipboard clipboard, primary;
  struct wl_list watches, inhibitors;
  bool inhibited;
  struct activation activation;
  struct pointer_protocols protocols;
  struct wl_list gestures;
  struct cursor cursor;
  struct touch touch;
  struct text_relay text;
  uint32_t input_serials[INPUT_HISTORY];
  unsigned input_next, input_count, primary_count;
  bool dismiss_grab, scrolling;
  int32_t wheel_remainder[2];
  int32_t panel_v120;
  uint64_t selection_id, selection_generation;
};

extern const struct wl_pointer_listener seat_pointer_events;
extern const struct wl_keyboard_listener seat_keyboard_events;
extern const struct wl_touch_listener seat_touch_events;
void seat_capabilities(struct seat *, uint32_t flags);
void seat_activate_window(struct seat *, struct surface *);
void seat_motion(void *, struct wl_pointer *, uint32_t, wl_fixed_t, wl_fixed_t);
void seat_button(void *, struct wl_pointer *, uint32_t, uint32_t, uint32_t, uint32_t);
void seat_reset_scroll(struct seat *);
void seat_reset_serials(struct seat *);
bool seat_take_serial(struct seat *, struct wl_client *, uint32_t serial, enum serial_use);
enum seat_gesture { GESTURE_SWIPE, GESTURE_PINCH, GESTURE_HOLD };
bool gestures_init(struct seat *);
void gestures_leave(struct seat *, struct surface *target);
void gesture_begin(struct seat *, enum seat_gesture, uint32_t time, uint32_t fingers);
void gesture_update(struct seat *, uint32_t time, wl_fixed_t dx, wl_fixed_t dy, wl_fixed_t scale, wl_fixed_t rotation);
void gesture_end(struct seat *, uint32_t time, bool cancelled);
bool idle_init(struct seat *);
void idle_activity(struct seat *);
void idle_sync(struct seat *);
bool seat_init(struct server *server);
void seat_bind_parent(struct seat *seat, struct wl_registry *registry, uint32_t name, uint32_t version);
void seat_remove_parent(struct seat *seat, uint32_t name);
void seat_desktop_ready(struct seat *seat);
void seat_finish(struct seat *seat);
