// Native wl_data_device clipboard. Clients move the bytes directly over
// the recipient's descriptor. No synchronous reads in the display loop.
#define _POSIX_C_SOURCE 200809L
#include "clipboard.h"
#include "seat.h"
#include "drag.h"
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <wayland-server-protocol.h>

static void unlink_resource(struct wl_resource *resource) {
  wl_list_remove(wl_resource_get_link(resource));
}

bool source_advertised(struct data_source *source, const char *mime) {
  char **type;
  wl_array_for_each(type, &source->types)
    if (!strcmp(*type, mime)) return true;
  return false;
}

static void receive(struct wl_client *client, struct wl_resource *offer, const char *mime, int32_t fd) {
  struct clipboard *clipboard = wl_resource_get_user_data(offer);
  source_send(clipboard && clipboard->focus == client ? clipboard->source : NULL, mime, fd);
}

void source_send(struct data_source *source, const char *mime, int32_t fd) {
  if (source && source_advertised(source, mime)) wl_data_source_send_send(source->resource, mime, fd);
  close(fd);
}

static void accept(struct wl_client *client, struct wl_resource *offer, uint32_t serial, const char *mime) {
  // Selection offers need no drag target negotiation.
}

static void finish(struct wl_client *client, struct wl_resource *offer) {
  wl_resource_post_error(offer, WL_DATA_OFFER_ERROR_INVALID_FINISH, "cannot finish a selection");
}

static void offer_actions(struct wl_client *client, struct wl_resource *offer, uint32_t actions, uint32_t preferred) {
  wl_resource_post_error(offer, WL_DATA_OFFER_ERROR_INVALID_OFFER, "selection has no drag actions");
}

struct wl_resource *source_offer(struct data_source *source, struct wl_resource *device,
                                 const struct wl_data_offer_interface *requests, void *owner,
                                 wl_resource_destroy_func_t gone) {
  struct wl_client *client = wl_resource_get_client(device);
  struct wl_resource *offer = wl_resource_create(client, &wl_data_offer_interface, wl_resource_get_version(device), 0);
  if (!offer) {
    wl_client_post_no_memory(client);
    return NULL;
  }
  wl_resource_set_implementation(offer, requests, owner, gone);
  wl_data_device_send_data_offer(device, offer);
  char **type;
  wl_array_for_each(type, &source->types) wl_data_offer_send_offer(offer, *type);
  return offer;
}

static void send_selection(struct clipboard *clipboard, struct wl_resource *device) {
  static const struct wl_data_offer_interface requests = {
    .accept = accept, .receive = receive, .destroy = destroy_request, .finish = finish, .set_actions = offer_actions};
  struct wl_client *client = wl_resource_get_client(device);
  if (client != clipboard->focus) return;
  if (!clipboard->source) return wl_data_device_send_selection(device, NULL);
  struct wl_resource *offer = source_offer(clipboard->source, device, &requests, clipboard, unlink_resource);
  if (!offer) return;
  wl_list_insert(&clipboard->offers, wl_resource_get_link(offer));
  wl_data_device_send_selection(device, offer);
}

static void publish(struct clipboard *clipboard) {
  // A retained offer must never resolve to a replacement source or regain
  // authority after its client loses and regains keyboard focus.
  struct wl_resource *offer, *next;
  wl_resource_for_each_safe(offer, next, &clipboard->offers) {
    unlink_resource(offer);
    wl_list_init(wl_resource_get_link(offer));
    wl_resource_set_user_data(offer, NULL);
  }
  struct wl_resource *device;
  wl_resource_for_each(device, &clipboard->devices) send_selection(clipboard, device);
}

void clipboard_focus(struct clipboard *clipboard, struct wl_client *client) {
  if (client == clipboard->focus) return;
  clipboard->focus = client;
  publish(clipboard);
}

static void source_gone(struct wl_resource *resource) {
  struct data_source *source = wl_resource_get_user_data(resource);
  drag_source_gone(source);
  if (source->clipboard->source == source) {
    source->clipboard->source = NULL;
    publish(source->clipboard);
  }
  char **type;
  wl_array_for_each(type, &source->types) free(*type);
  wl_array_release(&source->types);
  free(source);
}

