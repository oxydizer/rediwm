/* A window that prints what the touchpad does over it, by its number, and that
 * it was scrolled. On stdin
 * "inhibit" takes the shell's shortcuts, "second" opens another window of the
 * same client and "unmap" hides the first one. */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>

#include "pointer-gestures-client-protocol.h"
#include "shortcuts-inhibit-client-protocol.h"
#include "xdg-shell-client-protocol.h"

static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct xdg_wm_base *wm;
static struct zwp_pointer_gestures_v1 *gestures;
static struct zwp_keyboard_shortcuts_inhibit_manager_v1 *shortcuts;
static const char *name;
static struct wl_surface *surfaces[2];
static int windows;
static uint32_t last_time, last_serial;

static int number(struct wl_surface *surface) {
  for (int i = 0; i < windows; i++) if (surfaces[i] == surface) return i + 1;
  assert(!"another client's surface");
}
static void began(const char *kind, uint32_t serial, uint32_t time, struct wl_surface *surface, uint32_t fingers) {
  assert(serial > last_serial && time >= last_time);
  last_serial = serial, last_time = time;
  printf("%s %u in %d\n", kind, fingers, number(surface));
}
static void ended(const char *kind, uint32_t serial, uint32_t time, int32_t cancelled) {
  assert(serial > last_serial && time >= last_time);
  last_serial = serial, last_time = time;
  printf("%s %s\n", kind, cancelled ? "cancelled" : "done");
}
static void swipe_begin(void *d, struct zwp_pointer_gesture_swipe_v1 *g, uint32_t s, uint32_t t, struct wl_surface *w, uint32_t n) { (void)d, (void)g; began("swipe", s, t, w, n); }
static void swipe_update(void *d, struct zwp_pointer_gesture_swipe_v1 *g, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
  (void)d, (void)g;
  assert(t >= last_time);
  last_time = t;
  printf("swiped %d %d\n", wl_fixed_to_int(x), wl_fixed_to_int(y));
}
static void swipe_end(void *d, struct zwp_pointer_gesture_swipe_v1 *g, uint32_t s, uint32_t t, int32_t c) { (void)d, (void)g; ended("swipe", s, t, c); }
static const struct zwp_pointer_gesture_swipe_v1_listener swipe = {swipe_begin, swipe_update, swipe_end};
static void pinch_begin(void *d, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t s, uint32_t t, struct wl_surface *w, uint32_t n) { (void)d, (void)g; began("pinch", s, t, w, n); }
static void pinch_update(void *d, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t t, wl_fixed_t x, wl_fixed_t y, wl_fixed_t scale, wl_fixed_t turn) {
  (void)d, (void)g, (void)t;
  printf("pinched %d %d %.1f %d\n", wl_fixed_to_int(x), wl_fixed_to_int(y), wl_fixed_to_double(scale), wl_fixed_to_int(turn));
}
static void pinch_end(void *d, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t s, uint32_t t, int32_t c) { (void)d, (void)g; ended("pinch", s, t, c); }
static const struct zwp_pointer_gesture_pinch_v1_listener pinch = {pinch_begin, pinch_update, pinch_end};
static void hold_begin(void *d, struct zwp_pointer_gesture_hold_v1 *g, uint32_t s, uint32_t t, struct wl_surface *w, uint32_t n) { (void)d, (void)g; began("hold", s, t, w, n); }
static void hold_end(void *d, struct zwp_pointer_gesture_hold_v1 *g, uint32_t s, uint32_t t, int32_t c) { (void)d, (void)g; ended("hold", s, t, c); }
static const struct zwp_pointer_gesture_hold_v1_listener hold = {hold_begin, hold_end};

static void enter(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *w, wl_fixed_t x, wl_fixed_t y) { (void)d, (void)p, (void)s, (void)w, (void)x, (void)y; }
static void leave(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *w) { (void)d, (void)p, (void)s, (void)w; }
static void motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) { (void)d, (void)p, (void)t, (void)x, (void)y; }
static void button(void *d, struct wl_pointer *p, uint32_t s, uint32_t t, uint32_t b, uint32_t down) { (void)d, (void)p, (void)s, (void)t, (void)b, (void)down; }
static void axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t way, wl_fixed_t by) {
  (void)d, (void)p, (void)t;
  printf("scrolled %u %d\n", way, wl_fixed_to_int(by));
}
static void frame(void *d, struct wl_pointer *p) { (void)d, (void)p; }
static void source(void *d, struct wl_pointer *p, uint32_t s) { (void)d, (void)p, (void)s; }
static void stop(void *d, struct wl_pointer *p, uint32_t t, uint32_t way) { (void)d, (void)p, (void)t, (void)way; }
static void discrete(void *d, struct wl_pointer *p, uint32_t way, int32_t n) { (void)d, (void)p, (void)way, (void)n; }
static const struct wl_pointer_listener pointer_events = {
  .enter = enter, .leave = leave, .motion = motion, .button = button, .axis = axis,
  .frame = frame, .axis_source = source, .axis_stop = stop, .axis_discrete = discrete};
