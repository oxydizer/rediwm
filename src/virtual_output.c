// Proxy outputs for virtual monitors: see virtual_output.h.
#define _POSIX_C_SOURCE 200809L
#define WLR_USE_UNSTABLE
#include "virtual_output.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wlr/backend/interface.h>
#include <wlr/interfaces/wlr_output.h>
#include <wlr/render/swapchain.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/types/wlr_output.h>
#include <wlr/util/addon.h>
#include <wlr/util/box.h>
#include <wlr/util/log.h>
#include <wlr/util/transform.h>

// Head commits whose present event has not arrived yet. Presents come in
// commit order, and a Head has at most a couple in flight.
#define PRESENT_MAP_LEN 8

struct virtual_group; // the proxies of one Head

struct virtual_output {
  struct wlr_output output;
  struct wlr_output_impl impl; // per proxy: cursor hooks follow the Head's
  struct virtual_group *group; // NULL once the Head is gone
  struct wl_list link;         // virtual_group.proxies
  int origin_x, origin_y;
  struct wlr_buffer *cursor_buffer; // the image wlroots last gave this proxy
  bool follows_cursor_lock;
  struct wlr_buffer *(*capture_buffer)(struct wlr_output *, struct wlr_buffer *);
  int hotspot_x, hotspot_y;
  struct {
    uint32_t head_seq, proxy_seq;
    bool used;
  } presents[PRESENT_MAP_LEN];
  size_t present_next;
  // Set only while virtual_output.c commits its own crop of the view.
  bool accept_buffer;
  struct wlr_renderer *configure_renderer;
  struct wl_listener needs_frame;
};

struct virtual_group {
  struct wlr_output *head;
  struct wlr_addon addon; // on head->addons, keyed by the proxies' backend
  struct wl_list proxies;
  struct virtual_output *cursor_owner;
  struct wl_listener head_commit, head_present, head_destroy;
};

// The owner backend: no outputs of its own to start, no DRM device, no timelines.

static bool backend_start(struct wlr_backend *backend) {
  (void)backend;
  return true;
}

static void backend_destroy(struct wlr_backend *backend) {
  wlr_backend_finish(backend);
  free(backend);
}

static int backend_get_drm_fd(struct wlr_backend *backend) {
  (void)backend;
  return -1;
}

static const struct wlr_backend_impl backend_impl = {
    .start = backend_start,
    .destroy = backend_destroy,
    .get_drm_fd = backend_get_drm_fd,
};

struct wlr_backend *rediwm_virtual_backend_create(struct wl_event_loop *loop) {
  (void)loop;
  struct wlr_backend *backend = calloc(1, sizeof(*backend));
  if (!backend) return NULL;
  wlr_backend_init(backend, &backend_impl);
  // Whatever allocator serves the Head's cursor must pass wlr_output_init_render.
  backend->buffer_caps = WLR_BUFFER_CAP_DATA_PTR | WLR_BUFFER_CAP_DMABUF | WLR_BUFFER_CAP_SHM;
  backend->features.timeline = false;
  return backend;
}

static void output_destroy(struct wlr_output *output);

bool rediwm_virtual_output_is(const struct wlr_output *output) {
  return output && output->impl && output->impl->destroy == output_destroy;
}

static struct virtual_output *proxy_from(struct wlr_output *output) {
  assert(rediwm_virtual_output_is(output));
  return wl_container_of(output, (struct virtual_output *)NULL, output);
}

struct wlr_output *rediwm_virtual_output_head(const struct wlr_output *proxy) {
  struct virtual_output *p = proxy_from((struct wlr_output *)proxy);
  return p->group ? p->group->head : NULL;
}

// Cursor: forwarded to the Head's plane by the proxy that holds the hotspot.

static bool forward_cursor_image(struct virtual_output *p) {
  struct wlr_output *head = p->group->head;
  bool ok = head->impl->set_cursor(head, p->cursor_buffer, p->hotspot_x, p->hotspot_y);
  wlr_output_update_needs_frame(head);
  return ok;
}

