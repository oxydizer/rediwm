// libinput's public event API backed by a private socket, never host devices.
#include <assert.h>
#include <fcntl.h>
#include <libinput.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>

static bool settings_case(void);
struct libinput_event { int32_t type, first, second; };
struct libinput {
  const struct libinput_interface *interface;
  void *owner;
  int fd;
  bool ready;
  struct libinput_event next;
  unsigned announce; // plugged devices this context has yet to report
};

// By device index. A new context finds what is plugged in, as udev does.
static unsigned plugged;

struct libinput *libinput_udev_create_context(const struct libinput_interface *interface, void *owner,
                                             struct udev *udev) {
  assert(udev && !strcmp(getenv("LIBSEAT_BACKEND"), "fixture"));
  struct libinput *input = calloc(1, sizeof *input);
  input->interface = interface;
  input->owner = owner;
  input->fd = -1;
  input->announce = plugged;
  return input;
}

int libinput_udev_assign_seat(struct libinput *input, const char *name) {
  assert(!strcmp(name, "fixture-seat"));
  input->fd = input->interface->open_restricted("/dev/input/fixture-only", O_RDWR | O_NONBLOCK, input->owner);
  assert(input->fd >= 0);
  return 0;
}

int libinput_get_fd(struct libinput *input) { return input->fd; }

struct libinput *libinput_unref(struct libinput *input) {
  if (input->fd >= 0) input->interface->close_restricted(input->fd, input->owner);
  free(input);
  return NULL;
}

int libinput_dispatch(struct libinput *input) {
  if (input->announce) {
    int index = __builtin_ctz(input->announce);
    input->announce &= input->announce - 1;
    input->next = (struct libinput_event){.type = 'a', .first = index};
    input->ready = true;
    return 0;
  }
  ssize_t size = recv(input->fd, &input->next, sizeof input->next, MSG_DONTWAIT);
  if (size < 0) return 0;
  assert(size == sizeof input->next);
  if (settings_case() && input->next.type == 'a') plugged |= 1u << input->next.first;
  if (settings_case() && input->next.type == 'r') plugged &= ~(1u << input->next.first);
  input->ready = true;
  return 0;
}

struct libinput_event *libinput_get_event(struct libinput *input) {
  /* The real library reads all that waits at once. Most tests want each event
   * in a turn of its own. */
  if (!input->ready && (input->announce || getenv("REDIWM_TEST_INPUT_QUEUE"))) libinput_dispatch(input);
  if (!input->ready) return NULL;
  input->ready = false;
  return &input->next;
}

enum libinput_event_type libinput_event_get_type(struct libinput_event *event) {
  switch (event->type) {
    case 'a': return LIBINPUT_EVENT_DEVICE_ADDED;
    case 'r': return LIBINPUT_EVENT_DEVICE_REMOVED;
    case 'k': return LIBINPUT_EVENT_KEYBOARD_KEY;
    case 'm': return LIBINPUT_EVENT_POINTER_MOTION;
    case 'p': return LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE;
    case 'd': return LIBINPUT_EVENT_TOUCH_DOWN;
    case 'u': return LIBINPUT_EVENT_TOUCH_UP;
    case 'b': return LIBINPUT_EVENT_POINTER_BUTTON;
    case 'w': return LIBINPUT_EVENT_POINTER_SCROLL_WHEEL;
    // The touchpad: two fingers scroll, or some swipe, pinch or rest.
    case 'f': return LIBINPUT_EVENT_POINTER_SCROLL_FINGER;
    case 's': return LIBINPUT_EVENT_GESTURE_SWIPE_BEGIN;
    case 'S': return LIBINPUT_EVENT_GESTURE_SWIPE_UPDATE;
    case 'e': return LIBINPUT_EVENT_GESTURE_SWIPE_END;
    case 'i': return LIBINPUT_EVENT_GESTURE_PINCH_BEGIN;
    case 'I': return LIBINPUT_EVENT_GESTURE_PINCH_UPDATE;
    case 'n': return LIBINPUT_EVENT_GESTURE_PINCH_END;
    case 'h': return LIBINPUT_EVENT_GESTURE_HOLD_BEGIN;
    case 'H': return LIBINPUT_EVENT_GESTURE_HOLD_END;
    // Another device swipes at the same time.
    case 'x': return LIBINPUT_EVENT_GESTURE_SWIPE_UPDATE;
    case 'X': return LIBINPUT_EVENT_GESTURE_HOLD_BEGIN;
    default: abort();
  }
}

