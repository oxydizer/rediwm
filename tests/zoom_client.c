// Isolated Wayland fixture for desktop_zoom.py. No host-session access.
#define _GNU_SOURCE
#include "xdg-shell-client-protocol.h"
#include "xdg-decoration-client-protocol.h"
#ifdef TEST_MODAL_CONFIRMATION
#include "xdg-dialog.h"
static struct xdg_wm_dialog_v1 *dialogs;
static struct xdg_dialog_v1 *confirmation;
#endif
#include <assert.h>
#include <poll.h>
#include <errno.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_subcompositor *subcompositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct xdg_wm_base *wm;
static struct wl_surface *surface, *child, *popup_surface;
static struct xdg_popup *popup;
static struct wl_surface *nested_surface;
static struct xdg_surface *nested_xdg;
static struct xdg_popup *nested_popup;
static struct xdg_surface *xdg, *popup_xdg;
static struct xdg_toplevel *toplevel;
static struct zxdg_decoration_manager_v1 *decoration_manager;
static struct zxdg_toplevel_decoration_v1 *decoration;
static int width = 400, height = 260, frames;
static int test_min_w, test_min_h, test_max_w, test_max_h;
static int test_unmapped;
// Commands "hold" and "release": delay the ack and commit of a configure.
static int hold_configure, configure_held;
static uint32_t held_serial;
static unsigned test_xdg_version = 2;
static void released(void *data, struct wl_buffer *buffer) {
  (void)data;
  wl_buffer_destroy(buffer);
}
static const struct wl_buffer_listener buffer_listener = {released};
static unsigned top_color = 0xffff0000, bot_color = 0xff0000ff;
static unsigned *edge_pixels;
static size_t edge_bytes;
static int edge_fd = -1, edge_bw, edge_bh;
static struct wl_buffer *edge_buffer;
static int edge_geom_inset;
static int edge_buf_scale = 1;
static int edge_transform;
static int edge_mode;
static int perf_mode;
static int perf_damage;
// Optional fixture pacing; 0 leaves the original callback-driven behavior.
static int64_t perf_period_ns, perf_next_ns;
// REDIWM_TEST_PERF_DAMAGE_RECT="x,y,w,h": perf-damage frames report only this
// rectangle (a spinner-sized update) instead of the whole surface.
static int perf_rect[4], perf_rect_set, perf_rect_active;
// REDIWM_TEST_OPAQUE: XRGB8888 buffers (no alpha channel), the opaque case a
// compositor may scan out. REDIWM_TEST_HIDE_CURSOR: hide the pointer over the
// window, since a visible software cursor rules scanout out.
// REDIWM_TEST_NO_CHILD: no green subsurface, so the window is one surface.
// REDIWM_TEST_BUFFER_TRANSFORM: a wl_output transform for the buffer (6 is upside down).
// REDIWM_TEST_OPAQUE_REGION: an ARGB buffer whose opaque region covers it, as
// most toolkits send.
static int test_opaque, test_hide_cursor, test_no_child, test_opaque_region;
// REDIWM_TEST_FILL=AARRGGBB: one solid color, painted only on configure, so
// the window never asks for frames on its own (idle measurements).
static unsigned test_fill;
// REDIWM_TEST_MARGIN=N: N transparent pixels round the window geometry, where
// toolkits that draw their own titlebar put their shadow.
static int test_margin;
static int test_buffer_scale = 1; // Logical geometry remains independent of pixels.
// Firefox-style root/shadow plus independently committed content surface.
static int split_content, hold_content, split_opaque_short;
static int split_content_width, split_blank_after, split_transparent_advance;
static int test_size_step;
static const char *app_id = "rediwm.zoom-fixture";
static const char *title = "Zoom fixture";
static int late_app_id = 0;

static void fill_split(unsigned *pixels, int w, int h, unsigned top, unsigned bot) {
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++)
      pixels[y * w + x] = (y < h - 1) ? top : bot;
}

static void paint(struct wl_surface *s, int w, int h, unsigned color) {
  const int scale = s == surface ? test_buffer_scale : 1;
  const int logical_w = w, logical_h = h;
  const int margin = test_margin * scale;
  w *= scale;
  h *= scale;
  if (scale != 1) wl_surface_set_buffer_scale(s, scale);
  int fd = memfd_create("zoom-fixture", MFD_CLOEXEC);
  assert(fd >= 0 && ftruncate(fd, w * h * 4) == 0);
  unsigned *pixels =
      mmap(NULL, w * h * 4, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  assert(pixels != MAP_FAILED);
  if (split_content && s == surface)
    memset(pixels, 0, (size_t)w * h * 4);
  else if (color)
    for (int y = 0; y < h; y++)
      for (int x = 0; x < w; x++)
        pixels[y * w + x] = s == surface && (x < margin || y < margin || x >= w - margin || y >= h - margin) ? 0 : color;
  else if (edge_mode)
    fill_split(pixels, w, h, top_color, bot_color);
  else
    for (int y = 0; y < h; y++)
      for (int x = 0; x < w; x++)
        pixels[y * w + x] = y < h / 2 ? 0xffff0000 : 0xff0000ff;
  if (split_content && s == child && split_blank_after > 0 && split_blank_after < logical_w) {
    const int cut = split_blank_after * scale;
    for (int y = 0; y < h; ++y)
      memset(pixels + y * w + cut, 0, (size_t)(w - cut) * 4);
  }
  struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, w * h * 4);
  struct wl_buffer *buffer =
      wl_shm_pool_create_buffer(pool, 0, w, h, w * 4,
                                test_opaque ? WL_SHM_FORMAT_XRGB8888 : WL_SHM_FORMAT_ARGB8888);
  wl_surface_attach(s, buffer, 0, 0);
  if (test_opaque_region && s == surface) {
    struct wl_region *opaque = wl_compositor_create_region(compositor);
    wl_region_add(opaque, 0, 0, logical_w, logical_h);
    wl_surface_set_opaque_region(s, opaque);
    wl_region_destroy(opaque);
  }
  if (perf_rect_active)
    wl_surface_damage(s, perf_rect[0], perf_rect[1], perf_rect[2], perf_rect[3]);
  else
    wl_surface_damage(s, 0, 0, logical_w, logical_h);
  wl_buffer_add_listener(buffer, &buffer_listener, NULL);
  wl_shm_pool_destroy(pool);
  munmap(pixels, w * h * 4);
  close(fd);
}

