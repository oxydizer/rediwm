#pragma once
#include "workspace.h"
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

enum desktop_shortcut { SHORTCUT_NONE, SHORTCUT_NEXT, SHORTCUT_PREVIOUS, SHORTCUT_CLOSE, SHORTCUT_LOCK, SHORTCUT_EMOJI, SHORTCUT_SCREENSHOT_OUTPUT, SHORTCUT_SCREENSHOT_REGION, SHORTCUT_RECORD_SCREEN, SHORTCUT_NOOP, SHORTCUT_START, SHORTCUT_POWER, SHORTCUT_MAXIMIZE, SHORTCUT_FULLSCREEN, SHORTCUT_TILE_LEFT, SHORTCUT_TILE_RIGHT, SHORTCUT_TILE_UP, SHORTCUT_TILE_DOWN, SHORTCUT_FOCUS_LEFT, SHORTCUT_FOCUS_RIGHT, SHORTCUT_FOCUS_UP, SHORTCUT_FOCUS_DOWN, SHORTCUT_SPAWN, SHORTCUT_CUSTOM_COMMAND, SHORTCUT_MONITOR, SHORTCUT_WORKSPACE_NEXT, SHORTCUT_WORKSPACE_PREV, SHORTCUT_LAYOUT_MODE, SHORTCUT_LAYOUT_FLOAT, SHORTCUT_LAYOUT_WORKSPACE, SHORTCUT_LAYOUT_ROTATE, SHORTCUT_LAYOUT_SWAP_LEFT, SHORTCUT_LAYOUT_SWAP_RIGHT, SHORTCUT_LAYOUT_SWAP_UP, SHORTCUT_LAYOUT_SWAP_DOWN, SHORTCUT_LAYOUT_RESIZE_LEFT, SHORTCUT_LAYOUT_RESIZE_RIGHT, SHORTCUT_LAYOUT_RESIZE_UP, SHORTCUT_LAYOUT_RESIZE_DOWN, SHORTCUT_OPEN_LAUNCHER, SHORTCUT_OPEN_START, SHORTCUT_ALWAYS_FLOAT_APP, SHORTCUT_ALWAYS_TILE_APP, SHORTCUT_FORGET_APP, SHORTCUT_TAB_NEXT, SHORTCUT_TAB_PREVIOUS, SHORTCUT_LAYOUT_CONSUME_LEFT, SHORTCUT_LAYOUT_CONSUME_RIGHT, SHORTCUT_LAYOUT_CYCLE_WIDTH, SHORTCUT_RESTORE, SHORTCUT_SHOW_DESKTOP, SHORTCUT_WORKSPACE_SELECT_BASE = 1000, SHORTCUT_WORKSPACE_MOVE_BASE = 1100 };

/* Trusted shell plain-text field, never a password entry. Coordinates
 * are local to the full desktop or the primary output's panel. */
struct desktop_ime_field {
  uint64_t token;
  bool interrupted, panel, caret;
  int x, y, width, height;
};
struct emoji_target { uint64_t map_id, generation; bool terminal, desktop; };

/* The scene below a surface, blurred within its rounded box. Sigma 0: none. */
struct native_backdrop { float sigma, saturation, radius; };

struct panel_box {
  int x, y, width, height;
  int menu_x, menu_y, menu_width, menu_height;
  int work_x, work_y, work_width, work_height;
  int menu_dx, menu_dy; /* the menu's offset while it slides */
  float menu_fade; /* 0: opaque, 1: gone */
  bool menu_retained; /* closing: the last picture moves, nothing is painted */
  int tip_x, tip_y, tip_width, tip_height; /* Start's pointer, over the menu's edge */
  bool repaint_probe; /* input: provenance enabled */
  bool backdrops; /* input: the renderer can blur what is below the menu */
  struct native_backdrop menu_backdrop;
  float smoke_speed; /* zero keeps static smoke */
  bool workspace_smoke; /* input: Vulkan SDR */
  bool single_head_smoke; /* input: single-head ordinary popup */
  /* Borrowed only for this panel step, never callable by a client. */
  void *smoke_context;
  /* Same raster as the ordinary popup. Coordinates for input stay logical. */
  bool (*paint_smoke)(void *, uint32_t *, void *, int width, int height, float density);
  bool panel_material; /* input: eligible GPU panel, outside protected UI */
  struct native_backdrop panel_backdrop;
  float desktop_gone; /* how far the windows are gone for a peek at the desktop */
  uint32_t repaint_detail; /* opt-in panel-step provenance */
  bool menu_physical_raster; /* opt-in Start/launcher, notifications and capture picker; logical box unchanged */
};

