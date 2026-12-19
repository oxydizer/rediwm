// Wayland event-loop adapter for the production desktop App. The desktop
// owns one ordinary scene buffer beneath all client surfaces.
#include <stdlib.h>
#include <string.h>
#include "desktop.h"
#include "server.h"

struct desktop {
  struct server *server;
  const struct desktop_host *host;
  struct scene_view view, panel, menu, prompt;
  struct rediwm_snap prompt_box;
  bool prompt_dirty;
  uint64_t foreign_revision;
  bool panel_visible;
  struct wl_event_source *wake, *timer, *idle;
  bool inside;
  double x, y;
};

static bool paint_view(struct scene_view *view, struct rediwm_snap box,
                       bool (*paint)(void *, uint32_t *), void *context) {
  if (box.width < 1 || box.height < 1) {
    rediwm_node_set_enabled(&view->buffer->node, false);
    return true;
  }
  int width = box.width, height = box.height;
  pixman_image_t *image = pixman_image_create_bits(PIXMAN_a8r8g8b8, width, height, NULL, 0);
  if (!image) return false;
  bool ok = paint(context, pixman_image_get_data(image));
  if (ok) {
    struct rediwm_buffer *buffer = view->buffer;
    rediwm_node_set_position(&buffer->node, box.x, box.y);
    replace_image(view, image);
    rediwm_buffer_set_source(buffer, (struct rediwm_source_box){0, 0, width, height});
    rediwm_buffer_set_dest_size(buffer, width, height);
  }
  pixman_image_unref(image);
  return ok;
}

static bool update(struct desktop *desktop, bool wake, bool *changed) {
  struct server *server = desktop->server;
  const struct desktop_host *host = desktop->host;
  int width = server->logical.width;
  int height = server->logical.height;
  if (desktop->foreign_revision != server->windows_revision) {
    foreign_sync(server);
    desktop->foreign_revision = server->windows_revision;
  }
  int delay = 0;
  struct panel_box panel = {0};
  int panel_delay = 0;
  struct rediwm_snap primary = server->heads[0].box;
  bool bar_dirty = host->panel_step(host->context, primary.width, primary.height,
                                    server->windows_revision, &panel, &panel_delay);
  struct rediwm_snap area = {primary.x + panel.work_x, primary.y + panel.work_y, panel.work_width, panel.work_height};
  if (memcmp(&server->work_area, &area, sizeof area)) {
    server->work_area = area;
    layer_arrange(server, false);
  }
  bool dirty = host->step(host->context, width, height, wake, &delay);
  if (panel_delay > 0 && (!delay || delay > panel_delay)) delay = panel_delay;
  *changed = dirty || bar_dirty;
  if (wl_event_source_timer_update(desktop->timer, delay) < 0) return false;
  struct rediwm_snap box = {primary.x + panel.x, primary.y + panel.y, panel.width, panel.height};
  struct rediwm_snap menu = {primary.x + panel.menu_x, primary.y + panel.menu_y, panel.menu_width, panel.menu_height};
  if (bar_dirty) {
    if (!paint_view(&desktop->panel, box, host->panel_paint, host->context)) return false;
    if (!paint_view(&desktop->menu, menu, host->menu_paint, host->context)) return false;
    desktop->panel_visible = panel.width > 0 && panel.height > 0;
  } else {
    rediwm_node_set_position(&desktop->panel.buffer->node, box.x, box.y);
    rediwm_node_set_position(&desktop->menu.buffer->node, menu.x, menu.y);
  }
  if (!dirty) {
    rediwm_node_set_position(&desktop->view.buffer->node, server->logical.x, server->logical.y);
    return true;
  }
  return paint_view(&desktop->view, server->logical, host->paint, host->context);
}

static int dispatch(struct desktop *desktop, bool wake) {
  bool changed;
  if (!update(desktop, wake, &changed)) {
    desktop->server->failed = 1;
    wl_display_terminate(desktop->server->display);
  } else if (changed) repaint(desktop->server);
  return 0;
}

static int deadline(void *data) {
  return dispatch(data, false);
}

static int worker_ready(int fd, uint32_t mask, void *data) {
  return dispatch(data, true);
}

static void pointer_idle(void *data) {
  struct desktop *desktop = data;
  desktop->idle = NULL;
  dispatch(desktop, false);
}