static void add_type(struct wl_client *client, struct wl_resource *resource, const char *mime) {
  struct data_source *source = wl_resource_get_user_data(resource);
  if (source->used || source_advertised(source, mime)) return;
  char *copy = strdup(mime);
  if (!copy) return wl_client_post_no_memory(client);
  char **type = wl_array_add(&source->types, sizeof *type);
  if (!type) {
    free(copy);
    return wl_client_post_no_memory(client);
  }
  *type = copy;
}

static void source_actions(struct wl_client *client, struct wl_resource *resource, uint32_t actions) {
  struct data_source *source = wl_resource_get_user_data(resource);
  const uint32_t supported = WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY |
      WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE | WL_DATA_DEVICE_MANAGER_DND_ACTION_ASK;
  if (actions & ~supported)
    return wl_resource_post_error(resource, WL_DATA_SOURCE_ERROR_INVALID_ACTION_MASK, "unknown drag action");
  if (source->used || source->actions_set)
    return wl_resource_post_error(resource, WL_DATA_SOURCE_ERROR_INVALID_SOURCE, "source already configured");
  source->actions_set = true;
  source->actions = actions;
}

static void create_source(struct wl_client *client, struct wl_resource *manager, uint32_t id) {
  static const struct wl_data_source_interface requests = {
    .offer = add_type, .destroy = destroy_request, .set_actions = source_actions};
  struct data_source *source = calloc(1, sizeof *source);
  if (!source) return wl_client_post_no_memory(client);
  source->resource = wl_resource_create(client, &wl_data_source_interface, wl_resource_get_version(manager), id);
  if (!source->resource) {
    free(source);
    return wl_client_post_no_memory(client);
  }
  source->clipboard = wl_resource_get_user_data(manager);
  source->actions = WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY;
  wl_array_init(&source->types);
  wl_resource_set_implementation(source->resource, &requests, source, source_gone);
}

static void set_selection(struct wl_client *client, struct wl_resource *device,
                          struct wl_resource *resource, uint32_t serial) {
  struct clipboard *clipboard = wl_resource_get_user_data(device);
  struct data_source *source = resource ? wl_resource_get_user_data(resource) : NULL;
  // GTK 3 repeats set_selection after announcing SAVE_TARGETS. The
  // current source already owns the selection. Do not cancel or regrant it.
  if (source && source == clipboard->source) return;
  if (source && (source->used || source->actions_set))
    return wl_resource_post_error(resource, WL_DATA_SOURCE_ERROR_INVALID_SOURCE, "selection source already used");
  if (source) source->used = true;
  if (client != clipboard->focus || !seat_take_serial(clipboard->seat, client, serial)) {
    if (source) wl_data_source_send_cancelled(resource);
    return;
  }
  if (clipboard->source) wl_data_source_send_cancelled(clipboard->source->resource);
  clipboard->source = source;
  publish(clipboard);
}

static void device_gone(struct wl_resource *device) {
  drag_device_gone(wl_resource_get_user_data(device), device);
  unlink_resource(device);
}

static void get_device(struct wl_client *client, struct wl_resource *manager, uint32_t id, struct wl_resource *seat) {
  static const struct wl_data_device_interface requests = {
    .start_drag = start_drag, .set_selection = set_selection, .release = destroy_request};
  struct clipboard *clipboard = wl_resource_get_user_data(manager);
  struct wl_resource *device = wl_resource_create(client, &wl_data_device_interface, wl_resource_get_version(manager), id);
  if (!device) return wl_client_post_no_memory(client);
  wl_resource_set_implementation(device, &requests, clipboard, device_gone);
  wl_list_insert(&clipboard->devices, wl_resource_get_link(device));
  send_selection(clipboard, device);
}

static void bind_manager(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wl_data_device_manager_interface requests = {
    .create_data_source = create_source, .get_data_device = get_device};
  struct wl_resource *manager = wl_resource_create(client, &wl_data_device_manager_interface, version, id);
  if (!manager) return wl_client_post_no_memory(client);
  wl_resource_set_implementation(manager, &requests, data, NULL);
}

bool clipboard_init(struct clipboard *clipboard, struct seat *seat, struct wl_display *display) {
  clipboard->seat = seat;
  wl_list_init(&clipboard->devices);
  wl_list_init(&clipboard->offers);
  return wl_global_create(display, &wl_data_device_manager_interface, 3, clipboard, bind_manager) != NULL;
}