static void update_split_content(void) {
  assert(split_content && child && width > 0 && height > 0);
  paint(child, width, height, test_fill ? test_fill : 0xff2468ac);
  struct wl_region *opaque = wl_compositor_create_region(compositor);
  // Firefox can declare the opaque right edge one logical pixel short.
  int opaque_width = width > 1 && split_opaque_short ? width - 1 : width;
  wl_region_add(opaque, 0, 0, opaque_width, height);
  wl_surface_set_opaque_region(child, opaque);
  wl_region_destroy(opaque);
  wl_surface_commit(child);
  split_content_width = width;
  printf("content %d %d\n", width, height);
}

static void edge_release(void *data, struct wl_buffer *buffer) {
  (void)data;
  if (buffer != edge_buffer)
    wl_buffer_destroy(buffer);
}

static const struct wl_buffer_listener edge_buffer_listener = {edge_release};

static void edge_ensure(int bw, int bh) {
  if (edge_buffer && edge_bw == bw && edge_bh == bh)
    return;
  if (edge_buffer) {
    wl_buffer_destroy(edge_buffer);
    edge_buffer = NULL;
  }
  if (edge_pixels) {
    munmap(edge_pixels, edge_bytes);
    edge_pixels = NULL;
  }
  if (edge_fd >= 0) {
    close(edge_fd);
    edge_fd = -1;
  }
  edge_bytes = (size_t)bw * (size_t)bh * 4;
  edge_fd = memfd_create("zoom-edge", MFD_CLOEXEC);
  assert(edge_fd >= 0 && ftruncate(edge_fd, (off_t)edge_bytes) == 0);
  edge_pixels = mmap(NULL, edge_bytes, PROT_READ | PROT_WRITE, MAP_SHARED, edge_fd, 0);
  assert(edge_pixels != MAP_FAILED);
  struct wl_shm_pool *pool = wl_shm_create_pool(shm, edge_fd, (int32_t)edge_bytes);
  edge_buffer = wl_shm_pool_create_buffer(pool, 0, bw, bh, bw * 4, WL_SHM_FORMAT_ARGB8888);
  wl_buffer_add_listener(edge_buffer, &edge_buffer_listener, NULL);
  wl_shm_pool_destroy(pool);
  edge_bw = bw;
  edge_bh = bh;
}

static void edge_commit(int reuse, int dmg_x, int dmg_y, int dmg_w, int dmg_h) {
  int bw = width * edge_buf_scale;
  int bh = height * edge_buf_scale;
  if (!reuse)
    edge_bw = edge_bh = 0;
  edge_ensure(bw, bh);
  fill_split(edge_pixels, bw, bh, top_color, bot_color);
  wl_surface_set_buffer_scale(surface, edge_buf_scale);
  wl_surface_set_buffer_transform(surface, edge_transform);
  xdg_surface_set_window_geometry(xdg, edge_geom_inset, edge_geom_inset,
                                  width - 2 * edge_geom_inset, height - 2 * edge_geom_inset);
  wl_surface_attach(surface, edge_buffer, 0, 0);
  if (dmg_w > 0 && dmg_h > 0)
    wl_surface_damage(surface, dmg_x, dmg_y, dmg_w, dmg_h);
  wl_surface_commit(surface);
}
static void frame_done(void *data, struct wl_callback *callback, uint32_t time);
static const struct wl_callback_listener frame_listener = {frame_done};
static void request_frame(void) {
  wl_callback_add_listener(wl_surface_frame(surface), &frame_listener, NULL);
}
static void pace_perf_frame(void) {
  if (!perf_period_ns) return;
  struct timespec now;
  assert(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
  const int64_t ns = (int64_t)now.tv_sec * 1000000000LL + now.tv_nsec;
  // After an occluded/minimized interval start from now, never replay missed
  // deadlines in a burst. Ordinary callbacks share a steady absolute cadence.
  const int64_t deadline = perf_next_ns > ns ? perf_next_ns : ns;
  const struct timespec wake = {deadline / 1000000000LL, deadline % 1000000000LL};
  int result;
  do result = clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &wake, NULL);
  while (result == EINTR);
  assert(result == 0);
  perf_next_ns = deadline + perf_period_ns;
}
static void frame_done(void *data, struct wl_callback *callback,
                       uint32_t time) {
  (void)data;
  (void)time;
  wl_callback_destroy(callback);
  // An outstanding frame can complete during the unmap roundtrip.
  // Another empty commit would request the remap configure too early.
  if (test_unmapped) return;
  printf("frame %d\n", ++frames);
  const char *live_file = getenv("REDIWM_TEST_LIVE_FILE");
  if (live_file) {
    unsigned color = 0xff112233;
    FILE *file = fopen(live_file, "r");
    if (file) {
      int w = width, h = height;
      // An optional title after the size is sent only when it changes.
      static char live_title[256];
      char next_title[256];
      int fields = fscanf(file, "%x %d %d %255[^\n]", &color, &w, &h, next_title);
      if (fields >= 3 && w > 0 && h > 0) {
        width = w;
        height = h;
      }
      if (fields == 4 && strcmp(next_title, live_title)) {
        snprintf(live_title, sizeof live_title, "%s", next_title);
        xdg_toplevel_set_title(toplevel, live_title);
      }
      fclose(file);
    }
    request_frame();
    paint(surface, width, height, color);
    wl_surface_commit(surface);
    return;
  }
  if (perf_mode) {
    pace_perf_frame();
    request_frame();
    if (perf_damage) {
      perf_rect_active = perf_rect_set;
      paint(surface, width, height, 0);
      perf_rect_active = 0;
    }
    wl_surface_commit(surface);
    return;
  }
  if (frames < 8) {
    request_frame();
    wl_surface_commit(surface);
  }
}
static void entered(void *data, struct wl_surface *s, struct wl_output *out) {
  (void)data;
  (void)s;
  (void)out;
  puts("output-enter");
}
static void left(void *data, struct wl_surface *s, struct wl_output *out) {
  (void)data;
  (void)s;
  (void)out;
  puts("output-leave");
}
static const struct wl_surface_listener surface_listener = {.enter = entered,
                                                            .leave = left};
