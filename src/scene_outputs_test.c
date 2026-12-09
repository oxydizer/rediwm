// A client's wp_color_management_output_v1 hears that its own output's image
// description changed, followed by wl_output.done (scene_outputs.c sends it
// for wlroots 0.20 through wlroots' private list, whose layout this checks).
#define WLR_USE_UNSTABLE
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <poll.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <wayland-client.h>
#include <wayland-server-core.h>
#include <wlr/backend/headless.h>
#include <wlr/interfaces/wlr_output.h>
#include <wlr/types/wlr_color_management_v1.h>
#include <wlr/types/wlr_output.h>
#include <wlr/types/wlr_output_layout.h>
#include <wlr/util/log.h>
#include "color-management-v1-client-protocol.h"
#include "scene_outputs.h"

// Headless outputs refuse image descriptions: this one takes any state.
static bool accept_state(struct wlr_output *output, const struct wlr_output_state *state) {
  (void)output;
  (void)state;
  return true;
}
static const struct wlr_output_impl hdr_impl = {.commit = accept_state, .test = accept_state};

static void hdr_output(struct wlr_output *output, const char *name, struct wlr_backend *backend, struct wl_display *display) {
  struct wlr_output_state state;
  wlr_output_state_init(&state);
  wlr_output_state_set_custom_mode(&state, 640, 480, 60000);
  wlr_output_init(output, backend, &hdr_impl, wl_display_get_event_loop(display), &state);
  wlr_output_state_finish(&state);
  wlr_output_set_name(output, name); // wl_output v4 sends it: never NULL
  output->supported_primaries = WLR_COLOR_NAMED_PRIMARIES_SRGB | WLR_COLOR_NAMED_PRIMARIES_BT2020;
  output->supported_transfer_functions = WLR_COLOR_TRANSFER_FUNCTION_GAMMA22 | WLR_COLOR_TRANSFER_FUNCTION_ST2084_PQ;
  wlr_output_state_init(&state);
  wlr_output_state_set_enabled(&state, true);
  assert(wlr_output_commit_state(output, &state));
  wlr_output_state_finish(&state);
  wlr_output_create_global(output, display);
}

static void commit_hdr(struct wlr_output *output, bool on) {
  const struct wlr_output_image_description pq = {
      .primaries = WLR_COLOR_NAMED_PRIMARIES_BT2020, .transfer_function = WLR_COLOR_TRANSFER_FUNCTION_ST2084_PQ};
  struct wlr_output_state state;
  wlr_output_state_init(&state);
  wlr_output_state_set_image_description(&state, on ? &pq : NULL);
  assert(wlr_output_commit_state(output, &state));
  wlr_output_state_finish(&state);
  assert((output->image_description != NULL) == on);
}

// The client: two wl_outputs, in global order, and a colour output for each.
static struct {
  struct wp_color_manager_v1 *manager;
  struct wl_output *outputs[2];
  int count;
  int changed[2], done[2];
} client;

static void geometry(void *data, struct wl_output *o, int32_t x, int32_t y, int32_t w, int32_t h, int32_t subpixel,
                     const char *make, const char *model, int32_t transform) {
  (void)data, (void)o, (void)x, (void)y, (void)w, (void)h, (void)subpixel, (void)make, (void)model, (void)transform;
}
static void mode(void *data, struct wl_output *o, uint32_t flags, int32_t w, int32_t h, int32_t refresh) {
  (void)data, (void)o, (void)flags, (void)w, (void)h, (void)refresh;
}
static void done(void *data, struct wl_output *o) {
  (void)o;
  client.done[(intptr_t)data]++;
}
static void scale(void *data, struct wl_output *o, int32_t factor) { (void)data, (void)o, (void)factor; }
static void text(void *data, struct wl_output *o, const char *s) { (void)data, (void)o, (void)s; }
static const struct wl_output_listener output_listener = {geometry, mode, done, scale, text, text};

static void changed(void *data, struct wp_color_management_output_v1 *o) {
  (void)o;
  client.changed[(intptr_t)data]++;
}
static const struct wp_color_management_output_v1_listener color_output_listener = {changed};

static void global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
  (void)data, (void)version;
  if (!strcmp(interface, wp_color_manager_v1_interface.name)) {
    client.manager = wl_registry_bind(registry, name, &wp_color_manager_v1_interface, 1);
  } else if (!strcmp(interface, wl_output_interface.name) && client.count < 2) {
    struct wl_output *output = wl_registry_bind(registry, name, &wl_output_interface, 4);
    wl_output_add_listener(output, &output_listener, (void *)(intptr_t)client.count);
    client.outputs[client.count++] = output;
  }
}
static void global_remove(void *data, struct wl_registry *registry, uint32_t name) {
  (void)data, (void)registry, (void)name;
}
static const struct wl_registry_listener registry_listener = {global, global_remove};

