// Native clipboard and independent primary selection. Clients move the bytes directly over
// the recipient's descriptor. No synchronous reads in the display loop.
#define _POSIX_C_SOURCE 200809L
#include "clipboard.h"
#include "primary-selection-server.h"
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
  if (source && source_advertised(source, mime)) {
    if (source->receive) return source->receive(source, fd);
    if (source->clipboard->primary) zwp_primary_selection_source_v1_send_send(source->resource, mime, fd);
    else wl_data_source_send_send(source->resource, mime, fd);
  }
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
                                 const void *requests, void *owner,
                                 wl_resource_destroy_func_t gone) {
  struct wl_client *client = wl_resource_get_client(device);
  const bool primary = source->clipboard->primary;
  const struct wl_interface *interface = primary ? &zwp_primary_selection_offer_v1_interface : &wl_data_offer_interface;
  struct wl_resource *offer = wl_resource_create(client, interface, wl_resource_get_version(device), 0);
  if (!offer) {
    wl_client_post_no_memory(client);
    return NULL;
  }
  wl_resource_set_implementation(offer, requests, owner, gone);
  if (primary) zwp_primary_selection_device_v1_send_data_offer(device, offer);
  else wl_data_device_send_data_offer(device, offer);
  char **type;
  wl_array_for_each(type, &source->types) {
    if (primary) zwp_primary_selection_offer_v1_send_offer(offer, *type);
    else wl_data_offer_send_offer(offer, *type);
  }
  return offer;
}