struct osd_box { int x, y, width, height; };

enum { NATIVE_POINTER_ID_CAPACITY = 80, NATIVE_OUTPUT_NAME_CAPACITY = 48 };

/* Resolved live Wayland window rules. No client-side pin request. */
enum desktop_window_rule { DESKTOP_RULE_PINNED = 1, DESKTOP_RULE_FLOAT = 2, DESKTOP_RULE_TILE = 4, DESKTOP_RULE_FOCUS = 8, DESKTOP_RULE_NO_FOCUS = 16 };

/* What the rules say about a window's opening, fixed at its first commit. */
struct window_open_rules {
  char output[NATIVE_OUTPUT_NAME_CAPACITY]; /* empty: no rule */
  bool center, has_x, has_y;
  int32_t x, y; /* from the output's usable area */
  uint32_t width, height; /* zero: no rule */
  int8_t maximized, fullscreen; /* 1 open so, -1 never, 0 as the client asks */
};

#include "../scene_sector.h"
struct desktop_sector {
  struct rediwm_sector arc;
  int32_t x, y, width, height;
  float border_color[4];
  bool background, hub;
  uint32_t member, members, groups, page, workspace, head;
  float arrow, fade, intensity;
};
struct desktop_window {
  const struct desktop_sector *sector;
  uint64_t id;
  const char *title, *app_id;
  bool active, minimized;
  int32_t switcher_offset;
};

struct hdr_limits {
  float white;
  uint16_t peak, minimum, average;
};

struct monitor_settings {
  int width, height, refresh_mhz;
  int x, y;
  uint32_t transform;
  bool enabled, primary, positioned;
  uint8_t vrr; /* off, automatic, always */
  float hdr_white;
};

/* What Settings shows of a display, off or on. `head` is meaningful while
 * enabled. Modes are the usable ones the connector advertises. */
enum { DESKTOP_OUTPUT_MODES = 96 };
struct desktop_output_mode { int width, height, refresh_mhz; };
struct desktop_output_info {
  char name[48];
  bool enabled, hdr_supported, hdr_active;
  bool vrr_supported, vrr_active, vrr_needs_modeset;
  uint32_t head, scale, transform;
  int x, y, logical_width, logical_height;
  int width, height, refresh_mhz;
  int physical_width, physical_height;
  char vendor[4], model[16], serial[16]; /* empty if the display does not say */
  bool has_preferred;
  uint32_t mode_count, preferred_mode;
  struct desktop_output_mode modes[DESKTOP_OUTPUT_MODES];
};
/* What a display tool asks for, of every display. What it leaves out stays. */
struct desktop_output_change {
  char name[48];
  bool enabled, has_mode, has_position, has_transform, has_scale, has_adaptive_sync, adaptive_sync;
  struct desktop_output_mode mode; /* any rate if that is zero */
  int x, y;
  uint32_t transform;
  double scale;
};
/* How the host asks about an accepted change, and ends it. */
struct desktop_outputs_reply {
  bool (*wanted)(uint64_t ticket); /* before anything is changed */
  bool (*present)(uint64_t ticket); /* outputs_presented follows if true */
  void (*finished)(uint64_t ticket, bool success);
};
enum desktop_outputs_result {
  OUTPUTS_UNCHANGED, OUTPUTS_APPLIED,
  /* The displays are off: put the previous settings back and apply again. */
  OUTPUTS_REFUSED,
  /* Nobody to ask now: another session is in front, or a parent decides. */
  OUTPUTS_UNAVAILABLE
};

// The input adapter receives a keymap reference and borrows the arrow pixels.
struct input_settings {
  void *keymap;
  int rate, delay;
  const uint32_t *arrow;
  int width, height, hotspot_x, hotspot_y;
};

/* One theme image, valid until the next input_settings. `density` is output
   pixels for each of its pixels, so every scale shows the same size. */
enum { CURSOR_SCALE_UNIT = 120 };
struct cursor_picture {
  const uint32_t *pixels;
  int width, height, hotspot_x, hotspot_y;
  double density;
};

// Fixed-size, owned key with room for pointer-v1: and a SHA-256 hex digest.
// An empty key deliberately inherits the global defaults.
struct pointer_info {
  char id[NATIVE_POINTER_ID_CAPACITY];
  bool touchpad;
};

struct touch_info {
  char id[NATIVE_POINTER_ID_CAPACITY];
  char reported_output[NATIVE_OUTPUT_NAME_CAPACITY];
  bool reported;
};

