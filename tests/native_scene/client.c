// One scripted client on the connected socket supplied by the fixture.
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "xdg-client.h"

struct client {
  struct wl_compositor *compositor;
  struct wl_shm *shm;
  struct xdg_wm_base *shell;
  int sizes, configs, releases, frames;
};

static void global(void *data, struct wl_registry *registry, uint32_t name,
                   const char *interface, uint32_t version) {
  (void)version;
  struct client *client = data;
  if (!strcmp(interface, "wl_compositor"))
    client->compositor = wl_registry_bind(registry, name, &wl_compositor_interface, 1);
  if (!strcmp(interface, "wl_shm"))
    client->shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
  if (!strcmp(interface, "xdg_wm_base"))
    client->shell = wl_registry_bind(registry, name, &xdg_wm_base_interface, 1);
}

static void size(void *data, struct xdg_toplevel *top, int32_t width, int32_t height,
                 struct wl_array *states) {
  (void)top;
  assert(width == 4 && height == 3 && !states->size);
  ((struct client *)data)->sizes++;
}

static void configure(void *data, struct xdg_surface *role, uint32_t serial) {
  struct client *client = data;
  assert(client->sizes == 1);
  client->configs++;
  xdg_surface_ack_configure(role, serial);
}

static void released(void *data, struct wl_buffer *buffer) {
  (void)buffer;
  ((struct client *)data)->releases++;
}

static void done(void *data, struct wl_callback *callback, uint32_t time) {
  assert(time == 42);
  ((struct client *)data)->frames++;
  wl_callback_destroy(callback);
}

void run_client(int fd) {
  struct client client = {0};
  struct wl_display *display = wl_display_connect_to_fd(fd);
  assert(display);
  struct wl_registry *registry = wl_display_get_registry(display);
  const struct wl_registry_listener globals = {.global = global};
  wl_registry_add_listener(registry, &globals, &client);
  assert(wl_display_roundtrip(display) >= 0);
  assert(client.compositor && client.shm && client.shell);

  struct wl_surface *surface = wl_compositor_create_surface(client.compositor);
  struct xdg_surface *role = xdg_wm_base_get_xdg_surface(client.shell, surface);
  struct xdg_toplevel *top = xdg_surface_get_toplevel(role);
  const struct xdg_surface_listener config = {.configure = configure};
  const struct xdg_toplevel_listener dimensions = {.configure = size};
  xdg_toplevel_add_listener(top, &dimensions, &client);
  xdg_surface_add_listener(role, &config, &client);
  wl_surface_commit(surface);
  assert(wl_display_roundtrip(display) >= 0 && client.configs == 1);

  // Include a padding word on every row to catch tightly packed reads.
  uint32_t pixels[3][5] = {0};
  for (int y = 0; y < 3; y++)
    for (int x = 0; x < 4; x++) pixels[y][x] = 0xff000000u | (y << 8) | x;
  FILE *file = tmpfile();
  assert(file && fwrite(pixels, sizeof pixels, 1, file) == 1 && fflush(file) == 0);
  struct wl_shm_pool *pool = wl_shm_create_pool(client.shm, fileno(file), sizeof pixels);
  struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, 4, 3, sizeof pixels[0], WL_SHM_FORMAT_XRGB8888);
  wl_shm_pool_destroy(pool);
  fclose(file);
  const struct wl_buffer_listener release = {.release = released};
  const struct wl_callback_listener frame = {.done = done};
  wl_buffer_add_listener(buffer, &release, &client);
  wl_surface_attach(surface, buffer, 0, 0);
  wl_surface_damage(surface, 0, 0, 4, 3);
  wl_callback_add_listener(wl_surface_frame(surface), &frame, &client);
  wl_surface_commit(surface);
  assert(wl_display_roundtrip(display) >= 0 && client.frames == 1 && client.releases == 1);

  wl_buffer_destroy(buffer);
  wl_surface_attach(surface, NULL, 0, 0);
  wl_surface_commit(surface);
  xdg_toplevel_destroy(top);
  xdg_surface_destroy(role);
  wl_surface_destroy(surface);
  xdg_wm_base_destroy(client.shell);
  assert(wl_display_roundtrip(display) >= 0 && client.frames == 1 && client.releases == 1);
  wl_shm_destroy(client.shm);
  wl_compositor_destroy(client.compositor);
  wl_registry_destroy(registry);
  wl_display_disconnect(display);
}
