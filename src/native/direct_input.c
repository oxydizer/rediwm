// Physical input for the seat-managed output. libseat owns authorization,
// libinput owns device discovery, and the common seat routes all events.
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <libinput.h>
#include <libseat.h>
#include <libudev.h>
#include <wayland-client.h>
#include <xkbcommon/xkbcommon.h>
#include "direct_input.h"
#include "direct_pointer.h"
#include "direct_motion.h"
#include "direct_touch.h"
#include "desktop.h"
#include "seat.h"
#ifdef REDIWM_NATIVE_GPU
#include "dmabuf.h"
#endif

struct device {
  struct wl_list link;
  int fd, id;
};

struct direct_input {
  struct seat *seat;
  struct libseat *session;
  struct libinput *context;
  struct wl_event_source *events;
  struct wl_list devices;
  struct input_settings settings;
  struct direct_pointers pointer_settings;
  struct direct_motion motion;
  struct direct_touches touch_settings;
  struct xkb_state *state;
  pixman_image_t *arrow;
  int keyboards, pointers, touches;
};

static void release_device(struct direct_input *input, struct device *device) {
  wl_list_remove(&device->link);
  libseat_close_device(input->session, device->id);
  close(device->fd);
  free(device);
}

static int open_device(const char *path, int flags, void *data) {
  struct direct_input *input = data;
  struct device *device = calloc(1, sizeof *device);
  if (!device) return -ENOMEM;
  device->id = libseat_open_device(input->session, path, &device->fd);
  if (device->id < 0) {
    int error = errno;
    free(device);
    return -error;
  }
  wl_list_insert(&input->devices, &device->link);
  if (fcntl(device->fd, F_SETFD, FD_CLOEXEC) < 0 ||
      fcntl(device->fd, F_SETFL, flags & O_NONBLOCK) < 0) {
    int error = errno;
    release_device(input, device);
    return -error;
  }
  return device->fd;
}

static void close_device(int fd, void *data) {
  struct direct_input *input = data;
  struct device *device;
  wl_list_for_each(device, &input->devices, link)
    if (device->fd == fd) return release_device(input, device);
}

static bool keyboard(struct direct_input *input) {
  struct xkb_keymap *map = input->settings.keymap;
  input->state = xkb_state_new(map);
  if (!input->state) return false;
  char *text = xkb_keymap_get_as_string(map, XKB_KEYMAP_FORMAT_TEXT_V1);
  if (!text) return false;
  size_t size = strlen(text) + 1;
  // The compositor has already changed into its private runtime. Only a
  // read-only descriptor is shared with clients, even for old seat versions.
  char path[] = ".native-keymap-XXXXXX";
  int writer = mkstemp(path);
  if (writer < 0) {
    free(text);
    return false;
  }
  int reader = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  bool ok = !unlink(path) && reader >= 0 && size <= UINT32_MAX && write(writer, text, size) == (ssize_t)size;
  close(writer);
  free(text);
  if (!ok) {
    if (reader >= 0) close(reader);
    return false;
  }
  struct seat *seat = input->seat;
  seat_keyboard_events.keymap(seat, NULL, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, reader, size);
  seat_keyboard_events.repeat_info(seat, NULL, input->settings.rate, input->settings.delay);
  struct wl_array keys = {0};
  seat_keyboard_events.enter(seat, NULL, 0, NULL, &keys);
  return true;
}

