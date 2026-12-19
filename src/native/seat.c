// One parent seat, one child seat. Parent serials never cross displays.
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <wayland-client.h>
#include <wayland-server-protocol.h>
#include "seat.h"
#include "drag.h"
#include "desktop.h"
#include "xdg-client.h"
#include <math.h>

enum { SEAT_VERSION = 9, WHEEL_STEP = 120 };

extern void native_resize(int width, int height, double dx, double dy, bool top, bool bottom,
                          bool left, bool right, const struct size_limits *limits, struct rediwm_snap *result);

static bool owns(struct wl_resource *device, struct surface *target) {
  return target && target->base && wl_resource_get_client(device) == wl_resource_get_client(target->base);
}

static uint32_t serial(struct seat *seat) {
  return wl_display_next_serial(seat->server->display);
}

static bool mapped(struct surface *surface) {
  return surface && surface->root && surface->base;
}

// A button release can precede the client's reply to its press. Keep a
// short history, scoped to keyboard focus, and consume each serial once.
void remember_input(struct seat *seat, struct wl_resource *device, uint32_t serial) {
  if (!owns(device, seat->focus)) return;
  if (seat->input_count && seat->input_serials[(seat->input_next + INPUT_HISTORY - 1) % INPUT_HISTORY] == serial) return;
  seat->input_serials[seat->input_next] = serial;
  seat->input_next = (seat->input_next + 1) % INPUT_HISTORY;
  if (seat->input_count < INPUT_HISTORY) seat->input_count++;
}

bool seat_take_serial(struct seat *seat, struct wl_client *client, uint32_t serial) {
  if (!seat->focus || !seat->focus->base || wl_resource_get_client(seat->focus->base) != client) return false;
  for (unsigned i = 0; i < seat->input_count; i++) {
    if (seat->input_serials[i] != serial) continue;
    seat->input_count = seat->input_next = 0;
    return true;
  }
  return false;
}

static bool allow_popup(struct surface *surface, struct wl_resource *binding, uint32_t serial) {
  struct seat *seat = surface->server->seat;
  return wl_resource_get_user_data(binding) == seat && seat->focus == surface->popup.parent &&
      !seat->grab.target && seat_take_serial(seat, wl_resource_get_client(binding), serial);
}

static struct surface *grab_root(struct seat *seat) {
  struct surface *popup = popup_grab(seat->server);
  if (!popup) return NULL;
  while (popup->popup.parent && popup->popup.parent->popup.grabbed) popup = popup->popup.parent;
  return popup;
}

static void frame(struct wl_resource *resource) {
  if (wl_resource_get_version(resource) >= WL_POINTER_FRAME_SINCE_VERSION)
    wl_pointer_send_frame(resource);
}

static void pointer_enter(struct seat *seat, struct wl_resource *resource, uint32_t event) {
  wl_pointer_send_enter(resource, event, seat->hover->base, seat->sx, seat->sy);
  frame(resource);
}

static void hover(struct seat *seat, struct surface *target) {
  if (seat->hover == target) return;
  struct wl_resource *resource;
  uint32_t leave = serial(seat), enter = serial(seat);
  wl_resource_for_each(resource, &seat->pointers) {
    if (!owns(resource, seat->hover)) continue;
    wl_pointer_send_leave(resource, leave, seat->hover->base);
    frame(resource);
  }
  seat->scrolling = false;
  memset(seat->wheel_remainder, 0, sizeof seat->wheel_remainder);
  seat->hover = target;
  cursor_focus(&seat->cursor, target, enter);
  wl_resource_for_each(resource, &seat->pointers)
    if (owns(resource, target)) pointer_enter(seat, resource, enter);
}

void seat_begin_drag(struct seat *seat) {
  seat->press_serial = 0;
  hover(seat, NULL);
}

static void send_modifiers(struct seat *seat, struct wl_resource *resource, uint32_t event) {
  wl_keyboard_send_modifiers(resource, event, seat->depressed, seat->latched, seat->locked, seat->group);
}