enum desktop_tap_map { DESKTOP_TAP_MAP_DEFAULT, DESKTOP_TAP_MAP_LRM, DESKTOP_TAP_MAP_LMR, DESKTOP_TAP_MAP_LRN };
enum desktop_tap_drag_fingers { DESKTOP_TAP_DRAG_DEFAULT, DESKTOP_TAP_DRAG_SINGLE, DESKTOP_TAP_DRAG_SINGLE_TWO, DESKTOP_TAP_DRAG_SINGLE_TWO_THREE };
struct pointer_settings {
  double speed;
  bool natural_scroll, left_handed, tap, tap_drag, disable_while_typing, click_lock;
  bool strict_disable_while_typing;
  enum desktop_tap_map tap_map;
  enum desktop_tap_drag_fingers tap_drag_fingers;
};

// The host retains its App and worker until the Wayland loop returns.
struct x11_settings {
  double scale;
  char resources[256];
  size_t length;
};

/* The work area. The menu opens below an anchor of anchor_height, or above it. */
struct desktop_window_menu_geometry { uint32_t head; int32_t x, y, width, height, anchor_height; bool grid; };
/* Where window `id` is now; false once it is gone. */
bool desktop_window_area(void *server, uint64_t id, struct desktop_window_menu_geometry *);

enum desktop_switcher_navigation {
  SWITCHER_STAY, SWITCHER_DISMISS, SWITCHER_ACCEPT, SWITCHER_LEFT, SWITCHER_RIGHT, SWITCHER_UP, SWITCHER_DOWN,
  SWITCHER_ACTION_MASK = 15, SWITCHER_ABOVE = 16, SWITCHER_ABOVE_REVERSE = 32
};
enum desktop_switcher_modifier { SWITCHER_ALT = 1, SWITCHER_CTRL = 2 };

enum startup_step { STARTUP_SEAT_OPEN, STARTUP_SEAT_ACTIVE, STARTUP_FIRST_FRAME, STARTUP_WALLPAPER, STARTUP_SESSION_READY };

/* Only internal shell consumers use this metadata; no pixels or client IPC. */
struct desktop_preview_card {
  uint64_t id;
  int32_t x, y, width, height;
  struct { int32_t x, y, width, height; } shown; /* the part in view; menu cards only */
};

/* Scrolling: a new column's width, when the view moves, the direction of a
 * display's strips, and the widths a shortcut steps through. */
enum desktop_strip_center { STRIP_CENTER_NEVER, STRIP_CENTER_ON_OVERFLOW, STRIP_CENTER_ALWAYS };
enum desktop_strip_direction { STRIP_AUTO, STRIP_HORIZONTAL, STRIP_VERTICAL };
struct desktop_strip_preferences {
  double width, widths[8];
  double pan_speed; /* the view's way for a finger's */
  uint32_t width_count;
  bool border_seams; /* tiles leave a gutter for the handle between them */
  enum desktop_strip_center center;
  enum desktop_strip_direction direction;
};

/* Explicit retained shell viewports only, never a generic client target. */
enum desktop_kinetic_panel {
  REDIWM_KINETIC_PANEL_START = 1,
  REDIWM_KINETIC_PANEL_NOTICES = 2,
};
struct desktop_kinetic_target {
  uint64_t popup, tree, geometry;
  uint32_t panel;
  /* Logical pixels, even when a popup uses scaled design coordinates. */
  double offset;
};