// "settings-app": devices that keep what they are set to, as real ones do, so
// Settings can be checked against what the hardware reports.
static bool settings_case(void) {
  const char *scenario = getenv("REDIWM_TEST_KMS_CASE");
  return scenario && (!strncmp(scenario, "settings-", 9) || !strncmp(scenario, "refused", 7) || !strcmp(scenario, "ipc-suite"));
}
enum { KEYBOARD, MOUSE, TOUCHPAD, TOUCHSCREEN };
struct app_device {
  const char *name, *sysname;
  double speed;
  int natural, handed, tap, drag, dwt, map, fingers;
};
static struct app_device app_devices[] = {
  [KEYBOARD] = {.name = "Fixture keyboard", .sysname = "event0"},
  [MOUSE] = {.name = "Fixture mouse", .sysname = "event1"},
  [TOUCHPAD] = {.name = "Fixture touchpad", .sysname = "event2", .dwt = 1, .map = LIBINPUT_CONFIG_TAP_MAP_LRM,
#ifdef REDIWM_LIBINPUT_133
    .fingers = LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_FINGER_ONLY,
#endif
  },
  [TOUCHSCREEN] = {.name = "Fixture touchscreen", .sysname = "event3"},
};
static struct app_device *app(struct libinput_device *device) {
  for (unsigned i = 0; i < 4; i++) if ((struct app_device *)device == &app_devices[i]) return &app_devices[i];
  return NULL;
}
static unsigned kind_of(struct app_device *device) { return device - app_devices; }
static bool app_pointer(struct app_device *device) { return kind_of(device) == MOUSE || kind_of(device) == TOUCHPAD; }

static bool touchpad_case(void);
enum { SPEED = 1, HANDED = 2, SCROLL = 4, TAP = 8, DRAG = 16, DWT = 32 };
static unsigned configured;
void libinput_event_destroy(struct libinput_event *event) {
  assert(event);
  if (event->type == 'a' && touchpad_case()) {
    assert(configured == (SPEED | HANDED | SCROLL | TAP | DRAG | DWT));
    configured = 0;
  }
}

struct libinput_device *libinput_event_get_device(struct libinput_event *event) {
  if (!settings_case()) return (struct libinput_device *)event;
  switch (event->type) {
    case 'a': case 'r':
      assert(event->first >= 0 && event->first < 4);
      return (struct libinput_device *)&app_devices[event->first];
    case 'k': return (struct libinput_device *)&app_devices[KEYBOARD];
    case 'd': case 'u': return (struct libinput_device *)&app_devices[TOUCHSCREEN];
    case 'f': case 's': case 'S': case 'e': case 'i': case 'I': case 'n': case 'h': case 'H': return (struct libinput_device *)&app_devices[TOUCHPAD];
    default: return (struct libinput_device *)&app_devices[MOUSE];
  }
}

// Typing suppression has its own test. Without a seat no device takes part.
// With REDIWM_TEST_PHYSICAL the keyboard and the touchpad belong to one seat,
// as hardware does, and events come when they come. Then a touchpad can wait
// for its owner to stop typing.
static bool physical_case(void) { return getenv("REDIWM_TEST_PHYSICAL") != NULL; }
static uint64_t now_usec(void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (uint64_t)now.tv_sec * 1000000 + (uint64_t)now.tv_nsec / 1000;
}
struct libinput_seat *libinput_device_get_seat(struct libinput_device *device) {
  assert(device);
  return physical_case() ? (struct libinput_seat *)app_devices : NULL;
}
struct libinput_device_group *libinput_device_get_device_group(struct libinput_device *device) { assert(device); return NULL; }
const char *libinput_device_get_sysname(struct libinput_device *device) {
  assert(device);
  return app(device) ? app(device)->sysname : "event9";
}

int libinput_device_has_capability(struct libinput_device *device, enum libinput_device_capability cap) {
  assert(device);
  if (app(device)) {
    unsigned kind = kind_of(app(device));
    return cap == LIBINPUT_DEVICE_CAP_KEYBOARD ? kind == KEYBOARD : cap == LIBINPUT_DEVICE_CAP_TOUCH ? kind == TOUCHSCREEN :
           cap == LIBINPUT_DEVICE_CAP_POINTER && app_pointer(app(device));
  }
  return cap == LIBINPUT_DEVICE_CAP_KEYBOARD || cap == LIBINPUT_DEVICE_CAP_POINTER || cap == LIBINPUT_DEVICE_CAP_TOUCH;
}

