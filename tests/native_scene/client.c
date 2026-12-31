#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdbool.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "xdg-client.h"
#include "input.h"
#include "cursor-shape-client.h"
#include "pointer-gestures-client.h"
#include "tree.h"
#include "viewporter-client.h"
#include "fractional-scale-client.h"
#include "xdg-output-client.h"

struct client {
  struct wl_compositor *compositor;
  struct wl_shm *shm;
  struct wl_data_device_manager *devices;
  struct drop_target target;
  struct wl_subcompositor *subcompositor;
  struct wp_viewporter *viewporter;
  struct wp_fractional_scale_manager_v1 *fractional;
  struct zxdg_output_manager_v1 *logical;
  struct wl_output *output;
  struct test_output heads[2];
  int head_count;
  bool layout, dual, pattern, initial_fullscreen;
  struct wl_buffer *dense_buffer;
  uint32_t density;
  struct xdg_wm_base *shell;
  bool observe, geometry, tree, interactive;
  struct window_observer window;
  int sizes, configs, releases, frames, expected_frames;
};

static void global(void *data, struct wl_registry *registry, uint32_t name,
                   const char *interface, uint32_t version) {
  assert(version >= 1);
  struct client *client = data;
  if (!strcmp(interface, "wl_compositor"))
    client->compositor = wl_registry_bind(registry, name, &wl_compositor_interface, client->geometry ? 4 : 1);
  if (client->interactive && !strcmp(interface, "wl_data_device_manager"))
    client->devices = wl_registry_bind(registry, name, &wl_data_device_manager_interface, 3);
  if (client->observe && !strcmp(interface, "wp_cursor_shape_manager_v1"))
    client->window.shapes = observed_shapes = wl_registry_bind(registry, name, &wp_cursor_shape_manager_v1_interface, 1);
  if (client->observe && !strcmp(interface, "zwp_pointer_gestures_v1"))
    observed_gestures = wl_registry_bind(registry, name, &zwp_pointer_gestures_v1_interface, 3);
  if (client->observe && !client->layout && !strcmp(interface, "wl_output"))
    client->output = observe_output(registry, name, version, NULL);
  if (client->layout && !strcmp(interface, "wp_fractional_scale_manager_v1"))
    client->fractional = wl_registry_bind(registry, name, &wp_fractional_scale_manager_v1_interface, 1);
  if (client->layout && !strcmp(interface, "zxdg_output_manager_v1"))
    client->logical = wl_registry_bind(registry, name, &zxdg_output_manager_v1_interface, 3);
  if (client->layout && !strcmp(interface, "wl_output")) {
    assert(client->head_count < 2);
    struct test_output *head = &client->heads[client->head_count++];
    head->global = name;
    head->output = observe_output(registry, name, version, head);
  }
  if ((client->observe || client->layout) && !strcmp(interface, "wl_seat")) observe_input(registry, name, version, client->interactive ? &client->window : NULL);
  if ((client->geometry || client->interactive || client->layout) && !strcmp(interface, "wp_viewporter"))
    client->viewporter = wl_registry_bind(registry, name, &wp_viewporter_interface, 1);
  if ((client->tree || client->observe) && !strcmp(interface, "wl_subcompositor"))
    client->subcompositor = wl_registry_bind(registry, name, &wl_subcompositor_interface, 1);
  if (!strcmp(interface, "wl_shm"))
    client->shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
  if (!strcmp(interface, "xdg_wm_base"))
    client->shell = wl_registry_bind(registry, name, &xdg_wm_base_interface, client->interactive ? 6 : 1);
}

static void removed(void *data, struct wl_registry *registry, uint32_t name) {
  struct client *client = data;
  if (!client->layout || !client->head_count) return;
  struct test_output *head = &client->heads[client->head_count - 1];
  if (head->global != name) return;
  printf("removed %s\n", head->name);
  wl_output_release(head->output);
  client->head_count--;
}