struct desktop_host {
  void *context;
  /* Optional. May come again when a session returns. */
  void (*startup)(void *context, enum startup_step step);
  int xwayland_fd, wm_fd, ready_fd;
  void (*x11_settings)(void *context, uint32_t highest, struct x11_settings *settings);
  bool (*start_x11)(void *context, int *sockets);
  bool (*x11_display)(void *context, const char *number);
  size_t clipboard_limit;
  // Takes ownership of fd and copies bytes before returning.
  void (*clipboard_send)(void *context, const uint8_t *bytes, size_t length, int fd);
  /* Retire seat-owned desktop sources before the host is destroyed. */
  void (*clipboard_retire)(void *context);
  bool startup_locked;
  void (*gpu_started)(void *context, bool success);
  void (*gpu_wait)(void *context, bool pending);
  bool (*session_ready)(void *context);
  void (*guard_key)(void *context, uint32_t code);
  bool (*guard_paint)(void *context, uint32_t *pixels, int width, int height);
  void (*polkit_key)(void *context, void *xkb_state, uint32_t code);
  bool (*vault_shortcut)(void *context, void *xkb_state, uint32_t code);
  void (*polkit_cancel)(void *context);
  void (*guard_clear)(void *context);
  void (*lock_covered)(void *context);
  void (*announce_lock)(void *context, bool locked);
  int (*start)(void *context, void *loop, void *server);
  void (*stop)(void *context);
  bool (*allow_global)(void *context, const char *engine, const char *app, const char *name);
  void (*monitor_settings)(void *context, const char *name, struct monitor_settings *settings);
  uint32_t (*output_scale)(void *context, const char *name, int width, int height, int width_mm, int height_mm);
  /* Fills the display's gamma table. False: leave the display as it is.
   * Optional. */
  bool (*output_gamma)(void *context, const char *name, uint32_t size, uint16_t *r, uint16_t *g, uint16_t *b);
  bool (*input_settings)(void *context, struct input_settings *settings);
  /* A cursor-shape-v1 shape for an output scale, in 120ths. Optional. */
  bool (*cursor_shape)(void *context, uint32_t shape, uint32_t scale, struct cursor_picture *result);
  void (*pointer_info)(void *context, void *device, struct pointer_info *info);
  void (*pointer_settings)(void *context, const char *id, bool touchpad, struct pointer_settings *settings);
  double (*pointer_multiplier)(void *context, double dx, double dy);
  void (*touch_info)(void *context, void *device, struct touch_info *info);
  bool (*touch_output)(void *context, const char *id, char *name, size_t capacity);
  /* Outputs, input devices or workspaces changed. Optional; only a note. */
  void (*state_changed)(void *context);
  /* Optional. False if it can not be. Without `reply` that is all. Else the
   * displays are changed and saved, all or none, and `reply` hears of it. */
  bool (*change_outputs)(void *context, const struct desktop_output_change *, size_t count,
                         const struct desktop_outputs_reply *reply, uint64_t ticket);
  void (*outputs_presented)(void *context, uint64_t ticket, bool all);
  void (*window_wait_changed)(void *context);
  // Private opt-in observation only; never an output render obligation.
  uint64_t (*frame_wait_submitted)(void *context, unsigned head);
  void (*frame_wait_presented)(void *context, uint64_t ticket, unsigned head);
  /* Accepted synchronous rendered modeset; not a frame-wait event. */
  void (*wallpaper_modeset)(void *context, unsigned head);
  bool (*step)(void *context, int width, int height, bool wake, int *delay);
  bool (*paint)(void *context, uint32_t *pixels);
  void (*motion)(void *context, double x, double y, bool inside);
  void (*button)(void *context, uint32_t code, bool pressed);
  void (*keymap)(void *context, int fd, uint32_t size);
  void (*modifiers)(void *context, uint32_t depressed, uint32_t latched, uint32_t locked, uint32_t group);
  void (*repeat)(void *context, int rate, int delay);
  uint32_t (*window_gap)(void *context);
  void (*strip_preferences)(void *context, const char *output, struct desktop_strip_preferences *preferences);
  bool (*snap_to_edges)(void *context);
  bool (*allow_tearing)(void *context); /* in games; optional */
  bool (*float_app)(void *context, const char *app_id);
  /* The user's saved choice for the app: 1 floats, -1 tiles, 0 none. */
  int (*float_choice)(void *context, const char *app_id);
  /* Saves that choice in the background, then applies it. */
  void (*save_float_choice)(void *context, const char *app_id, uint64_t window, int choice);
  uint32_t (*window_rules)(void *context, const char *app_id, const char *title, bool dialog);
  void (*window_open_rules)(void *context, const char *app_id, const char *title, bool dialog, struct window_open_rules *out);
  int (*shortcut)(void *context, uint32_t key);
  /* Genuine depressed Alt/Ctrl, not IME virtual echo or latched modifiers. */
  uint32_t (*switcher_modifiers)(void *context);
  bool (*switcher_label)(void *, const struct desktop_window *, int width, uint32_t *pixels, int pixel_width, int pixel_height, float scale);
  bool (*switcher_flow)(void *, int64_t *, float *, float *, float *, float *);
  bool (*switcher_circle)(void *, int64_t *now, float *base, float *accent, bool *background);
  int32_t (*switcher_sample)(void *, uint32_t selected, bool opening, bool *moving);
  int (*switcher_navigation)(void *context, uint32_t key);
  /* Actual keymap Logo modifier, for compositor-owned window moves. */
  bool (*move_modifier)(void *context);
  /* Synchronous borrowed labels; no client image or preview capture. */
  bool (*switcher_hub)(void *, const struct desktop_window *, size_t, int, uint32_t *, int, int, float);
  bool (*switcher_paint)(void *context, const struct desktop_window *rows, size_t count,
                         size_t total, size_t selected, int width, int height, uint32_t *pixels);
  bool (*shell_shortcut)(void *context, int action);
  /* On press: arm only an unbound lone Super. On release: toggle Start. */
  bool (*super_tap)(void *context, uint32_t code, bool pressed);
  bool (*launch_shortcut)(void *context, uint32_t key, int action);
  bool (*ime_field)(void *context, struct desktop_ime_field *field);
  void (*ime_clear)(void *context, uint64_t token);
  void (*ime_apply)(void *context, uint64_t token, const uint8_t *preedit, size_t preedit_len,
                    int32_t cursor, const uint8_t *commit, size_t commit_len);
  bool (*ime_offer)(void *context, uint64_t token, uint32_t code);
  void (*ime_key)(void *context, uint64_t token, uint32_t code, uint32_t depressed,
                  uint32_t latched, uint32_t locked, uint32_t group);
  /* Hardware audio and backlight keys may be handled even while a shell menu has focus. */
  bool (*audio_key)(void *context, uint32_t key);
  bool (*media_key)(void *context, uint32_t key);
  /* An app rang the bell; hardware was plugged in or out during this session. */
  void (*system_bell)(void *context);
  void (*device_changed)(void *context, bool plugged);
  void (*window_sound)(void *context, uint8_t cue);
  bool (*emoji_open)(void *context, const struct emoji_target *target);
  bool (*capture_open)(void *context, uint32_t head, bool picker);
  bool (*recording_toggle)(void *context, uint32_t head, bool allow_open);
  void (*key)(void *context, uint32_t key, bool pressed);
  void (*blur)(void *context);
  bool (*panel_step)(void *context, int width, int height, uint64_t revision,
                     struct panel_box *box, int *delay);
  void (*panel_visibility)(void *context, bool visible);
  bool (*panel_paint)(void *context, uint32_t *pixels);
  /* Optional device-density raster; the panel work area remains logical. */
  bool (*panel_paint_physical)(void *context, uint32_t *pixels, int width, int height, float scale);
  bool (*window_grid_enabled)(void *context);
  bool (*window_grid_motion)(void *context, double x, double y, bool initial);
  bool (*show_window_menu)(void *context, uint64_t id, int x, int y, const struct desktop_window_menu_geometry *);
  uint64_t (*xdg_window_menu)(void *context, uint32_t *head);
  void (*dismiss_xdg_window_menu)(void *context);
  bool (*menu_open)(void *context);
  /* Optional nonmodal presentation (notification preview). */
  bool (*menu_visible)(void *context);
  /* A trusted capture picker may cover a fullscreen window. */
  bool (*capture_picker_open)(void *context);
  /* Active capture picker output; ordinary panel menus stay on head zero. */
  uint32_t (*capture_picker_head)(void *context);
  /* Optional premultiplied ARGB scrim behind a modal menu. */
  uint32_t (*menu_scrim)(void *context);
  bool (*menu_paint)(void *context, uint32_t *pixels);
  /* Optional physical-density menu image. Layout and pointer coordinates remain logical. */
  bool (*menu_paint_physical)(void *context, uint32_t *pixels, int width, int height, float scale);
  bool (*menu_tip_paint)(void *context, uint32_t *pixels, int width, int height, float scale);
  /* What the menu shows above its live pictures, as large as the menu. False
   * for nothing. Called right after the menu itself was painted. */
  bool (*menu_overlay_paint)(void *context, uint32_t *pixels, int width, int height, float scale);
  /* Start/Launcher only: return retained painted card slots relative to the menu. */
  size_t (*menu_preview_cards)(void *context, int x, int y, int width, int height,
                               struct desktop_preview_card *out, size_t capacity);
  /* Optional live preview of one taskbar window, on the primary output. The
   * host paints the panel; the shell binds the window's retained pictures
   * inside the card, both in output coordinates. */
  bool (*chip_preview_step)(void *context, struct osd_box *box, int *delay);
  bool (*chip_preview_paint)(void *context, uint32_t *pixels, int width, int height, float scale);
  bool (*chip_preview_card)(void *context, struct desktop_preview_card *out);
  /* Optional independent noninteractive on-screen feedback. */
  bool (*osd_step)(void *context, struct osd_box *box, uint32_t *head, int *delay);
  bool (*osd_paint)(void *context, uint32_t *pixels);
  /* Optional visual sample on a confirmed primary-output presentation. */
  /* Independent noninteractive tooltip, with immediate validity check. */
  bool (*tooltip_step)(void *context, struct osd_box *box, uint32_t *head, int *delay);
  bool (*tooltip_paint)(void *context, uint32_t *pixels);
  bool (*tooltip_visible)(void *context);
  bool (*panel_motion)(void *context, double x, double y, bool inside, bool *changed);
  /* A chip selection: ordinary click toggles; middle press requests close.
   * The seat owns the button pair and revalidates the live mapping. */
  uint64_t (*panel_button)(void *context, uint32_t code, bool pressed);
  bool (*panel_dragging)(void *context); /* a chip follows the pointer */
  bool (*panel_scroll)(void *context, double delta, int32_t discrete);
  bool (*panel_kinetic_target)(void *context, struct desktop_kinetic_target *out);
  bool (*panel_kinetic_scroll)(void *context, const struct desktop_kinetic_target *target, double delta);
  void (*bind)(void *context, void *registry, uint32_t name, const char *interface, uint32_t version);
  void (*attach)(void *context, void *surface);
  void (*unbind)(void *context);
};

