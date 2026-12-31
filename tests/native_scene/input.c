// Protocol observer for the independent SHM client.
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdio.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <wayland-client.h>
#include "input.h"
#include "xdg-client.h"
#include "cursor-shape-client.h"
#include "pointer-gestures-client.h"

static void cursor_frame(void *data, struct wl_callback *callback, uint32_t time) {
  wl_callback_destroy(callback);
  puts("cursor frame");
}

struct wp_cursor_shape_manager_v1 *observed_shapes;
static uint32_t shape_serial;
static void ask_shape(struct wl_pointer *pointer, uint32_t serial, uint32_t shape) {
  assert(observed_shapes);
  struct wp_cursor_shape_device_v1 *device = wp_cursor_shape_manager_v1_get_pointer(observed_shapes, pointer);
  wp_cursor_shape_device_v1_set_shape(device, serial, shape);
  wp_cursor_shape_device_v1_destroy(device);
}

static void enter(void *data, struct wl_pointer *pointer, uint32_t serial, struct wl_surface *surface,
                  wl_fixed_t x, wl_fixed_t y) {
  assert(surface && serial);
  shape_serial = serial;
  struct window_observer *window = data;
  if (window && surface == window->surface) {
    static const struct wl_callback_listener listener = {.done = cursor_frame};
    window->enter_serial = serial;
    wl_pointer_set_cursor(pointer, serial, window->cursor, 3, 2);
    wl_surface_attach(window->cursor, window->cursor_buffer, 0, 0);
    wl_surface_damage(window->cursor, 0, 0, 4, 3);
    wl_callback_add_listener(wl_surface_frame(window->cursor), &listener, NULL);
    wl_surface_commit(window->cursor);
  }
  // Only the root registered the output membership listener.
  printf("%s %d %d\n", wl_surface_get_user_data(surface) ? "enter" : "child-enter",
         wl_fixed_to_int(x), wl_fixed_to_int(y));
}
static void leave(void *data, struct wl_pointer *pointer, uint32_t serial, struct wl_surface *surface) {
  assert(surface && serial);
  puts("leave");
}
static void motion(void *data, struct wl_pointer *pointer, uint32_t time, wl_fixed_t x, wl_fixed_t y) {
  printf("motion %d %d\n", wl_fixed_to_int(x), wl_fixed_to_int(y));
}
static void popup_configure(void *data, struct xdg_popup *popup, int32_t x, int32_t y,
                            int32_t width, int32_t height) {
  assert(width == 4 && height == 3);
  printf("popup configured %d %d\n", x, y);
}

static void popup_ack(void *data, struct xdg_surface *role, uint32_t serial) {
  struct window_observer *window = data;
  xdg_surface_ack_configure(role, serial);
  wl_surface_attach(window->popup_surface, window->popup_buffer, 0, 0);
  wl_surface_commit(window->popup_surface);
}

static void popup_done(void *data, struct xdg_popup *popup) {
  struct window_observer *window = data;
  xdg_popup_destroy(popup);
  xdg_surface_destroy(window->popup_role);
  wl_surface_destroy(window->popup_surface);
  puts("popup dismissed");
}