static void bounds(void *data, struct xdg_toplevel *top, int32_t width, int32_t height) {
  printf("bounds %d %d\n", width, height);
}

static void capabilities(void *data, struct xdg_toplevel *top, struct wl_array *actions) {
  bool maximize = false, fullscreen = false, minimize = false;
  uint32_t *action;
  wl_array_for_each(action, actions) {
    maximize |= *action == XDG_TOPLEVEL_WM_CAPABILITIES_MAXIMIZE;
    fullscreen |= *action == XDG_TOPLEVEL_WM_CAPABILITIES_FULLSCREEN;
    minimize |= *action == XDG_TOPLEVEL_WM_CAPABILITIES_MINIMIZE;
  }
  assert(maximize && fullscreen);
  printf("minimize %d\n", minimize);
}

static struct wl_shm_pool *pool_from_pixels(struct client *client, const void *pixels, size_t bytes) {
  FILE *file = tmpfile();
  assert(file && fwrite(pixels, bytes, 1, file) == 1 && fflush(file) == 0);
  struct wl_shm_pool *pool = wl_shm_create_pool(client->shm, fileno(file), bytes);
  fclose(file);
  return pool;
}

// One-pixel alternation must survive the viewport and output transforms
// without an intermediate reduction to logical resolution.
static void dense_pattern(struct client *client, int logical_width, int logical_height) {
  enum { unit = 120 };
  int width = (logical_width * client->density + unit / 2) / unit;
  int height = (logical_height * client->density + unit / 2) / unit;
  size_t bytes = (size_t)width * height * sizeof(uint32_t);
  uint32_t *pixels = malloc(bytes);
  assert(pixels);
  for (int y = 0; y < height; y++)
    for (int x = 0; x < width; x++) pixels[y * width + x] = ((x + y) & 1) ? 0x00d0e0f0 : 0x00081828;
  struct wl_shm_pool *pool = pool_from_pixels(client, pixels, bytes);
  free(pixels);
  struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, WL_SHM_FORMAT_XRGB8888);
  wl_shm_pool_destroy(pool);
  wl_surface_attach(client->window.surface, buffer, 0, 0);
  wl_surface_damage(client->window.surface, 0, 0, logical_width, logical_height);
  client->dense_buffer = buffer;
  client->pattern = true;
}

static void size(void *data, struct xdg_toplevel *top, int32_t width, int32_t height,
                 struct wl_array *states) {
  (void)top;
  struct client *client = data;
  if (client->initial_fullscreen) {
    // The first configure targets the 1.6x head, before any buffer is
    // attached. Observe the scale before handling the logical size.
    assert(client->configs == 0 && width == 160 && height == 120);
    assert(states->size == sizeof(uint32_t) && *(uint32_t *)states->data == XDG_TOPLEVEL_STATE_FULLSCREEN);
    assert(client->density == 192);
    puts("initial fullscreen density 192");
  } else if ((client->interactive || client->dual) && client->configs >= 3 && width > 0 && height > 0) {
    uint32_t *state;
    const char *mode = "settled";
    wl_array_for_each(state, states) {
      if (*state == XDG_TOPLEVEL_STATE_RESIZING) mode = "resizing";
      if (*state == XDG_TOPLEVEL_STATE_MAXIMIZED) mode = "maximized";
      if (*state == XDG_TOPLEVEL_STATE_FULLSCREEN) mode = "fullscreen";
    }
    printf("configure %d %d %s\n", width, height, mode);
    // The dual-output client expands from the 4x3 seam probe to a
    // fullscreen surface. Its original tiny region is no longer suitable.
    if (client->dual) {
      wl_surface_set_input_region(client->window.surface, NULL);
      if (client->density > 120 && !client->pattern && !strcmp(mode, "fullscreen"))
        dense_pattern(client, width, height);
    }
    wp_viewport_set_destination(client->window.viewport, width, height);
    client->window.commit = true;
  } else if (client->observe && client->configs >= 3) {
    assert(!width && !height);
    assert(!states->size || (states->size == sizeof(uint32_t) &&
           *(uint32_t *)states->data == XDG_TOPLEVEL_STATE_ACTIVATED));
    puts(states->size ? "active" : "inactive");
  } else if (client->configs % 3 == 1) {
    // The fixture requests maximize and restore before each initial attach.
    assert(width > 0 && height > 0 && states->size == sizeof(uint32_t));
    assert(*(uint32_t *)states->data == XDG_TOPLEVEL_STATE_MAXIMIZED);
  } else assert(width == 0 && height == 0 && !states->size);
  client->sizes++;
}