void desktop_motion(struct server *server, double x, double y, bool inside) {
  struct desktop *desktop = server->desktop;
  x -= server->logical.x;
  y -= server->logical.y;
  if (!desktop || (desktop->inside == inside && (!inside || (desktop->x == x && desktop->y == y)))) return;
  desktop->inside = inside;
  desktop->x = x;
  desktop->y = y;
  desktop->host->motion(desktop->host->context, x, y, inside);
  desktop_changed(server);
}

void desktop_changed(struct server *server) {
  struct desktop *desktop = server->desktop;
  if (!desktop || desktop->idle) return;
  desktop->idle = wl_event_loop_add_idle(wl_display_get_event_loop(server->display), pointer_idle, desktop);
  if (!desktop->idle) {
    server->failed = 1;
    wl_display_terminate(server->display);
  }
}

bool desktop_configure(struct server *server, const struct desktop_host *host) {
  if (!host) return true;
  if (!server->desktop) {
    struct desktop *desktop = calloc(1, sizeof *desktop);
    if (!desktop) return false;
    server->desktop = desktop;
    desktop->server = server;
    desktop->host = host;
    struct rediwm_buffer *buffer = rediwm_buffer_create_bound(&server->scene->tree, NULL, NULL);
    if (!buffer) return false;
    desktop->view.buffer = buffer;
    buffer->node.data = &desktop->view;
    rediwm_node_lower_to_bottom(&buffer->node);
    desktop->panel.buffer = rediwm_buffer_create_bound(&server->scene->tree, NULL, NULL);
    if (!desktop->panel.buffer) return false;
    desktop->panel.buffer->node.data = &desktop->panel;
    desktop->menu.buffer = rediwm_buffer_create_bound(&server->scene->tree, NULL, NULL);
    if (!desktop->menu.buffer) return false;
    desktop->menu.buffer->node.data = &desktop->menu;
    struct wl_event_loop *loop = wl_display_get_event_loop(server->display);
    int fd = host->start(host->context, loop, server);
    if (fd < 0) return false;
    server->desktop_input = host;
    if (!security_init(server) || !foreign_init(server) || !lock_init(server) || !capture_init(server)) return false;
#ifdef REDIWM_NATIVE_XWAYLAND
    if ((host->xwayland_fd >= 0 || host->start_x11) && !xwm_init(server)) return false;
#endif
    desktop->timer = wl_event_loop_add_timer(loop, deadline, desktop);
    desktop->wake = wl_event_loop_add_fd(loop, fd, WL_EVENT_READABLE, worker_ready, desktop);
    if (!desktop->wake || !desktop->timer) return false;
  }
  bool changed;
  return update(server->desktop, false, &changed);
}

void desktop_finish(struct server *server) {
  struct desktop *desktop = server->desktop;
  if (!desktop) return;
  if (desktop->idle) wl_event_source_remove(desktop->idle);
  if (desktop->wake) wl_event_source_remove(desktop->wake);
  if (desktop->timer) wl_event_source_remove(desktop->timer);
  if (server->desktop_input) {
#ifdef REDIWM_NATIVE_XWAYLAND
    if (server->xwm) xwm_finish(server);
#endif
    security_finish(server);
    desktop->host->stop(desktop->host->context);
    server->desktop_input = NULL;
  }
  if (desktop->prompt.buffer) rediwm_node_destroy(&desktop->prompt.buffer->node);
  if (desktop->menu.buffer) rediwm_node_destroy(&desktop->menu.buffer->node);
  if (desktop->panel.buffer) rediwm_node_destroy(&desktop->panel.buffer->node);
  if (desktop->view.buffer) rediwm_node_destroy(&desktop->view.buffer->node);
  free(desktop);
  server->desktop = NULL;
}

uint64_t desktop_newest_window(void *data) {
  struct server *server = data;
  return server->newest_window;
}

bool desktop_window_appeared(void *data, int32_t pid, const uint8_t *app_id, size_t length, uint64_t after) {
  struct server *server = data;
  struct surface *surface;
  bool app_match = false;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (!surface->base || !is_window(surface) || !surface->root || surface->map_id <= after) continue;
    pid_t owner;
    wl_client_get_credentials(wl_resource_get_client(surface->base), &owner, NULL, NULL);
    // Only a direct child can take focus from a running client. App IDs
    // are self-reported and only complete launch feedback.
    if (pid > 0 && owner == pid) {
      server->pending_focus = surface->map_id;
      return true;
    }
    if (length && surface->app_id && strlen(surface->app_id) == length &&
        !memcmp(surface->app_id, app_id, length)) app_match = true;
  }
  return app_match;
}

void desktop_windows_changed(struct server *server) {
  if (!server->desktop_input || !server->publish) return;
  server->windows_revision++;
  desktop_changed(server);
}