static bool output_set_cursor(struct wlr_output *output, struct wlr_buffer *buffer, int hotspot_x, int hotspot_y) {
  struct virtual_output *p = proxy_from(output);
  wlr_buffer_unlock(p->cursor_buffer);
  p->cursor_buffer = buffer ? wlr_buffer_lock(buffer) : NULL;
  p->hotspot_x = hotspot_x;
  p->hotspot_y = hotspot_y;
  if (!p->group) return false;
  if (p->group->cursor_owner == p) return forward_cursor_image(p);
  // Shown when a move brings the hotspot inside this proxy.
  return true;
}

static bool output_move_cursor(struct wlr_output *output, int x, int y) {
  struct virtual_output *p = proxy_from(output);
  if (!p->group) return false;
  struct virtual_group *group = p->group;
  int width, height;
  wlr_output_transformed_resolution(output, &width, &height);
  bool inside = x >= 0 && y >= 0 && x < width && y < height;
  if (inside && group->cursor_owner != p) {
    group->cursor_owner = p;
    if (!forward_cursor_image(p)) return false;
  }
  // An owner leaving through an inner edge keeps the plane until the next
  // proxy claims it; the position is continuous across the panel meanwhile.
  if (group->cursor_owner != p) return true;
  struct wlr_output *head = group->head;
  bool ok = head->impl->move_cursor(head, x + p->origin_x, y + p->origin_y);
  wlr_output_update_needs_frame(head);
  return ok;
}

static const struct wlr_drm_format_set *output_get_cursor_formats(struct wlr_output *output, uint32_t buffer_caps) {
  struct virtual_output *p = proxy_from(output);
  if (!p->group) return NULL;
  struct wlr_output *head = p->group->head;
  return head->impl->get_cursor_formats(head, buffer_caps);
}

static const struct wlr_output_cursor_size *output_get_cursor_sizes(struct wlr_output *output, size_t *len) {
  struct virtual_output *p = proxy_from(output);
  if (!p->group) {
    *len = 0;
    return NULL;
  }
  struct wlr_output *head = p->group->head;
  return head->impl->get_cursor_sizes(head, len);
}

// State: logical changes only. The Head owns everything physical.

static bool output_test(struct wlr_output *output, const struct wlr_output_state *state) {
  (void)output;
  // A buffer may be tested (wlroots tests a swapchain before a capture source
  // offers its formats), but only committed by the crop below.
  const uint32_t refused = WLR_OUTPUT_STATE_RENDER_FORMAT | WLR_OUTPUT_STATE_WAIT_TIMELINE |
                           WLR_OUTPUT_STATE_SIGNAL_TIMELINE | WLR_OUTPUT_STATE_COLOR_TRANSFORM;
  if (state->committed & refused) return false;
  if ((state->committed & WLR_OUTPUT_STATE_ADAPTIVE_SYNC_ENABLED) && state->adaptive_sync_enabled) return false;
  if ((state->committed & WLR_OUTPUT_STATE_IMAGE_DESCRIPTION) && state->image_description) return false;
  if ((state->committed & WLR_OUTPUT_STATE_LAYERS) && state->layers_len > 0) return false;
  if ((state->committed & WLR_OUTPUT_STATE_MODE) && state->mode_type != WLR_OUTPUT_STATE_MODE_CUSTOM) return false;
  return true;
}

static bool output_commit(struct wlr_output *output, const struct wlr_output_state *state) {
  struct virtual_output *p = proxy_from(output);
  if (p->configure_renderer) {
    // wlroots has finished checking for a modeset buffer. Restore the
    // renderer before its commit listeners update cursor images.
    output->renderer = p->configure_renderer;
    p->configure_renderer = NULL;
  }
  // A buffer only from the crop below, never from anyone else: committing the
  // Head's frame would hand the whole panel to capture. wlroots applies the
  // rest itself; there is nothing to present.
  if ((state->committed & WLR_OUTPUT_STATE_BUFFER) && !p->accept_buffer) return false;
  return output_test(output, state);
}