static void configured(void *data, struct xdg_surface *xs, uint32_t serial) {
  (void)data;
  if (xs == xdg && test_unmapped) return;
  if (xs == xdg && hold_configure) {
    held_serial = serial;
    configure_held = 1;
    puts("configure held");
    return;
  }
  xdg_surface_ack_configure(xs, serial);
  if (xs == nested_xdg) {
    paint(nested_surface, 100, 60, 0xff00ffff);
    wl_surface_commit(nested_surface);
    return;
  }
  if (xs == popup_xdg) {
    paint(popup_surface, 100, 60, 0xffffff00);
    wl_surface_commit(popup_surface);
    return;
  }
  printf("configure %d %d\n", width, height);
  if (edge_mode && width > 2 * edge_geom_inset && height > 2 * edge_geom_inset)
    xdg_surface_set_window_geometry(xdg, edge_geom_inset, edge_geom_inset,
                                    width - 2 * edge_geom_inset, height - 2 * edge_geom_inset);
  if (test_margin)
    xdg_surface_set_window_geometry(xdg, test_margin, test_margin, width, height);
  paint(surface, width + 2 * test_margin, height + 2 * test_margin, test_fill);
  if (!child && !test_no_child) {
    child = wl_compositor_create_surface(compositor);
    struct wl_subsurface *sub =
        wl_subcompositor_get_subsurface(subcompositor, child, surface);
    if (split_content) {
      wl_subsurface_set_position(sub, test_margin, test_margin);
      wl_subsurface_set_desync(sub);
      update_split_content();
    } else {
      wl_subsurface_set_position(sub, 100, 80);
      paint(child, 60, 40, 0xff00ff00);
      wl_surface_commit(child);
    }
  } else if (split_content && !hold_content) {
    update_split_content();
  }
  request_frame();
  wl_surface_commit(surface);
  if (late_app_id && app_id) {
    xdg_toplevel_set_app_id(toplevel, app_id);
    wl_surface_commit(surface);
    late_app_id = 0;
  }
}
static const struct xdg_surface_listener xdg_listener = {configured};
static void top_configure(void *data, struct xdg_toplevel *t, int32_t w,
                          int32_t h, struct wl_array *states) {
  (void)data;
  (void)t;
  if (test_xdg_version >= 6) {
    uint32_t *state;
    int top = 0, bottom = 0, left = 0, right = 0;
    wl_array_for_each(state, states) {
      if (*state == XDG_TOPLEVEL_STATE_CONSTRAINED_TOP) top = 1;
      if (*state == XDG_TOPLEVEL_STATE_CONSTRAINED_BOTTOM) bottom = 1;
      if (*state == XDG_TOPLEVEL_STATE_CONSTRAINED_LEFT) left = 1;
      if (*state == XDG_TOPLEVEL_STATE_CONSTRAINED_RIGHT) right = 1;
    }
    printf("constrained%s%s%s%s\n", top ? " top" : "", bottom ? " bottom" : "",
           left ? " left" : "", right ? " right" : "");
  }
  if (w > 0)
    width = w;
  if (h > 0)
    height = h;
  if (width < test_min_w) width = test_min_w;
  if (height < test_min_h) height = test_min_h;
  if (test_max_w && width > test_max_w) width = test_max_w;
  if (test_max_h && height > test_max_h) height = test_max_h;
  // As a terminal: whole cells only, without saying so in the size limits.
  if (test_size_step) {
    width -= width % test_size_step;
    height -= height % test_size_step;
  }
}
// A close-confirmation transient used by the window-group regression. The
// marker lets the harness cancel once, then allow the ordinary close path.
static struct wl_surface *confirm_surface;
static struct xdg_surface *confirm_xdg;
static struct xdg_toplevel *confirm_top;
static struct zxdg_toplevel_decoration_v1 *confirm_decoration;
static void confirm_configure(void *data, struct xdg_surface *s, uint32_t serial) {
  (void)data;
  xdg_surface_ack_configure(s, serial);
  paint(confirm_surface, 240, 120, 0xffeeeeee);
  wl_surface_commit(confirm_surface);
}
static const struct xdg_surface_listener confirm_surface_listener = {confirm_configure};
static void confirm_size(void *data, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *states) {
  (void)data; (void)t; (void)w; (void)h; (void)states;
}
static void confirm_close(void *data, struct xdg_toplevel *t) {
  (void)data; (void)t;
  if (confirm_decoration) zxdg_toplevel_decoration_v1_destroy(confirm_decoration);
  confirm_decoration = NULL;
#ifdef TEST_MODAL_CONFIRMATION
  xdg_dialog_v1_destroy(confirmation);
  confirmation = NULL;
#endif
  xdg_toplevel_destroy(confirm_top);
  xdg_surface_destroy(confirm_xdg);
  wl_surface_destroy(confirm_surface);
  confirm_top = NULL;
}
static void bounds(void *data, struct xdg_toplevel *top, int32_t w, int32_t h) {
  (void)data; (void)top; (void)w; (void)h;
}
static void capabilities(void *data, struct xdg_toplevel *top, struct wl_array *caps) {
  (void)data; (void)top; (void)caps;
}
static const struct xdg_toplevel_listener confirm_top_listener = {
    .configure = confirm_size, .close = confirm_close, .configure_bounds = bounds, .wm_capabilities = capabilities};