int run_kms(int fd, const char *path, const char *socket, const struct desktop_host *host);
int run_nested(const char *parent, const char *socket, const struct desktop_host *host);

bool desktop_hardware_active(void *server);
/* Non-input IPC menu opener: refuses live input grabs, lock and absent seat. */
bool desktop_open_start_menu(void *server, bool launcher);
/* This session has the displays, and is not locked. Unlike the one above, it
 * is also true without a keyboard. */
bool desktop_in_front(void *server);
void desktop_keep_awake(void *server, bool awake);
/* As if there had been input. */
void desktop_note_activity(void *server);
bool desktop_keyboard_group_available(void *server);
bool desktop_set_keyboard_group(void *server, uint32_t group);
bool desktop_pointer_settings_available(void *server);
/* No button, grab or drag that a changed mapping could strand. */
bool desktop_pointer_settings_idle(void *server);
bool desktop_refresh_pointer_settings(void *server);
/* Reads input_settings again: keymap, key repeat and the default cursor. False
 * while a key is held or another session is in front: ask again later. */
bool desktop_refresh_keyboard(void *server);
size_t desktop_outputs(void *server, struct desktop_output_info *out, size_t capacity);
/* Reads monitor_settings and output_scale again and applies them. */
enum desktop_outputs_result desktop_outputs_apply(void *server);
/* The same after a refused change. A display that refuses its mode now gets
 * another one, as at login. */