static void open_popup(struct window_observer *window, uint32_t serial) {
  static const struct xdg_popup_listener listener = {.configure = popup_configure, .popup_done = popup_done};
  static const struct xdg_surface_listener config = {.configure = popup_ack};
  struct xdg_positioner *position = xdg_wm_base_create_positioner(window->shell);
  xdg_positioner_set_size(position, 4, 3);
  xdg_positioner_set_anchor_rect(position, 0, 0, 4, 3);
  xdg_positioner_set_anchor(position, XDG_POSITIONER_ANCHOR_TOP_LEFT);
  xdg_positioner_set_offset(position, -2, -2);
  xdg_positioner_set_reactive(position);
  xdg_positioner_set_constraint_adjustment(position, XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X |
                                                    XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_Y);
  xdg_positioner_set_gravity(position, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
  window->popup_surface = wl_compositor_create_surface(window->compositor);
  wl_surface_set_user_data(window->popup_surface, window);
  window->popup_role = xdg_wm_base_get_xdg_surface(window->shell, window->popup_surface);
  xdg_surface_add_listener(window->popup_role, &config, window);
  struct xdg_popup *popup = xdg_surface_get_popup(window->popup_role, window->role, position);
  xdg_positioner_destroy(position);
  xdg_popup_add_listener(popup, &listener, window);
  xdg_popup_grab(popup, window->seat, serial);
  wl_surface_commit(window->popup_surface);
}

static void button(void *data, struct wl_pointer *pointer, uint32_t serial, uint32_t time,
                   uint32_t code, uint32_t state) {
  printf("button %u %u %u\n", code, state, serial);
  if (state == WL_POINTER_BUTTON_STATE_PRESSED && code == 0x118)
    ask_shape(pointer, shape_serial, WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_TEXT);
  if (state == WL_POINTER_BUTTON_STATE_PRESSED && code == 0x119)
    ask_shape(pointer, shape_serial - 1, WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_POINTER);
  struct window_observer *window = data;
  if (!window || state != WL_POINTER_BUTTON_STATE_PRESSED) return;
  enum { primary = 0x110, secondary = 0x111, middle = 0x112, side = 0x113, extra = 0x114 };
  if (code == extra) {
    assert(window->shapes);
    if (!window->device) window->device = wp_cursor_shape_manager_v1_get_pointer(window->shapes, pointer);
    wp_cursor_shape_device_v1_set_shape(window->device, window->enter_serial, WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_TEXT);
  }
  enum { window_menu = 0x115, invalid_menu = 0x116 };
  if (code == window_menu || code == invalid_menu)
    xdg_toplevel_show_window_menu(window->top, window->seat, code == window_menu ? serial : 0, 1, 1);
  if (code == 0x117) {
    xdg_toplevel_set_max_size(window->top, 0, 0);
    wl_surface_commit(window->surface);
    puts("limits cleared");
  }
  if (code == side) open_popup(window, serial);
  if (code == middle) {
    if (window->maximized) xdg_toplevel_unset_maximized(window->top);
    else xdg_toplevel_set_maximized(window->top);
    window->maximized = !window->maximized;
  }
  if (code == primary) xdg_toplevel_move(window->top, window->seat, serial);
  if (code == secondary)
    xdg_toplevel_resize(window->top, window->seat, serial, XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT);
}
static void axis(void *data, struct wl_pointer *pointer, uint32_t time, uint32_t axis, wl_fixed_t value) {
  printf("axis %u %d\n", axis, wl_fixed_to_int(value));
}
static void axis_source(void *data, struct wl_pointer *pointer, uint32_t source) {
  printf("source %u\n", source);
}
static void axis_stop(void *data, struct wl_pointer *pointer, uint32_t time, uint32_t axis) {
  printf("stop %u\n", axis);
}
static void discrete(void *data, struct wl_pointer *pointer, uint32_t axis, int32_t steps) {
  printf("discrete %u %d\n", axis, steps);
}
static void frame(void *data, struct wl_pointer *pointer) { puts("frame"); }

static void keymap(void *data, struct wl_keyboard *keyboard, uint32_t format, int fd, uint32_t size) {
  char header[11];
  assert(format == WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 && size > sizeof header);
  assert(pread(fd, header, sizeof header, 0) == sizeof header);
  assert(!memcmp(header, "xkb_keymap ", sizeof header));
  close(fd);
  puts("keymap");
}
static void focus(void *data, struct wl_keyboard *keyboard, uint32_t serial,
                  struct wl_surface *surface, struct wl_array *keys) {
  assert(surface && serial);
  assert(wl_surface_get_user_data(surface));
  printf("focus %zu\n", keys->size / sizeof(uint32_t));
}
static void blur(void *data, struct wl_keyboard *keyboard, uint32_t serial, struct wl_surface *surface) {
  assert(surface && serial);
  puts("blur");
}
static void key(void *data, struct wl_keyboard *keyboard, uint32_t serial, uint32_t time,
                uint32_t code, uint32_t state) {
  printf("key %u %u %u\n", code, state, serial);
}
static void modifiers(void *data, struct wl_keyboard *keyboard, uint32_t serial,
                      uint32_t depressed, uint32_t latched, uint32_t locked, uint32_t group) {
  printf("mods %u\n", depressed);
}
static void repeat(void *data, struct wl_keyboard *keyboard, int32_t rate, int32_t delay) {
  assert(rate >= 0 && delay >= 0);
  puts("repeat");
}
static void swipe_begin(void *data, struct zwp_pointer_gesture_swipe_v1 *swipe, uint32_t serial, uint32_t time,
                        struct wl_surface *surface, uint32_t fingers) {
  assert(serial && surface);
  printf("swipe %u\n", fingers);
}
static void swipe_update(void *data, struct zwp_pointer_gesture_swipe_v1 *swipe, uint32_t time, wl_fixed_t dx, wl_fixed_t dy) {
  printf("swiped %d %d\n", wl_fixed_to_int(dx), wl_fixed_to_int(dy));
}
static void swipe_end(void *data, struct zwp_pointer_gesture_swipe_v1 *swipe, uint32_t serial, uint32_t time, int32_t cancelled) {
  printf("swipe-end %d\n", cancelled);
}
static void pinch_begin(void *data, struct zwp_pointer_gesture_pinch_v1 *pinch, uint32_t serial, uint32_t time,
                        struct wl_surface *surface, uint32_t fingers) {
  assert(serial && surface);
  printf("pinch %u\n", fingers);
}
static void pinch_update(void *data, struct zwp_pointer_gesture_pinch_v1 *pinch, uint32_t time, wl_fixed_t dx, wl_fixed_t dy,
                         wl_fixed_t scale, wl_fixed_t rotation) {
  printf("pinched %d %d %.1f %d\n", wl_fixed_to_int(dx), wl_fixed_to_int(dy), wl_fixed_to_double(scale), wl_fixed_to_int(rotation));
}
static void pinch_end(void *data, struct zwp_pointer_gesture_pinch_v1 *pinch, uint32_t serial, uint32_t time, int32_t cancelled) {
  printf("pinch-end %d\n", cancelled);
}
static void hold_begin(void *data, struct zwp_pointer_gesture_hold_v1 *hold, uint32_t serial, uint32_t time,
                       struct wl_surface *surface, uint32_t fingers) {
  assert(serial && surface);
  printf("hold %u\n", fingers);
}
static void hold_end(void *data, struct zwp_pointer_gesture_hold_v1 *hold, uint32_t serial, uint32_t time, int32_t cancelled) {
  printf("hold-end %d\n", cancelled);
}
struct zwp_pointer_gestures_v1 *observed_gestures;
static void observe_gestures(struct wl_pointer *pointer) {
  struct zwp_pointer_gestures_v1 *gestures = observed_gestures;
  static const struct zwp_pointer_gesture_swipe_v1_listener swipe = {swipe_begin, swipe_update, swipe_end};
  static const struct zwp_pointer_gesture_pinch_v1_listener pinch = {pinch_begin, pinch_update, pinch_end};
  static const struct zwp_pointer_gesture_hold_v1_listener hold = {hold_begin, hold_end};
  zwp_pointer_gesture_swipe_v1_add_listener(zwp_pointer_gestures_v1_get_swipe_gesture(gestures, pointer), &swipe, NULL);
  zwp_pointer_gesture_pinch_v1_add_listener(zwp_pointer_gestures_v1_get_pinch_gesture(gestures, pointer), &pinch, NULL);
  zwp_pointer_gesture_hold_v1_add_listener(zwp_pointer_gestures_v1_get_hold_gesture(gestures, pointer), &hold, NULL);
}
static void capabilities(void *data, struct wl_seat *seat, uint32_t flags) {
  static const struct wl_pointer_listener pointer = {
    .enter = enter, .leave = leave, .motion = motion, .button = button, .axis = axis, .axis_source = axis_source,
    .axis_stop = axis_stop, .axis_discrete = discrete, .frame = frame};
  static const struct wl_keyboard_listener keyboard = {
    .keymap = keymap, .enter = focus, .leave = blur, .key = key,
    .modifiers = modifiers, .repeat_info = repeat};
  if (flags & WL_SEAT_CAPABILITY_POINTER) {
    struct wl_pointer *device = wl_seat_get_pointer(seat);
    wl_pointer_add_listener(device, &pointer, data);
    if (observed_gestures) observe_gestures(device);
  }
  if (flags & WL_SEAT_CAPABILITY_KEYBOARD)
    wl_keyboard_add_listener(wl_seat_get_keyboard(seat), &keyboard, NULL);
}
static void name(void *data, struct wl_seat *seat, const char *name) {}

void observe_input(struct wl_registry *registry, uint32_t global, uint32_t version, struct window_observer *window) {
  static const struct wl_seat_listener listener = {.capabilities = capabilities, .name = name};
  assert(version >= 5);
  struct wl_seat *seat = wl_registry_bind(registry, global, &wl_seat_interface, 5);
  if (window) window->seat = seat;
  wl_seat_add_listener(seat, &listener, window);
}

static void output_geometry(void *data, struct wl_output *output, int32_t x, int32_t y,
                            int32_t width, int32_t height, int32_t subpixel, const char *make,
                            const char *model, int32_t transform) {
  if (data) {
    struct test_output *head = data;
    head->x = x;
    head->y = y;
    printf("geometry %s %d %d\n", head->name, x, y);
    printf("transform %s %d\n", head->name, transform);
  } else assert(x == 0 && y == 0 && transform == WL_OUTPUT_TRANSFORM_NORMAL);
}

static void output_mode(void *data, struct wl_output *output, uint32_t flags, int32_t width,
                        int32_t height, int32_t refresh) {
  assert(flags & WL_OUTPUT_MODE_CURRENT);
  if (data) {
    struct test_output *head = data;
    head->width = width;
    printf("mode %s %d %d %d %d\n", head->name, head->x, width, height, refresh);
  } else printf("mode %d %d\n", width, height);
}

static void output_done(void *data, struct wl_output *output) { puts("output-done"); }
static void output_scale(void *data, struct wl_output *output, int32_t scale) {
  if (data) printf("scale %s %d\n", ((struct test_output *)data)->name, scale);
  else assert(scale == 1);
}
static void output_name(void *data, struct wl_output *output, const char *name) {
  if (data) snprintf(((struct test_output *)data)->name, sizeof ((struct test_output *)data)->name, "%s", name);
  else assert(!strcmp(name, "NATIVE-1"));
}
static void description(void *data, struct wl_output *output, const char *text) {}

struct wl_output *observe_output(struct wl_registry *registry, uint32_t global, uint32_t version, struct test_output *head) {
  static const struct wl_output_listener listener = {
    .geometry = output_geometry, .mode = output_mode, .done = output_done,
    .scale = output_scale, .name = output_name, .description = description};
  assert(version >= 4);
  struct wl_output *output = wl_registry_bind(registry, global, &wl_output_interface, 4);
  wl_output_add_listener(output, &listener, head);
  return output;
}

static void surface_enter(void *data, struct wl_surface *surface, struct wl_output *output) {
  if (data != surface) {
    assert(data == output);
    puts("output-enter");
  } else printf("output-enter %s\n", ((struct test_output *)wl_output_get_user_data(output))->name);
}

static void surface_leave(void *data, struct wl_surface *surface, struct wl_output *output) {
  if (data != surface) {
    assert(data == output);
    puts("output-leave");
  } else printf("output-leave %s\n", ((struct test_output *)wl_output_get_user_data(output))->name);
}

void observe_membership(struct wl_surface *surface, struct wl_output *output) {
  static const struct wl_surface_listener listener = {.enter = surface_enter, .leave = surface_leave};
  // A root spanning multiple outputs has no single expected output.
  // Keep non-null user data so input still identifies it as a root.
  wl_surface_add_listener(surface, &listener, output ? (void *)output : (void *)surface);
}

// Raw surface drop target. The sender is the shared desktop transfer fixture.
static void drop_type(void *data, struct wl_data_offer *offer, const char *name) {
  struct drop_target *target = data;
  if (!strcmp(name, "text/uri-list")) target->uris = true;
  if (!strcmp(name, "image/png")) target->png = true;
}

static void drop_actions(void *data, struct wl_data_offer *offer, uint32_t actions) {
  assert(actions & WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY);
}

static void drop_action(void *data, struct wl_data_offer *offer, uint32_t action) {
  printf("drop-action %u\n", action);
}

static void offered(void *data, struct wl_data_device *device, struct wl_data_offer *offer) {
  static const struct wl_data_offer_listener listener = {
      .offer = drop_type, .source_actions = drop_actions, .action = drop_action};
  struct drop_target *target = data;
  target->uris = false;
  target->png = false;
  wl_data_offer_add_listener(offer, &listener, data);
}

static void drop_enter(void *data, struct wl_data_device *device, uint32_t serial,
                       struct wl_surface *surface, wl_fixed_t x, wl_fixed_t y, struct wl_data_offer *offer) {
  struct drop_target *target = data;
  assert(offer && target->uris);
  target->offer = offer;
  wl_data_offer_accept(offer, serial, "text/uri-list");
  wl_data_offer_set_actions(offer, WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY, WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY);
  printf("drop-enter %d %d\n", wl_fixed_to_int(x), wl_fixed_to_int(y));
}

static void drop_leave(void *data, struct wl_data_device *device) {
  struct drop_target *target = data;
  if (target->offer) wl_data_offer_destroy(target->offer);
  target->offer = NULL;
  puts("drop-leave");
}

static void drop_motion(void *data, struct wl_data_device *device, uint32_t time, wl_fixed_t x, wl_fixed_t y) {
  printf("drop-motion %d %d\n", wl_fixed_to_int(x), wl_fixed_to_int(y));
}

static void drop(void *data, struct wl_data_device *device) {
  struct drop_target *target = data;
  int fds[2];
  assert(pipe(fds) == 0);
  wl_data_offer_receive(target->offer, "text/uri-list", fds[1]);
  close(fds[1]);
  assert(wl_display_flush(target->display) >= 0);
  char payload[512];
  ssize_t count = read(fds[0], payload, sizeof payload - 1);
  assert(count > 0);
  close(fds[0]);
  assert(count >= 2 && payload[count - 2] == '\r' && payload[count - 1] == '\n');
  payload[count - 2] = 0;
  printf("drop-data %s\n", payload);
  wl_data_offer_finish(target->offer);
}

static void selection(void *data, struct wl_data_device *device, struct wl_data_offer *offer) {
  struct drop_target *target = data;
  if (offer && target->png && target->png_path) {
    int fds[2];
    assert(pipe(fds) == 0);
    wl_data_offer_receive(offer, "image/png", fds[1]);
    close(fds[1]);
    assert(wl_display_flush(target->display) >= 0);
    size_t path_len = strlen(target->png_path);
    char *staging = malloc(path_len + 5);
    assert(staging);
    snprintf(staging, path_len + 5, "%s.tmp", target->png_path);
    FILE *file = fopen(staging, "wb");
    assert(file);
    size_t total = 0;
    char buffer[16384];
    for (;;) {
      struct pollfd ready = {.fd = fds[0], .events = POLLIN};
      assert(poll(&ready, 1, 5000) > 0);
      ssize_t count = read(fds[0], buffer, sizeof buffer);
      assert(count >= 0);
      if (!count) break;
      total += (size_t)count;
      assert(total <= 64 * 1024 * 1024);
      assert(fwrite(buffer, 1, (size_t)count, file) == (size_t)count);
    }
    close(fds[0]);
    assert(fclose(file) == 0);
    // Refocusing the client can offer the previous PNG just before the new
    // selection retires it. A revoked offer sends EOF without any bytes.
    // Never replace the last complete file with such an empty transfer.
    if (total == 0) {
      assert(unlink(staging) == 0);
    } else {
      assert(total > 8);
      assert(rename(staging, target->png_path) == 0);
    }
    free(staging);
  }
  if (offer) wl_data_offer_destroy(offer);
}

void observe_drop(struct drop_target *target, struct wl_display *display, struct wl_seat *seat,
                  struct wl_data_device_manager *manager) {
  static const struct wl_data_device_listener listener = {
    .data_offer = offered, .enter = drop_enter, .motion = drop_motion, .leave = drop_leave,
    .drop = drop, .selection = selection};
  target->display = display;
  wl_data_device_add_listener(wl_data_device_manager_get_data_device(manager, seat), &listener, target);
}
