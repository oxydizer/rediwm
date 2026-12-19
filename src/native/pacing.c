// Presentation-clock constraints live on the commit, not the protocol proxy.
#define _POSIX_C_SOURCE 200809L
#include <limits.h>
#include <time.h>
#include "server.h"
#include "fifo-server.h"
#include "commit-timing-server.h"

enum { NS_PER_MS = 1000000, NS_PER_SECOND = 1000000000, HIDDEN_MS = 50, LATE_REFRESHES = 2 };

static struct surface *fifo_owner(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) wl_resource_post_error(resource, WP_FIFO_V1_ERROR_SURFACE_DESTROYED, "surface destroyed");
  return surface;
}

static void set_barrier(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = fifo_owner(resource);
  if (surface) surface->pending_pacing.set = true;
}

static void wait_barrier(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = fifo_owner(resource);
  if (surface) surface->pending_pacing.wait = true;
}

static void fifo_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface) surface->fifo = NULL;
}

static void get_fifo(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                     struct wl_resource *base) {
  static const struct wp_fifo_v1_interface requests = {
    .destroy = destroy_request, .set_barrier = set_barrier, .wait_barrier = wait_barrier};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->fifo)
    return wl_resource_post_error(manager, WP_FIFO_MANAGER_V1_ERROR_ALREADY_EXISTS, "duplicate FIFO");
  surface->fifo = create_resource(client, id, &wp_fifo_v1_interface, &requests, surface, fifo_gone);
}

static void bind_fifo(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_fifo_manager_v1_interface requests = {.destroy = destroy_request, .get_fifo = get_fifo};
  create_resource(client, id, &wp_fifo_manager_v1_interface, &requests, data, NULL);
}

static void timestamp(struct wl_client *client, struct wl_resource *resource,
                      uint32_t high, uint32_t low, uint32_t ns) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface)
    return wl_resource_post_error(resource, WP_COMMIT_TIMER_V1_ERROR_SURFACE_DESTROYED, "surface destroyed");
  if (ns >= NS_PER_SECOND)
    return wl_resource_post_error(resource, WP_COMMIT_TIMER_V1_ERROR_INVALID_TIMESTAMP, "nanoseconds out of range");
  if (surface->pending_pacing.timed)
    return wl_resource_post_error(resource, WP_COMMIT_TIMER_V1_ERROR_TIMESTAMP_EXISTS, "timestamp already set");
  uint64_t seconds = ((uint64_t)high << 32) | low;
  surface->pending_pacing.timed = true;
  surface->pending_pacing.target = seconds > (UINT64_MAX - ns) / NS_PER_SECOND ?
      UINT64_MAX : seconds * NS_PER_SECOND + ns;
}

static void timer_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (surface) surface->commit_timer = NULL;
}

static void get_timer(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                      struct wl_resource *base) {
  static const struct wp_commit_timer_v1_interface requests = {.destroy = destroy_request, .set_timestamp = timestamp};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->commit_timer)
    return wl_resource_post_error(manager, WP_COMMIT_TIMING_MANAGER_V1_ERROR_COMMIT_TIMER_EXISTS, "duplicate timer");
  surface->commit_timer = create_resource(client, id, &wp_commit_timer_v1_interface, &requests, surface, timer_gone);
}

static void bind_timing(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_commit_timing_manager_v1_interface requests = {.destroy = destroy_request, .get_timer = get_timer};
  create_resource(client, id, &wp_commit_timing_manager_v1_interface, &requests, data, NULL);
}

static int wake(void *data) {
  struct server *server = data;
  server->pacing_deadline = 0;
  tree_resume(server);
  return 0;
}

bool pacing_init(struct server *server) {
  server->pacing_timer = wl_event_loop_add_timer(wl_display_get_event_loop(server->display), wake, server);
  return server->pacing_timer &&
      wl_global_create(server->display, &wp_fifo_manager_v1_interface, 1, server, bind_fifo) &&
      (server->presentation_clock != CLOCK_MONOTONIC ||
       wl_global_create(server->display, &wp_commit_timing_manager_v1_interface, 1, server, bind_timing));
}

void pacing_schedule(struct server *server, uint64_t deadline) {
  if (!server->pacing_timer || deadline == server->pacing_deadline) return;
  uint64_t now = frame_time_ns();
  uint64_t ms = deadline > now ? (deadline - now - 1) / NS_PER_MS + 1 : 1;
  if (wl_event_source_timer_update(server->pacing_timer, !deadline ? 0 : ms > INT_MAX ? INT_MAX : (int)ms)) {
    server->failed = 1;
    wl_display_terminate(server->display);
  }
  server->pacing_deadline = deadline;
}

void pacing_arm(struct surface *surface) {
  surface->barrier = ++surface->server->barrier_serial;
  surface->armed_ns = frame_time_ns();
}

// Use the production hidden and late-output policy. Snapshots have no
// hardware latch, so pace those at the headless callback frequency.
uint64_t pacing_target(struct update *update, uint64_t now) {
  uint64_t target = update->pacing.target;
  struct surface *surface = update->owner;
  if (!update->pacing.wait || !surface->barrier) return target;
  struct server *server = surface->server;
  uint64_t delay = HIDDEN_MS * NS_PER_MS;
  if (surface->visual.visible_outputs && server->head_count) {
    int rate = server->heads[pacing_head(&surface->visual)].mode.refresh_mhz;
    uint64_t period = rate > 0 ? (uint64_t)NS_PER_SECOND * 1000 / rate : NS_PER_SECOND / 60;
    delay = server->backend ? LATE_REFRESHES * period : period;
  }
  uint64_t late = surface->armed_ns + delay;
  if (late <= now) surface->barrier = 0;
  else if (late > target) target = late;
  return target;
}

uint64_t pacing_ticket(struct server *server, unsigned head) {
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link)
    if (surface->barrier && surface->visual.visible_outputs && pacing_head(&surface->visual) == head)
      return server->barrier_serial;
  return 0;
}

void pacing_latched(struct server *server, unsigned head, uint64_t serial) {
  if (!serial) return;
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (!surface->barrier || surface->barrier > serial || !surface->visual.visible_outputs ||
        pacing_head(&surface->visual) != head) continue;
    surface->barrier = 0;
    // Do not apply commits inside a DRM or parent feedback callback.
    if (server->pacing_deadline) pacing_schedule(server, 1);
  }
}
