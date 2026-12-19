// Native pointer drag. The seat owns routing until button release. A
// successful drop keeps only the source and the final offer alive until
// the destination has finished reading, independently of the next grab.
#include <stdlib.h>
#include <wayland-server-protocol.h>
#include "seat.h"
#include "drag.h"

struct data_drag {
  struct seat *seat;
  struct surface *origin, *target;
  struct wl_listener origin_gone;
  struct data_source *source;
  struct wl_resource *device, *offer;
  uint32_t action, enter;
  bool accepted, dropped;
};

enum {
  COPY = WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY,
  MOVE = WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE,
  ASK = WL_DATA_DEVICE_MANAGER_DND_ACTION_ASK,
};

static void choose(struct data_drag *drag, uint32_t supported, uint32_t preferred) {
  uint32_t common = drag->source->actions & supported;
  uint32_t action = common & preferred ? preferred : common & COPY ? COPY : common & MOVE ? MOVE : 0;
  if (drag->action == action) return;
  drag->action = action;
  struct wl_resource *source = drag->source->resource;
  if (wl_resource_get_version(source) >= WL_DATA_SOURCE_ACTION_SINCE_VERSION)
    wl_data_source_send_action(source, action);
  if (drag->offer && wl_resource_get_version(drag->offer) >= WL_DATA_OFFER_ACTION_SINCE_VERSION)
    wl_data_offer_send_action(drag->offer, action);
}

static void invalidate(struct data_drag *drag) {
  if (drag->offer) wl_resource_set_user_data(drag->offer, NULL);
  drag->offer = NULL;
}

static void leave(struct data_drag *drag) {
  if (drag->device) wl_data_device_send_leave(drag->device);
  if (drag->source && drag->target) {
    wl_data_source_send_target(drag->source->resource, NULL);
    choose(drag, 0, 0);
  }
  invalidate(drag);
  drag->target = NULL;
  drag->device = NULL;
  drag->accepted = false;
}

static void end_grab(struct data_drag *drag) {
  struct seat *seat = drag->seat;
  seat->transfer = NULL;
  wl_list_remove(&drag->origin_gone.link);
  drag->origin = NULL;
  struct server *server = seat->server;
  if (server->drag_icon) {
    rediwm_node_set_enabled(&server->drag_icon->tree->node, false);
    server->drag_icon = NULL;
    repaint(server);
  }
}

static void complete(struct data_drag *drag, bool success) {
  invalidate(drag);
  if (drag->source) {
    struct wl_resource *source = drag->source->resource;
    drag->source->transfer = NULL;
    if (!success) wl_data_source_send_cancelled(source);
    else if (wl_resource_get_version(source) >= WL_DATA_SOURCE_DND_FINISHED_SINCE_VERSION)
      wl_data_source_send_dnd_finished(source);
  }
  free(drag);
}

void drag_cancel(struct seat *seat) {
  struct data_drag *drag = seat->transfer;
  if (!drag) return;
  leave(drag);
  end_grab(drag);
  complete(drag, false);
}

void drag_source_gone(struct data_source *source) {
  struct data_drag *drag = source->transfer;
  if (!drag) return;
  drag->source = NULL;
  if (drag->dropped) complete(drag, false);
  else drag_cancel(drag->seat);
}

void drag_device_gone(struct clipboard *clipboard, struct wl_resource *device) {
  struct data_drag *drag = clipboard->seat->transfer;
  if (!drag || drag->device != device) return;
  drag->device = NULL;
  leave(drag);
}

static void origin_gone(struct wl_listener *listener, void *data) {
  struct data_drag *drag = wl_container_of(listener, drag, origin_gone);
  drag_cancel(drag->seat);
}

static void offer_gone(struct wl_resource *offer) {
  struct data_drag *drag = wl_resource_get_user_data(offer);
  if (!drag) return;
  drag->offer = NULL;
  if (drag->dropped) complete(drag, wl_resource_get_version(offer) < WL_DATA_OFFER_FINISH_SINCE_VERSION);
  else drag->accepted = false;
}

static void accept(struct wl_client *client, struct wl_resource *offer, uint32_t serial, const char *mime) {
  struct data_drag *drag = wl_resource_get_user_data(offer);
  if (!drag || drag->dropped || drag->enter != serial) return;
  drag->accepted = mime && source_advertised(drag->source, mime);
  wl_data_source_send_target(drag->source->resource, drag->accepted ? mime : NULL);
}

static void receive(struct wl_client *client, struct wl_resource *offer, const char *mime, int32_t fd) {
  struct data_drag *drag = wl_resource_get_user_data(offer);
  source_send(drag ? drag->source : NULL, mime, fd);
}

static void finish(struct wl_client *client, struct wl_resource *offer) {
  struct data_drag *drag = wl_resource_get_user_data(offer);
  if (!drag) return;
  if (!drag->dropped || !drag->accepted || !drag->action || drag->action == ASK)
    return wl_resource_post_error(offer, WL_DATA_OFFER_ERROR_INVALID_FINISH, "no completed drop");
  complete(drag, true);
}

