// Translate pointer requests at the child-seat boundary. Only the focused
// surface can acquire a constraint. A parent proxy lives for one activation.
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include "seat_internal.h"
#include "pointer-constraints-server.h"
#include "pointer-constraints-client.h"
#include "relative-pointer-server.h"
#include "relative-pointer-client.h"
#include "pointer-warp-server.h"
#include "pointer-warp-client.h"

struct constraint {
  struct seat *seat;
  struct surface *surface;
  struct wl_resource *resource;
  struct wl_listener destroyed;
  struct zwp_locked_pointer_v1 *lock;
  struct zwp_confined_pointer_v1 *confine;
  pixman_region32_t allowed;
  bool locked, oneshot, active;
};

static void relative_motion(void *data, struct zwp_relative_pointer_v1 *parent, uint32_t hi, uint32_t lo,
                            wl_fixed_t dx, wl_fixed_t dy, wl_fixed_t raw_x, wl_fixed_t raw_y) {
  struct seat *seat = data;
  if (!seat->inside || !seat->hover || seat->transfer || seat->grab.target) return;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &seat->protocols.receivers)
    if (owns(resource, seat->hover))
      zwp_relative_pointer_v1_send_relative_motion(resource, hi, lo, dx, dy, raw_x, raw_y);
}

void pointer_relative(struct seat *seat, uint64_t time, double dx, double dy, double raw_x, double raw_y) {
  relative_motion(seat, NULL, time >> 32, time, wl_fixed_from_double(dx), wl_fixed_from_double(dy),
                  wl_fixed_from_double(raw_x), wl_fixed_from_double(raw_y));
}

static void relative_sync(struct seat *seat) {
  static const struct zwp_relative_pointer_v1_listener listener = {.relative_motion = relative_motion};
  struct pointer_protocols *protocols = &seat->protocols;
  bool needed = protocols->relative_manager && seat->pointer && !wl_list_empty(&protocols->receivers);
  if (needed && !protocols->relative) {
    protocols->relative = zwp_relative_pointer_manager_v1_get_relative_pointer(protocols->relative_manager, seat->pointer);
    if (protocols->relative) zwp_relative_pointer_v1_add_listener(protocols->relative, &listener, seat);
  } else if (!needed && protocols->relative) {
    zwp_relative_pointer_v1_destroy(protocols->relative);
    protocols->relative = NULL;
  } else return;
  if (seat->server->publish) nested_flush(seat->server);
}

static void relative_gone(struct wl_resource *resource) {
  wl_list_remove(wl_resource_get_link(resource));
  relative_sync(wl_resource_get_user_data(resource));
}

static void get_relative(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                         struct wl_resource *pointer) {
  static const struct zwp_relative_pointer_v1_interface requests = {.destroy = destroy_request};
  struct seat *seat = wl_resource_get_user_data(pointer);
  struct wl_resource *resource = create_resource(client, id, &zwp_relative_pointer_v1_interface,
                                                  &requests, seat, relative_gone);
  if (!resource) return;
  wl_list_insert(&seat->protocols.receivers, wl_resource_get_link(resource));
  relative_sync(seat);
}

static void bind_relative(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct zwp_relative_pointer_manager_v1_interface requests = {
    .destroy = destroy_request, .get_relative_pointer = get_relative};
  create_resource(client, id, &zwp_relative_pointer_manager_v1_interface, &requests, data, NULL);
}

static bool contains(const pixman_region32_t *region, wl_fixed_t x, wl_fixed_t y) {
  return pixman_region32_contains_point(region, (int)floor(wl_fixed_to_double(x)),
                                        (int)floor(wl_fixed_to_double(y)), NULL);
}