static void close_request(void *data, struct xdg_toplevel *top) {
  puts("close requested");
}

static void configure(void *data, struct xdg_surface *role, uint32_t serial) {
  struct client *client = data;
  assert(client->sizes == client->configs + 1);
  client->configs++;
  xdg_surface_ack_configure(role, serial);
  if (client->window.commit) {
    client->window.commit = false;
    wl_surface_commit(client->window.surface);
    if (client->dense_buffer) {
      wl_buffer_destroy(client->dense_buffer);
      client->dense_buffer = NULL;
    }
  }
}

static void released(void *data, struct wl_buffer *buffer) {
  (void)buffer;
  ((struct client *)data)->releases++;
}

static void done(void *data, struct wl_callback *callback, uint32_t time) {
  (void)time;
  ((struct client *)data)->frames++;
  wl_callback_destroy(callback);
}

static void wait_frames(struct client *client, struct wl_display *display) {
  while (client->frames < client->expected_frames) assert(wl_display_dispatch(display) >= 0);
  assert(client->frames == client->expected_frames);
}

static void popup_configure(void *data, struct xdg_surface *role, uint32_t serial) {
  xdg_surface_ack_configure(role, serial);
}

static int margin_commands(struct client *client, struct wl_display *display,
                            struct wl_surface *surface, struct xdg_surface *role) {
  assert(getchar() == 'p');
  static const struct xdg_surface_listener listener = {.configure = popup_configure};
  struct wl_surface *child = wl_compositor_create_surface(client->compositor);
  struct xdg_surface *child_role = xdg_wm_base_get_xdg_surface(client->shell, child);
  xdg_surface_add_listener(child_role, &listener, NULL);
  struct xdg_positioner *position = xdg_wm_base_create_positioner(client->shell);
  xdg_positioner_set_size(position, 1, 1);
  xdg_positioner_set_anchor_rect(position, 0, 0, 1, 1);
  xdg_positioner_set_anchor(position, XDG_POSITIONER_ANCHOR_TOP_RIGHT);
  xdg_positioner_set_gravity(position, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
  struct xdg_popup *popup = xdg_surface_get_popup(child_role, role, position);
  xdg_positioner_destroy(position);
  wl_surface_commit(child);
  assert(wl_display_roundtrip(display) >= 0);
  // Commit the ack before the first buffer. The popup still belongs at (1, 0).
  wl_surface_commit(child);
  const uint32_t green = 0xff00ff00;
  struct wl_shm_pool *pool = pool_from_pixels(client, &green, sizeof green);
  struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, 1, 1, sizeof green, WL_SHM_FORMAT_XRGB8888);
  wl_shm_pool_destroy(pool);
  wl_surface_attach(child, buffer, 0, 0);
  wl_surface_commit(child);
  assert(wl_display_roundtrip(display) >= 0);
  puts("popup");
  fflush(stdout);

  // Treat the top row as a decoration margin, then remove the margin.
  for (int margin = 1; margin >= 0; margin--) {
    assert(getchar() == 'g');
    xdg_surface_set_window_geometry(role, 0, margin, 1, 2 - margin);
    wl_surface_commit(surface);
    assert(wl_display_roundtrip(display) >= 0);
    puts("geometry");
    fflush(stdout);
  }
  int command = getchar();
  wl_buffer_destroy(buffer);
  xdg_popup_destroy(popup);
  xdg_surface_destroy(child_role);
  wl_surface_destroy(child);
  return command;
}