size_t desktop_windows(void *data, struct desktop_window *out, size_t capacity) {
  struct server *server = data;
  size_t count = 0;
  uint64_t active = server->focused_window;
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (!active || surface->map_id != active) continue;
    active = window_owner(surface)->map_id;
    break;
  }
  wl_list_for_each(surface, &server->surfaces, link) {
    if (!surface->base || !is_window(surface) || surface->owner || !surface->map_id || !surface->visual.buffer->image) continue;
    if (count < capacity) {
      out[count] = (struct desktop_window){
        .id = surface->map_id, .active = surface->map_id == active,
        .minimized = surface->minimized, .title = surface->title ? surface->title : "",
        .app_id = surface->app_id ? surface->app_id : ""};
    }
    count++;
  }
  return count;
}

void desktop_guard_changed(void *data) {
  struct server *server = data;
  if (!server->desktop || !server->locker || server->locker->origin != LOCK_BUILTIN) return;
  server->desktop->prompt_dirty = true;
  repaint(server);
}

static bool paint_prompt(void *data, uint32_t *pixels) {
  struct desktop *desktop = data;
  return desktop->host->guard_paint(desktop->host->context, pixels,
                                    desktop->prompt_box.width, desktop->prompt_box.height);
}

// A missing prompt (including allocation failure) leaves the opaque guard
// in place. No ordinary desktop buffer is admitted to the locked scene.
static void order_prompt(struct desktop *desktop) {
  struct server *server = desktop->server;
  struct scene_view *view = &desktop->prompt;
  if (!server->locker || server->locker->origin != LOCK_BUILTIN ||
      !desktop->host->guard_paint || !server->head_count) {
    if (view->buffer) rediwm_node_set_enabled(&view->buffer->node, false);
    server->guard_view = NULL;
    return;
  }
  if (!view->buffer) {
    view->buffer = rediwm_buffer_create_bound(&server->scene->tree, NULL, NULL);
    if (!view->buffer) return;
    view->buffer->node.data = view;
  }
  struct rediwm_snap area = server->heads[0].box;
  if (!server->guard_view || desktop->prompt_dirty || memcmp(&desktop->prompt_box, &area, sizeof area)) {
    desktop->prompt_box = area;
    if (!paint_view(view, area, paint_prompt, desktop)) {
      rediwm_node_set_enabled(&view->buffer->node, false);
      server->guard_view = NULL;
      return;
    }
    desktop->prompt_dirty = false;
    server->guard_view = view;
    rediwm_node_set_enabled(&view->buffer->node, true);
  }
}

void desktop_order(struct server *server) {
  struct desktop *desktop = server->desktop;
  if (!desktop || !desktop->panel.buffer) return;
  order_prompt(desktop);
  if (server->layer_count) rediwm_node_lower_to_bottom(&desktop->view.buffer->node);
  struct rediwm_node *panel = &desktop->panel.buffer->node;
  bool visible = desktop->panel_visible && !server->locker;
  struct rediwm_node *node;
  wl_list_for_each_reverse(node, &server->scene->tree.children, link) {
    if (node->type != REDIWM_NODE_TREE || !node->enabled) continue;
    struct surface *surface = node->data;
    if (surface && (surface->drag_role || surface->layer || surface->x_unmanaged)) continue;
    if (surface && is_window(surface)) {
      struct surface *owner = window_owner(surface);
      struct rediwm_snap area = output_area(owner, true);
      if (area.x != server->heads[0].box.x || area.y != server->heads[0].box.y) continue;
      if (window_fullscreen(owner)) visible = false;
    }
    break;
  }
  desktop->host->panel_visibility(desktop->host->context, visible);
  rediwm_node_set_enabled(panel, visible);
  if (visible) rediwm_node_raise_to_top(panel);
  struct rediwm_node *menu = &desktop->menu.buffer->node;
  bool open = visible && desktop->host->menu_open(desktop->host->context);
  rediwm_node_set_enabled(menu, open);
  if (open) rediwm_node_raise_to_top(menu);
}

bool desktop_panel_motion(struct server *server, double x, double y, bool inside) {
  if (!server->desktop_input || server->locker) return false;
  const struct desktop_host *host = server->desktop_input;
  bool changed = false;
  struct rediwm_snap primary = server->heads[0].box;
  bool hit = host->panel_motion(host->context, x - primary.x, y - primary.y,
      inside && server->desktop->panel.buffer->node.enabled, &changed);
  if (changed) desktop_changed(server);
  return hit;
}