static bool capabilities(struct direct_input *input) {
  struct seat *seat = input->seat;
  uint32_t old = seat->capabilities;
  uint32_t flags = (input->keyboards ? WL_SEAT_CAPABILITY_KEYBOARD : 0) |
                   (input->pointers || input->touches ? WL_SEAT_CAPABILITY_POINTER : 0) |
                   (input->touches ? WL_SEAT_CAPABILITY_TOUCH : 0);
  if (flags == old) return true;
  if ((old & ~flags) & WL_SEAT_CAPABILITY_TOUCH) seat_touch_events.cancel(&seat->touch, NULL);
  if ((old & ~flags) & WL_SEAT_CAPABILITY_POINTER) seat_pointer_events.leave(seat, NULL, 0, NULL);
  if ((old & ~flags) & WL_SEAT_CAPABILITY_KEYBOARD) {
    seat_keyboard_events.leave(seat, NULL, 0, NULL);
    xkb_state_unref(input->state);
    input->state = NULL;
    close(seat->keymap);
    seat->keymap = -1;
  }
  if (((flags & ~old) & WL_SEAT_CAPABILITY_KEYBOARD) && !keyboard(input)) return false;
  if ((flags & ~old) & WL_SEAT_CAPABILITY_POINTER) {
    struct rediwm_snap layout = seat->server->logical;
    double x = layout.x + layout.width / 2, y = layout.y + layout.height / 2;
    output_clamp(seat->server, &x, &y);
    seat_pointer_events.enter(seat, NULL, 0, NULL, wl_fixed_from_double(x), wl_fixed_from_double(y));
  }
  seat_capabilities(seat, flags);
  if (seat->server->batch_frames) repaint(seat->server);
  return true;
}

static bool change_device(struct direct_input *input, struct libinput_device *device, int delta) {
  if (libinput_device_has_capability(device, LIBINPUT_DEVICE_CAP_KEYBOARD)) input->keyboards += delta;
  if (libinput_device_has_capability(device, LIBINPUT_DEVICE_CAP_TOUCH)) {
    if (delta > 0) {
      bool collision;
      if (!direct_touch_added(&input->touch_settings, device, &collision)) return false;
      input->touches++;
      // Cancel active sequences before an ambiguous identity changes their
      // coordinate space. No finger jumps to another screen mid-gesture.
      if (collision) seat_touch_events.cancel(&input->seat->touch, NULL);
    } else if (direct_touch_removed(&input->touch_settings, device)) {
      input->touches--;
      seat_touch_events.cancel(&input->seat->touch, NULL);
    }
  }
  if (libinput_device_has_capability(device, LIBINPUT_DEVICE_CAP_POINTER)) {
    input->pointers += delta;
    if (delta > 0) {
      if (!direct_pointer_added(&input->pointer_settings, device)) return false;
    } else direct_pointer_removed(&input->pointer_settings, device);
  }
  return capabilities(input);
}

static void key(struct direct_input *input, struct libinput_event_keyboard *event) {
  bool pressed = libinput_event_keyboard_get_key_state(event) == LIBINPUT_KEY_STATE_PRESSED;
  if (!input->state || libinput_event_keyboard_get_seat_key_count(event) != (unsigned)pressed) return;
  uint32_t code = libinput_event_keyboard_get_key(event);
  seat_keyboard_events.key(input->seat, NULL, 0, libinput_event_keyboard_get_time(event), code, pressed);
  struct xkb_state *state = input->state;
  if (xkb_state_update_key(state, code + 8, pressed ? XKB_KEY_DOWN : XKB_KEY_UP))
    seat_keyboard_events.modifiers(input->seat, NULL, 0,
      xkb_state_serialize_mods(state, XKB_STATE_MODS_DEPRESSED),
      xkb_state_serialize_mods(state, XKB_STATE_MODS_LATCHED),
      xkb_state_serialize_mods(state, XKB_STATE_MODS_LOCKED),
      xkb_state_serialize_layout(state, XKB_STATE_LAYOUT_EFFECTIVE));
}