static void keyboard_enter(struct seat *seat, struct wl_resource *resource, uint32_t event) {
  wl_keyboard_send_enter(resource, event, seat->focus->base, &seat->keys);
  send_modifiers(seat, resource, event);
}

static void desktop_modifiers(struct seat *seat) {
  const struct desktop_host *host = seat->server->desktop_input;
  if (host)
    host->modifiers(host->context, seat->depressed, seat->latched, seat->locked, seat->group);
}

void seat_desktop_ready(struct seat *seat) {
  const struct desktop_host *host = seat->server->desktop_input;
  if (!host) return;
  host->keymap(host->context, seat->keymap,
               seat->format == WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 ? seat->size : 0);
  host->repeat(host->context, seat->rate, seat->delay);
  desktop_modifiers(seat);
}

static void focus(struct seat *seat, struct surface *target) {
  const struct desktop_host *host = seat->server->desktop_input;
  bool desktop = host && seat->active && !target;
  if (seat->desktop_focus != desktop) {
    seat->desktop_focus = desktop;
    if (desktop) desktop_modifiers(seat);
    else if (host) {
      host->blur(host->context);
      desktop_changed(seat->server);
    }
  }
  if (seat->focus == target) return text_sync(seat);
  struct wl_resource *resource;
  uint32_t leave = serial(seat), enter = serial(seat);
  wl_resource_for_each(resource, &seat->keyboards)
    if (owns(resource, seat->focus)) wl_keyboard_send_leave(resource, leave, seat->focus->base);
  seat->focus = target;
  seat->input_count = seat->input_next = 0;
  clipboard_focus(&seat->clipboard, target ? wl_resource_get_client(target->base) : NULL);
  window_focus(seat->server, target);
  wl_resource_for_each(resource, &seat->keyboards)
    if (owns(resource, target)) keyboard_enter(seat, resource, enter);
  text_sync(seat);
}

static void sync_focus(struct seat *seat) {
  touch_sync(&seat->touch);
  drag_sync(seat);
  if (seat->grab.target && !mapped(seat->grab.target)) seat->grab.target = NULL;
  // A disappearing grab owner must not redirect its releases to a sibling.
  seat->panel_hover = desktop_panel_motion(seat->server, wl_fixed_to_double(seat->x),
      wl_fixed_to_double(seat->y), seat->inside && (!seat->buttons || seat->panel_grab));
  struct surface *popup = popup_grab(seat->server);
  if (!seat->buttons) {
    struct surface *target = seat->panel_hover || !seat->inside ? NULL :
        surface_at(seat->server, seat->x, seat->y, &seat->sx, &seat->sy);
    if (popup && target && target->root != popup->popup.parent->root) target = NULL;
    hover(seat, target);
  }
  else if (!mapped(seat->hover) || !surface_local(seat->hover, seat->x, seat->y, true, &seat->sx, &seat->sy)) hover(seat, NULL);
  desktop_motion(seat->server, wl_fixed_to_double(seat->x), wl_fixed_to_double(seat->y),
                 seat->inside && !popup && !seat->hover && !seat->panel_hover && (!seat->buttons || seat->desktop_grab));
  // Selection survives parent keyboard leave, but never child unmap.
  if (!mapped(seat->selected)) seat->selected = NULL;
  if (!seat->active || seat->keymap < 0) return;
  if (seat->server->pending_focus) {
    struct surface *surface;
    wl_list_for_each(surface, &seat->server->surfaces, link) {
      if (surface->map_id == seat->server->pending_focus && mapped(surface)) {
        seat->selected = surface;
        seat->server->desktop_selected = false;
        break;
      }
    }
    seat->server->pending_focus = 0;
  }
  if (!seat->selected && !seat->server->desktop_selected) {
    struct scene_view *view;
    wl_list_for_each_reverse(view, &seat->server->stack, link) {
      struct surface *surface = view->surface;
      if (!surface || !surface->top || !mapped(surface)) continue;
      seat->selected = surface;
      break;
    }
  }
  const struct desktop_host *host = seat->server->desktop_input;
  if (seat->selected) seat->selected = window_modal(seat->selected);
  struct surface *target = mapped(popup) ? popup : seat->selected;
  focus(seat, host && host->menu_open(host->context) ? NULL : target);
}