static void send_selection(struct clipboard *clipboard, struct wl_resource *device) {
  static const struct wl_data_offer_interface requests = {
    .accept = accept, .receive = receive, .destroy = destroy_request, .finish = finish, .set_actions = offer_actions};
  struct wl_client *client = wl_resource_get_client(device);
  if (client != clipboard->focus) return;
  static const struct zwp_primary_selection_offer_v1_interface primary = {
    .receive = receive, .destroy = destroy_request};
  struct wl_resource *offer = NULL;
  if (clipboard->source) {
    const void *handler = clipboard->primary ? (const void *)&primary : (const void *)&requests;
    offer = source_offer(clipboard->source, device, handler, clipboard, unlink_resource);
    if (!offer) return;
    wl_list_insert(&clipboard->offers, wl_resource_get_link(offer));
  }
  if (clipboard->primary) zwp_primary_selection_device_v1_send_selection(device, offer);
  else wl_data_device_send_selection(device, offer);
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

void clipboard_focus(struct seat *seat, struct wl_client *client) {
  if (client == seat->clipboard.focus) return;
  struct wl_resource *device;
  wl_resource_for_each(device, &seat->primary.devices)
    if (wl_resource_get_client(device) == seat->primary.focus)
      zwp_primary_selection_device_v1_send_selection(device, NULL);
  seat->clipboard.focus = seat->primary.focus = client;
  seat->primary.owner_serial = 0;
  if (seat->clipboard.focus_changed) seat->clipboard.focus_changed(&seat->clipboard);
  if (seat->primary.focus_changed) seat->primary.focus_changed(&seat->primary);
  publish(&seat->clipboard);
  publish(&seat->primary);
}

static void source_gone(struct wl_resource *resource) {
  struct data_source *source = wl_resource_get_user_data(resource);
  if (!source->clipboard->primary) drag_source_gone(source);
  if (source->clipboard->source == source) {
    source->clipboard->source = NULL;
    if (source->clipboard->changed) source->clipboard->changed(source->clipboard);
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
  static const struct zwp_primary_selection_source_v1_interface primary = {
    .offer = add_type, .destroy = destroy_request};
  source->clipboard = wl_resource_get_user_data(manager);
  const bool selection = source->clipboard->primary;
  const struct wl_interface *interface = selection ? &zwp_primary_selection_source_v1_interface : &wl_data_source_interface;
  source->resource = wl_resource_create(client, interface, wl_resource_get_version(manager), id);
  if (!source->resource) {
    free(source);
    return wl_client_post_no_memory(client);
  }
  source->actions = WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY;
  wl_array_init(&source->types);
  const void *handler = selection ? (const void *)&primary : (const void *)&requests;
  wl_resource_set_implementation(source->resource, handler, source, source_gone);
}

static void cancel(struct data_source *source) {
  if (source->clipboard->primary) zwp_primary_selection_source_v1_send_cancelled(source->resource);
  else wl_data_source_send_cancelled(source->resource);
}

void clipboard_replace(struct clipboard *clipboard, struct data_source *source) {
  if (clipboard->source && clipboard->source->resource) cancel(clipboard->source);
  clipboard->source = source;
  if (clipboard->changed) clipboard->changed(clipboard);
  publish(clipboard);
}

static void set_selection(struct wl_client *client, struct wl_resource *device,
                          struct wl_resource *resource, uint32_t serial) {
  struct clipboard *clipboard = wl_resource_get_user_data(device);
  struct data_source *source = resource ? wl_resource_get_user_data(resource) : NULL;
  // GTK 3 repeats set_selection after announcing SAVE_TARGETS. The
  // current source already owns the selection. Do not cancel or regrant it.
  if (source && source == clipboard->source) return;
  if (source && clipboard->primary && source->used) return cancel(source);
  if (source && (source->used || source->actions_set))
    return wl_resource_post_error(resource, WL_DATA_SOURCE_ERROR_INVALID_SOURCE, "selection source already used");
  if (source) source->used = true;
  enum serial_use use = clipboard->primary ? PRIMARY_SELECTION : INPUT_ACTION;
  // A toolkit may replace its own primary source twice during one
  // selection edit. Reuse never survives the source or keyboard focus.
  bool replace = clipboard->primary && clipboard->source && clipboard->source->resource &&
                 serial && serial == clipboard->owner_serial &&
                 wl_resource_get_client(clipboard->source->resource) == client;
  if (client != clipboard->focus || (!replace && !seat_take_serial(clipboard->seat, client, serial, use))) {
    if (source) cancel(source);
    return;
  }
  clipboard->owner_serial = serial;
  clipboard_replace(clipboard, source);
}

static void device_gone(struct wl_resource *device) {
  struct clipboard *clipboard = wl_resource_get_user_data(device);
  if (!clipboard->primary) drag_device_gone(clipboard, device);
  unlink_resource(device);
}

static void get_device(struct wl_client *client, struct wl_resource *manager, uint32_t id, struct wl_resource *seat) {
  static const struct wl_data_device_interface requests = {
    .start_drag = start_drag, .set_selection = set_selection, .release = destroy_request};
  struct clipboard *clipboard = wl_resource_get_user_data(manager);
  static const struct zwp_primary_selection_device_v1_interface primary = {
    .set_selection = set_selection, .destroy = destroy_request};
  const struct wl_interface *interface = clipboard->primary ? &zwp_primary_selection_device_v1_interface : &wl_data_device_interface;
  const void *handler = clipboard->primary ? (const void *)&primary : (const void *)&requests;
  struct wl_resource *device = create_version(client, id, wl_resource_get_version(manager), interface,
                                               handler, clipboard, device_gone);
  if (!device) return;
  wl_list_insert(&clipboard->devices, wl_resource_get_link(device));
  send_selection(clipboard, device);
}

static void bind_manager(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wl_data_device_manager_interface requests = {
    .create_data_source = create_source, .get_data_device = get_device};
  static const struct zwp_primary_selection_device_manager_v1_interface primary = {
    .create_source = create_source, .get_device = get_device, .destroy = destroy_request};
  struct clipboard *clipboard = data;
  if (clipboard->primary)
    create_version(client, id, version, &zwp_primary_selection_device_manager_v1_interface, &primary, data, NULL);
  else
    create_version(client, id, version, &wl_data_device_manager_interface, &requests, data, NULL);
}

bool clipboard_init(struct seat *seat, struct wl_display *display) {
  struct clipboard *channels[] = {&seat->clipboard, &seat->primary};
  for (unsigned i = 0; i < sizeof channels / sizeof channels[0]; i++) {
    struct clipboard *clipboard = channels[i];
    clipboard->seat = seat;
    clipboard->primary = clipboard == &seat->primary;
    wl_list_init(&clipboard->devices);
    wl_list_init(&clipboard->offers);
  }
  return wl_global_create(display, &wl_data_device_manager_interface, 3, &seat->clipboard, bind_manager) &&
         wl_global_create(display, &zwp_primary_selection_device_manager_v1_interface, 1, &seat->primary, bind_manager);
}