enum desktop_outputs_result desktop_outputs_restore(void *server);
/* Asks output_gamma again for every display. No frame is drawn. */
void desktop_refresh_gamma(void *server);
enum desktop_gamma_status { GAMMA_NEUTRAL, GAMMA_PENDING, GAMMA_APPLIED, GAMMA_UNSUPPORTED, GAMMA_REJECTED };
struct desktop_gamma { uint32_t size; enum desktop_gamma_status status; };
/* What became of output_gamma's table on a display that is on. Changes nothing.
 * False: nobody here has color tables, or the display is not on. */
bool desktop_gamma_state(void *server, const char *name, struct desktop_gamma *out);
/* Live devices for Settings. Handles are struct libinput_device, borrowed for
 * the call; `token` names the device until it goes. */
struct desktop_input_device {
  uint64_t token;
  void *handle;
  bool touch, touch_mapped;
  bool touch_reported; /* the device itself names a display */
  char id[NATIVE_POINTER_ID_CAPACITY]; /* empty: not editable */
  char output[NATIVE_OUTPUT_NAME_CAPACITY];
};
size_t desktop_input_devices(void *server, struct desktop_input_device *out, size_t capacity);
void desktop_window_rules_refresh(void *server);
void desktop_repaint(void *server);
void desktop_switcher_icon_ready(void *server);
void desktop_session_failed(void *server);
void desktop_session_quit(void *server);
bool desktop_emoji_valid(void *server, const struct emoji_target *target);
bool desktop_emoji_paste(void *server, const struct emoji_target *target, uint32_t code, uint32_t modifiers, uint32_t group);
bool desktop_lock_pending(void *server);
void desktop_request_cover(void *server);
bool desktop_polkit_begin(void *server);
void desktop_polkit_end(void *server);
void desktop_guard_changed(void *server);
void desktop_guard_authenticated(void *server);
bool desktop_clipboard_files(void *server, const uint8_t *uris, size_t length, bool cut);
// -2: the desktop's own file list (or no source); -1: unavailable;
// otherwise a close-on-exec read descriptor owned by the caller.
int desktop_clipboard_paste_files(void *server);
void desktop_clipboard_clear_owned(void *server);
bool desktop_clipboard_text_access(void *server);
bool desktop_clipboard_text(void *server, const uint8_t *bytes, size_t length);
// Internal capture host only. A delayed encoding result cannot replace a
// newer user selection or survive a lock, pause, or newer capture request.
struct capture_clipboard_grant { uint64_t capture_epoch, selection_revision, sequence; };
bool desktop_clipboard_capture_grant(void *server, struct capture_clipboard_grant *grant);
bool desktop_clipboard_capture_png(void *server, const struct capture_clipboard_grant *grant,
                                   const uint8_t *bytes, size_t length);