static int geometry_commands(struct client *client, struct wl_display *display,
                             struct wl_surface *surface, struct xdg_surface *role, int command) {
  assert(client->viewporter);
  struct wp_viewport *viewport = wp_viewporter_get_viewport(client->viewporter, surface);
  wp_viewporter_destroy(client->viewporter);
  while (command >= '0' && command <= '7') {
    wl_surface_set_buffer_transform(surface, command - '0');
    wl_surface_commit(surface);
    assert(wl_display_roundtrip(display) >= 0);
    puts("transformed");
    fflush(stdout);
    command = getchar();
  }
  if (command == 'v') {
    wp_viewport_set_source(viewport, 0, wl_fixed_from_double(0.25),
                           wl_fixed_from_int(1), wl_fixed_from_double(0.5));
    wp_viewport_set_destination(viewport, 3, 2);
    assert(wl_display_roundtrip(display) >= 0);
    puts("pending");
    fflush(stdout);
    assert(getchar() == 'c');
    wl_surface_commit(surface);
    assert(wl_display_roundtrip(display) >= 0);
    puts("cropped");
    fflush(stdout);
    assert(getchar() == 'r');
    wp_viewport_destroy(viewport);
    wl_surface_commit(surface);
    assert(wl_display_roundtrip(display) >= 0);
    puts("reset");
    fflush(stdout);
    return margin_commands(client, display, surface, role);
  }
  return command;
}

typedef uint32_t pixel_row[5];

static struct wl_shm_pool *fixture_pixels(struct client *client, struct wl_surface *surface,
                                          struct xdg_surface *role, bool inset, bool overlay, bool patch) {
  bool interactive = client->interactive;
  // Include row padding and leave XRGB's unused byte clear.
  pixel_row pixels[3] = {0};
  for (int y = 0; y < 3; y++)
    for (int x = 0; x < 4; x++)
      pixels[y][x] = interactive ? 0x0000ff00u : inset ? 0x00ff0000u : overlay ? 0x80800000u : (uint32_t)((y << 8) | x);
  if (patch) pixels[2][2] = 0x0000ff00;
  if (client->geometry || client->tree) {
    pixels[2][0] = 0x0000ff00u;
    for (int y = 0; y < 2; y++)
      for (int x = 0; x < 4; x++) pixels[y][x] = x < 2 ? 0x00ff0000u : 0x000000ffu;
  }
  struct wl_shm_pool *pool = pool_from_pixels(client, pixels, sizeof pixels);
  if (interactive) {
    client->window.compositor = client->compositor;
    client->window.shell = client->shell;
    client->window.role = role;
    client->window.cursor = wl_compositor_create_surface(client->compositor);
    client->window.cursor_buffer = wl_shm_pool_create_buffer(pool, 0, 4, 3, sizeof(pixel_row), WL_SHM_FORMAT_XRGB8888);
    client->window.popup_buffer = wl_shm_pool_create_buffer(pool, 0, 4, 3, sizeof(pixel_row), WL_SHM_FORMAT_XRGB8888);
  }
  if (inset && !interactive) {
    assert(client->subcompositor);
    struct wl_surface *overhang = wl_compositor_create_surface(client->compositor);
    struct wl_subsurface *sub = wl_subcompositor_get_subsurface(client->subcompositor, overhang, surface);
    wl_subsurface_set_position(sub, 5, 0);
    struct wl_buffer *pixel = wl_shm_pool_create_buffer(pool, 0, 1, 1, sizeof(pixel_row),
                                                        WL_SHM_FORMAT_XRGB8888);
    wl_surface_attach(overhang, pixel, 0, 0);
    wl_surface_commit(overhang);
  }
  return pool;
}