// The input lane uses a touchpad with explicit non-default preferences.
static bool touchpad_case(void) {
  const char *scenario = getenv("REDIWM_TEST_KMS_CASE");
  return scenario && !strcmp(scenario, "input");
}

struct libinput_device *libinput_device_ref(struct libinput_device *device) { assert(device); return device; }
struct libinput_device *libinput_device_unref(struct libinput_device *device) { assert(device); return NULL; }
static bool touchscreen_case(void) {
  const char *scenario = getenv("REDIWM_TEST_KMS_CASE");
  return scenario && (!strcmp(scenario, "hotplug") || !strcmp(scenario, "stacked") || !strncmp(scenario, "rotation-", 9));
}

struct udev_device *fixture_pointer_udev(void);
struct udev_device *fixture_app_udev(unsigned kind);
struct udev_device *libinput_device_get_udev_device(struct libinput_device *device) {
  assert(device);
  if (app(device)) return fixture_app_udev(kind_of(app(device)));
  return touchpad_case() || touchscreen_case() ? fixture_pointer_udev() : NULL;
}
const char *libinput_device_get_name(struct libinput_device *device) {
  assert(device);
  if (app(device)) return app(device)->name;
  return touchscreen_case() ? "Fixture touchscreen" : "Fixture touchpad";
}
const char *libinput_device_get_output_name(struct libinput_device *device) {
  assert(device);
  // A reported output cannot override a saved, explicit assignment.
  return touchscreen_case() ? "NATIVE-1" : NULL;
}
unsigned int libinput_device_get_id_bustype(struct libinput_device *device) { assert(device); return 3; }
unsigned int libinput_device_get_id_vendor(struct libinput_device *device) { assert(device); return 0x1234; }
unsigned int libinput_device_get_id_product(struct libinput_device *device) { assert(device); return 0x5678; }

int libinput_device_config_tap_get_finger_count(struct libinput_device *device) {
  assert(device);
  return touchpad_case() || app(device) == &app_devices[TOUCHPAD] ? 3 : 0;
}

#ifdef REDIWM_LIBINPUT_133
// The device is a fixture event, so even read-only configuration calls must
// stay in the fixture. Model a touchpad already using its two tap defaults.
uint32_t libinput_device_config_click_lock_get_modes(struct libinput_device *device) {
  assert(device);
  return 0;
}

enum libinput_config_tap_button_map libinput_device_config_tap_get_button_map(struct libinput_device *device) {
  if (app(device)) return app(device)->map;
  assert(device && touchpad_case());
  return LIBINPUT_CONFIG_TAP_MAP_LMR;
}

enum libinput_config_tap_button_map libinput_device_config_tap_get_default_button_map(struct libinput_device *device) {
  if (app(device)) return LIBINPUT_CONFIG_TAP_MAP_LRM;
  return libinput_device_config_tap_get_button_map(device);
}

enum libinput_config_multi_finger_drag_state libinput_device_config_tap_get_multi_finger_drag_enabled(struct libinput_device *device) {
  if (app(device)) return app(device)->fingers;
  assert(device && touchpad_case());
  return LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_AND_TWO_FINGER;
}

enum libinput_config_multi_finger_drag_state libinput_device_config_tap_get_default_multi_finger_drag_enabled(struct libinput_device *device) {
  if (app(device)) return LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_FINGER_ONLY;
  return libinput_device_config_tap_get_multi_finger_drag_enabled(device);
}