static bool coordinates(struct surface *surface, wl_fixed_t sx, wl_fixed_t sy, wl_fixed_t *x, wl_fixed_t *y) {
  struct rediwm_snap box = surface->visual.box;
  const int64_t unit = wl_fixed_from_int(1);
  int64_t gx = box.x * unit + sx, gy = box.y * unit + sy;
  if (gx < 0 || gy < 0 || gx >= pixman_image_get_width(surface->server->output) * unit ||
      gy >= pixman_image_get_height(surface->server->output) * unit) return false;
  *x = gx;
  *y = gy;
  return surface_local(surface, *x, *y, false, &sx, &sy);
}

static void warp(struct wl_client *client, struct wl_resource *manager, struct wl_resource *base,
                 struct wl_resource *pointer, wl_fixed_t sx, wl_fixed_t sy, uint32_t serial) {
  struct seat *seat = wl_resource_get_user_data(pointer);
  struct surface *surface = wl_resource_get_user_data(base);
  if (seat->server->locker || !seat->inside || !seat->hover || !surface->root || seat->hover->root != surface->root ||
      seat->transfer || seat->grab.target || serial != seat->cursor.child_serial) return;
  wl_fixed_t x, y;
  if (!coordinates(surface, sx, sy, &x, &y)) return;
  struct pointer_protocols *protocols = &seat->protocols;
  struct constraint *active = protocols->active;
  if (active && (active->locked || !contains(&active->allowed, x, y))) return;
  if (protocols->warp && seat->pointer) {
    wp_pointer_warp_v1_warp_pointer(protocols->warp, protocols->window, seat->pointer, x, y,
                                   seat->cursor.parent_serial);
    nested_flush(seat->server);
  } else if (protocols->local) {
    seat_motion(seat, NULL, 0, x, y);
    repaint(seat->server);
  }
}

static void bind_warp(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_pointer_warp_v1_interface requests = {.destroy = destroy_request, .warp_pointer = warp};
  create_resource(client, id, &wp_pointer_warp_v1_interface, &requests, data, NULL);
}

static void detach(struct constraint *constraint) {
  struct surface *surface = constraint->surface;
  if (!surface) return;
  wl_list_remove(&constraint->destroyed.link);
  surface->constraint = NULL;
  rules_drop(surface->pointer_rules);
  rules_drop(surface->pending_rules);
  surface->pointer_rules = surface->pending_rules = NULL;
  constraint->surface = NULL;
}

static void deactivate(struct constraint *constraint, bool notify) {
  struct seat *seat = constraint->seat;
  if (seat->protocols.active != constraint) return;
  seat->protocols.active = NULL;
  if (constraint->lock) zwp_locked_pointer_v1_destroy(constraint->lock);
  if (constraint->confine) zwp_confined_pointer_v1_destroy(constraint->confine);
  constraint->lock = NULL;
  constraint->confine = NULL;
  if (!seat->protocols.local && seat->server->publish) nested_flush(seat->server);
  if (!constraint->active) return;
  constraint->active = false;
  if (notify) {
    if (constraint->locked) zwp_locked_pointer_v1_send_unlocked(constraint->resource);
    else zwp_confined_pointer_v1_send_unconfined(constraint->resource);
  }
  if (constraint->oneshot) detach(constraint);
}

static void activated(struct constraint *constraint) {
  constraint->active = true;
  if (constraint->locked) zwp_locked_pointer_v1_send_locked(constraint->resource);
  else zwp_confined_pointer_v1_send_confined(constraint->resource);
}

static void locked(void *data, struct zwp_locked_pointer_v1 *lock) { activated(data); }
static void unlocked(void *data, struct zwp_locked_pointer_v1 *lock) { deactivate(data, true); }
static void confined(void *data, struct zwp_confined_pointer_v1 *confine) { activated(data); }
static void unconfined(void *data, struct zwp_confined_pointer_v1 *confine) { deactivate(data, true); }

static struct wl_region *parent_region(struct constraint *constraint) {
  struct pointer_protocols *protocols = &constraint->seat->protocols;
  struct wl_region *region = wl_compositor_create_region(protocols->compositor);
  if (!region) return NULL;
  int count;
  pixman_box32_t *boxes = pixman_region32_rectangles(&constraint->allowed, &count);
  for (int i = 0; i < count; i++) {
    pixman_box32_t box = boxes[i];
    wl_region_add(region, box.x1, box.y1, box.x2 - box.x1, box.y2 - box.y1);
  }
  return region;
}

