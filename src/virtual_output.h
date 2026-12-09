// Proxy outputs for virtual monitors (docs/plans/virtual-monitors.md).
//
// A proxy is a wlr_output with no buffers of its own: a rectangle of a physical
// output (its Head) that clients see as a monitor. The Head draws every proxy in
// its own pass; a proxy only repeats the Head's timing and forwards the cursor.
//
// * Born enabled with a custom mode from `wlr_output_init`'s initial state, so
//   nothing is allocated. Later configuration goes through
//   `rediwm_virtual_output_configure`, which keeps wlroots from attaching a
//   modeset buffer.
// * Commits that carry a buffer, timelines, adaptive sync or a colour transform
//   fail: nobody can attach the Head's frame to a proxy, which would hand the
//   whole panel to capture. The one exception is the proxy's own copy of its
//   rectangle of each Head frame, committed while something captures it
//   (wlroots' output capture source and screencopy then capture exactly this
//   monitor).
// * Every Head commit is mirrored by an empty proxy commit, and every Head
//   present event by a proxy present event carrying the proxy's own commit
//   sequence, so presentation feedback and frame timing behave as on the Head.
//   `wlr_output_schedule_frame` on a proxy asks its Head for a frame.
// * The hardware cursor plane belongs to the Head. The proxy whose cursor
//   position lies inside it owns the plane; others only remember their image.
//
// Proxies use a private backend that offers no DRM fd and no timelines. Ask the
// Head (`rediwm_virtual_output_head`) for anything physical.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <wayland-server-core.h>

struct wlr_allocator;
struct wlr_backend;
struct wlr_output;
struct wlr_output_state;
struct wlr_renderer;
struct wlr_buffer;

struct rediwm_virtual_output_desc {
  const char *name;        // "DP-1.1"
  const char *description; // NULL: the Head's, plus " (index of count)"
  int index, count;        // 1-based position among the Head's proxies
  int width, height;       // mode, in device pixels before the transform
  float scale;
  // Where the view starts in the Head's transformed (layout-oriented) device
  // space: a cursor at proxy (x, y) sits at Head (x + origin_x, y + origin_y).
  int origin_x, origin_y;
  // Borrowed source for the view's crop, normally the Head's SDR encode.
  struct wlr_buffer *(*capture_buffer)(struct wlr_output *, struct wlr_buffer *);
};

// The owner backend for every proxy. Destroy it after the last proxy.
struct wlr_backend *rediwm_virtual_backend_create(struct wl_event_loop *loop);

// Creates an enabled proxy of `head`, with the Head's transform, refresh, make,
// model and serial, and a physical size in proportion to its rectangle.
// `allocator`/`renderer` serve its cursor; NULL leaves it without one.
struct wlr_output *rediwm_virtual_output_create(struct wlr_backend *backend, struct wlr_output *head,
                                                const struct rediwm_virtual_output_desc *desc,
                                                struct wlr_allocator *allocator, struct wlr_renderer *renderer);
bool rediwm_virtual_output_is(const struct wlr_output *output);
// NULL once the Head is gone (the proxy is then inert until destroyed).
struct wlr_output *rediwm_virtual_output_head(const struct wlr_output *proxy);
void rediwm_virtual_output_set_origin(struct wlr_output *proxy, int origin_x, int origin_y);
void rediwm_virtual_output_follow_cursor_lock(struct wlr_output *proxy);
// Commits mode, scale, transform or enable changes without allocating.
bool rediwm_virtual_output_configure(struct wlr_output *proxy, const struct wlr_output_state *state);