static int frame_commands(struct client *client, struct wl_display *display, struct wl_surface *surface,
                          const struct wl_callback_listener *frame) {
  int command = getchar();
  while (command == 'f' || command == 't') {
    wait_frames(client, display);
    if (command == 't') {
      for (int i = 0; i < 6; i++) {
        wl_callback_add_listener(wl_surface_frame(surface), frame, client);
        wl_surface_commit(surface);
        client->expected_frames++;
        wait_frames(client, display);
      }
    }
    puts("paced");
    fflush(stdout);
    command = getchar();
  }
  return command;
}

static int patch_commands(struct client *client, struct wl_display *display, struct wl_surface *surface,
                          struct xdg_surface *role, struct wl_shm_pool *pool) {
  int command = 'p';
  // Replace just one visible sample, then restore the original image.
  struct wl_shm_pool *patch = fixture_pixels(client, surface, role, false, false, true);
  for (int i = 0; i < 2; i++) {
    assert(command == 'p');
    struct wl_buffer *next = wl_shm_pool_create_buffer(i ? pool : patch, 0, 4, 3,
        sizeof(pixel_row), WL_SHM_FORMAT_XRGB8888);
    wl_surface_attach(surface, next, 0, 0);
    wl_surface_damage(surface, 2, 2, 1, 1);
    wl_surface_commit(surface);
    assert(wl_display_roundtrip(display) >= 0);
    wl_buffer_destroy(next);
    puts(i ? "restored" : "patched");
    fflush(stdout);
    command = getchar();
  }
  wl_shm_pool_destroy(patch);
  return command;
}

static void density(void *data, struct wp_fractional_scale_v1 *resource, uint32_t scale) {
  ((struct client *)data)->density = scale;
  printf("density %u\n", scale);
}

static int logical_event(const void *data, void *proxy, uint32_t opcode,
                         const struct wl_message *message, union wl_argument *args) {
  const struct test_output *head = data;
  if (!strcmp(message->name, "logical_position"))
    printf("position %s %d %d\n", head->name, args[0].i, args[1].i);
  if (!strcmp(message->name, "logical_size"))
    printf("logical %s %d %d\n", head->name, args[0].i, args[1].i);
  return 0;
}

static void observe_layout(struct client *client, struct wl_surface *surface) {
  assert(client->head_count == (client->dual ? 2 : 1) && client->viewporter && client->fractional && client->logical);
  static const struct wp_fractional_scale_v1_listener listener = {.preferred_scale = density};
  struct wp_fractional_scale_v1 *scale = wp_fractional_scale_manager_v1_get_fractional_scale(client->fractional, surface);
  wp_fractional_scale_v1_add_listener(scale, &listener, client);
  for (int i = 0; i < client->head_count; i++) {
    struct test_output *head = &client->heads[i];
    struct zxdg_output_v1 *output = zxdg_output_manager_v1_get_xdg_output(client->logical, head->output);
    wl_proxy_add_dispatcher((struct wl_proxy *)output, logical_event, head, NULL);
  }
  client->window.surface = surface;
  client->window.viewport = wp_viewporter_get_viewport(client->viewporter, surface);
}