static void scroll(struct seat *seat, struct libinput_event_pointer *event, enum libinput_event_type type) {
  uint32_t time = libinput_event_pointer_get_time(event);
  bool wheel = type == LIBINPUT_EVENT_POINTER_SCROLL_WHEEL;
  uint32_t source = wheel ? WL_POINTER_AXIS_SOURCE_WHEEL :
      type == LIBINPUT_EVENT_POINTER_SCROLL_FINGER ? WL_POINTER_AXIS_SOURCE_FINGER : WL_POINTER_AXIS_SOURCE_CONTINUOUS;
  seat_pointer_events.axis_source(seat, NULL, source);
  for (uint32_t axis = WL_POINTER_AXIS_VERTICAL_SCROLL; axis <= WL_POINTER_AXIS_HORIZONTAL_SCROLL; axis++) {
    enum libinput_pointer_axis direction = axis == WL_POINTER_AXIS_VERTICAL_SCROLL ?
        LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL : LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL;
    if (!libinput_event_pointer_has_axis(event, direction)) continue;
    double value = libinput_event_pointer_get_scroll_value(event, direction);
    if (wheel)
      seat_pointer_events.axis_value120(seat, NULL, axis, lround(libinput_event_pointer_get_scroll_value_v120(event, direction)));
    if (value) seat_pointer_events.axis(seat, NULL, time, axis, wl_fixed_from_double(value));
    else seat_pointer_events.axis_stop(seat, NULL, time, axis);
  }
  seat_pointer_events.frame(seat, NULL);
}

static void pointer(struct direct_input *input, struct libinput_event_pointer *event, enum libinput_event_type type) {
  struct seat *seat = input->seat;
  touch_interrupt(&seat->touch);
  uint32_t time = libinput_event_pointer_get_time(event);
  if (type == LIBINPUT_EVENT_POINTER_BUTTON) {
    seat_button(seat, NULL, 0, time, libinput_event_pointer_get_button(event),
                libinput_event_pointer_get_button_state(event) == LIBINPUT_BUTTON_STATE_PRESSED);
    return;
  }
  if (type != LIBINPUT_EVENT_POINTER_MOTION && type != LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE)
    return scroll(seat, event, type);
  struct rediwm_snap layout = seat->server->logical;
  bool absolute = type == LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE;
  double x, y;
  const bool free_motion = !seat->protocols.active;
  if (absolute) {
    input->motion.valid = false;
    x = layout.x + libinput_event_pointer_get_absolute_x_transformed(event, layout.width);
    y = layout.y + libinput_event_pointer_get_absolute_y_transformed(event, layout.height);
  } else {
    const struct desktop_host *host = seat->server->desktop_input;
    double dx = libinput_event_pointer_get_dx(event), dy = libinput_event_pointer_get_dy(event);
    const double multiplier = host->pointer_multiplier(host->context, dx, dy);
    dx *= multiplier;
    dy *= multiplier;
    pointer_relative(seat, libinput_event_pointer_get_time_usec(event), dx, dy,
        libinput_event_pointer_get_dx_unaccelerated(event), libinput_event_pointer_get_dy_unaccelerated(event));
    direct_motion_begin(&input->motion, free_motion, seat->x, seat->y, dx, dy, &x, &y);
  }
  output_clamp(seat->server, &x, &y);
  const wl_fixed_t requested_x = wl_fixed_from_double(x), requested_y = wl_fixed_from_double(y);
  seat_motion(seat, NULL, time, requested_x, requested_y);
  if (!absolute)
    direct_motion_end(&input->motion, free_motion && !seat->protocols.active, x, y,
        requested_x, requested_y, seat->x, seat->y);
  repaint(seat->server);
}