static void activate(struct constraint *constraint) {
  static const struct zwp_locked_pointer_v1_listener lock_events = {.locked = locked, .unlocked = unlocked};
  static const struct zwp_confined_pointer_v1_listener confine_events = {.confined = confined, .unconfined = unconfined};
  struct seat *seat = constraint->seat;
  struct pointer_protocols *protocols = &seat->protocols;
  protocols->active = constraint;
  if (protocols->local) return activated(constraint);
  struct wl_region *region = parent_region(constraint);
  if (!region) return wl_resource_post_no_memory(constraint->resource);
  uint32_t lifetime = ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_ONESHOT;
  if (constraint->locked) {
    constraint->lock = zwp_pointer_constraints_v1_lock_pointer(protocols->constraints, protocols->window,
                                                                seat->pointer, region, lifetime);
    if (constraint->lock) zwp_locked_pointer_v1_add_listener(constraint->lock, &lock_events, constraint);
  } else {
    constraint->confine = zwp_pointer_constraints_v1_confine_pointer(protocols->constraints, protocols->window,
                                                                     seat->pointer, region, lifetime);
    if (constraint->confine) zwp_confined_pointer_v1_add_listener(constraint->confine, &confine_events, constraint);
  }
  wl_region_destroy(region);
  nested_flush(seat->server);
}

static bool allowed(struct constraint *constraint) {
  struct surface *surface = constraint->surface;
  struct rediwm_snap box = surface->visual.box;
  pixman_region32_t region;
  pixman_region32_init_rect(&region, 0, 0, box.width, box.height);
  if (surface->limited) pixman_region32_intersect(&region, &region, &surface->input);
  struct pointer_rules *rules = surface->pointer_rules;
  if (rules->limited) pixman_region32_intersect(&region, &region, &rules->region);
  pixman_region32_translate(&region, box.x, box.y);
  bool changed = !pixman_region32_equal(&region, &constraint->allowed);
  pixman_region32_fini(&constraint->allowed);
  constraint->allowed = region;
  return changed;
}

void pointer_sync(struct seat *seat) {
  relative_sync(seat);
  struct constraint *current = seat->protocols.active;
  struct constraint *wanted = NULL;
  if (!seat->server->locker && seat->inside && seat->active && seat->hover && seat->focus && seat->hover->root == seat->focus->root &&
      !seat->grab.target && !seat->transfer && !seat->touch.emulating)
    wanted = seat->hover->constraint;
  bool changed = wanted && allowed(wanted);
  if (wanted && !contains(&wanted->allowed, seat->x, seat->y)) wanted = NULL;
  if (current != wanted) {
    if (current) deactivate(current, true);
    if (wanted) activate(wanted);
  } else if (current && changed && !seat->protocols.local) {
    struct wl_region *region = parent_region(current);
    if (!region) return wl_resource_post_no_memory(current->resource);
    if (current->lock) zwp_locked_pointer_v1_set_region(current->lock, region);
    if (current->confine) zwp_confined_pointer_v1_set_region(current->confine, region);
    wl_region_destroy(region);
    wl_surface_commit(seat->protocols.window);
    nested_flush(seat->server);
  }
}

bool pointer_constrain(struct seat *seat, wl_fixed_t *x, wl_fixed_t *y) {
  struct constraint *current = seat->protocols.active;
  if (!current || !current->active) return true;
  if (current->locked) return false;
  if (contains(&current->allowed, *x, *y)) return true;
  pixman_box32_t box;
  if (!pixman_region32_contains_point(&current->allowed, wl_fixed_to_int(seat->x),
                                      wl_fixed_to_int(seat->y), &box)) return false;
  *x = fmax(wl_fixed_from_int(box.x1), fmin(*x, wl_fixed_from_int(box.x2) - 1));
  *y = fmax(wl_fixed_from_int(box.y1), fmin(*y, wl_fixed_from_int(box.y2) - 1));
  return true;
}

