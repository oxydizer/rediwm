// Parent and direct input share the same versioned pointer events.
#include "seat_internal.h"

enum { WHEEL_STEP = 120 };

// Keep both axes and their metadata in a single pointer frame. Older
// parents lack frames and send only the axis value.
static void pointer_frame(void *data, struct wl_pointer *pointer) {
  struct seat *seat = data;
  if (!seat->scrolling) return;
  seat->scrolling = false;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->pointers)
    if (owns(resource, seat->hover)) frame(resource);
}

static void axis(void *data, struct wl_pointer *pointer, uint32_t time, uint32_t axis, wl_fixed_t value) {
  struct seat *seat = data;
  idle_activity(seat);
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->pointers)
    if (owns(resource, seat->hover)) wl_pointer_send_axis(resource, time, axis, value);
  seat->scrolling = true;
  if (pointer && wl_pointer_get_version(pointer) < WL_POINTER_FRAME_SINCE_VERSION) pointer_frame(seat, pointer);
}

static void axis_source(void *data, struct wl_pointer *pointer, uint32_t source) {
  struct seat *seat = data;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->pointers) {
    int version = wl_resource_get_version(resource);
    if (!owns(resource, seat->hover) || version < WL_POINTER_AXIS_SOURCE_SINCE_VERSION) continue;
    bool legacy = source == WL_POINTER_AXIS_SOURCE_WHEEL_TILT && version < WL_POINTER_AXIS_SOURCE_WHEEL_TILT_SINCE_VERSION;
    wl_pointer_send_axis_source(resource, legacy ? WL_POINTER_AXIS_SOURCE_WHEEL : source);
  }
}

static void axis_stop(void *data, struct wl_pointer *pointer, uint32_t time, uint32_t axis) {
  struct seat *seat = data;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->pointers)
    if (owns(resource, seat->hover) && wl_resource_get_version(resource) >= WL_POINTER_AXIS_STOP_SINCE_VERSION)
      wl_pointer_send_axis_stop(resource, time, axis);
  seat->scrolling = true;
}

static void axis_direction(void *data, struct wl_pointer *pointer, uint32_t axis, uint32_t direction) {
  struct seat *seat = data;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->pointers)
    if (owns(resource, seat->hover) && wl_resource_get_version(resource) >= WL_POINTER_AXIS_RELATIVE_DIRECTION_SINCE_VERSION)
      wl_pointer_send_axis_relative_direction(resource, axis, direction);
}

static void axis_value120(void *data, struct wl_pointer *pointer, uint32_t axis, int32_t value) {
  struct seat *seat = data;
  idle_activity(seat);
  if (!seat->hover || axis > WL_POINTER_AXIS_HORIZONTAL_SCROLL || !value) return;
  int64_t total = (int64_t)seat->wheel_remainder[axis] + value;
  int32_t steps = total / WHEEL_STEP;
  seat->wheel_remainder[axis] = total % WHEEL_STEP;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->pointers) {
    if (!owns(resource, seat->hover)) continue;
    int version = wl_resource_get_version(resource);
    if (version >= WL_POINTER_AXIS_VALUE120_SINCE_VERSION)
      wl_pointer_send_axis_value120(resource, axis, value);
    else if (steps && version >= WL_POINTER_AXIS_DISCRETE_SINCE_VERSION)
      wl_pointer_send_axis_discrete(resource, axis, steps);
  }
}

static void axis_discrete(void *data, struct wl_pointer *pointer, uint32_t axis, int32_t steps) {
  int64_t units = (int64_t)steps * WHEEL_STEP;
  if (units >= INT32_MIN && units <= INT32_MAX) axis_value120(data, pointer, axis, (int32_t)units);
}

const struct wl_pointer_listener seat_pointer_events = {
    .enter = seat_enter, .leave = seat_leave, .motion = seat_motion, .button = seat_button, .axis = axis,
    .frame = pointer_frame, .axis_source = axis_source, .axis_stop = axis_stop, .axis_discrete = axis_discrete,
    .axis_value120 = axis_value120, .axis_relative_direction = axis_direction};