bool seat_touch_focus(struct seat *seat, struct surface *target) {
  const struct desktop_host *host = seat->server->desktop_input;
  if (host && host->menu_open(host->context)) return false;
  struct surface *popup = grab_root(seat);
  if (popup && (!target || popup->root != target->root)) {
    popup_dismiss(popup);
    return false;
  }
  if (!target) return false;
  seat->server->desktop_selected = false;
  seat->selected = target->root;
  sync_focus(seat);
  return true;
}

static void move_to(struct surface *surface, struct rediwm_snap box) {
  int64_t x = (int64_t)box.x - surface->window.geometry.x;
  int64_t y = (int64_t)box.y - surface->window.geometry.y;
  rediwm_node_set_position(&surface->tree->node, rediwm_node_coordinate(x), rediwm_node_coordinate(y));
  repaint(surface->server);
}

static void drag(struct seat *seat) {
  struct grab *grab = &seat->grab;
  struct surface *surface = grab->target;
  double dx = wl_fixed_to_double(seat->x) - wl_fixed_to_double(seat->press_x);
  double dy = wl_fixed_to_double(seat->y) - wl_fixed_to_double(seat->press_y);
  struct rediwm_snap box = grab->initial;
  if (!grab->edges) {
    box.x = rediwm_node_coordinate((int64_t)box.x + lround(dx));
    box.y = rediwm_node_coordinate((int64_t)box.y + lround(dy));
    move_to(surface, box);
    return;
  }
  struct size_limits limits = surface->window.limits;
  if (!limits.max_width || limits.max_width > MAX_SIDE) limits.max_width = MAX_SIDE;
  if (!limits.max_height || limits.max_height > MAX_SIDE) limits.max_height = MAX_SIDE;
  uint32_t edges = grab->edges;
  native_resize(box.width, box.height, dx, dy,
                edges & XDG_TOPLEVEL_RESIZE_EDGE_TOP, edges & XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM,
                edges & XDG_TOPLEVEL_RESIZE_EDGE_LEFT, edges & XDG_TOPLEVEL_RESIZE_EDGE_RIGHT,
                &limits, &box);
  box.x = rediwm_node_coordinate((int64_t)grab->initial.x + box.x);
  box.y = rediwm_node_coordinate((int64_t)grab->initial.y + box.y);
  if (box.width == grab->requested.width && box.height == grab->requested.height) return;
  grab->requested = box;
  window_resize(surface, box, edges, true);
}

static void end_grab(struct seat *seat, bool cancel) {
  struct grab grab = seat->grab;
  seat->grab = (struct grab){0};
  if (!grab.target) return;
  if (grab.edges)
    window_resize(grab.target, cancel ? grab.initial : grab.requested, grab.edges, false);
  else if (cancel) move_to(grab.target, grab.initial);
}

static void begin_grab(struct surface *surface, struct wl_resource *binding, uint32_t event, uint32_t edges) {
  struct seat *seat = surface->server->seat;
  if (surface->maximized || surface->fullscreen ||
      surface->window.ack.state == XDG_TOPLEVEL_STATE_MAXIMIZED ||
      surface->window.ack.state == XDG_TOPLEVEL_STATE_FULLSCREEN) return;
  if (wl_resource_get_user_data(binding) != seat || !seat->buttons || event != seat->press_serial ||
      !seat->hover || seat->hover->root != surface || !mapped(surface)) return;
  struct rediwm_snap box = window_bounds(surface);
  if (box.width < 1 || box.height < 1 || box.width > MAX_SIDE || box.height > MAX_SIDE) return;
  seat->press_serial = 0;
  seat->grab = (struct grab){.target = surface, .initial = box, .edges = edges};
  hover(seat, NULL);
  window_raise(surface);
  if (edges) repaint(surface->server);
  drag(seat);
}

