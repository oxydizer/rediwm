#include <assert.h>
#include <stdio.h>
#include "tree.h"

static void done(void *data, struct wl_callback *callback, uint32_t time) {
  (*(int *)data)++;
  wl_callback_destroy(callback);
}

static void checkpoint(struct wl_display *display, const char *name, int command,
                       const int *frames, int expected) {
  assert(wl_display_roundtrip(display) >= 0);
  while (*frames < expected) assert(wl_display_dispatch(display) >= 0);
  assert(*frames == expected);
  puts(name);
  fflush(stdout);
  assert(getchar() == command);
}

static void attach(struct wl_surface *surface, struct wl_buffer *buffer) {
  wl_surface_attach(surface, buffer, 0, 0);
  wl_surface_commit(surface);
}

void exercise_tree(struct wl_display *display, struct wl_compositor *compositor,
                   struct wl_subcompositor *manager, struct wl_surface *root,
                   struct wl_shm_pool *pool, int stride) {
  static const struct wl_callback_listener listener = {.done = done};
  int frames = 0;
  assert(manager);
  struct wl_buffer *red = wl_shm_pool_create_buffer(pool, 0, 2, 2, stride, WL_SHM_FORMAT_XRGB8888);
  struct wl_buffer *blue = wl_shm_pool_create_buffer(pool, 8, 2, 2, stride, WL_SHM_FORMAT_XRGB8888);
  struct wl_buffer *green = wl_shm_pool_create_buffer(pool, 2 * stride, 1, 1, stride, WL_SHM_FORMAT_XRGB8888);
  attach(root, red);
  struct wl_surface *child = wl_compositor_create_surface(compositor);
  struct wl_surface *leaf = wl_compositor_create_surface(compositor);
  struct wl_subsurface *branch = wl_subcompositor_get_subsurface(manager, child, root);
  struct wl_subsurface *tip = wl_subcompositor_get_subsurface(manager, leaf, child);
  wl_subsurface_set_position(branch, 1, 1);
  wl_subsurface_set_position(tip, 1, 0);
  wl_subsurface_set_desync(tip); // Still synchronized through the branch.
  wl_callback_add_listener(wl_surface_frame(leaf), &listener, &frames);
  attach(leaf, green);
  wl_callback_add_listener(wl_surface_frame(child), &listener, &frames);
  attach(child, blue);
  wl_callback_add_listener(wl_surface_frame(child), &listener, &frames);
  wl_surface_commit(child);
  // This newer commit must not overtake the state captured by the branch.
  attach(leaf, NULL);
  checkpoint(display, "cached", 'a', &frames, 0);
  wl_surface_commit(root);
  checkpoint(display, "applied", 'b', &frames, 3);
  wl_subsurface_place_below(branch, root);
  wl_surface_commit(child);
  wl_surface_commit(root);
  checkpoint(display, "behind", 'c', &frames, 3);
  wl_subsurface_place_above(branch, root);
  wl_subsurface_set_position(branch, -1, 0);
  wl_surface_commit(root);
  checkpoint(display, "moved", 'd', &frames, 3);
  attach(child, NULL);
  wl_subsurface_set_desync(branch);
  checkpoint(display, "hidden", 'e', &frames, 3);
  attach(child, blue);
  checkpoint(display, "immediate", 'f', &frames, 3);
  // The second branch must remain invisible until root applies its placement.
  struct wl_surface *sibling = wl_compositor_create_surface(compositor);
  struct wl_subsurface *marker = wl_subcompositor_get_subsurface(manager, sibling, root);
  wl_subcompositor_destroy(manager);
  wl_subsurface_set_desync(marker);
  attach(sibling, green);
  checkpoint(display, "pending-sibling", 'g', &frames, 3);
  wl_surface_commit(root);
  checkpoint(display, "above-sibling", 'h', &frames, 3);
  wl_subsurface_place_below(marker, child);
  wl_surface_commit(root);
  checkpoint(display, "below-sibling", 'i', &frames, 3);
  wl_subsurface_place_below(branch, root);
  wl_surface_commit(root);
  checkpoint(display, "split-stack", 'j', &frames, 3);
  wl_subsurface_destroy(marker);
  wl_surface_destroy(sibling);
  wl_subsurface_set_sync(branch);
  attach(leaf, green);
  wl_surface_commit(child);
  wl_surface_destroy(leaf);
  wl_subsurface_destroy(tip);
  wl_subsurface_destroy(branch);
  checkpoint(display, "detached", 'q', &frames, 3);
  wl_surface_destroy(child);
  wl_buffer_destroy(green);
  wl_buffer_destroy(blue);
  wl_buffer_destroy(red);
}