// Runs both ends until their messages (and wlroots' idle wl_output.done) are through.
static void exchange(struct wl_display *server, struct wl_display *display) {
  for (int i = 0; i < 6; i++) {
    wl_display_flush(display);
    wl_event_loop_dispatch(wl_display_get_event_loop(server), 5);
    wl_display_flush_clients(server);
    while (wl_display_prepare_read(display) != 0) wl_display_dispatch_pending(display);
    struct pollfd fd = {.fd = wl_display_get_fd(display), .events = POLLIN};
    if (poll(&fd, 1, 5) > 0) {
      wl_display_read_events(display);
    } else {
      wl_display_cancel_read(display);
    }
    wl_display_dispatch_pending(display);
  }
}

int main(void) {
  wlr_log_init(WLR_ERROR, NULL);
  struct wl_display *server = wl_display_create();
  struct wlr_backend *backend = wlr_headless_backend_create(wl_display_get_event_loop(server));
  assert(server && backend);
  static struct wlr_output a, b;
  hdr_output(&a, "A", backend, server);
  hdr_output(&b, "B", backend, server);
  struct wlr_output_layout *layout = wlr_output_layout_create(server);
  struct rediwm_scene_outputs *scene = rediwm_scene_outputs_create(layout);
  assert(scene);
  struct rediwm_scene_target *first = rediwm_scene_target_create(scene, &a);
  struct rediwm_scene_target *second = rediwm_scene_target_create(scene, &b);
  assert(first && second && rediwm_scene_output_create(scene, first, &a, NULL) &&
      rediwm_scene_output_create(scene, second, &b, NULL));
  const enum wp_color_manager_v1_transfer_function functions[] = {
      WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_GAMMA22, WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ};
  const enum wp_color_manager_v1_primaries primaries[] = {WP_COLOR_MANAGER_V1_PRIMARIES_SRGB, WP_COLOR_MANAGER_V1_PRIMARIES_BT2020};
  const enum wp_color_manager_v1_render_intent intent = WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL;
  const struct wlr_color_manager_v1_options options = {
      .features = {.parametric = true, .set_mastering_display_primaries = true},
      .render_intents = &intent, .render_intents_len = 1,
      .transfer_functions = functions, .transfer_functions_len = 2,
      .primaries = primaries, .primaries_len = 2,
  };
  struct wlr_color_manager_v1 *manager = wlr_color_manager_v1_create(server, 1, &options);
  assert(manager);
  rediwm_scene_outputs_set_color_manager(scene, manager);

  int fds[2];
  assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, fds) == 0);
  assert(wl_client_create(server, fds[0]));
  struct wl_display *display = wl_display_connect_to_fd(fds[1]);
  assert(display);
  wl_registry_add_listener(wl_display_get_registry(display), &registry_listener, NULL);
  exchange(server, display);
  assert(client.manager && client.count == 2);
  for (intptr_t i = 0; i < 2; i++) {
    struct wp_color_management_output_v1 *o = wp_color_manager_v1_get_output(client.manager, client.outputs[i]);
    wp_color_management_output_v1_add_listener(o, &color_output_listener, (void *)i);
  }
  exchange(server, display);
  const int done_a = client.done[0], done_b = client.done[1];
  assert(done_a > 0 && done_b > 0 && client.changed[0] == 0 && client.changed[1] == 0);

  // HDR on for the first output: only its colour output hears it, then done.
  commit_hdr(&a, true);
  exchange(server, display);
  assert(client.changed[0] == 1 && client.changed[1] == 0);
  assert(client.done[0] == done_a + 1 && client.done[1] == done_b);

  // Other state is not a description change.
  struct wlr_output_state state;
  wlr_output_state_init(&state);
  wlr_output_state_set_scale(&state, 2);
  assert(wlr_output_commit_state(&a, &state));
  wlr_output_state_finish(&state);
  exchange(server, display);
  assert(client.changed[0] == 1);

  // HDR off again, and on for the other output.
  commit_hdr(&a, false);
  exchange(server, display);
  assert(client.changed[0] == 2 && client.changed[1] == 0);
  commit_hdr(&b, true);
  exchange(server, display);
  assert(client.changed[0] == 2 && client.changed[1] == 1);

  wl_display_disconnect(display);
  return 0;
}