static void show_confirm(void) {
  if (confirm_top) return;
  confirm_surface = wl_compositor_create_surface(compositor);
  confirm_xdg = xdg_wm_base_get_xdg_surface(wm, confirm_surface);
  xdg_surface_add_listener(confirm_xdg, &confirm_surface_listener, NULL);
  confirm_top = xdg_surface_get_toplevel(confirm_xdg);
  xdg_toplevel_add_listener(confirm_top, &confirm_top_listener, NULL);
  xdg_toplevel_set_parent(confirm_top, toplevel);
#ifdef TEST_MODAL_CONFIRMATION
  // Classic centers modal dialogs. A parent alone requests a sibling offset.
  assert(dialogs);
  confirmation = xdg_wm_dialog_v1_get_xdg_dialog(dialogs, confirm_top);
  xdg_dialog_v1_set_modal(confirmation);
#endif
  xdg_toplevel_set_app_id(confirm_top, app_id);
  xdg_toplevel_set_title(confirm_top, "Confirm close");
  wl_surface_commit(confirm_surface);
}
static void top_close(void *data, struct xdg_toplevel *t) {
  (void)data;
  (void)t;
  const char *marker = getenv("REDIWM_TEST_CLOSE_MARKER");
  if (marker && access(marker, F_OK) == 0) { show_confirm(); return; }
  exit(0);
}
static const struct xdg_toplevel_listener top_listener = {
    .configure = top_configure, .close = top_close, .configure_bounds = bounds, .wm_capabilities = capabilities};
static void popup_configure(void *data, struct xdg_popup *p, int32_t x,
                            int32_t y, int32_t w, int32_t h) {
  (void)data;
  (void)p;
  printf("%s %d %d %d %d\n",
         p == nested_popup ? "nested" : "popup", x, y, w, h);
}
static void popup_done(void *data, struct xdg_popup *p) {
  (void)data;
  (void)p;
}
static void popup_repositioned(void *data, struct xdg_popup *p, uint32_t token) {
  (void)data;
  (void)p;
  printf("repositioned %u\n", token);
}
static const struct xdg_popup_listener popup_listener = {
    .configure = popup_configure, .popup_done = popup_done, .repositioned = popup_repositioned};