static void enter(void *data, struct wl_pointer *pointer, uint32_t parent_serial,
                  struct wl_surface *surface, wl_fixed_t x, wl_fixed_t y) {
  struct seat *seat = data;
  if (pointer && seat->touch.emulating) touch_interrupt(&seat->touch);
  seat->cursor.parent_serial = parent_serial;
  seat->cursor.inside = true;
  seat->inside = true;
  seat->x = x;
  seat->y = y;
  sync_focus(seat);
}

static void leave(void *data, struct wl_pointer *pointer, uint32_t parent_serial,
                  struct wl_surface *surface) {
  struct seat *seat = data;
  if (pointer && seat->touch.emulating) touch_interrupt(&seat->touch);
  seat->cursor.inside = false;
  drag_cancel(seat);
  seat->inside = false;
  end_grab(seat, true);
  seat->press_serial = 0;
  seat->buttons = 0;
  seat->dismiss_grab = false;
  seat->desktop_grab = false;
  seat->panel_grab = seat->panel_hover = false;
  desktop_panel_motion(seat->server, 0, 0, false);
  hover(seat, NULL);
  desktop_motion(seat->server, 0, 0, false);
}

void seat_motion(void *data, struct wl_pointer *pointer, uint32_t time, wl_fixed_t x, wl_fixed_t y) {
  struct seat *seat = data;
  if (pointer && seat->touch.emulating) touch_interrupt(&seat->touch);
  int dx = wl_fixed_to_int(x) - wl_fixed_to_int(seat->x);
  int dy = wl_fixed_to_int(y) - wl_fixed_to_int(seat->y);
  seat->x = x;
  seat->y = y;
  if (seat->transfer) {
    drag_motion(seat, time);
    if (seat->server->drag_icon) {
      struct rediwm_node *node = &seat->server->drag_icon->tree->node;
      rediwm_node_set_position(node, rediwm_node_coordinate((int64_t)node->x + dx),
                               rediwm_node_coordinate((int64_t)node->y + dy));
      repaint(seat->server);
    }
    return;
  }
  if (seat->grab.target) return drag(seat);
  struct surface *previous = seat->hover;
  sync_focus(seat);
  if (!previous || previous != seat->hover) return;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->pointers) {
    if (!owns(resource, previous)) continue;
    wl_pointer_send_motion(resource, time, seat->sx, seat->sy);
    frame(resource);
  }
}

void seat_activate_window(struct seat *seat, struct surface *surface) {
  for (struct surface *owner = surface; owner; owner = owner->owner) owner->minimized = false;
  window_refresh(seat->server);
  surface = window_modal(surface);
  window_raise(surface);
  seat->server->desktop_selected = false;
  seat->selected = surface;
  repaint(seat->server);
}

static bool has_window(struct surface *surface) {
  return surface->map_id && surface->top && surface->base && surface->visual.buffer->image;
}

static void toggle_window(struct seat *seat, uint64_t id) {
  struct surface *surface;
  wl_list_for_each(surface, &seat->server->surfaces, link) {
    if (surface->map_id != id || !has_window(surface)) continue;
    if (seat->focus && window_owner(seat->focus->root) == surface && !surface->minimized) return window_minimize(surface);
    // A taskbar entry represents the whole owner group. Restore its
    // most recently focused member if that mapping still exists.
    struct surface *member;
    wl_list_for_each(member, &seat->server->surfaces, link) {
      if (member->map_id == surface->last_active && has_window(member) &&
          !member->minimized && window_owner(member) == surface) return seat_activate_window(seat, member);
    }
    return seat_activate_window(seat, surface);
  }
}

// Walk the stable taskbar order, including minimized and overflow windows.
// Raising a scene tree never changes the order of the surface list.
static void cycle_windows(struct seat *seat, int direction) {
  struct surface *surface, *first = NULL, *previous = NULL, *target = NULL;
  wl_list_for_each(surface, &seat->server->surfaces, link) {
    if (!has_window(surface)) continue;
    if (!first) first = surface;
    if (direction > 0 && previous == seat->selected) target = surface;
    if (direction < 0 && surface == seat->selected) target = previous;
    previous = surface;
  }
  if (!target) target = direction > 0 ? first : previous;
  if (target && target != seat->selected) seat_activate_window(seat, target);
}