bool rediwm_virtual_output_configure(struct wlr_output *proxy, const struct wlr_output_state *state) {
  if (!(state->committed & (WLR_OUTPUT_STATE_MODE | WLR_OUTPUT_STATE_ENABLED))) {
    return wlr_output_commit_state(proxy, state);
  }
  // Enabling or a mode change would make wlroots attach an empty buffer from a
  // new swapchain (output_ensure_buffer) unless the output has no renderer.
  struct virtual_output *p = proxy_from(proxy);
  struct wlr_renderer *renderer = proxy->renderer;
  p->configure_renderer = renderer;
  proxy->renderer = NULL;
  bool ok = wlr_output_commit_state(proxy, state);
  p->configure_renderer = NULL;
  proxy->renderer = renderer;
  return ok;
}

void rediwm_virtual_output_set_origin(struct wlr_output *proxy, int origin_x, int origin_y) {
  struct virtual_output *p = proxy_from(proxy);
  p->origin_x = origin_x;
  p->origin_y = origin_y;
}

void rediwm_virtual_output_follow_cursor_lock(struct wlr_output *proxy) {
  struct virtual_output *p = proxy_from(proxy);
  if (!p->group) return;
  const bool locked = p->group->head->software_cursor_locks > 0;
  if (locked == p->follows_cursor_lock) return;
  p->follows_cursor_lock = locked;
  wlr_output_lock_software_cursors(proxy, locked);
}

// Capture: a proxy that something captures (wlroots' output capture source and
// screencopy hold an attach-render lock on it) commits, with each Head frame, a
// copy of its own rectangle of that frame and nothing else. Both read the
// buffer an output commits, so they capture exactly this monitor, with their
// own shm/dmabuf, damage and cursor handling. The copy uses the renderer that
// drew the Head's frame, which orders it after that frame.

// The proxy's rectangle in the Head's buffer (before the Head's transform).
static struct wlr_box view_rect(struct virtual_output *p) {
  struct wlr_output *head = p->group->head;
  int head_width, head_height, width, height;
  wlr_output_transformed_resolution(head, &head_width, &head_height);
  wlr_output_transformed_resolution(&p->output, &width, &height);
  const struct wlr_box rect = {p->origin_x, p->origin_y, width, height};
  struct wlr_box box;
  wlr_box_transform(&box, &rect, wlr_output_transform_invert(head->transform), head_width, head_height);
  return box;
}

static struct wlr_buffer *crop(struct virtual_output *p, struct wlr_buffer *source, struct wlr_box rect) {
  struct wlr_output *output = &p->output;
  if (!source || rect.x < 0 || rect.y < 0 ||
      rect.width != output->width || rect.height != output->height ||
      rect.width > source->width - rect.x || rect.height > source->height - rect.y) return NULL;
  if (!output->renderer || !output->allocator) return NULL;
  if (!wlr_output_configure_primary_swapchain(output, NULL, &output->swapchain)) return NULL;
  struct wlr_buffer *buffer = wlr_swapchain_acquire(output->swapchain);
  if (!buffer) return NULL;
  struct wlr_texture *texture = wlr_texture_from_buffer(output->renderer, source);
  struct wlr_render_pass *pass = texture ? wlr_renderer_begin_buffer_pass(output->renderer, buffer, NULL) : NULL;
  bool ok = false;
  if (pass) {
    wlr_render_pass_add_texture(pass, &(struct wlr_render_texture_options){
        .texture = texture,
        .src_box = {rect.x, rect.y, rect.width, rect.height},
        .dst_box = {0, 0, buffer->width, buffer->height},
        .blend_mode = WLR_RENDER_BLEND_MODE_NONE,
    });
    ok = wlr_render_pass_submit(pass);
  }
  if (texture) wlr_texture_destroy(texture);
  if (!ok) {
    wlr_buffer_unlock(buffer);
    return NULL;
  }
  return buffer;
}

// Timing: every Head commit and present event is repeated on each proxy.