int main(int argc, char **argv) {
  assert((argc == 2 || argc == 4) && getenv("WAYLAND_DISPLAY") && !getenv("WAYLAND_SOCKET"));
  bool overlay = !strcmp(argv[1], "overlay");
  bool interactive = !strcmp(argv[1], "interactive");
  bool capture_window = interactive && getenv("REDIWM_TEST_CAPTURE_WINDOW") != NULL;
  bool scaled = !strcmp(argv[1], "scaled");
  bool inset = scaled || interactive || !strcmp(argv[1], "inset");
  bool pinned_hole = !strcmp(argv[1], "hole-no-focus");
  bool hole = pinned_hole || !strcmp(argv[1], "hole");
  struct client client = {.interactive = interactive, .observe = inset || hole, .geometry = !strcmp(argv[1], "geometry")};
  client.initial_fullscreen = !strcmp(argv[1], "initial-fullscreen");
  client.dual = client.initial_fullscreen || !strcmp(argv[1], "dual");
  client.layout = client.dual || scaled;
  client.tree = !strcmp(argv[1], "tree");
  if (client.observe || client.dual) setbuf(stdout, NULL);
  struct wl_display *display = wl_display_connect(getenv("WAYLAND_DISPLAY"));
  assert(display);
  struct wl_registry *registry = wl_display_get_registry(display);
  const struct wl_registry_listener globals = {.global = global, .global_remove = removed};
  wl_registry_add_listener(registry, &globals, &client);
  assert(wl_display_roundtrip(display) >= 0);
  assert(client.compositor && client.shm && client.shell);

  struct wl_surface *surface = wl_compositor_create_surface(client.compositor);
  if (client.observe || client.dual) observe_membership(surface, client.output);
  if (client.layout) observe_layout(&client, surface);
  struct xdg_surface *role = xdg_wm_base_get_xdg_surface(client.shell, surface);
  struct xdg_toplevel *top = xdg_surface_get_toplevel(role);
  const struct xdg_surface_listener config = {.configure = configure};
  const struct xdg_toplevel_listener dimensions = {
      .configure = size, .close = close_request, .configure_bounds = bounds, .wm_capabilities = capabilities};
  xdg_toplevel_add_listener(top, &dimensions, &client);
  xdg_surface_add_listener(role, &config, &client);
  xdg_toplevel_set_title(top, argc == 4 ? argv[3] : "SHM sample");
  xdg_toplevel_set_app_id(top, argc == 4 ? argv[2] : (pinned_hole ? "native.fixture.hole" : "sample"));
  xdg_toplevel_set_min_size(top, 1, 1);
  if (client.initial_fullscreen) {
    xdg_toplevel_set_fullscreen(top, client.heads[1].output);
    wl_surface_commit(surface);
    assert(wl_display_roundtrip(display) >= 0 && client.configs == 1);
    wl_display_disconnect(display);
    return 0;
  }
  if (interactive) {
    assert(client.viewporter && client.window.seat && client.devices);
    client.target.png_path = getenv("REDIWM_TEST_CLIPBOARD_PNG");
    observe_drop(&client.target, display, client.window.seat, client.devices);
    client.window.surface = surface;
    client.window.top = top;
    client.window.viewport = wp_viewporter_get_viewport(client.viewporter, surface);
    xdg_toplevel_set_max_size(top, capture_window ? 320 : 18, capture_window ? 240 : 14);
  }
  struct wl_region *region = wl_compositor_create_region(client.compositor);
  wl_region_add(region, 0, 0, 4, 3);
  wl_region_subtract(region, 0, 0, 1, 1);
  wl_surface_set_input_region(surface, inset ? NULL : region);
  wl_surface_set_opaque_region(surface, overlay ? NULL : region);
  wl_region_destroy(region);

  struct wl_shm_pool *pool = fixture_pixels(&client, surface, role, inset, overlay, false);
  const struct wl_buffer_listener release = {.release = released};
  const struct wl_callback_listener frame = {.done = done};
  int maps = 0;
  for (;;) {
    wl_surface_commit(surface);
    maps++;
    assert(wl_display_roundtrip(display) >= 0 && client.configs == maps * 3 - 2);
    if (client.tree) {
      exercise_tree(display, client.compositor, client.subcompositor, surface, pool, sizeof(pixel_row));
      wl_display_disconnect(display);
      return 0;
    }
    xdg_toplevel_set_maximized(top);
    xdg_toplevel_unset_maximized(top);
    assert(wl_display_roundtrip(display) >= 0 && client.configs == maps * 3);
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, 4, client.geometry ? 2 : 3, sizeof(pixel_row),
        overlay ? WL_SHM_FORMAT_ARGB8888 : WL_SHM_FORMAT_XRGB8888);
    wl_buffer_add_listener(buffer, &release, &client);
    struct wl_buffer *unused = wl_shm_pool_create_buffer(pool, 0, 4, 3, sizeof(pixel_row),
                                                           WL_SHM_FORMAT_XRGB8888);
    wl_buffer_add_listener(unused, &release, &client);
    wl_surface_attach(surface, unused, 0, 0);
    int offset = capture_window ? 0 : (inset || hole) ? 40 : overlay ? 1 : -1;
    if (client.geometry) {
      offset = 0;
      wl_surface_set_buffer_scale(surface, 2);
      wl_surface_damage_buffer(surface, 0, 0, 4, 2);
    }
    if (client.dual) {
      // The new window starts at the primary's origin. Straddle the
      // common edge using the live positions of the two monitors.
      struct test_output *primary = &client.heads[0], *secondary = &client.heads[1];
      if (secondary->y < primary->y) {
        assert(secondary->x == primary->x);
        wl_surface_attach(surface, buffer, 1, -1);
      } else {
        assert(secondary->x == primary->x + primary->width && secondary->y == primary->y);
        wl_surface_attach(surface, buffer, secondary->x - primary->x - 2, 1);
      }
    } else wl_surface_attach(surface, buffer, offset, offset);
    wl_buffer_destroy(unused);
    if (capture_window) {
      wp_viewport_set_destination(client.window.viewport, 320, 240);
      xdg_surface_set_window_geometry(role, 0, 0, 320, 240);
      wl_surface_set_opaque_region(surface, NULL);
      wl_surface_damage(surface, 0, 0, 320, 240);
    } else wl_surface_damage(surface, 0, 0, 4, 3);
    wl_callback_add_listener(wl_surface_frame(surface), &frame, &client);
    wl_callback_add_listener(wl_surface_frame(surface), &frame, &client);
    wl_surface_commit(surface);
    client.expected_frames += 2;
    assert(wl_display_roundtrip(display) >= 0 && client.releases == maps);
    wl_buffer_destroy(buffer);
    wl_surface_commit(surface);
    assert(wl_display_roundtrip(display) >= 0);
    puts("mapped");
    fflush(stdout);
    if (client.observe) {
      while (wl_display_dispatch(display) >= 0) {}
      return 0;
    }
    if (client.dual) {
      wait_frames(&client, display);
      puts("both presented");
      assert(getchar() == 's');
      xdg_toplevel_set_fullscreen(top, client.heads[1].output);
      while (wl_display_dispatch(display) >= 0) {}
      return 0;
    }
    int command = frame_commands(&client, display, surface, &frame);
    if (command == 'p') command = patch_commands(&client, display, surface, role, pool);
    if (client.geometry) command = geometry_commands(&client, display, surface, role, command);
    if (command == 'd') {
      // Exit with live resources and an uncommitted frame request.
      wl_surface_frame(surface);
      assert(wl_display_roundtrip(display) >= 0);
      wl_display_disconnect(display);
      return 0;
    }
    assert(command == 'u');
    wait_frames(&client, display);
    wl_surface_attach(surface, NULL, 0, 0);
    wl_surface_commit(surface);
    assert(wl_display_roundtrip(display) >= 0);
    puts("unmapped");
    fflush(stdout);
    command = getchar();
    if (command == 'q') break;
    assert(command == 'm');
  }
  wl_shm_pool_destroy(pool);
  xdg_toplevel_destroy(top);
  xdg_surface_destroy(role);
  wl_surface_destroy(surface);
  xdg_wm_base_destroy(client.shell);
  assert(wl_display_roundtrip(display) >= 0 && client.frames == client.expected_frames && client.releases == maps);
  wl_shm_destroy(client.shm);
  wl_compositor_destroy(client.compositor);
  wl_registry_destroy(registry);
  wl_display_disconnect(display);
}