enum libinput_config_status libinput_device_config_tap_set_button_map(struct libinput_device *device, enum libinput_config_tap_button_map map) {
  assert(app(device));
  app(device)->map = map;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

enum libinput_config_status libinput_device_config_tap_set_multi_finger_drag_enabled(struct libinput_device *device, enum libinput_config_multi_finger_drag_state state) {
  assert(app(device));
  app(device)->fingers = state;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}
#endif

double libinput_device_config_accel_get_speed(struct libinput_device *device) { return app(device) ? app(device)->speed : 0; }
int libinput_device_config_scroll_get_natural_scroll_enabled(struct libinput_device *device) { return app(device) ? app(device)->natural : 0; }
int libinput_device_config_left_handed_get(struct libinput_device *device) { return app(device) ? app(device)->handed : 0; }
enum libinput_config_tap_state libinput_device_config_tap_get_enabled(struct libinput_device *device) { return app(device) ? app(device)->tap : 0; }
enum libinput_config_drag_state libinput_device_config_tap_get_drag_enabled(struct libinput_device *device) { return app(device) ? app(device)->drag : 0; }
enum libinput_config_dwt_state libinput_device_config_dwt_get_enabled(struct libinput_device *device) { return app(device) ? app(device)->dwt : 0; }

int libinput_device_config_accel_is_available(struct libinput_device *device) { return !app(device) || app_pointer(app(device)); }
int libinput_device_config_left_handed_is_available(struct libinput_device *device) { return !app(device) || app_pointer(app(device)); }
int libinput_device_config_scroll_has_natural_scroll(struct libinput_device *device) { return !app(device) || app_pointer(app(device)); }
int libinput_device_config_dwt_is_available(struct libinput_device *device) { return touchpad_case() || app(device) == &app_devices[TOUCHPAD]; }

enum libinput_config_status libinput_device_config_tap_set_enabled(
    struct libinput_device *device, enum libinput_config_tap_state state) {
  if (app(device)) {
    app(device)->tap = state;
    return LIBINPUT_CONFIG_STATUS_SUCCESS;
  }
  assert(device && touchpad_case() && state == LIBINPUT_CONFIG_TAP_DISABLED);
  configured |= TAP;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}
enum libinput_config_status libinput_device_config_tap_set_drag_enabled(
    struct libinput_device *device, enum libinput_config_drag_state state) {
  if (app(device)) {
    app(device)->drag = state;
    return LIBINPUT_CONFIG_STATUS_SUCCESS;
  }
  assert(device && touchpad_case() && state == LIBINPUT_CONFIG_DRAG_DISABLED);
  configured |= DRAG;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}
enum libinput_config_status libinput_device_config_dwt_set_enabled(
    struct libinput_device *device, enum libinput_config_dwt_state state) {
  if (app(device)) {
    app(device)->dwt = state;
    return LIBINPUT_CONFIG_STATUS_SUCCESS;
  }
  assert(device && touchpad_case() && state == LIBINPUT_CONFIG_DWT_DISABLED);
  configured |= DWT;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

enum libinput_config_status libinput_device_config_accel_set_speed(struct libinput_device *device, double value) {
  if (app(device)) {
    app(device)->speed = value;
    return LIBINPUT_CONFIG_STATUS_SUCCESS;
  }
  assert(device && value >= -1 && value <= 1);
  if (touchpad_case()) {
    assert(value > -.451 && value < -.449);
    configured |= SPEED;
  }
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

enum libinput_config_status libinput_device_config_left_handed_set(struct libinput_device *device, int value) {
  if (app(device)) {
    // One value this mouse refuses, after others of the same request.
    if (value && kind_of(app(device)) == MOUSE) return LIBINPUT_CONFIG_STATUS_INVALID;
    app(device)->handed = value;
    return LIBINPUT_CONFIG_STATUS_SUCCESS;
  }
  assert(device && value == touchpad_case());
  configured |= HANDED;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

enum libinput_config_status libinput_device_config_scroll_set_natural_scroll_enabled(struct libinput_device *device,
                                                                                  int value) {
  if (app(device)) {
    app(device)->natural = value;
    return LIBINPUT_CONFIG_STATUS_SUCCESS;
  }
  assert(device && value == !touchpad_case());
  configured |= SCROLL;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

struct libinput_event_keyboard *libinput_event_get_keyboard_event(struct libinput_event *event) {
  return (struct libinput_event_keyboard *)event;
}
struct libinput_event_pointer *libinput_event_get_pointer_event(struct libinput_event *event) {
  return (struct libinput_event_pointer *)event;
}

#define EVENT(field) (((struct libinput_event *)event)->field)
uint32_t libinput_event_keyboard_get_time(struct libinput_event_keyboard *event) { assert(event); return 101; }
uint64_t libinput_event_keyboard_get_time_usec(struct libinput_event_keyboard *event) { assert(event); return physical_case() ? now_usec() : 101000; }
uint32_t libinput_event_keyboard_get_key(struct libinput_event_keyboard *event) { return EVENT(first); }
uint32_t libinput_event_keyboard_get_seat_key_count(struct libinput_event_keyboard *event) { return EVENT(second); }
enum libinput_key_state libinput_event_keyboard_get_key_state(struct libinput_event_keyboard *event) {
  return EVENT(second);
}
// Turns of the wheel are told apart by when they come.
uint32_t libinput_event_pointer_get_time(struct libinput_event_pointer *event) {
  return EVENT(type) == 'w' || physical_case() ? (uint32_t)(now_usec() / 1000) : 102;
}
double libinput_event_pointer_get_dx(struct libinput_event_pointer *event) { return EVENT(first); }
double libinput_event_pointer_get_dy(struct libinput_event_pointer *event) { return EVENT(second); }
uint32_t libinput_event_pointer_get_button(struct libinput_event_pointer *event) { return EVENT(first); }
enum libinput_button_state libinput_event_pointer_get_button_state(struct libinput_event_pointer *event) {
  return EVENT(second);
}
int libinput_event_pointer_has_axis(struct libinput_event_pointer *event, enum libinput_pointer_axis axis) {
  assert(event);
  return axis == LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL || EVENT(type) == 'f';
}
double libinput_event_pointer_get_scroll_value(struct libinput_event_pointer *event, enum libinput_pointer_axis axis) {
  if (EVENT(type) == 'f') return axis == LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL ? EVENT(second) : EVENT(first);
  assert(axis == LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL);
  return EVENT(first);
}
double libinput_event_pointer_get_scroll_value_v120(struct libinput_event_pointer *event, enum libinput_pointer_axis axis) {
  assert(axis == LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL);
  return EVENT(second);
}

struct libinput_event_gesture *libinput_event_get_gesture_event(struct libinput_event *event) {
  return (struct libinput_event_gesture *)event;
}
uint32_t libinput_event_gesture_get_time(struct libinput_event_gesture *event) {
  assert(event);
  return (uint32_t)(now_usec() / 1000);
}
double libinput_event_gesture_get_scale(struct libinput_event_gesture *event) { assert(event); return 1.5; }
double libinput_event_gesture_get_angle_delta(struct libinput_event_gesture *event) { assert(event); return -2; }
uint64_t libinput_event_gesture_get_time_usec(struct libinput_event_gesture *event) { assert(event); return physical_case() ? now_usec() : 103000; }
int libinput_event_gesture_get_finger_count(struct libinput_event_gesture *event) { return EVENT(first); }
int libinput_event_gesture_get_cancelled(struct libinput_event_gesture *event) { return EVENT(first); }
double libinput_event_gesture_get_dx(struct libinput_event_gesture *event) { return EVENT(first); }
double libinput_event_gesture_get_dy(struct libinput_event_gesture *event) { return EVENT(second); }

uint64_t libinput_event_pointer_get_time_usec(struct libinput_event_pointer *event) {
  return (uint64_t)libinput_event_pointer_get_time(event) * 1000;
}
double libinput_event_pointer_get_dx_unaccelerated(struct libinput_event_pointer *event) { return EVENT(first); }
double libinput_event_pointer_get_dy_unaccelerated(struct libinput_event_pointer *event) { return EVENT(second); }

// Absolute coordinates are in the logical extent requested by the caller.
static double absolute_coordinate(int32_t value, uint32_t extent) {
  assert(value >= 0 && (uint32_t)value < extent);
  return value;
}

double libinput_event_pointer_get_absolute_x_transformed(struct libinput_event_pointer *event, uint32_t width) {
  return absolute_coordinate(EVENT(first), width);
}
double libinput_event_pointer_get_absolute_y_transformed(struct libinput_event_pointer *event, uint32_t height) {
  return absolute_coordinate(EVENT(second), height);
}

struct libinput_event_touch *libinput_event_get_touch_event(struct libinput_event *event) {
  return (struct libinput_event_touch *)event;
}
uint32_t libinput_event_touch_get_time(struct libinput_event_touch *event) { assert(event); return 103; }
int32_t libinput_event_touch_get_seat_slot(struct libinput_event_touch *event) { assert(event); return 0; }
double libinput_event_touch_get_x_transformed(struct libinput_event_touch *event, uint32_t width) {
  return absolute_coordinate(EVENT(first), width);
}
double libinput_event_touch_get_y_transformed(struct libinput_event_touch *event, uint32_t height) {
  return absolute_coordinate(EVENT(second), height);
}