static void touch(struct direct_input *input, struct libinput_device *device,
                  struct libinput_event_touch *event, enum libinput_event_type type) {
  struct seat *seat = input->seat;
  if (type == LIBINPUT_EVENT_TOUCH_FRAME) return seat_touch_events.frame(&seat->touch, NULL);
  struct touch_mapping mapping;
  if (!direct_touch_mapping(&input->touch_settings, device, seat->server, &mapping)) {
    // A preferred connector may be disconnected; the stored preference
    // survives, but this device must not interact with a different display.
    idle_activity(seat);
    return;
  }
  if (type == LIBINPUT_EVENT_TOUCH_CANCEL) return seat_touch_events.cancel(&seat->touch, NULL);
  uint32_t time = libinput_event_touch_get_time(event);
  int32_t id = libinput_event_touch_get_seat_slot(event);
  if (type == LIBINPUT_EVENT_TOUCH_UP) return seat_touch_events.up(&seat->touch, NULL, 0, time, id);
  double px, py;
  direct_touch_position(&mapping, libinput_event_touch_get_x_transformed(event, direct_touch_input_width(&mapping)),
      libinput_event_touch_get_y_transformed(event, direct_touch_input_height(&mapping)), &px, &py);
  if (!mapping.output) output_clamp(seat->server, &px, &py);
  wl_fixed_t x = wl_fixed_from_double(px), y = wl_fixed_from_double(py);
  if (type == LIBINPUT_EVENT_TOUCH_DOWN) seat_touch_events.down(&seat->touch, NULL, 0, time, NULL, id, x, y);
  else seat_touch_events.motion(&seat->touch, NULL, time, id, x, y);
}

static bool process(struct direct_input *input) {
  if (libinput_dispatch(input->context) < 0) return false;
  struct libinput_event *event;
  while ((event = libinput_get_event(input->context))) {
    enum libinput_event_type type = libinput_event_get_type(event);
    bool ok = true;
    switch (type) {
      case LIBINPUT_EVENT_DEVICE_ADDED:
      case LIBINPUT_EVENT_DEVICE_REMOVED:
        ok = change_device(input, libinput_event_get_device(event), type == LIBINPUT_EVENT_DEVICE_ADDED ? 1 : -1);
        break;
      case LIBINPUT_EVENT_KEYBOARD_KEY: key(input, libinput_event_get_keyboard_event(event)); break;
      case LIBINPUT_EVENT_POINTER_MOTION:
      case LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE:
      case LIBINPUT_EVENT_POINTER_BUTTON:
      case LIBINPUT_EVENT_POINTER_SCROLL_WHEEL:
      case LIBINPUT_EVENT_POINTER_SCROLL_FINGER:
      case LIBINPUT_EVENT_POINTER_SCROLL_CONTINUOUS:
        pointer(input, libinput_event_get_pointer_event(event), type);
        break;
      case LIBINPUT_EVENT_TOUCH_DOWN:
      case LIBINPUT_EVENT_TOUCH_MOTION:
      case LIBINPUT_EVENT_TOUCH_UP:
      case LIBINPUT_EVENT_TOUCH_FRAME:
      case LIBINPUT_EVENT_TOUCH_CANCEL:
        touch(input, libinput_event_get_device(event), libinput_event_get_touch_event(event), type);
        break;
      default: break;
    }
    libinput_event_destroy(event);
    if (!ok) return false;
  }
  return true;
}

static int dispatch(int fd, uint32_t mask, void *data) {
  struct direct_input *input = data;
  if (fd != libinput_get_fd(input->context) || (mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP)) || !process(input)) {
    input->seat->server->failed = 1;
    wl_display_terminate(input->seat->server->display);
  }
  return 0;
}

void direct_input_stop(struct direct_input *input) {
  if (!input) return;
  if (input->events) wl_event_source_remove(input->events);
  input->keyboards = input->pointers = input->touches = 0;
  if (input->seat->server->publish) capabilities(input);
  input->seat->cursor.local = false;
  direct_pointers_finish(&input->pointer_settings);
  direct_touches_finish(&input->touch_settings);
  if (input->context) libinput_unref(input->context);
  while (!wl_list_empty(&input->devices)) {
    struct device *device = wl_container_of(input->devices.next, device, link);
    release_device(input, device);
  }
  if (input->state) xkb_state_unref(input->state);
  if (input->settings.keymap) xkb_keymap_unref(input->settings.keymap);
  if (input->arrow) pixman_image_unref(input->arrow);
  free(input);
}