void seat_button(void *data, struct wl_pointer *pointer, uint32_t parent_serial,
                   uint32_t time, uint32_t code, uint32_t state) {
  struct seat *seat = data;
  if (pointer && seat->touch.emulating) touch_interrupt(&seat->touch);
  bool pressed = state == WL_POINTER_BUTTON_STATE_PRESSED;
  if (seat->transfer) {
    if (pressed) seat->buttons++;
    else if (seat->buttons) seat->buttons--;
    if (!seat->buttons) drag_release(seat);
    sync_focus(seat);
    return;
  }
  struct surface *popup = grab_root(seat);
  if (seat->dismiss_grab || (popup && pressed && !seat->buttons && !seat->hover)) {
    if (pressed) seat->buttons++;
    else if (seat->buttons) seat->buttons--;
    seat->dismiss_grab = seat->buttons != 0;
    if (popup) popup_dismiss(popup);
    sync_focus(seat);
    return;
  }
  if (seat->panel_grab || (pressed && !seat->buttons && seat->panel_hover)) {
    if (pressed) seat->buttons++;
    else if (seat->buttons) seat->buttons--;
    seat->panel_grab = seat->buttons != 0;
    const struct desktop_host *host = seat->server->desktop_input;
    uint64_t id = host->panel_button(host->context, code, pressed);
    if (id) toggle_window(seat, id);
    desktop_changed(seat->server);
    sync_focus(seat);
    return;
  }
  if (pressed) {
    if (!seat->buttons) {
      seat->desktop_grab = seat->server->desktop_input && seat->inside && !seat->hover;
      if (seat->hover || seat->desktop_grab) {
        seat->server->desktop_selected = seat->desktop_grab;
        seat->selected = seat->hover ? seat->hover->root : NULL;
        sync_focus(seat);
      }
    }
    seat->buttons++;
  } else if (seat->buttons) seat->buttons--;
  else return;
  if (!seat->buttons) {
    seat->press_serial = 0;
    end_grab(seat, false);
  }
  if (seat->desktop_grab) {
    const struct desktop_host *host = seat->server->desktop_input;
    host->button(host->context, code, state == WL_POINTER_BUTTON_STATE_PRESSED);
    desktop_changed(seat->server);
    if (!seat->buttons) seat->desktop_grab = false;
  }
  struct wl_resource *resource;
  uint32_t event = serial(seat);
  if (state == WL_POINTER_BUTTON_STATE_PRESSED && seat->buttons == 1 && seat->hover) {
    seat->press_serial = event;
    seat->press_x = seat->x;
    seat->press_y = seat->y;
  }
  wl_resource_for_each(resource, &seat->pointers) {
    if (!owns(resource, seat->hover)) continue;
    remember_input(seat, resource, event);
    wl_pointer_send_button(resource, event, time, code, state);
    frame(resource);
  }
  sync_focus(seat);
}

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

static void keymap(void *data, struct wl_keyboard *keyboard, uint32_t format, int fd, uint32_t size) {
  struct seat *seat = data;
  if (seat->keymap >= 0) close(seat->keymap);
  seat->keymap = fd;
  seat->format = format;
  seat->size = size;
  seat_desktop_ready(seat);
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->keyboards)
    wl_keyboard_send_keymap(resource, format, fd, size);
  sync_focus(seat);
}

static void keyboard_in(void *data, struct wl_keyboard *keyboard, uint32_t parent_serial,
                        struct wl_surface *surface, struct wl_array *keys) {
  struct seat *seat = data;
  if (wl_array_copy(&seat->keys, keys) < 0) return;
  seat->active = true;
  sync_focus(seat);
}

static void keyboard_out(void *data, struct wl_keyboard *keyboard, uint32_t parent_serial,
                         struct wl_surface *surface) {
  struct seat *seat = data;
  seat->active = false;
  drag_cancel(seat);
  struct surface *popup = grab_root(seat);
  if (popup) popup_dismiss(popup);
  seat->consumed_escape = false;
  end_grab(seat, true);
  seat->keys.size = 0;
  seat->depressed = seat->latched = seat->locked = seat->group = 0;
  focus(seat, NULL);
}