static void group_handle_head_commit(struct wl_listener *listener, void *data) {
  struct virtual_group *group = wl_container_of(listener, group, head_commit);
  const struct wlr_output_state *head_state = ((struct wlr_output_event_commit *)data)->state;
  struct virtual_output *p;
  wl_list_for_each(p, &group->proxies, link) {
    if (!p->output.enabled) continue;
    struct wlr_output_state state;
    wlr_output_state_init(&state);
    struct wlr_buffer *copy = NULL;
    if ((head_state->committed & WLR_OUTPUT_STATE_BUFFER) && p->output.attach_render_locks > 0) {
      const struct wlr_box rect = view_rect(p);
      struct wlr_buffer *source = p->capture_buffer ? p->capture_buffer(group->head, head_state->buffer) :
          (group->head->image_description ? NULL : head_state->buffer);
      copy = crop(p, source, rect);
      if (copy) {
        wlr_output_state_set_buffer(&state, copy);
        pixman_region32_t damage;
        pixman_region32_init(&damage);
        if (head_state->committed & WLR_OUTPUT_STATE_DAMAGE) {
          pixman_region32_intersect_rect(&damage, &head_state->damage, rect.x, rect.y, rect.width, rect.height);
          pixman_region32_translate(&damage, -rect.x, -rect.y);
        } else {
          pixman_region32_union_rect(&damage, &damage, 0, 0, rect.width, rect.height);
        }
        wlr_output_state_set_damage(&state, &damage);
        pixman_region32_fini(&damage);
      }
    }
    p->accept_buffer = copy != NULL;
    bool ok = wlr_output_commit_state(&p->output, &state);
    p->accept_buffer = false;
    wlr_output_state_finish(&state);
    if (copy) wlr_buffer_unlock(copy);
    if (!ok) continue;
    p->presents[p->present_next].head_seq = group->head->commit_seq;
    p->presents[p->present_next].proxy_seq = p->output.commit_seq;
    p->presents[p->present_next].used = true;
    p->present_next = (p->present_next + 1) % PRESENT_MAP_LEN;
  }
}

static void group_handle_head_present(struct wl_listener *listener, void *data) {
  struct virtual_group *group = wl_container_of(listener, group, head_present);
  const struct wlr_output_event_present *event = data;
  struct virtual_output *p;
  wl_list_for_each(p, &group->proxies, link) {
    for (size_t i = 0; i < PRESENT_MAP_LEN; i++) {
      if (!p->presents[i].used || p->presents[i].head_seq != event->commit_seq) continue;
      p->presents[i].used = false;
      struct wlr_output_event_present copy = *event;
      copy.commit_seq = p->presents[i].proxy_seq;
      wlr_output_send_present(&p->output, &copy);
      break;
    }
  }
}

static void group_destroy(struct virtual_group *group) {
  struct virtual_output *p, *tmp;
  wl_list_for_each_safe(p, tmp, &group->proxies, link) {
    p->group = NULL;
    wl_list_remove(&p->link);
    wl_list_init(&p->link);
  }
  wl_list_remove(&group->head_commit.link);
  wl_list_remove(&group->head_present.link);
  wl_list_remove(&group->head_destroy.link);
  wlr_addon_finish(&group->addon);
  free(group);
}

static void group_handle_head_destroy(struct wl_listener *listener, void *data) {
  (void)data;
  struct virtual_group *group = wl_container_of(listener, group, head_destroy);
  group_destroy(group);
}

static void group_addon_destroy(struct wlr_addon *addon) {
  struct virtual_group *group = wl_container_of(addon, group, addon);
  group_destroy(group);
}

static const struct wlr_addon_interface group_addon_impl = {
    .name = "rediwm_virtual_group",
    .destroy = group_addon_destroy,
};

static struct virtual_group *group_get(struct wlr_output *head, struct wlr_backend *backend) {
  struct wlr_addon *addon = wlr_addon_find(&head->addons, backend, &group_addon_impl);
  if (addon) return wl_container_of(addon, (struct virtual_group *)NULL, addon);
  struct virtual_group *group = calloc(1, sizeof(*group));
  if (!group) return NULL;
  group->head = head;
  wl_list_init(&group->proxies);
  wlr_addon_init(&group->addon, &head->addons, backend, &group_addon_impl);
  group->head_commit.notify = group_handle_head_commit;
  wl_signal_add(&head->events.commit, &group->head_commit);
  group->head_present.notify = group_handle_head_present;
  wl_signal_add(&head->events.present, &group->head_present);
  group->head_destroy.notify = group_handle_head_destroy;
  wl_signal_add(&head->events.destroy, &group->head_destroy);
  return group;
}