static void actions(struct wl_client *client, struct wl_resource *offer, uint32_t supported, uint32_t preferred) {
  struct data_drag *drag = wl_resource_get_user_data(offer);
  if (!drag) return;
  if (supported & ~(COPY | MOVE | ASK))
    return wl_resource_post_error(offer, WL_DATA_OFFER_ERROR_INVALID_ACTION_MASK, "invalid drag actions");
  if ((preferred & ~supported) || (preferred & (preferred - 1)))
    return wl_resource_post_error(offer, WL_DATA_OFFER_ERROR_INVALID_ACTION, "invalid preferred action");
  if (drag->dropped && drag->action != ASK) return;
  choose(drag, supported, preferred);
}

static void enter(struct data_drag *drag, struct surface *target, wl_fixed_t x, wl_fixed_t y) {
  static const struct wl_data_offer_interface requests = {
    .accept = accept, .receive = receive, .destroy = destroy_request, .finish = finish, .set_actions = actions};
  struct wl_client *client = wl_resource_get_client(target->base);
  if (!drag->source && client != wl_resource_get_client(drag->origin->base)) return;
  struct wl_resource *device;
  wl_resource_for_each(device, &drag->seat->clipboard.devices) {
    if (wl_resource_get_client(device) != client) continue;
    if (drag->source) {
      drag->offer = source_offer(drag->source, device, &requests, drag, offer_gone);
      if (!drag->offer) return;
      if (wl_resource_get_version(drag->offer) >= WL_DATA_OFFER_SOURCE_ACTIONS_SINCE_VERSION)
        wl_data_offer_send_source_actions(drag->offer, drag->source->actions);
      else choose(drag, COPY, COPY);
    }
    drag->target = target;
    drag->device = device;
    drag->enter = wl_display_next_serial(drag->seat->server->display);
    wl_data_device_send_enter(device, drag->enter, target->base, x, y, drag->offer);
    return;
  }
}

void drag_motion(struct seat *seat, uint32_t time) {
  struct data_drag *drag = seat->transfer;
  wl_fixed_t x, y;
  struct surface *target = surface_at(seat->server, seat->x, seat->y, &x, &y);
  if (drag->target != target) {
    leave(drag);
    if (target) enter(drag, target, x, y);
  }
  if (drag->device) wl_data_device_send_motion(drag->device, time, x, y);
}

void drag_sync(struct seat *seat) {
  struct data_drag *drag = seat->transfer;
  if (!drag) return;
  if (!drag->origin->root) return drag_cancel(seat);
  if (drag->target && !drag->target->root) leave(drag);
}

void drag_release(struct seat *seat) {
  struct data_drag *drag = seat->transfer;
  if (!drag->device || (drag->source && (!drag->offer || !drag->accepted || !drag->action)))
    return drag_cancel(seat);
  wl_data_device_send_drop(drag->device);
  if (drag->source && wl_resource_get_version(drag->source->resource) >= WL_DATA_SOURCE_DND_DROP_PERFORMED_SINCE_VERSION)
    wl_data_source_send_dnd_drop_performed(drag->source->resource);
  wl_data_device_send_leave(drag->device);
  drag->device = NULL;
  drag->target = NULL;
  drag->dropped = true;
  end_grab(drag);
  if (!drag->source) complete(drag, true);
}

void start_drag(struct wl_client *client, struct wl_resource *device, struct wl_resource *resource,
                struct wl_resource *origin, struct wl_resource *icon, uint32_t serial) {
  struct clipboard *clipboard = wl_resource_get_user_data(device);
  struct seat *seat = clipboard->seat;
  struct data_source *source = resource ? wl_resource_get_user_data(resource) : NULL;
  if (source && source->used)
    return wl_resource_post_error(resource, WL_DATA_SOURCE_ERROR_INVALID_SOURCE, "source already used");
  if (source) source->used = true;
  if (seat->server->locker || !seat->buttons || serial != seat->press_serial || !seat->hover || seat->hover->base != origin ||
      seat->transfer || seat->grab.target || !seat_take_serial(seat, client, serial, INPUT_ACTION)) {
    if (resource) wl_data_source_send_cancelled(resource);
    return;
  }
  struct surface *image = icon ? wl_resource_get_user_data(icon) : NULL;
  if (image && (image->role || image->lock_role || image->cursor_role || image->was_child || image->constructed))
    return wl_resource_post_error(device, WL_DATA_DEVICE_ERROR_ROLE, "drag icon already has a role");
  struct data_drag *drag = calloc(1, sizeof *drag);
  if (!drag) return wl_client_post_no_memory(client);
  drag->seat = seat;
  drag->origin = seat->hover;
  drag->origin_gone.notify = origin_gone;
  wl_resource_add_destroy_listener(origin, &drag->origin_gone);
  drag->source = source;
  if (source) source->transfer = drag;
  seat->transfer = drag;
  if (image) {
    image->drag_role = true;
    seat->server->drag_icon = image;
    rediwm_node_set_position(&image->tree->node, wl_fixed_to_int(seat->x), wl_fixed_to_int(seat->y));
    rediwm_node_set_enabled(&image->tree->node, image->visual.buffer->image != NULL);
  }
  seat_begin_drag(seat);
  drag_motion(seat, 0);
  if (image) repaint(seat->server);
}