// Returns a close-on-exec read descriptor or -1; caller owns the descriptor.
int desktop_clipboard_paste_text(void *server);
// Trusted shell capture selection data. Coordinates are output-relative
// logical pixels for a region; zero width/height selects the full output.
// A window token is the monotonically assigned map_id, never a raw pointer.
struct desktop_capture_output {
  uint64_t layout_revision;
  uint32_t head;
  int x, y, width, height;
  int pixel_width, pixel_height;
  char name[48];
};
struct desktop_capture_window { uint64_t id; int x, y, width, height; };
/* Private benchmark host only: locate/move the sole floating glxgears window. */
bool desktop_benchmark_glx(void *server, bool move, bool measure, uint64_t request_ns, int x, int y, struct desktop_capture_window *out);
/* The private connected harness may move only its named disposable fixture. */
bool desktop_benchmark_drag(void *server, uint64_t *token, unsigned action, uint64_t request_ns, int x, int y, struct desktop_capture_window *out);
bool desktop_benchmark_resize(void *server, uint64_t *token, unsigned action, int width, int height, struct desktop_capture_window *out);
/* Private opt-in KMS idle snapshot. Cumulative counters, never a polling timer. */
struct desktop_idle_sample {
  uint64_t repaints, renders, damaged, shell_updates, shell_changes;
  uint64_t shell_timers, shell_workers, shell_idles, short_arms;
  uint64_t publishes, requests, attempts, kept, modesets, failed, queued, completed;
  uint64_t layout_revision;
  uint32_t pending;
};
bool desktop_benchmark_idle(void *server, struct desktop_idle_sample *out);
bool desktop_capture_window_at(void *server, uint32_t head, uint64_t layout_revision, int x, int y, struct desktop_capture_window *out);
struct desktop_capture_request {
  uint64_t id, layout_revision, window;
  uint32_t head;
  int x, y, width, height;
};
// A non-null pixel array belongs to the receiver (C allocator). Pixels are
// tightly packed premultiplied ARGB. Null reports cancellation or failure.
// A rejected request never calls complete; an accepted request calls it once.
typedef void (*desktop_capture_complete_fn)(void *context, uint64_t id,
                                             uint64_t presented_ticket, uint32_t *pixels, uint32_t width, uint32_t height);
size_t desktop_capture_outputs(void *server, struct desktop_capture_output *out, size_t capacity);
bool desktop_capture_request(void *server, const struct desktop_capture_request *request,
                             void *context, desktop_capture_complete_fn complete);
void desktop_capture_cancel(void *server, uint64_t id);
void desktop_capture_picker_retire(void *server);
/* A validated managed recorder source. Region coordinates are physical
 * pixels in the upright output stream; zero dimensions select all pixels. */
struct desktop_recording_source {
  bool window;
  char identifier[48];
  uint32_t head;
  int x, y, width, height;
};
bool desktop_recording_source(void *server, const struct desktop_capture_request *request, struct desktop_recording_source *out);
void *desktop_recording_client_create(void *server, int fd);
bool desktop_capturing(void *server);
void desktop_stop_capture(void *server);
/* Show Desktop (native_show_desktop.zig). */
bool desktop_show_desktop(void *server);
bool desktop_showing_desktop(void *server);
bool desktop_peek_allowed(void *server);
bool desktop_peek_interrupted(void *server);
void desktop_peek_end(void *server);
uint64_t desktop_newest_window(void *server);
/* The app that shortcuts go to instead of the shell; empty without a name, null for none. */
const char *desktop_shortcuts_inhibitor(void *server);
bool desktop_activate_app(void *server, const uint8_t *app_id, size_t length);
bool desktop_activation_token(void *server, uint8_t *name, size_t capacity);
bool desktop_notification_activation_token(void *server, uint8_t *name, size_t capacity);
bool desktop_window_appeared(void *server, int32_t pid, const uint8_t *app_id, size_t length, uint64_t after);

