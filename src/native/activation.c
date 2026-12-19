// Authorization belongs to the focused request at issuance. The requester
// can close before another process presents the resulting one-use token.
#include <stdlib.h>
#include <string.h>
#include "seat.h"
#include "xdg-activation-server.h"

extern bool native_activation_token(char *name, size_t capacity);
extern uint64_t frame_time_ns(void);
static const uint64_t lifetime_ns = 10ULL * 1000000000ULL;

struct request {
  struct seat *seat;
  uint64_t source;
  uint32_t serial;
  bool committed, seat_valid;
};

static struct request *pending(struct wl_resource *resource) {
  struct request *request = wl_resource_get_user_data(resource);
  if (!request->committed) return request;
  wl_resource_post_error(resource, XDG_ACTIVATION_TOKEN_V1_ERROR_ALREADY_USED, "token already committed");
  return NULL;
}

static void set_serial(struct wl_client *client, struct wl_resource *resource,
                       uint32_t serial, struct wl_resource *binding) {
  struct request *request = pending(resource);
  if (!request) return;
  request->serial = serial;
  request->seat_valid = wl_resource_get_user_data(binding) == request->seat;
}

static void set_source(struct wl_client *client, struct wl_resource *resource, struct wl_resource *base) {
  struct request *request = pending(resource);
  if (!request) return;
  struct surface *surface = wl_resource_get_user_data(base);
  request->source = surface->root ? surface->root->map_id : 0;
}

static void set_app_id(struct wl_client *client, struct wl_resource *resource, const char *app_id) {
  // An application ID is advisory and grants no authority.
  (void)pending(resource);
}

static void commit(struct wl_client *client, struct wl_resource *resource) {
  struct request *request = pending(resource);
  if (!request) return;
  request->committed = true;
  char name[TOKEN_BYTES * 2 + 1] = {0};
  struct seat *seat = request->seat;
  if (native_activation_token(name, sizeof name) && !seat->server->locker && request->seat_valid && request->source &&
      request->source == seat->server->focused_window && seat_take_serial(seat, client, request->serial, INPUT_ACTION)) {
    struct activation *activation = &seat->activation;
    unsigned index = activation->next;
    activation->next = (index + 1) % TOKEN_SLOTS;
    memcpy(activation->tokens[index].name, name, sizeof name);
    activation->tokens[index].expires = frame_time_ns() + lifetime_ns;
  }
  xdg_activation_token_v1_send_done(resource, name);
}

static void gone(struct wl_resource *resource) {
  free(wl_resource_get_user_data(resource));
}

static void get_token(struct wl_client *client, struct wl_resource *manager, uint32_t id) {
  static const struct xdg_activation_token_v1_interface requests = {
    .set_serial = set_serial, .set_app_id = set_app_id, .set_surface = set_source,
    .commit = commit, .destroy = destroy_request};
  struct request *request = calloc(1, sizeof *request);
  if (!request) return wl_client_post_no_memory(client);
  request->seat = wl_resource_get_user_data(manager);
  if (!create_resource(client, id, &xdg_activation_token_v1_interface, &requests, request, gone)) free(request);
}

static void activate(struct wl_client *client, struct wl_resource *manager,
                     const char *name, struct wl_resource *base) {
  struct seat *seat = wl_resource_get_user_data(manager);
  struct activation *activation = &seat->activation;
  uint64_t now = frame_time_ns();
  for (unsigned i = 0; i < TOKEN_SLOTS; i++) {
    if (activation->tokens[i].expires <= now || strcmp(name, activation->tokens[i].name)) continue;
    memset(&activation->tokens[i], 0, sizeof activation->tokens[i]);
    struct surface *target = wl_resource_get_user_data(base);
    if (!seat->server->locker && is_window(target) && target->map_id && target->visual.buffer->image && !seat->buttons &&
        !popup_grab(seat->server)) seat_activate_window(seat, target);
    return;
  }
}

static void bind_activation(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct xdg_activation_v1_interface requests = {
    .destroy = destroy_request, .get_activation_token = get_token, .activate = activate};
  create_resource(client, id, &xdg_activation_v1_interface, &requests, data, NULL);
}

bool activation_init(struct seat *seat) {
  return wl_global_create(seat->server->display, &xdg_activation_v1_interface, 1, seat, bind_activation) != NULL;
}