struct direct_input *direct_input_start(struct server *server, struct libseat *session) {
  static const struct libinput_interface interface = {.open_restricted = open_device, .close_restricted = close_device};
  struct direct_input *input = calloc(1, sizeof *input);
  if (!input) return NULL;
  input->seat = server->seat;
  input->session = session;
  wl_list_init(&input->devices);
  const struct desktop_host *host = server->desktop_input;
  direct_pointers_init(&input->pointer_settings, host);
  direct_touches_init(&input->touch_settings, host);
  if (!host || !host->pointer_info || !host->pointer_settings || !host->pointer_multiplier ||
      !host->touch_info || !host->touch_output || !host->input_settings(host->context, &input->settings)) goto failed;
  struct input_settings *settings = &input->settings;
  input->arrow = pixman_image_create_bits(PIXMAN_a8r8g8b8, settings->width, settings->height,
      (uint32_t *)settings->arrow, settings->width * 4);
  if (!input->arrow) goto failed;
  struct udev *udev = udev_new();
  if (!udev) goto failed;
  input->context = libinput_udev_create_context(&interface, input, udev);
  udev_unref(udev);
  if (!input->context || libinput_udev_assign_seat(input->context, libseat_seat_name(session))) goto failed;
  if (!pointer_local_init(input->seat)) goto failed;
  input->seat->cursor.local = true;
  input->events = wl_event_loop_add_fd(wl_display_get_event_loop(server->display), libinput_get_fd(input->context),
                                       WL_EVENT_READABLE, dispatch, input);
  if (!input->events || !process(input)) goto failed;
  return input;
failed:
  direct_input_stop(input);
  return NULL;
}

struct direct_cursor direct_input_cursor(struct direct_input *input, const struct output_head *head,
                                         struct surface *window) {
  if (!input || !input->pointers) return (struct direct_cursor){0};
  struct seat *seat = input->seat;
  struct cursor *cursor = &seat->cursor;
  if (!cursor->inside || cursor->hidden) return (struct direct_cursor){0};
  // A window capture cannot reveal another window's pointer or cursor image.
  if (window) {
    struct surface *hover = seat->hover;
    while (hover && hover->parent) hover = hover->parent;
    if (hover != window) return (struct direct_cursor){0};
  }
  pixman_image_t *image = input->arrow, *mask = NULL;
  int x = input->settings.hotspot_x, y = input->settings.hotspot_y;
  int width = input->settings.width, height = input->settings.height;
  if (cursor->image) {
    image = cursor->image->visual.buffer->image;
    if (!image) return (struct direct_cursor){0};
    mask = cursor->image->visual.mask;
    rediwm_buffer_size(cursor->image->visual.buffer, &width, &height);
    x = cursor->x;
    y = cursor->y;
  }
  if (width <= 0 || height <= 0) return (struct direct_cursor){0};
  struct rediwm_snap position = {
      rediwm_node_coordinate((int64_t)wl_fixed_to_int(seat->x) - x),
      rediwm_node_coordinate((int64_t)wl_fixed_to_int(seat->y) - y), width, height};
  struct rediwm_snap origin = window ? window_bounds(window) : head->pixels;
  if (!window) position = output_pixels(head, position);
  position.x = rediwm_node_coordinate((int64_t)position.x - origin.x);
  position.y = rediwm_node_coordinate((int64_t)position.y - origin.y);
  if (position.x >= origin.width || position.y >= origin.height ||
      position.x <= -position.width || position.y <= -position.height) return (struct direct_cursor){0};
  return (struct direct_cursor){
      .stamp = {.position = position, .revision = cursor->image ? cursor->revision : 0},
      .source = {0, 0, width, height}, .image = image, .mask = mask,
      .matrix = cursor->image ? &cursor->image->source_matrix : NULL};
}

bool direct_cursor_paint(const struct direct_cursor *cursor, pixman_image_t *target) {
  if (!cursor->image) return true;
#ifdef REDIWM_NATIVE_GPU
  if (cursor->matrix && !gpu_materialize(cursor->image)) return false;
#endif
  return output_blit(cursor->image, cursor->mask, target, cursor->matrix, cursor->source, cursor->stamp.position);
}