static void key(void *data, struct wl_keyboard *keyboard, uint32_t parent_serial,
                uint32_t time, uint32_t code, uint32_t state) {
  struct seat *seat = data;
  if (!seat->active) return;
  enum { EVDEV_ESCAPE = 1 };
  if (code == EVDEV_ESCAPE && (seat->grab.target || seat->transfer || seat->consumed_escape)) {
    seat->consumed_escape = state == WL_KEYBOARD_KEY_STATE_PRESSED;
    if (seat->consumed_escape) {
      drag_cancel(seat);
      end_grab(seat, true);
    }
    return;
  }
  const struct desktop_host *host = seat->server->desktop_input;
  // Keep shell-only presses out of wl_keyboard.enter and suppress their
  // matching releases even when dismissal restores the child immediately.
  bool pressed = state == WL_KEYBOARD_KEY_STATE_PRESSED;
  if (pressed && host && host->menu_open(host->context)) {
    host->key(host->context, code, true);
    desktop_changed(seat->server);
    return;
  }
  if (pressed && host && !seat->buttons && !popup_grab(seat->server)) {
    switch (host->shortcut(host->context, code)) {
      case SHORTCUT_NEXT: return cycle_windows(seat, 1);
      case SHORTCUT_PREVIOUS: return cycle_windows(seat, -1);
      case SHORTCUT_CLOSE: return window_close(seat->selected);
      default: break;
    }
  }
  uint32_t *held;
  if (pressed) {
    held = wl_array_add(&seat->keys, sizeof *held);
    if (!held) return;
    *held = code;
  } else {
    bool found = false;
    wl_array_for_each(held, &seat->keys) {
      if (*held != code) continue;
      seat->keys.size -= sizeof *held;
      *held = ((uint32_t *)seat->keys.data)[seat->keys.size / sizeof *held];
      found = true;
      break;
    }
    if (!found && !seat->desktop_focus) return;
  }
  if (host && seat->desktop_focus) {
    host->key(host->context, code, state == WL_KEYBOARD_KEY_STATE_PRESSED);
    desktop_changed(seat->server);
    return;
  }
  struct wl_resource *resource;
  uint32_t event = serial(seat);
  wl_resource_for_each(resource, &seat->keyboards) {
    if (!owns(resource, seat->focus)) continue;
    remember_input(seat, resource, event);
    wl_keyboard_send_key(resource, event, time, code, state);
  }
}

static void modifiers(void *data, struct wl_keyboard *keyboard, uint32_t parent_serial,
                      uint32_t depressed, uint32_t latched, uint32_t locked, uint32_t group) {
  struct seat *seat = data;
  seat->depressed = depressed;
  seat->latched = latched;
  seat->locked = locked;
  seat->group = group;
  desktop_modifiers(seat);
  struct wl_resource *resource;
  uint32_t event = serial(seat);
  wl_resource_for_each(resource, &seat->keyboards)
    if (owns(resource, seat->focus)) send_modifiers(seat, resource, event);
}

static void repeat(void *data, struct wl_keyboard *keyboard, int32_t rate, int32_t delay) {
  struct seat *seat = data;
  seat->rate = rate;
  seat->delay = delay;
  const struct desktop_host *host = seat->server->desktop_input;
  if (host) host->repeat(host->context, rate, delay);
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->keyboards)
    if (wl_resource_get_version(resource) >= WL_KEYBOARD_REPEAT_INFO_SINCE_VERSION)
      wl_keyboard_send_repeat_info(resource, rate, delay);
}

const struct wl_pointer_listener seat_pointer_events = {
    .enter = enter, .leave = leave, .motion = seat_motion, .button = seat_button, .axis = axis,
    .frame = pointer_frame, .axis_source = axis_source, .axis_stop = axis_stop, .axis_discrete = axis_discrete,
    .axis_value120 = axis_value120, .axis_relative_direction = axis_direction};