static void gone(struct wl_resource *resource) {
  struct constraint *constraint = wl_resource_get_user_data(resource);
  struct seat *seat = constraint->seat;
  struct surface *surface = constraint->surface;
  wl_fixed_t x = 0, y = 0;
  bool hint = false;
  if (constraint->active && constraint->locked && surface && seat->server->publish) {
    struct pointer_rules *rules = surface->pointer_rules;
    hint = rules->hint && coordinates(surface, rules->x, rules->y, &x, &y);
    if (hint && constraint->lock) {
      zwp_locked_pointer_v1_set_cursor_position_hint(constraint->lock, x, y);
      wl_surface_commit(seat->protocols.window);
    }
  }
  deactivate(constraint, false);
  detach(constraint);
  pixman_region32_fini(&constraint->allowed);
  free(constraint);
  if (hint && seat->protocols.local) {
    seat_motion(seat, NULL, 0, x, y);
    repaint(seat->server);
  }
}

static void surface_gone(struct wl_listener *listener, void *data) {
  struct constraint *constraint = wl_container_of(listener, constraint, destroyed);
  deactivate(constraint, true);
  detach(constraint);
}

// A queued surface update can retain an older rules object until an
// acquire fence or parent commit is ready. Never edit a shared snapshot.
static struct pointer_rules *edit(struct constraint *constraint) {
  struct surface *surface = constraint->surface;
  if (!surface) return NULL;
  struct pointer_rules *old = surface->pending_rules;
  if (old && old->refs == 1) return old;
  struct pointer_rules *rules = calloc(1, sizeof *rules);
  if (!rules) {
    wl_resource_post_no_memory(constraint->resource);
    return NULL;
  }
  pixman_region32_init(&rules->region);
  rules->refs = 1;
  rules->generation = surface->constraint_generation;
  if (old) {
    rules->hint = old->hint;
    rules->x = old->x;
    rules->y = old->y;
    rules->limited = old->limited;
    if (old->limited && !pixman_region32_copy(&rules->region, &old->region))
      wl_resource_post_no_memory(constraint->resource);
    rules_drop(old);
  }
  surface->pending_rules = rules;
  return rules;
}

static void hint(struct wl_client *client, struct wl_resource *resource, wl_fixed_t x, wl_fixed_t y) {
  struct pointer_rules *rules = edit(wl_resource_get_user_data(resource));
  if (!rules) return;
  rules->hint = true;
  rules->x = x;
  rules->y = y;
}

static void region(struct wl_client *client, struct wl_resource *resource, struct wl_resource *value) {
  struct pointer_rules *rules = edit(wl_resource_get_user_data(resource));
  if (!rules) return;
  rules->limited = value != NULL;
  if (value && !pixman_region32_copy(&rules->region, wl_resource_get_user_data(value)))
    wl_client_post_no_memory(client);
}

