// Seat-local notification deadlines. No input subscription means no timer.
// An inhibitor follows the effective scene, including unmap and minimization.
#include <limits.h>
#include <stdlib.h>
#include "seat.h"
#include "ext-idle-notify-server.h"
#include "idle-inhibit-server.h"

extern uint64_t frame_time_ns(void);

struct watch {
  struct wl_list link;
  struct wl_resource *resource;
  struct wl_event_source *timer;
  uint64_t deadline;
  uint32_t duration;
  bool idle, input_only;
};

struct inhibitor {
  struct wl_list link;
  struct seat *seat;
  struct surface *surface;
  struct wl_listener gone;
};

enum { NS_PER_MS = 1000000 };

static void arm(struct watch *watch, uint64_t now) {
  uint64_t remaining = (watch->deadline - now + NS_PER_MS - 1) / NS_PER_MS;
  // Zero disarms a Wayland timer, including for zero-timeout subscriptions.
  int delay = remaining > INT_MAX ? INT_MAX : (int)remaining;
  if (wl_event_source_timer_update(watch->timer, delay ? delay : 1) < 0)
    wl_resource_post_no_memory(watch->resource);
}

static int expired(void *data) {
  struct watch *watch = data;
  uint64_t now = frame_time_ns();
  if (watch->deadline > now) arm(watch, now);
  else if (watch->deadline && !watch->idle) {
    watch->idle = true;
    ext_idle_notification_v1_send_idled(watch->resource);
  }
  return 0;
}

static void reset(struct watch *watch, uint64_t now, bool inhibited) {
  if (watch->idle) {
    ext_idle_notification_v1_send_resumed(watch->resource);
    watch->idle = false;
  }
  if (inhibited) {
    if (watch->deadline) wl_event_source_timer_update(watch->timer, 0);
    watch->deadline = 0;
    return;
  }
  watch->deadline = now + (uint64_t)watch->duration * NS_PER_MS;
  arm(watch, now);
}

void idle_activity(struct seat *seat) {
  if (seat->server->locker || wl_list_empty(&seat->watches)) return;
  uint64_t now = frame_time_ns();
  struct watch *watch;
  wl_list_for_each(watch, &seat->watches, link)
    if (watch->input_only || !seat->inhibited) reset(watch, now, false);
}

void idle_sync(struct seat *seat) {
  if (!seat->server->publish) return;
  bool inhibited = false;
  struct inhibitor *inhibitor;
  wl_list_for_each(inhibitor, &seat->inhibitors, link) {
    struct surface *surface = inhibitor->surface;
    if (surface && surface->base && surface->root && surface->visual.outputs &&
        (is_window(surface->root) || surface->root->layer)) {
      inhibited = true;
      break;
    }
  }
  if (seat->inhibited == inhibited) return;
  seat->inhibited = inhibited;
  uint64_t now = frame_time_ns();
  struct watch *watch;
  wl_list_for_each(watch, &seat->watches, link)
    if (!watch->input_only) reset(watch, now, inhibited);
}

static void watch_gone(struct wl_resource *resource) {
  struct watch *watch = wl_resource_get_user_data(resource);
  if (watch->timer) wl_event_source_remove(watch->timer);
  wl_list_remove(&watch->link);
  free(watch);
}

static void subscribe(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                      uint32_t duration, struct wl_resource *binding, bool input_only) {
  static const struct ext_idle_notification_v1_interface requests = {.destroy = destroy_request};
  struct seat *seat = wl_resource_get_user_data(binding);
  struct watch *watch = calloc(1, sizeof *watch);
  if (!watch) return wl_client_post_no_memory(client);
  watch->duration = duration;
  watch->input_only = input_only;
  watch->resource = create_version(client, id, wl_resource_get_version(manager),
      &ext_idle_notification_v1_interface, &requests, watch, watch_gone);
  if (!watch->resource) return free(watch);
  wl_list_insert(&seat->watches, &watch->link);
  watch->timer = wl_event_loop_add_timer(wl_display_get_event_loop(seat->server->display), expired, watch);
  if (!watch->timer) return wl_client_post_no_memory(client);
  reset(watch, frame_time_ns(), !input_only && seat->inhibited);
}

static void observe(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                    uint32_t duration, struct wl_resource *binding) {
  subscribe(client, manager, id, duration, binding, false);
}

static void observe_input(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                          uint32_t duration, struct wl_resource *binding) {
  subscribe(client, manager, id, duration, binding, true);
}

static void bind_notifier(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct ext_idle_notifier_v1_interface requests = {
    .destroy = destroy_request, .get_idle_notification = observe, .get_input_idle_notification = observe_input};
  create_version(client, id, version, &ext_idle_notifier_v1_interface, &requests, data, NULL);
}

static void surface_gone(struct wl_listener *listener, void *data) {
  struct inhibitor *inhibitor = wl_container_of(listener, inhibitor, gone);
  wl_list_remove(&listener->link);
  inhibitor->surface = NULL;
  idle_sync(inhibitor->seat);
}

static void inhibitor_gone(struct wl_resource *resource) {
  struct inhibitor *inhibitor = wl_resource_get_user_data(resource);
  if (inhibitor->surface) wl_list_remove(&inhibitor->gone.link);
  wl_list_remove(&inhibitor->link);
  idle_sync(inhibitor->seat);
  free(inhibitor);
}

static void inhibit(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                    struct wl_resource *surface) {
  static const struct zwp_idle_inhibitor_v1_interface requests = {.destroy = destroy_request};
  struct inhibitor *inhibitor = calloc(1, sizeof *inhibitor);
  if (!inhibitor) return wl_client_post_no_memory(client);
  inhibitor->seat = wl_resource_get_user_data(manager);
  inhibitor->surface = wl_resource_get_user_data(surface);
  if (!create_resource(client, id, &zwp_idle_inhibitor_v1_interface, &requests, inhibitor, inhibitor_gone))
    return free(inhibitor);
  wl_list_insert(&inhibitor->seat->inhibitors, &inhibitor->link);
  inhibitor->gone.notify = surface_gone;
  wl_resource_add_destroy_listener(surface, &inhibitor->gone);
  idle_sync(inhibitor->seat);
}

static void bind_inhibit(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct zwp_idle_inhibit_manager_v1_interface requests = {
    .destroy = destroy_request, .create_inhibitor = inhibit};
  create_resource(client, id, &zwp_idle_inhibit_manager_v1_interface, &requests, data, NULL);
}

bool idle_init(struct seat *seat) {
  wl_list_init(&seat->watches);
  wl_list_init(&seat->inhibitors);
  return wl_global_create(seat->server->display, &ext_idle_notifier_v1_interface, 2, seat, bind_notifier) &&
         wl_global_create(seat->server->display, &zwp_idle_inhibit_manager_v1_interface, 1, seat, bind_inhibit);
}
