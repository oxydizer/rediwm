// Test the managed-seat pointer adapter without a real device or seat.
// The host callback emulates records resolved by config.input_device.
#include <assert.h>
#include <libinput.h>
#include <stdio.h>
#include <string.h>
#include "desktop.h"
#include "direct_pointer.h"

struct libinput_device {
  const char *id;
  bool touchpad, supported;
  unsigned refs, updates;
  struct pointer_settings applied;
};

struct libinput_device *libinput_device_ref(struct libinput_device *device) {
  device->refs++;
  return device;
}

struct libinput_device *libinput_device_unref(struct libinput_device *device) {
  assert(device->refs);
  device->refs--;
  return NULL;
}

int libinput_device_config_accel_is_available(struct libinput_device *device) { return device->supported; }
int libinput_device_config_left_handed_is_available(struct libinput_device *device) { return device->supported; }
int libinput_device_config_scroll_has_natural_scroll(struct libinput_device *device) { return device->supported; }
int libinput_device_config_tap_get_finger_count(struct libinput_device *device) { return device->touchpad && device->supported ? 3 : 0; }
int libinput_device_config_dwt_is_available(struct libinput_device *device) { return device->touchpad && device->supported; }

enum libinput_config_status libinput_device_config_accel_set_speed(struct libinput_device *device, double speed) {
  assert(device->supported);
  device->applied.speed = speed;
  device->updates++;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

enum libinput_config_status libinput_device_config_left_handed_set(struct libinput_device *device, int enabled) {
  assert(device->supported);
  device->applied.left_handed = enabled;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

enum libinput_config_status libinput_device_config_scroll_set_natural_scroll_enabled(struct libinput_device *device, int enabled) {
  assert(device->supported);
  device->applied.natural_scroll = enabled;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

enum libinput_config_status libinput_device_config_tap_set_enabled(
    struct libinput_device *device, enum libinput_config_tap_state state) {
  assert(device->touchpad && device->supported);
  device->applied.tap = state == LIBINPUT_CONFIG_TAP_ENABLED;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

enum libinput_config_status libinput_device_config_tap_set_drag_enabled(
    struct libinput_device *device, enum libinput_config_drag_state state) {
  assert(device->touchpad && device->supported);
  device->applied.tap_drag = state == LIBINPUT_CONFIG_DRAG_ENABLED;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

enum libinput_config_status libinput_device_config_dwt_set_enabled(
    struct libinput_device *device, enum libinput_config_dwt_state state) {
  assert(device->touchpad && device->supported);
  device->applied.disable_while_typing = state == LIBINPUT_CONFIG_DWT_ENABLED;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}

#ifdef REDIWM_LIBINPUT_133
uint32_t libinput_device_config_click_lock_get_modes(struct libinput_device *device) {
  return device->supported && !device->touchpad ? LIBINPUT_CONFIG_CLICK_LOCK_TIMEOUT : 0;
}
enum libinput_config_click_lock_mode libinput_device_config_click_lock_get_mode(struct libinput_device *device) {
  return device->applied.click_lock ? LIBINPUT_CONFIG_CLICK_LOCK_TIMEOUT : LIBINPUT_CONFIG_CLICK_LOCK_DISABLED;
}
enum libinput_config_status libinput_device_config_click_lock_set_mode(
    struct libinput_device *device, enum libinput_config_click_lock_mode mode) {
  assert(device->supported && !device->touchpad);
  device->applied.click_lock = mode == LIBINPUT_CONFIG_CLICK_LOCK_TIMEOUT;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}
enum libinput_config_tap_button_map libinput_device_config_tap_get_button_map(struct libinput_device *device) {
  switch (device->applied.tap_map) {
    case DESKTOP_TAP_MAP_LRM: return LIBINPUT_CONFIG_TAP_MAP_LRM;
    case DESKTOP_TAP_MAP_LRN: return LIBINPUT_CONFIG_TAP_MAP_LRN;
    default: return LIBINPUT_CONFIG_TAP_MAP_LMR;
  }
}
enum libinput_config_tap_button_map libinput_device_config_tap_get_default_button_map(struct libinput_device *device) {
  (void)device;
  return LIBINPUT_CONFIG_TAP_MAP_LMR;
}
enum libinput_config_status libinput_device_config_tap_set_button_map(
    struct libinput_device *device, enum libinput_config_tap_button_map map) {
  assert(device->supported && device->touchpad);
  device->applied.tap_map = map == LIBINPUT_CONFIG_TAP_MAP_LRN ? DESKTOP_TAP_MAP_LRN :
      map == LIBINPUT_CONFIG_TAP_MAP_LRM ? DESKTOP_TAP_MAP_LRM : DESKTOP_TAP_MAP_LMR;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}
enum libinput_config_multi_finger_drag_state libinput_device_config_tap_get_multi_finger_drag_enabled(struct libinput_device *device) {
  switch (device->applied.tap_drag_fingers) {
    case DESKTOP_TAP_DRAG_SINGLE: return LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_FINGER_ONLY;
    case DESKTOP_TAP_DRAG_SINGLE_TWO: return LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_AND_TWO_FINGER;
    default: return LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_TWO_THREE_FINGER;
  }
}
enum libinput_config_multi_finger_drag_state libinput_device_config_tap_get_default_multi_finger_drag_enabled(struct libinput_device *device) {
  (void)device;
  return LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_AND_TWO_FINGER;
}
enum libinput_config_status libinput_device_config_tap_set_multi_finger_drag_enabled(
    struct libinput_device *device, enum libinput_config_multi_finger_drag_state mode) {
  assert(device->supported && device->touchpad);
  device->applied.tap_drag_fingers = mode == LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_FINGER_ONLY ? DESKTOP_TAP_DRAG_SINGLE :
      mode == LIBINPUT_CONFIG_MULTI_FINGER_DRAG_SINGLE_AND_TWO_FINGER ? DESKTOP_TAP_DRAG_SINGLE_TWO : DESKTOP_TAP_DRAG_SINGLE_TWO_THREE;
  return LIBINPUT_CONFIG_STATUS_SUCCESS;
}
#endif

static void info(void *context, void *raw, struct pointer_info *result) {
  (void)context;
  struct libinput_device *device = raw;
  *result = (struct pointer_info){.touchpad = device->touchpad};
  if (device->id) snprintf(result->id, sizeof result->id, "%s", device->id);
}

static double default_touchpad_speed = -.4, default_pointer_speed = .25, chosen_speed = .8;

static void settings(void *context, const char *id, bool touchpad, struct pointer_settings *result) {
  (void)context;
  *result = (struct pointer_settings){.speed = touchpad ? default_touchpad_speed : default_pointer_speed, .natural_scroll = true,
      .tap = true, .tap_drag = true, .disable_while_typing = true, .click_lock = true,
      .tap_map = DESKTOP_TAP_MAP_LRN, .tap_drag_fingers = DESKTOP_TAP_DRAG_SINGLE};
  if (id && !strcmp(id, "pointer-v1:chosen")) {
    *result = (struct pointer_settings){.speed = chosen_speed, .left_handed = true};
  }
}

static void expect_default(struct libinput_device *device) {
  assert(device->applied.speed == (device->touchpad ? default_touchpad_speed : default_pointer_speed));
  assert(device->applied.natural_scroll && !device->applied.left_handed);
  if (device->touchpad)
    assert(device->applied.tap && device->applied.tap_drag && device->applied.disable_while_typing);
#ifdef REDIWM_LIBINPUT_133
  if (device->touchpad) {
    assert(!device->applied.click_lock);
    assert(device->applied.tap_map == DESKTOP_TAP_MAP_LRN);
    assert(device->applied.tap_drag_fingers == DESKTOP_TAP_DRAG_SINGLE);
  } else {
    assert(device->applied.click_lock);
    assert(device->applied.tap_map == DESKTOP_TAP_MAP_DEFAULT);
    assert(device->applied.tap_drag_fingers == DESKTOP_TAP_DRAG_DEFAULT);
  }
#endif
}

int main(void) {
  struct desktop_host host = {.pointer_info = info, .pointer_settings = settings};
  struct direct_pointers pointers;
  direct_pointers_init(&pointers, &host);
  // Start with a concrete nondefault map so restoring the default requires a write.
  struct libinput_device chosen = {.id = "pointer-v1:chosen", .supported = true, .touchpad = true,
                                   .applied.tap_map = DESKTOP_TAP_MAP_LRM};
  struct libinput_device other = {.id = "pointer-v1:other", .supported = true};
  struct libinput_device anonymous = {.touchpad = true, .supported = true};
  struct libinput_device unsupported = {.id = "pointer-v1:no-controls", .touchpad = true};
  assert(direct_pointer_added(&pointers, &chosen));
  assert(chosen.refs == 1 && chosen.updates == 1);
  assert(chosen.applied.speed == .8 && chosen.applied.left_handed && !chosen.applied.natural_scroll);
  assert(!chosen.applied.tap && !chosen.applied.tap_drag && !chosen.applied.disable_while_typing);
#ifdef REDIWM_LIBINPUT_133
  assert(chosen.applied.tap_map == DESKTOP_TAP_MAP_LMR);
  assert(chosen.applied.tap_drag_fingers == DESKTOP_TAP_DRAG_SINGLE_TWO);
#endif
  assert(direct_pointer_added(&pointers, &other));
  assert(direct_pointer_added(&pointers, &anonymous));
  assert(direct_pointer_added(&pointers, &unsupported));
  expect_default(&other);
  expect_default(&anonymous);
  assert(unsupported.refs == 1 && unsupported.updates == 0);

  // The second peer must not inherit the first device's explicit override.
  // Both use defaults even after one peer disconnects.
  struct libinput_device duplicate = {.id = chosen.id, .touchpad = true, .supported = true};
  assert(direct_pointer_added(&pointers, &duplicate));
  expect_default(&chosen);
  expect_default(&duplicate);
  assert(chosen.updates == 2 && other.updates == 1);
  default_touchpad_speed = -.2;
  default_pointer_speed = .6;
  chosen_speed = .95;
  direct_pointers_refresh(&pointers);
  expect_default(&chosen);
  expect_default(&duplicate);
  expect_default(&anonymous);
  expect_default(&other);
  assert(chosen.refs == 1 && chosen.updates == 3 && other.updates == 2);
  assert(unsupported.refs == 1 && unsupported.updates == 0);
  direct_pointer_removed(&pointers, &duplicate);
  expect_default(&chosen);
  assert(duplicate.refs == 0 && chosen.updates == 3);
  direct_pointer_removed(&pointers, &chosen);
  assert(chosen.refs == 0);
  // A fresh connection can apply an unambiguous persisted preference again.
  assert(direct_pointer_added(&pointers, &chosen));
  assert(chosen.applied.speed == chosen_speed);
#ifdef REDIWM_LIBINPUT_133
  assert(chosen.applied.tap_map == DESKTOP_TAP_MAP_LMR);
  assert(chosen.applied.tap_drag_fingers == DESKTOP_TAP_DRAG_SINGLE_TWO);
#endif
  direct_pointers_finish(&pointers);
  assert(wl_list_empty(&pointers.devices));
  assert(chosen.refs == 0 && other.refs == 0 && anonymous.refs == 0 && unsupported.refs == 0);
  puts("Native pointer preferences passed: overrides, defaults, capabilities, collisions, reconnect and teardown");
}