static void constrain(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                      struct wl_resource *base, struct wl_resource *pointer, struct wl_resource *value,
                      uint32_t lifetime, bool lock) {
  static const struct zwp_locked_pointer_v1_interface lock_requests = {
    .destroy = destroy_request, .set_region = region, .set_cursor_position_hint = hint};
  static const struct zwp_confined_pointer_v1_interface confine_requests = {
    .destroy = destroy_request, .set_region = region};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->constraint)
    return wl_resource_post_error(manager, ZWP_POINTER_CONSTRAINTS_V1_ERROR_ALREADY_CONSTRAINED,
                                  "pointer already constrained");
  struct constraint *constraint = calloc(1, sizeof *constraint);
  if (!constraint) return wl_client_post_no_memory(client);
  constraint->seat = wl_resource_get_user_data(pointer);
  constraint->surface = surface;
  constraint->locked = lock;
  constraint->oneshot = lifetime == ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_ONESHOT;
  constraint->resource = lock ?
      create_resource(client, id, &zwp_locked_pointer_v1_interface, &lock_requests, constraint, gone) :
      create_resource(client, id, &zwp_confined_pointer_v1_interface, &confine_requests, constraint, gone);
  if (!constraint->resource) return free(constraint);
  pixman_region32_init(&constraint->allowed);
  constraint->destroyed.notify = surface_gone;
  wl_resource_add_destroy_listener(base, &constraint->destroyed);
  surface->constraint_generation++;
  surface->constraint = constraint;
  region(client, constraint->resource, value);
  if (!surface->pending_rules) return detach(constraint);
  surface->pointer_rules = rules_ref(surface->pending_rules);
  pointer_sync(constraint->seat);
}

static void lock_pointer(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                         struct wl_resource *base, struct wl_resource *pointer, struct wl_resource *value,
                         uint32_t lifetime) {
  constrain(client, manager, id, base, pointer, value, lifetime, true);
}

static void confine_pointer(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                            struct wl_resource *base, struct wl_resource *pointer, struct wl_resource *value,
                            uint32_t lifetime) {
  constrain(client, manager, id, base, pointer, value, lifetime, false);
}

static void bind_constraints(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct zwp_pointer_constraints_v1_interface requests = {
    .destroy = destroy_request, .lock_pointer = lock_pointer, .confine_pointer = confine_pointer};
  create_resource(client, id, &zwp_pointer_constraints_v1_interface, &requests, data, NULL);
}

static bool expose(struct seat *seat, const struct wl_interface *interface, wl_global_bind_func_t bind) {
  return wl_global_create(seat->server->display, interface, 1, seat, bind) != NULL;
}

bool pointer_local_init(struct seat *seat) {
  if (seat->protocols.local) return true;
  seat->protocols.local = true;
  return expose(seat, &zwp_relative_pointer_manager_v1_interface, bind_relative) &&
         expose(seat, &wp_pointer_warp_v1_interface, bind_warp) &&
         expose(seat, &zwp_pointer_constraints_v1_interface, bind_constraints);
}

void pointer_bind(struct seat *seat, struct wl_registry *registry, uint32_t name, const char *interface) {
  struct pointer_protocols *protocols = &seat->protocols;
  const struct wl_interface *relative = &zwp_relative_pointer_manager_v1_interface;
  const struct wl_interface *constraints = &zwp_pointer_constraints_v1_interface;
  const struct wl_interface *warper = &wp_pointer_warp_v1_interface;
  bool ok = true;
  if (!protocols->relative_manager && !strcmp(interface, relative->name)) {
    protocols->relative_manager = wl_registry_bind(registry, name, relative, 1);
    ok = protocols->relative_manager && expose(seat, relative, bind_relative);
  } else if (!protocols->constraints && !strcmp(interface, constraints->name)) {
    protocols->constraints = wl_registry_bind(registry, name, constraints, 1);
    ok = protocols->constraints && expose(seat, constraints, bind_constraints);
  } else if (!protocols->warp && !strcmp(interface, warper->name)) {
    protocols->warp = wl_registry_bind(registry, name, warper, 1);
    ok = protocols->warp && expose(seat, warper, bind_warp);
  }
  if (!ok) {
    seat->server->failed = 1;
    wl_display_terminate(seat->server->display);
  }
}

void pointer_finish(struct seat *seat) {
  struct pointer_protocols *protocols = &seat->protocols;
  if (protocols->relative) zwp_relative_pointer_v1_destroy(protocols->relative);
  if (protocols->relative_manager) zwp_relative_pointer_manager_v1_destroy(protocols->relative_manager);
  if (protocols->constraints) zwp_pointer_constraints_v1_destroy(protocols->constraints);
  if (protocols->warp) wp_pointer_warp_v1_destroy(protocols->warp);
}