enum desktop_window_action {
  WINDOW_TOGGLE_FLOATING, WINDOW_TOGGLE_ALWAYS_ON_TOP, WINDOW_CLOSE, WINDOW_FORCE_CLOSE,
  WINDOW_ALWAYS_FLOAT_APP, WINDOW_ALWAYS_TILE_APP, WINDOW_FORGET_APP, WINDOW_GRID_FULLSCREEN, WINDOW_GRID_FIRST = 32
};
/* What the window menu's rows depend on (taskbar/window_menu_model.zig). */
struct desktop_window_state { uint64_t layout_revision; uint32_t grid_slots; bool always_on_top, tiling, can_float, floats;
  bool can_save; int app_choice; /* for the app, as float_choice */ };
bool desktop_window_state(void *server, uint64_t id, struct desktop_window_state *state);
void desktop_window_action(void *server, uint64_t id, enum desktop_window_action action);

// Window strings are borrowed for the duration of the synchronous layout pass.
// In the order of the taskbar's chips.
size_t desktop_windows(void *server, struct desktop_window *out, size_t capacity);
/* A chip on the taskbar, along it. */
struct desktop_chip_slot { uint64_t id; double x, width; };
bool desktop_chip_drag(void *server, uint64_t id, const struct desktop_chip_slot *slots, size_t count, double axis);

/* Internal Start/launcher host only, not client IPC. All mapped owner roots
 * across native workspaces. Strings borrow the scene for this event turn;
 * copy before retaining. Zero workspace means numbered workspaces are off. */
struct desktop_launcher_window {
  uint64_t id;
  const char *title, *app_id;
  uint32_t workspace;
  uint64_t focus_order; /* the higher, the later it had the focus; 0 never */
  bool active, minimized;
  /* On a workspace that tiles; whether it floats there; whether that can be
   * changed now; and whether it is a tile of a split layout in view. */
  bool tiling, floats, can_float, can_split;
};
/* SIZE_MAX means refused/unavailable, not an empty desktop. */
size_t desktop_launcher_windows(void *server, struct desktop_launcher_window *out,
                                size_t capacity, uint64_t *revision);
/* Validate a physical menu action. A keyboard action owns exactly the
 * synchronous Enter lease from trusted shell dispatch; a pointer action owns
 * the released click and has no held keys. */
bool desktop_launcher_action_allowed(void *server, bool keyboard);
/* Focus the selected mapping, never toggle/minimize it. Validate the
 * displayed revision, exact raw app ID and current seat before switching. */
bool desktop_launcher_activate(void *server, uint64_t id, const uint8_t *app_id,
                               size_t length, uint64_t revision, bool keyboard);

/* What a card or its app's buttons do to a listed window, by the same rules. The
 * menu stays open, and the focus where it is. */
enum desktop_launcher_command {
  LAUNCHER_CLOSE, /* asks it, as its titlebar does */
  LAUNCHER_TOGGLE_FLOATING,
  LAUNCHER_TOGGLE_SPLIT,
  LAUNCHER_MOVE_HERE, /* to the workspace in view */
};
bool desktop_launcher_command(void *server, uint64_t id, const uint8_t *app_id, size_t length,
                              uint64_t revision, bool keyboard, enum desktop_launcher_command command);

/* Private Start/Launcher rim host. Bit 31 means decorated, low bits use
 * ui.window_chrome.Slot. The action requires an actual physical primary
 * panel release and revalidates identity, revision and availability. */
uint32_t desktop_launcher_band_mask(void *server, uint64_t id, const uint8_t *app_id,
                                    size_t length, uint64_t revision);
bool desktop_launcher_band_action(void *server, uint64_t id, const uint8_t *app_id,
                                   size_t length, uint64_t revision, uint32_t slot);
/* Whether the seat lets the taskbar show this listed window now, and the
 * size of its picture. Read-only: no pointer or activation token is minted. */
bool desktop_chip_preview_source(void *server, uint64_t id, int *width, int *height);
/* Focus a previewed window, restoring it first. Never minimizes. */
bool desktop_chip_preview_activate(void *server, uint64_t id);
/* Revalidate a Start preview's exact window mapping, app identity and current
 * revision against the active, unprotected shell seat. Read-only. */
bool desktop_launcher_preview_valid(void *server, uint64_t id, const uint8_t *app_id,
                                    size_t length, uint64_t revision);
