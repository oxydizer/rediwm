// Drive the actual listener with libwayland lists and record outgoing events.
#include "seat_internal.h"
#include "desktop.h"
#include <assert.h>
#include <stdarg.h>

struct target {
  struct wl_list link;
  int version;
  unsigned events[16], count;
  int32_t last;
  struct wl_client *client;
};

int wl_resource_get_version(const struct wl_resource *r) { return ((const struct target *)r)->version; }
struct wl_client *wl_resource_get_client(struct wl_resource *r) { return ((struct target *)r)->client; }
struct wl_resource *wl_resource_from_link(struct wl_list *link) { return (struct wl_resource *)link; }
struct wl_list *wl_resource_get_link(struct wl_resource *r) { return (struct wl_list *)r; }
uint32_t wl_proxy_get_version(struct wl_proxy *p) { return 4; }
void wl_resource_post_event(struct wl_resource *r, uint32_t opcode, ...) {
  struct target *t = (struct target *)r;
  assert(opcode < 16);
  ++t->events[opcode];
  ++t->count;
  va_list args;
  va_start(args, opcode);
  if (opcode == WL_POINTER_AXIS_DISCRETE || opcode == WL_POINTER_AXIS_VALUE120) {
    (void)va_arg(args, uint32_t);
    t->last = va_arg(args, int32_t);
  }
  va_end(args);
}

void idle_activity(struct seat *s) {}
static unsigned panel_calls, panel_changes;
static double panel_delta;
static int32_t panel_discrete;
static bool menu_open(void *context) { return true; }
static bool panel_scroll(void *context, double delta, int32_t discrete) {
  ++panel_calls;
  panel_delta = delta;
  panel_discrete = discrete;
  return true;
}
void desktop_changed(struct server *server) { ++panel_changes; }
void seat_enter(void *s, struct wl_pointer *p, uint32_t n, struct wl_surface *w, int x, int y) {}
void seat_leave(void *s, struct wl_pointer *p, uint32_t n, struct wl_surface *w) {}
void seat_motion(void *s, struct wl_pointer *p, uint32_t n, int x, int y) {}
void seat_button(void *s, struct wl_pointer *p, uint32_t n, uint32_t t, uint32_t b, uint32_t v) {}

int main(void) {
  struct target targets[] = {{.version=4}, {.version=5}, {.version=8}, {.version=9}, {.version=9}};
  struct surface hover = {.base = (struct wl_resource *)&targets[0]};
  struct seat s = {.hover = &hover};
  wl_list_init(&s.pointers);
  for (unsigned i = 0; i < 5; ++i) {
    targets[i].client = (struct wl_client *)&targets[i == 4];
    wl_list_insert(&s.pointers, &targets[i].link);
  }
  const struct wl_pointer_listener *listener = &seat_pointer_events;
  s.start_tap = 126; // Pending Super tap must retire before any real wheel input.
  listener->axis_value120(&s, NULL, 0, -70);
  assert(!s.start_tap);
  listener->axis_value120(&s, NULL, 1, 60);
  assert(!targets[1].count && targets[2].last == 60);
  listener->axis_value120(&s, NULL, 0, -55);
  assert(targets[1].last == -1 && targets[2].last == -55);
  assert(s.wheel_remainder[0] == -5 && s.wheel_remainder[1] == 60);
  listener->axis_discrete(&s, NULL, 1, INT32_MAX);
  listener->axis_value120(&s, NULL, 2, 120);
  assert(targets[2].count == 3);
  listener->axis_relative_direction(&s, NULL, 0, 1);
  assert(!targets[2].events[WL_POINTER_AXIS_RELATIVE_DIRECTION]);
  assert(targets[3].events[WL_POINTER_AXIS_RELATIVE_DIRECTION] == 1);
  s.start_tap = 127;
  listener->axis(&s, NULL, 5, 0, 42);
  assert(!s.start_tap);
  listener->axis_stop(&s, NULL, 6, 1);
  assert(s.scrolling && targets[0].count == 1);
  listener->frame(&s, NULL);
  listener->frame(&s, NULL);
  assert(targets[1].events[WL_POINTER_FRAME] == 1);
  listener->axis(&s, (struct wl_pointer *)&s, 7, 1, 60);
  assert(targets[1].events[WL_POINTER_FRAME] == 2);
  assert(!targets[4].count && !s.scrolling);
  seat_reset_scroll(&s);
  assert(!s.wheel_remainder[0] && !s.wheel_remainder[1]);
  // An active Start menu consumes wheel and finger motion exactly once,
  // with no duplicate client scroll or stale v120 remainder.
  struct desktop_host host = {.menu_open=menu_open, .panel_scroll=panel_scroll};
  struct server server = {.desktop_input=&host};
  s.server = &server;
  s.hover = NULL;
  s.active = true;
  s.panel_hover = true;
  listener->axis_value120(&s, NULL, WL_POINTER_AXIS_VERTICAL_SCROLL, 120);
  listener->axis(&s, NULL, 0, WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_double(15.0));
  assert(panel_calls == 1 && panel_changes == 1 && panel_delta == 15 && panel_discrete == 120);
  listener->frame(&s, NULL);
  listener->axis(&s, NULL, 0, WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_double(-8.0));
  assert(panel_calls == 2 && panel_changes == 2 && panel_delta == -8 && panel_discrete == 0);
  listener->axis(&s, NULL, 0, WL_POINTER_AXIS_HORIZONTAL_SCROLL, wl_fixed_from_double(5.0));
  assert(panel_calls == 2);
  server.locker = &server.guard;
  listener->axis(&s, NULL, 0, WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_double(15.0));
  assert(panel_calls == 2);
}