static void proxy_handle_needs_frame(struct wl_listener *listener, void *data) {
  (void)data;
  struct virtual_output *p = wl_container_of(listener, p, needs_frame);
  // wlroots signals only when the latch was clear, and only a commit clears
  // it. The Head may skip a redundant commit, so no mirrored commit follows:
  // clear it here, or every later request on this monitor would be lost.
  p->output.needs_frame = false;
  if (p->group) wlr_output_schedule_frame(p->group->head);
}

static void output_destroy(struct wlr_output *output) {
  struct virtual_output *p = proxy_from(output);
  // wlr_output_finish requires every listener gone after its destroy signal.
  wl_list_remove(&p->needs_frame.link);
  wlr_output_finish(output);
  struct virtual_group *group = p->group;
  if (group) {
    wl_list_remove(&p->link);
    if (group->cursor_owner == p) {
      group->cursor_owner = NULL;
      if (group->head->impl->set_cursor) group->head->impl->set_cursor(group->head, NULL, 0, 0);
    }
    wlr_output_schedule_frame(group->head);
    if (wl_list_empty(&group->proxies)) group_destroy(group);
  }
  wlr_buffer_unlock(p->cursor_buffer);
  free(p);
}

static char *copy_or_null(const char *s) { return s ? strdup(s) : NULL; }

struct wlr_output *rediwm_virtual_output_create(struct wlr_backend *backend, struct wlr_output *head,
                                                const struct rediwm_virtual_output_desc *desc,
                                                struct wlr_allocator *allocator, struct wlr_renderer *renderer) {
  assert(backend->impl == &backend_impl);
  if (desc->width <= 0 || desc->height <= 0 || desc->scale <= 0) return NULL;
  struct virtual_output *p = calloc(1, sizeof(*p));
  if (!p) return NULL;
  struct virtual_group *group = group_get(head, backend);
  if (!group) {
    free(p);
    return NULL;
  }
  p->impl = (struct wlr_output_impl){
      .destroy = output_destroy,
      .test = output_test,
      .commit = output_commit,
  };
  // Without a plane on the Head, wlroots draws a software cursor on the proxy.
  if (head->impl->set_cursor && head->impl->move_cursor) {
    p->impl.set_cursor = output_set_cursor;
    p->impl.move_cursor = output_move_cursor;
    if (head->impl->get_cursor_formats) p->impl.get_cursor_formats = output_get_cursor_formats;
    if (head->impl->get_cursor_sizes) p->impl.get_cursor_sizes = output_get_cursor_sizes;
  }
  p->origin_x = desc->origin_x;
  p->origin_y = desc->origin_y;
  p->capture_buffer = desc->capture_buffer;

  struct wlr_output_state state;
  wlr_output_state_init(&state);
  wlr_output_state_set_enabled(&state, true);
  wlr_output_state_set_custom_mode(&state, desc->width, desc->height, head->refresh);
  wlr_output_state_set_scale(&state, desc->scale);
  wlr_output_state_set_transform(&state, head->transform);
  wlr_output_init(&p->output, backend, &p->impl, head->event_loop, &state);
  wlr_output_state_finish(&state);

  wlr_output_set_name(&p->output, desc->name);
  if (desc->description) {
    wlr_output_set_description(&p->output, desc->description);
  } else {
    char description[256];
    snprintf(description, sizeof(description), "%s (%d of %d)", head->description ? head->description : head->name,
             desc->index, desc->count);
    wlr_output_set_description(&p->output, description);
  }
  p->output.make = copy_or_null(head->make);
  p->output.model = copy_or_null(head->model);
  p->output.serial = copy_or_null(head->serial);
  if (head->width > 0 && head->height > 0) {
    p->output.phys_width = (int32_t)((int64_t)head->phys_width * desc->width / head->width);
    p->output.phys_height = (int32_t)((int64_t)head->phys_height * desc->height / head->height);
  }
  p->output.subpixel = head->subpixel;

  if (allocator && renderer && !wlr_output_init_render(&p->output, allocator, renderer)) {
    wlr_log(WLR_ERROR, "virtual output %s: no cursor rendering", desc->name);
  }

  p->needs_frame.notify = proxy_handle_needs_frame;
  wl_signal_add(&p->output.events.needs_frame, &p->needs_frame);
  wl_list_insert(group->proxies.prev, &p->link);
  p->group = group;
  return &p->output;
}