const struct wl_keyboard_listener seat_keyboard_events = {
    .keymap = keymap, .enter = keyboard_in, .leave = keyboard_out,
    .key = key, .modifiers = modifiers, .repeat_info = repeat};

static void capabilities(void *data, struct wl_seat *parent, uint32_t flags) {
  struct seat *seat = data;
  if (flags & WL_SEAT_CAPABILITY_POINTER) {
    if (!seat->pointer) {
      seat->pointer = wl_seat_get_pointer(parent);
      cursor_pointer(&seat->cursor, seat->pointer);
      if (seat->pointer) wl_pointer_add_listener(seat->pointer, &seat_pointer_events, seat);
    }
  } else if (seat->pointer) {
    leave(seat, seat->pointer, 0, NULL);
    cursor_pointer(&seat->cursor, NULL);
    if (wl_pointer_get_version(seat->pointer) >= WL_POINTER_RELEASE_SINCE_VERSION)
      wl_pointer_release(seat->pointer);
    else wl_pointer_destroy(seat->pointer);
    seat->pointer = NULL;
  }
  if (flags & WL_SEAT_CAPABILITY_KEYBOARD) {
    if (!seat->keyboard) {
      seat->keyboard = wl_seat_get_keyboard(parent);
      if (seat->keyboard) wl_keyboard_add_listener(seat->keyboard, &seat_keyboard_events, seat);
    }
  } else if (seat->keyboard) {
    keyboard_out(seat, seat->keyboard, 0, NULL);
    if (wl_keyboard_get_version(seat->keyboard) >= WL_KEYBOARD_RELEASE_SINCE_VERSION)
      wl_keyboard_release(seat->keyboard);
    else wl_keyboard_destroy(seat->keyboard);
    seat->keyboard = NULL;
    if (seat->keymap >= 0) close(seat->keymap);
    seat->keymap = -1;
    seat->rate = seat->delay = 0;
  }
  touch_capability(&seat->touch, parent, flags & WL_SEAT_CAPABILITY_TOUCH);
  seat_capabilities(seat, (seat->touch.parent ? WL_SEAT_CAPABILITY_TOUCH | WL_SEAT_CAPABILITY_POINTER : 0) |
                       (seat->pointer ? WL_SEAT_CAPABILITY_POINTER : 0) |
                       (seat->keyboard ? WL_SEAT_CAPABILITY_KEYBOARD : 0));
}

void seat_capabilities(struct seat *seat, uint32_t flags) {
  seat->capabilities = flags;
  seat->observed |= seat->capabilities;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->bindings)
    wl_seat_send_capabilities(resource, seat->capabilities);
}

static void parent_name(void *data, struct wl_seat *parent, const char *name) {}

void seat_bind_parent(struct seat *seat, struct wl_registry *registry, uint32_t name, uint32_t version) {
  static const struct wl_seat_listener listener = {.capabilities = capabilities, .name = parent_name};
  if (seat->parent) return;
  seat->name = name;
  seat->parent = wl_registry_bind(registry, name, &wl_seat_interface,
      version < SEAT_VERSION ? version : SEAT_VERSION);
  if (seat->parent) wl_seat_add_listener(seat->parent, &listener, seat);
}

void seat_remove_parent(struct seat *seat, uint32_t name) {
  if (!seat->parent || seat->name != name) return;
  capabilities(seat, seat->parent, 0);
  wl_seat_destroy(seat->parent);
  seat->parent = NULL;
}

static void release(struct wl_client *client, struct wl_resource *resource) {
  wl_resource_destroy(resource);
}

static void unbind(struct wl_resource *resource) {
  wl_list_remove(wl_resource_get_link(resource));
}

static struct wl_resource *bind_resource(struct wl_client *client, uint32_t id, uint32_t version,
    const struct wl_interface *interface, const void *requests, struct seat *seat, struct wl_list *list) {
  struct wl_resource *resource = wl_resource_create(client, interface, version, id);
  if (!resource) {
    wl_client_post_no_memory(client);
    return NULL;
  }
  wl_resource_set_implementation(resource, requests, seat, unbind);
  wl_list_insert(list, wl_resource_get_link(resource));
  return resource;
}