static struct xdg_positioner *popup_positioner(int x, int y) {
  struct xdg_positioner *pos = xdg_wm_base_create_positioner(wm);
  xdg_positioner_set_size(pos, 100, 60);
  xdg_positioner_set_anchor_rect(pos, x, y, 1, 1);
  xdg_positioner_set_anchor(pos, XDG_POSITIONER_ANCHOR_TOP_LEFT);
  xdg_positioner_set_gravity(pos, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
  // A browser context menu permits the compositor to slide it on screen.
  if (getenv("REDIWM_TEST_POPUP_SLIDE"))
    xdg_positioner_set_constraint_adjustment(
        pos, XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X |
                 XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_Y);
  return pos;
}
static void open_popup(void) {
  if (popup_surface) return;
  popup_surface = wl_compositor_create_surface(compositor);
  popup_xdg = xdg_wm_base_get_xdg_surface(wm, popup_surface);
  xdg_surface_add_listener(popup_xdg, &xdg_listener, NULL);
  int x = 50, y = 40;
  const char *at = getenv("REDIWM_TEST_POPUP_AT");
  if (at && sscanf(at, "%d,%d", &x, &y) != 2) abort();
  struct xdg_positioner *pos = popup_positioner(x, y);
  popup = xdg_surface_get_popup(popup_xdg, xdg, pos);
  xdg_popup_add_listener(popup, &popup_listener, NULL);
  xdg_positioner_destroy(pos);
  wl_surface_commit(popup_surface);
}
static void open_nested(int x, int y) {
  assert(popup_xdg && !nested_popup);
  nested_surface = wl_compositor_create_surface(compositor);
  nested_xdg = xdg_wm_base_get_xdg_surface(wm, nested_surface);
  xdg_surface_add_listener(nested_xdg, &xdg_listener, NULL);
  struct xdg_positioner *pos = popup_positioner(x, y);
  nested_popup = xdg_surface_get_popup(nested_xdg, popup_xdg, pos);
  xdg_popup_add_listener(nested_popup, &popup_listener, NULL);
  xdg_positioner_destroy(pos);
  wl_surface_commit(nested_surface);
}

static void close_nested(void) {
  assert(nested_popup);
  xdg_popup_destroy(nested_popup);
  xdg_surface_destroy(nested_xdg);
  wl_surface_destroy(nested_surface);
  nested_popup = NULL;
  nested_xdg = NULL;
  nested_surface = NULL;
}

static void ping(void *d, struct xdg_wm_base *base, uint32_t serial) {
  (void)d;
  xdg_wm_base_pong(base, serial);
}
static const struct xdg_wm_base_listener wm_listener = {ping};
static const char *name(struct wl_surface *s) {
  if (s == nested_surface) return "nested";
  return s == surface ? "main" : s == child ? "child" : "popup";
}
static void pointer_enter(void *d, struct wl_pointer *p, uint32_t serial,
                          struct wl_surface *s, wl_fixed_t x, wl_fixed_t y) {
  (void)d;
  if (test_hide_cursor)
    wl_pointer_set_cursor(p, serial, NULL, 0, 0);
  printf("enter %s %.3f %.3f\n", name(s), wl_fixed_to_double(x),
         wl_fixed_to_double(y));
}
static void pointer_leave(void *d, struct wl_pointer *p, uint32_t serial,
                          struct wl_surface *s) {
  (void)d;
  (void)p;
  (void)serial;
  (void)s;
}
static void pointer_motion(void *d, struct wl_pointer *p, uint32_t time,
                           wl_fixed_t x, wl_fixed_t y) {
  (void)d;
  (void)p;
  (void)time;
  printf("motion %.3f %.3f\n", wl_fixed_to_double(x), wl_fixed_to_double(y));
}
static void pointer_button(void *d, struct wl_pointer *p, uint32_t serial,
                           uint32_t time, uint32_t b, uint32_t state) {
  (void)d;
  (void)p;
  (void)serial;
  (void)time;
  printf("button %u %u\n", b, state);
  if (b == 272 && state && getenv("REDIWM_TEST_RESIZE"))
    xdg_toplevel_resize(toplevel, seat, serial, XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT);
  if (b == 273 && state)
    open_popup();
}
static void pointer_axis(void *d, struct wl_pointer *p, uint32_t time,
                         uint32_t axis, wl_fixed_t value) {
  (void)d;
  (void)p;
  (void)time;
  (void)axis;
  printf("axis %.3f\n", wl_fixed_to_double(value));
}
static void pointer_frame(void *d, struct wl_pointer *p) {
  (void)d;
  (void)p;
}
static void pointer_source(void *d, struct wl_pointer *p, uint32_t s) {
  (void)d;
  (void)p;
  (void)s;
}
static void pointer_stop(void *d, struct wl_pointer *p, uint32_t t,
                         uint32_t a) {
  (void)d;
  (void)p;
  (void)t;
  (void)a;
}
static void pointer_discrete(void *d, struct wl_pointer *p, uint32_t a,
                             int32_t v) {
  (void)d;
  (void)p;
  (void)a;
  (void)v;
}
static const struct wl_pointer_listener pointer_listener = {
    .enter = pointer_enter,
    .leave = pointer_leave,
    .motion = pointer_motion,
    .button = pointer_button,
    .axis = pointer_axis,
    .frame = pointer_frame,
    .axis_source = pointer_source,
    .axis_stop = pointer_stop,
    .axis_discrete = pointer_discrete};
static void keymap(void *d, struct wl_keyboard *k, uint32_t format, int32_t fd,
                   uint32_t size) {
  (void)d;
  (void)k;
  (void)format;
  (void)size;
  close(fd);
}
static void key_enter(void *d, struct wl_keyboard *k, uint32_t serial,
                      struct wl_surface *s, struct wl_array *keys) {
  (void)d;
  (void)k;
  (void)serial;
  (void)s;
  (void)keys;
}
static void key_leave(void *d, struct wl_keyboard *k, uint32_t serial,
                      struct wl_surface *s) {
  (void)d;
  (void)k;
  (void)serial;
  (void)s;
}
/* Noninstalled fixture: update real xdg size hints, including zero resets. */
static void update_constraints(void) {
  const char *path = getenv("REDIWM_TEST_CONSTRAINTS");
  if (!path) return;
  FILE *file = fopen(path, "r");
  if (!file) return;
  int min_w, min_h, max_w, max_h;
  if (fscanf(file, "%d %d %d %d", &min_w, &min_h, &max_w, &max_h) == 4) {
    test_min_w = min_w; test_min_h = min_h;
    test_max_w = max_w; test_max_h = max_h;
    if (min_w > 0 && min_w == max_w) width = min_w;
    if (min_h > 0 && min_h == max_h) height = min_h;
    xdg_toplevel_set_min_size(toplevel, min_w, min_h);
    xdg_toplevel_set_max_size(toplevel, max_w, max_h);
  }
  fclose(file);
}

static void key(void *d, struct wl_keyboard *k, uint32_t serial, uint32_t time,
                uint32_t code, uint32_t state) {
  (void)d;
  (void)k;
  (void)serial;
  (void)time;
  printf("key %u %u\n", code, state);
  if (!state) return;
  if (code == 87 && getenv("REDIWM_TEST_CONSTRAINTS")) {
    update_constraints();
    wl_surface_commit(surface);
  }
  if (decoration && code == 63)
    zxdg_toplevel_decoration_v1_set_mode(decoration, ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE);
  if (decoration && code == 64)
    zxdg_toplevel_decoration_v1_set_mode(decoration, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
  if (decoration && code == 65)
    zxdg_toplevel_decoration_v1_unset_mode(decoration);
  if (code == 66) xdg_toplevel_set_maximized(toplevel);
  if (code == 67) xdg_toplevel_unset_maximized(toplevel);
  if (code == 68) xdg_toplevel_set_minimized(toplevel);
  if (!edge_mode) return;
  if (code == 2) {
    top_color ^= 0x00ff00;
    edge_commit(1, 0, 0, width, height > 1 ? height - 1 : 1);
    puts("edge above");
  } else if (code == 3) {
    bot_color = bot_color == 0xff0000ff ? 0xff00ff00 : 0xff0000ff;
    edge_commit(1, 0, height - 1, width, 1);
    puts("edge row");
  } else if (code == 4) {
    edge_commit(1, 0, 0, 0, 0);
    puts("edge none");
  } else if (code == 5) {
    edge_commit(0, 0, 0, width, height > 1 ? height - 1 : 1);
    puts("edge rotate");
  } else if (code == 6) {
    edge_commit(0, 0, 0, width, height);
    puts("edge full");
  } else if (code == 7) {
    edge_buf_scale = edge_buf_scale == 1 ? 2 : 1;
    edge_commit(0, 0, 0, width, height);
    puts("edge scale");
  } else if (code == 8) {
    edge_transform = edge_transform ? 0 : WL_OUTPUT_TRANSFORM_90;
    edge_commit(0, 0, 0, width, height);
    puts("edge transform");
  } else if (code == 9) {
    edge_geom_inset = edge_geom_inset ? 0 : 8;
    edge_commit(0, 0, 0, width, height);
    puts("edge geometry");
  } else if (code == 10) {
    wl_surface_attach(surface, NULL, 0, 0);
    wl_surface_commit(surface);
    puts("edge unmap");
  } else if (code == 11) {
    edge_commit(0, 0, 0, width, height);
    puts("edge remap");
  }
}
static void modifiers(void *d, struct wl_keyboard *k, uint32_t serial,
                      uint32_t depressed, uint32_t latched, uint32_t locked,
                      uint32_t group) {
  (void)d;
  (void)k;
  (void)serial;
  (void)depressed;
  (void)latched;
  (void)locked;
  (void)group;
}
static void repeat(void *d, struct wl_keyboard *k, int32_t rate,
                   int32_t delay) {
  (void)d;
  (void)k;
  (void)rate;
  (void)delay;
}
static const struct wl_keyboard_listener keyboard_listener = {
    keymap, key_enter, key_leave, key, modifiers, repeat};
static void caps(void *d, struct wl_seat *s, uint32_t c) {
  (void)d;
  static struct wl_pointer *mouse;
  if (!(c & WL_SEAT_CAPABILITY_POINTER)) {
    if (mouse) wl_pointer_release(mouse);
    mouse = NULL;
  } else if (!mouse) {
    mouse = wl_seat_get_pointer(s);
    wl_pointer_add_listener(mouse, &pointer_listener, NULL);
  }
  if (c & WL_SEAT_CAPABILITY_KEYBOARD)
    wl_keyboard_add_listener(wl_seat_get_keyboard(s), &keyboard_listener, NULL);
}
static void seat_name(void *d, struct wl_seat *s, const char *n) {
  (void)d;
  (void)s;
  (void)n;
}
static const struct wl_seat_listener seat_listener = {caps, seat_name};
static void global(void *d, struct wl_registry *r, uint32_t id,
                   const char *interface, uint32_t version) {
  (void)d;
  (void)version;
  if (!strcmp(interface, "wl_compositor"))
    compositor = wl_registry_bind(r, id, &wl_compositor_interface, 4);
  else if (!strcmp(interface, "wl_subcompositor"))
    subcompositor = wl_registry_bind(r, id, &wl_subcompositor_interface, 1);
  else if (!strcmp(interface, "wl_shm"))
    shm = wl_registry_bind(r, id, &wl_shm_interface, 1);
#ifdef TEST_MODAL_CONFIRMATION
  else if (!strcmp(interface, "xdg_wm_dialog_v1"))
    dialogs = wl_registry_bind(r, id, &xdg_wm_dialog_v1_interface, 1);
#endif
  else if (!strcmp(interface, "zxdg_decoration_manager_v1"))
    decoration_manager = wl_registry_bind(r, id, &zxdg_decoration_manager_v1_interface, 1);
  else if (!strcmp(interface, "xdg_wm_base")) {
    assert(version >= test_xdg_version);
    wm = wl_registry_bind(r, id, &xdg_wm_base_interface, test_xdg_version);
    xdg_wm_base_add_listener(wm, &wm_listener, NULL);
  } else if (!strcmp(interface, "wl_seat")) {
    seat = wl_registry_bind(r, id, &wl_seat_interface, 5);
    wl_seat_add_listener(seat, &seat_listener, NULL);
  } else if (!strcmp(interface, "wl_output"))
    wl_registry_bind(r, id, &wl_output_interface, 1);
}
static void removed(void *d, struct wl_registry *r, uint32_t id) {
  (void)d;
  (void)r;
  (void)id;
}
static const struct wl_registry_listener registry_listener = {global, removed};
static void decoration_configure(void *data, struct zxdg_toplevel_decoration_v1 *d, uint32_t mode) {
  (void)data;
  (void)d;
  printf("decoration %u\n", mode);
}
static const struct zxdg_toplevel_decoration_v1_listener decoration_listener = {decoration_configure};
int main(int argc, char *argv[]) {
  setbuf(stdout, NULL);
  if (getenv("REDIWM_TEST_XDG_VERSION")) test_xdg_version = atoi(getenv("REDIWM_TEST_XDG_VERSION"));
  edge_mode = getenv("REDIWM_TEST_EDGE") != NULL;
  perf_mode = getenv("REDIWM_TEST_PERF") != NULL;
  perf_damage = getenv("REDIWM_TEST_PERF_DAMAGE") != NULL;
  const char *perf_hz = getenv("REDIWM_TEST_PERF_HZ");
  if (perf_hz) {
    char *end;
    const long hz = strtol(perf_hz, &end, 10);
    assert(*perf_hz && !*end && hz >= 0 && hz <= 1000);
    if (hz) perf_period_ns = 1000000000LL / hz;
  }
  test_opaque = getenv("REDIWM_TEST_OPAQUE") != NULL;
  test_hide_cursor = getenv("REDIWM_TEST_HIDE_CURSOR") != NULL;
  test_no_child = getenv("REDIWM_TEST_NO_CHILD") != NULL;
  split_content = getenv("REDIWM_TEST_SPLIT_CONTENT") != NULL;
  split_opaque_short = getenv("REDIWM_TEST_SPLIT_OPAQUE_SHORT") != NULL;
  split_transparent_advance = getenv("REDIWM_TEST_SPLIT_TRANSPARENT_ADVANCE") != NULL;
  assert(!split_content || (!test_no_child && !test_opaque));
  test_opaque_region = getenv("REDIWM_TEST_OPAQUE_REGION") != NULL;
  if (getenv("REDIWM_TEST_FILL")) test_fill = (unsigned)strtoul(getenv("REDIWM_TEST_FILL"), NULL, 16);
  if (getenv("REDIWM_TEST_SIZE_STEP")) test_size_step = atoi(getenv("REDIWM_TEST_SIZE_STEP"));
  if (getenv("REDIWM_TEST_MARGIN")) test_margin = atoi(getenv("REDIWM_TEST_MARGIN"));
  if (getenv("REDIWM_TEST_BUFFER_SCALE")) test_buffer_scale = atoi(getenv("REDIWM_TEST_BUFFER_SCALE"));
  assert(test_buffer_scale >= 1 && test_buffer_scale <= 4);
  const char *rect = getenv("REDIWM_TEST_PERF_DAMAGE_RECT");
  perf_rect_set = rect && sscanf(rect, "%d,%d,%d,%d", &perf_rect[0], &perf_rect[1],
                                 &perf_rect[2], &perf_rect[3]) == 4;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--app-id") && i + 1 < argc) {
      app_id = argv[++i];
    } else if (!strcmp(argv[i], "--title") && i + 1 < argc) {
      title = argv[++i];
    } else if (!strcmp(argv[i], "--late-app-id")) {
      late_app_id = 1;
    }
  }
  display = wl_display_connect(NULL);
  assert(display);
  struct wl_registry *r = wl_display_get_registry(display);
  wl_registry_add_listener(r, &registry_listener, NULL);
  wl_display_roundtrip(display);
  assert(compositor && subcompositor && shm && wm);
  surface = wl_compositor_create_surface(compositor);
  if (getenv("REDIWM_TEST_BUFFER_TRANSFORM")) wl_surface_set_buffer_transform(surface, atoi(getenv("REDIWM_TEST_BUFFER_TRANSFORM")));
  wl_surface_add_listener(surface, &surface_listener, NULL);
  xdg = xdg_wm_base_get_xdg_surface(wm, surface);
  xdg_surface_add_listener(xdg, &xdg_listener, NULL);
  toplevel = xdg_surface_get_toplevel(xdg);
  xdg_toplevel_add_listener(toplevel, &top_listener, NULL);
  if (title) xdg_toplevel_set_title(toplevel, title);
  if (!late_app_id && app_id) xdg_toplevel_set_app_id(toplevel, app_id);
  update_constraints();
  const char *initial_state = getenv("REDIWM_TEST_INITIAL_STATE");
  if (initial_state && !strcmp(initial_state, "maximized"))
    xdg_toplevel_set_maximized(toplevel);
  if (initial_state && !strcmp(initial_state, "fullscreen"))
    xdg_toplevel_set_fullscreen(toplevel, NULL);
  const char *mode = getenv("REDIWM_TEST_DECORATION");
  if (decoration_manager && (!mode || strcmp(mode, "absent"))) {
    decoration = zxdg_decoration_manager_v1_get_toplevel_decoration(decoration_manager, toplevel);
    zxdg_toplevel_decoration_v1_add_listener(decoration, &decoration_listener, NULL);
    if (!mode || strcmp(mode, "default"))
      zxdg_toplevel_decoration_v1_set_mode(decoration,
          mode && !strcmp(mode, "client") ? ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE : ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
  }
  wl_surface_commit(surface);
  if (getenv("REDIWM_TEST_COMMANDS")) {
    for (;;) {
      if (wl_display_dispatch_pending(display) < 0) break;
      wl_display_flush(display);
      struct pollfd fds[] = {{wl_display_get_fd(display), POLLIN, 0}, {STDIN_FILENO, POLLIN, 0}};
      if (poll(fds, 2, -1) < 0) { if (errno == EINTR) continue; break; }
      if (fds[0].revents && wl_display_dispatch(display) < 0) break;
      if (fds[1].revents) {
        char command[32];
        if (!fgets(command, sizeof(command), stdin)) break;
        int x, y;
        if (sscanf(command, "nested %d %d", &x, &y) == 2)
          open_nested(x, y);
        if (!strcmp(command, "close-nested\n")) {
          close_nested();
          assert(wl_display_roundtrip(display) >= 0);
          puts("nested closed");
        }
        if (!strcmp(command, "close-popup\n")) {
          assert(popup && !nested_popup);
          xdg_popup_destroy(popup);
          xdg_surface_destroy(popup_xdg);
          wl_surface_destroy(popup_surface);
          popup = NULL;
          popup_xdg = NULL;
          popup_surface = NULL;
          assert(wl_display_roundtrip(display) >= 0);
          puts("popup closed");
        }
        if (sscanf(command, "reopen %d %d", &x, &y) == 2) {
          if (popup_surface) {
            xdg_popup_destroy(popup);
            xdg_surface_destroy(popup_xdg);
            wl_surface_destroy(popup_surface);
            popup = NULL;
            popup_xdg = NULL;
            popup_surface = NULL;
          }
          char position[64];
          snprintf(position, sizeof(position), "%d,%d", x, y);
          assert(setenv("REDIWM_TEST_POPUP_AT", position, 1) == 0);
          open_popup();
        }
        if (popup && test_xdg_version >= 3 && sscanf(command, "reposition %d %d", &x, &y) == 2) {
          struct xdg_positioner *pos = popup_positioner(x, y);
          xdg_popup_reposition(popup, pos, 1);
          xdg_positioner_destroy(pos);
        }
        if (split_content && !strcmp(command, "hold-content\n")) {
          hold_content = 1;
          puts("content held");
        }
        if (split_content && hold_content && !strcmp(command, "advance-content-stale\n")) {
          // Advance the buffer but deliberately retain the previous opaque region.
          if (split_transparent_advance) split_blank_after = split_content_width;
          paint(child, width, height, test_fill ? test_fill : 0xff2468ac);
          split_blank_after = 0;
          wl_surface_commit(child);
          split_content_width = width;
          printf("content %d %d\n", width, height);
        }
        if (split_content && hold_content && !strcmp(command, "refresh-content-opaque\n")) {
          if (split_transparent_advance) paint(child, width, height, test_fill ? test_fill : 0xff2468ac);
          struct wl_region *opaque = wl_compositor_create_region(compositor);
          wl_region_add(opaque, 0, 0, width > 1 && split_opaque_short ? width - 1 : width, height);
          wl_surface_set_opaque_region(child, opaque);
          wl_region_destroy(opaque);
          wl_surface_commit(child);
          puts("opaque region refreshed");
        }
        if (split_content && !strcmp(command, "release-content\n")) {
          hold_content = 0;
          update_split_content();
        }
        if (!strcmp(command, "hold\n")) {
          hold_configure = 1;
          puts("holding");
        }
        if (!strcmp(command, "release\n")) {
          hold_configure = 0;
          if (configure_held) configured(NULL, xdg, held_serial);
          configure_held = 0;
        }
        if (!strcmp(command, "maximize\n")) xdg_toplevel_set_maximized(toplevel);
        if (!strcmp(command, "minimize\n")) xdg_toplevel_set_minimized(toplevel);
        if (!strcmp(command, "unmaximize\n")) xdg_toplevel_unset_maximized(toplevel);
        if (!strcmp(command, "fullscreen\n")) xdg_toplevel_set_fullscreen(toplevel, NULL);
        if (!strcmp(command, "unfullscreen\n")) xdg_toplevel_unset_fullscreen(toplevel);
        if (!strcmp(command, "unmap\n")) {
          test_unmapped = 1;
          wl_surface_attach(surface, NULL, 0, 0);
        }
        if (!strcmp(command, "remap\n")) {
          test_unmapped = 0;
          update_constraints();
          /* xdg-shell resets role properties when the surface is unmapped. */
          if (app_id) xdg_toplevel_set_app_id(toplevel, app_id);
          if (title) xdg_toplevel_set_title(toplevel, title);
          if (decoration) zxdg_toplevel_decoration_v1_set_mode(decoration,
              mode && !strcmp(mode, "client") ? ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE : ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
        }
        /* An empty commit after unmap requests a fresh initial configure. */
        if (!strcmp(command, "unmap\n") || !strcmp(command, "remap\n")) wl_surface_commit(surface);
        if (test_unmapped && wl_display_roundtrip(display) < 0) break;
      }
    }
  } else {
    while (wl_display_dispatch(display) >= 0) {}
  }
  return 0;
}