static struct wl_pointer *pointer;
static void capabilities(void *d, struct wl_seat *s, uint32_t flags) {
  (void)d;
  if (!(flags & WL_SEAT_CAPABILITY_POINTER) || pointer) return;
  pointer = wl_seat_get_pointer(s);
  wl_pointer_add_listener(pointer, &pointer_events, NULL);
  zwp_pointer_gesture_swipe_v1_add_listener(zwp_pointer_gestures_v1_get_swipe_gesture(gestures, pointer), &swipe, NULL);
  zwp_pointer_gesture_pinch_v1_add_listener(zwp_pointer_gestures_v1_get_pinch_gesture(gestures, pointer), &pinch, NULL);
  zwp_pointer_gesture_hold_v1_add_listener(zwp_pointer_gestures_v1_get_hold_gesture(gestures, pointer), &hold, NULL);
}
static void seat_name(void *d, struct wl_seat *s, const char *n) { (void)d, (void)s, (void)n; }
static const struct wl_seat_listener seat_events = {capabilities, seat_name};
static void ping(void *d, struct xdg_wm_base *b, uint32_t s) { (void)d, xdg_wm_base_pong(b, s); }
static const struct xdg_wm_base_listener wm_events = {ping};

static void global(void *d, struct wl_registry *r, uint32_t id, const char *interface, uint32_t version) {
  (void)d, (void)version;
#define BIND(slot, type, n) if (!strcmp(interface, type##_interface.name)) slot = wl_registry_bind(r, id, &type##_interface, n)
  BIND(compositor, wl_compositor, 4);
  BIND(shm, wl_shm, 1);
  BIND(seat, wl_seat, 5);
  BIND(wm, xdg_wm_base, 1);
  BIND(gestures, zwp_pointer_gestures_v1, 3);
  BIND(shortcuts, zwp_keyboard_shortcuts_inhibit_manager_v1, 1);
}
static void global_remove(void *d, struct wl_registry *r, uint32_t id) { (void)d, (void)r, (void)id; }
static const struct wl_registry_listener registry_events = {global, global_remove};

static int width = 600, height = 400;
static void released(void *d, struct wl_buffer *b) { (void)d; wl_buffer_destroy(b); }
static const struct wl_buffer_listener buffer_events = {released};
static void configure(void *data, struct xdg_surface *shell, uint32_t serial) {
  struct wl_surface *surface = data;
  size_t size = (size_t)width * height * 4;
  int fd = memfd_create("gesture-client", MFD_CLOEXEC);
  assert(fd >= 0 && ftruncate(fd, (off_t)size) == 0);
  struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, (int)size);
  struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, WL_SHM_FORMAT_XRGB8888);
  wl_buffer_add_listener(buffer, &buffer_events, NULL);
  wl_shm_pool_destroy(pool);
  close(fd);
  xdg_surface_ack_configure(shell, serial);
  wl_surface_attach(surface, buffer, 0, 0);
  wl_surface_damage(surface, 0, 0, width, height);
  wl_surface_commit(surface);
}
static const struct xdg_surface_listener shell_events = {configure};
static void resize(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *s) {
  (void)d, (void)t, (void)s;
  if (w > 0 && h > 0) width = w, height = h;
}
static void closed(void *d, struct xdg_toplevel *t) { (void)d, (void)t, exit(0); }
static const struct xdg_toplevel_listener top_events = {.configure = resize, .close = closed};

static void open_window(void) {
  assert(windows < 2);
  struct wl_surface *surface = surfaces[windows++] = wl_compositor_create_surface(compositor);
  struct xdg_surface *shell = xdg_wm_base_get_xdg_surface(wm, surface);
  xdg_surface_add_listener(shell, &shell_events, surface);
  struct xdg_toplevel *top = xdg_surface_get_toplevel(shell);
  xdg_toplevel_add_listener(top, &top_events, NULL);
  char id[64];
  snprintf(id, sizeof(id), "%s%s", name, windows == 1 ? "" : "-second");
  xdg_toplevel_set_app_id(top, id);
  wl_surface_commit(surface);
}

static void order(const char *line) {
  if (!strcmp(line, "inhibit")) assert(zwp_keyboard_shortcuts_inhibit_manager_v1_inhibit_shortcuts(shortcuts, surfaces[0], seat));
  else if (!strcmp(line, "second")) open_window();
  else if (!strcmp(line, "unmap")) wl_surface_attach(surfaces[0], NULL, 0, 0), wl_surface_commit(surfaces[0]);
  else assert(!"unknown order");
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  struct wl_display *display = wl_display_connect(NULL);
  assert(argc == 2 && display);
  name = argv[1];
  wl_registry_add_listener(wl_display_get_registry(display), &registry_events, NULL);
  wl_display_roundtrip(display);
  assert(compositor && shm && seat && wm && gestures && shortcuts);
  xdg_wm_base_add_listener(wm, &wm_events, NULL);
  wl_seat_add_listener(seat, &seat_events, NULL);
  open_window();
  struct pollfd ends[] = {{wl_display_get_fd(display), POLLIN, 0}, {STDIN_FILENO, POLLIN, 0}};
  char line[64];
  size_t used = 0;
  while (wl_display_dispatch_pending(display) >= 0 && wl_display_flush(display) >= 0) {
    if (poll(ends, 2, -1) < 0 && errno != EINTR) return 1;
    if (ends[0].revents && wl_display_dispatch(display) < 0) return 1;
    if (ends[1].revents) {
      char byte;
      if (read(STDIN_FILENO, &byte, 1) != 1) ends[1].fd = -1;
      else if (byte != '\n') assert(used < sizeof(line) - 1), line[used++] = byte;
      else line[used] = 0, used = 0, order(line);
    }
  }
  return 1;
}