static void get_pointer(struct wl_client *client, struct wl_resource *binding, uint32_t id) {
  static const struct wl_pointer_interface requests = {.set_cursor = cursor_set, .release = release};
  struct seat *seat = wl_resource_get_user_data(binding);
  if (!(seat->observed & WL_SEAT_CAPABILITY_POINTER))
    return wl_resource_post_error(binding, WL_SEAT_ERROR_MISSING_CAPABILITY, "no pointer device");
  struct wl_resource *resource = bind_resource(client, id, wl_resource_get_version(binding),
      &wl_pointer_interface, &requests, seat, &seat->pointers);
  if (resource && owns(resource, seat->hover)) pointer_enter(seat, resource, seat->cursor.child_serial);
}

static void get_keyboard(struct wl_client *client, struct wl_resource *binding, uint32_t id) {
  static const struct wl_keyboard_interface requests = {.release = release};
  struct seat *seat = wl_resource_get_user_data(binding);
  if (!(seat->observed & WL_SEAT_CAPABILITY_KEYBOARD))
    return wl_resource_post_error(binding, WL_SEAT_ERROR_MISSING_CAPABILITY, "no keyboard device");
  struct wl_resource *resource = bind_resource(client, id, wl_resource_get_version(binding),
      &wl_keyboard_interface, &requests, seat, &seat->keyboards);
  if (!resource) return;
  if (wl_resource_get_version(resource) >= WL_KEYBOARD_REPEAT_INFO_SINCE_VERSION)
    wl_keyboard_send_repeat_info(resource, seat->rate, seat->delay);
  if (seat->keymap >= 0)
    wl_keyboard_send_keymap(resource, seat->format, seat->keymap, seat->size);
  if (owns(resource, seat->focus)) keyboard_enter(seat, resource, serial(seat));
}

static void get_touch(struct wl_client *client, struct wl_resource *binding, uint32_t id) {
  struct seat *seat = wl_resource_get_user_data(binding);
  if (!(seat->observed & WL_SEAT_CAPABILITY_TOUCH))
    return wl_resource_post_error(binding, WL_SEAT_ERROR_MISSING_CAPABILITY, "no touch device");
  touch_bind(&seat->touch, client, binding, id);
}

static void bind_seat(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wl_seat_interface requests = {
    .get_pointer = get_pointer, .get_keyboard = get_keyboard, .get_touch = get_touch, .release = release};
  struct seat *seat = data;
  struct wl_resource *binding = bind_resource(client, id, version, &wl_seat_interface,
      &requests, seat, &seat->bindings);
  if (!binding) return;
  if (version >= WL_SEAT_NAME_SINCE_VERSION) wl_seat_send_name(binding, "native");
  wl_seat_send_capabilities(binding, seat->capabilities);
}

bool seat_init(struct server *server) {
  struct seat *seat = calloc(1, sizeof *seat);
  if (!seat) return false;
  seat->server = server;
  seat->cursor.server = server;
  seat->touch.server = server;
  wl_list_init(&seat->touch.devices);
  wl_list_init(&seat->text.inputs);
  seat->keymap = -1;
  wl_array_init(&seat->keys);
  wl_list_init(&seat->bindings);
  wl_list_init(&seat->pointers);
  wl_list_init(&seat->keyboards);
  server->seat = seat;
  server->sync_focus = sync_focus;
  server->begin_grab = begin_grab;
  server->allow_popup = allow_popup;
  return activation_init(seat) && clipboard_init(&seat->clipboard, seat, server->display) &&
      wl_global_create(server->display, &wl_seat_interface, SEAT_VERSION, seat, bind_seat) != NULL;
}

void seat_finish(struct seat *seat) {
  if (!seat) return;
  seat->grab.target = NULL;
  seat->hover = seat->focus = seat->selected = NULL; // Child resources have already been destroyed.
  seat_remove_parent(seat, seat->name);
  if (seat->keymap >= 0) close(seat->keymap);
  text_finish(seat);
  cursor_finish(&seat->cursor);
  wl_array_release(&seat->keys);
  free(seat);
}
