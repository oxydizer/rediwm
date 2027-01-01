/* An outside dock and bar: lists the windows through
 * wlr-foreign-toplevel-management and the workspaces through ext-workspace,
 * and does what stdin says. After each line "sync <n>" everything the
 * compositor had to say is printed. Windows go by their app ID. "panel" and
 * "unpanel" show and hide a surface of its own that takes the keyboard, as a
 * launcher or window switcher has. With --late, outputs are bound by "bind"
 * only. "release" gives one back. The object of a display that went away is
 * called "old-" and its name. */
#define _GNU_SOURCE
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>

#include "ext-workspace-client-protocol.h"
#include "wlr-foreign-toplevel-client-protocol.h"
#include "wlr-layer-shell-client-protocol.h"

struct window {
  struct zwlr_foreign_toplevel_handle_v1 *handle;
  char *app;
  struct window *next;
};
struct output {
  struct wl_output *proxy;
  uint32_t id;
  char name[64];
  struct output *next;
};
static struct window *windows;
static struct output *outputs;
static struct wl_seat *seat;
static struct zwlr_foreign_toplevel_manager_v1 *manager;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct zwlr_layer_shell_v1 *layers;
static struct wl_surface *panel_surface;
static struct zwlr_layer_surface_v1 *panel;

static struct window *of(struct zwlr_foreign_toplevel_handle_v1 *handle) {
  return handle ? zwlr_foreign_toplevel_handle_v1_get_user_data(handle) : NULL;
}
static const char *name(struct zwlr_foreign_toplevel_handle_v1 *handle) {
  struct window *window = of(handle);
  return window && window->app ? window->app : "-";
}
static const char *output_name(struct wl_output *proxy) {
  for (struct output *output = outputs; output; output = output->next)
    if (output->proxy == proxy) return output->name;
  return "-";
}

static void title(void *data, struct zwlr_foreign_toplevel_handle_v1 *handle, const char *text) {
  (void)data;
  printf("title %s %s\n", name(handle), text);
}
static void app_id(void *data, struct zwlr_foreign_toplevel_handle_v1 *handle, const char *text) {
  struct window *window = data;
  free(window->app);
  window->app = strdup(text);
  printf("app %s\n", name(handle));
}
static void enter(void *data, struct zwlr_foreign_toplevel_handle_v1 *handle, struct wl_output *output) {
  (void)data;
  printf("enter %s %s\n", name(handle), output_name(output));
}
static void leave(void *data, struct zwlr_foreign_toplevel_handle_v1 *handle, struct wl_output *output) {
  (void)data;
  printf("leave %s %s\n", name(handle), output_name(output));
}
static void state(void *data, struct zwlr_foreign_toplevel_handle_v1 *handle, struct wl_array *array) {
  (void)data;
  static const char *const names[] = {"maximized", "minimized", "activated", "fullscreen"};
  uint32_t *value;
  printf("state %s", name(handle));
  wl_array_for_each(value, array) {
    assert(*value < 4);
    printf(" %s", names[*value]);
  }
  puts("");
}
static void done(void *data, struct zwlr_foreign_toplevel_handle_v1 *handle) {
  (void)data;
  printf("done %s\n", name(handle));
}
static void closed(void *data, struct zwlr_foreign_toplevel_handle_v1 *handle) {
  struct window *window = data;
  printf("closed %s\n", name(handle));
  for (struct window **link = &windows; *link; link = &(*link)->next)
    if (*link == window) {
      *link = window->next;
      break;
    }
  zwlr_foreign_toplevel_handle_v1_destroy(handle);
  free(window->app);
  free(window);
}
static void parent(void *data, struct zwlr_foreign_toplevel_handle_v1 *handle, struct zwlr_foreign_toplevel_handle_v1 *owner) {
  (void)data;
  printf("parent %s %s\n", name(handle), owner ? name(owner) : "none");
}
static const struct zwlr_foreign_toplevel_handle_v1_listener handle_events = {title, app_id, enter, leave, state, done, closed, parent};

static void toplevel(void *data, struct zwlr_foreign_toplevel_manager_v1 *source, struct zwlr_foreign_toplevel_handle_v1 *handle) {
  (void)data;
  (void)source;
  struct window *window = calloc(1, sizeof(*window));
  assert(window);
  window->handle = handle;
  window->next = windows;
  windows = window;
  zwlr_foreign_toplevel_handle_v1_add_listener(handle, &handle_events, window);
}
static void finished(void *data, struct zwlr_foreign_toplevel_manager_v1 *source) {
  (void)data;
  puts("finished");
  zwlr_foreign_toplevel_manager_v1_destroy(source);
  manager = NULL;
}
static const struct zwlr_foreign_toplevel_manager_v1_listener manager_events = {toplevel, finished};

struct workspace {
  struct ext_workspace_handle_v1 *handle;
  char name[64], id[64];
  struct workspace *next;
};
static struct workspace *workspaces;
static struct ext_workspace_manager_v1 *workspace_manager;

static const char *workspace_name(struct ext_workspace_handle_v1 *handle) {
  return ((struct workspace *)ext_workspace_handle_v1_get_user_data(handle))->name;
}
static void workspace_id(void *data, struct ext_workspace_handle_v1 *handle, const char *text) {
  (void)handle;
  struct workspace *workspace = data;
  snprintf(workspace->id, sizeof(workspace->id), "%s", text);
}
static void workspace_called(void *data, struct ext_workspace_handle_v1 *handle, const char *text) {
  (void)handle;
  struct workspace *workspace = data;
  snprintf(workspace->name, sizeof(workspace->name), "%s", text);
  printf("workspace-id %s %s\n", workspace->name, workspace->id);
}
static void coordinates(void *d, struct ext_workspace_handle_v1 *h, struct wl_array *a) { (void)d, (void)h, (void)a; }
static void workspace_state(void *data, struct ext_workspace_handle_v1 *handle, uint32_t flags) {
  (void)data;
  assert(!(flags & ~(uint32_t)EXT_WORKSPACE_HANDLE_V1_STATE_ACTIVE));
  printf("workspace %s %s\n", workspace_name(handle), flags ? "active" : "idle");
}
static void workspace_can(void *data, struct ext_workspace_handle_v1 *handle, uint32_t flags) {
  (void)data, (void)handle;
  assert(flags == EXT_WORKSPACE_HANDLE_V1_WORKSPACE_CAPABILITIES_ACTIVATE);
}
static void workspace_removed(void *data, struct ext_workspace_handle_v1 *handle) {
  (void)data;
  printf("workspace-removed %s\n", workspace_name(handle));
}
static const struct ext_workspace_handle_v1_listener workspace_events = {workspace_id, workspace_called, coordinates, workspace_state, workspace_can, workspace_removed};

static void group_can(void *d, struct ext_workspace_group_handle_v1 *g, uint32_t flags) { (void)d, (void)g, assert(!flags); }
static void group_enter(void *data, struct ext_workspace_group_handle_v1 *group, struct wl_output *output) {
  (void)data, (void)group;
  printf("enter (group) %s\n", output_name(output));
}
static void group_leave(void *data, struct ext_workspace_group_handle_v1 *group, struct wl_output *output) {
  (void)data, (void)group;
  printf("leave (group) %s\n", output_name(output));
}
static void group_workspace(void *data, struct ext_workspace_group_handle_v1 *group, struct ext_workspace_handle_v1 *workspace) {
  (void)data, (void)group;
  printf("in-group %s\n", workspace_name(workspace));
}
static void group_workspace_gone(void *d, struct ext_workspace_group_handle_v1 *g, struct ext_workspace_handle_v1 *w) { (void)d, (void)g, (void)w; }
static void group_removed(void *d, struct ext_workspace_group_handle_v1 *g) { (void)d, (void)g; }
static const struct ext_workspace_group_handle_v1_listener group_events = {group_can, group_enter, group_leave, group_workspace, group_workspace_gone, group_removed};

static void new_group(void *data, struct ext_workspace_manager_v1 *source, struct ext_workspace_group_handle_v1 *group) {
  (void)data, (void)source;
  ext_workspace_group_handle_v1_add_listener(group, &group_events, NULL);
}
static void new_workspace(void *data, struct ext_workspace_manager_v1 *source, struct ext_workspace_handle_v1 *handle) {
  (void)data, (void)source;
  struct workspace *workspace = calloc(1, sizeof(*workspace));
  assert(workspace);
  workspace->handle = handle;
  workspace->next = workspaces;
  workspaces = workspace;
  ext_workspace_handle_v1_add_listener(handle, &workspace_events, workspace);
}
static void workspaces_done(void *d, struct ext_workspace_manager_v1 *m) { (void)d, (void)m; puts("workspaces-done"); }
static void workspaces_finished(void *data, struct ext_workspace_manager_v1 *source) {
  (void)data;
  puts("workspaces-finished");
  ext_workspace_manager_v1_destroy(source);
}
static const struct ext_workspace_manager_v1_listener workspaces_events = {new_group, new_workspace, workspaces_done, workspaces_finished};

static void geometry(void *d, struct wl_output *o, int32_t x, int32_t y, int32_t w, int32_t h, int32_t s, const char *a, const char *b, int32_t t) {
  (void)d, (void)o, (void)x, (void)y, (void)w, (void)h, (void)s, (void)a, (void)b, (void)t;
}
static void mode(void *d, struct wl_output *o, uint32_t f, int32_t w, int32_t h, int32_t r) { (void)d, (void)o, (void)f, (void)w, (void)h, (void)r; }
static void output_done(void *d, struct wl_output *o) { (void)d, (void)o; }
static void scale(void *d, struct wl_output *o, int32_t f) { (void)d, (void)o, (void)f; }
static void output_called(void *data, struct wl_output *proxy, const char *text) {
  (void)proxy;
  struct output *output = data;
  snprintf(output->name, sizeof(output->name), "%s", text);
  printf("display %s\n", output->name);
}
static void description(void *d, struct wl_output *o, const char *t) { (void)d, (void)o, (void)t; }
static const struct wl_output_listener output_events = {geometry, mode, output_done, scale, output_called, description};

enum { PANEL_SIZE = 40 };
static void panel_configure(void *data, struct zwlr_layer_surface_v1 *target, uint32_t serial, uint32_t width, uint32_t height) {
  (void)data, (void)width, (void)height;
  const int size = PANEL_SIZE * PANEL_SIZE * 4;
  int fd = memfd_create("panel", 0);
  assert(fd >= 0 && !ftruncate(fd, size));
  struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
  struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, PANEL_SIZE, PANEL_SIZE, PANEL_SIZE * 4, WL_SHM_FORMAT_XRGB8888);
  zwlr_layer_surface_v1_ack_configure(target, serial);
  wl_surface_attach(panel_surface, buffer, 0, 0);
  wl_surface_commit(panel_surface);
  wl_shm_pool_destroy(pool);
  close(fd);
}
static void panel_closed(void *data, struct zwlr_layer_surface_v1 *target) { (void)data, (void)target; }
static const struct zwlr_layer_surface_v1_listener panel_events = {panel_configure, panel_closed};
static void show_panel(void) {
  panel_surface = wl_compositor_create_surface(compositor);
  panel = zwlr_layer_shell_v1_get_layer_surface(layers, panel_surface, NULL, ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, "switcher");
  zwlr_layer_surface_v1_add_listener(panel, &panel_events, NULL);
  zwlr_layer_surface_v1_set_size(panel, PANEL_SIZE, PANEL_SIZE);
  zwlr_layer_surface_v1_set_keyboard_interactivity(panel, ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE);
  wl_surface_commit(panel_surface);
}
static void hide_panel(void) {
  zwlr_layer_surface_v1_destroy(panel);
  wl_surface_destroy(panel_surface);
}

static void bind_output(struct wl_registry *registry, struct output *output) {
  output->proxy = wl_registry_bind(registry, output->id, &wl_output_interface, 4);
  wl_output_add_listener(output->proxy, &output_events, output);
}

static bool late_outputs;
static uint32_t late_workspaces;
static uint32_t late_manager; /* bound after the outputs, for their names */
static void global(void *data, struct wl_registry *registry, uint32_t id, const char *interface, uint32_t version) {
  (void)data;
  if (!strcmp(interface, wl_seat_interface.name)) {
    seat = wl_registry_bind(registry, id, &wl_seat_interface, 1);
  } else if (!strcmp(interface, wl_compositor_interface.name)) {
    compositor = wl_registry_bind(registry, id, &wl_compositor_interface, 4);
  } else if (!strcmp(interface, wl_shm_interface.name)) {
    shm = wl_registry_bind(registry, id, &wl_shm_interface, 1);
  } else if (!strcmp(interface, zwlr_layer_shell_v1_interface.name)) {
    layers = wl_registry_bind(registry, id, &zwlr_layer_shell_v1_interface, 1);
  } else if (!strcmp(interface, wl_output_interface.name)) {
    struct output *output = calloc(1, sizeof(*output));
    assert(output && version >= 4);
    output->id = id;
    output->next = outputs;
    outputs = output;
    if (!late_outputs) bind_output(registry, output);
  } else if (!strcmp(interface, zwlr_foreign_toplevel_manager_v1_interface.name)) {
    assert(version == 3);
    late_manager = id;
  } else if (!strcmp(interface, ext_workspace_manager_v1_interface.name)) {
    late_workspaces = id;
  }
}
static void global_remove(void *data, struct wl_registry *registry, uint32_t id) {
  (void)data, (void)registry;
  for (struct output *output = outputs; output; output = output->next) {
    if (output->id != id) continue;
    char old[64];
    snprintf(old, sizeof(old), "old-%.59s", output->name);
    strcpy(output->name, old);
    printf("gone %s\n", output->name);
  }
}
static const struct wl_registry_listener registry_events = {global, global_remove};

static bool workspace_command(const char *verb, const char *name) {
  bool ask = !strcmp(verb, "workspace-ask"), destroy = !strcmp(verb, "workspace-destroy");
  bool commit = !strcmp(verb, "workspace-commit"), both = !strcmp(verb, "workspace");
  if (!ask && !destroy && !commit && !both) return false;
  for (struct workspace *workspace = workspaces; workspace; workspace = workspace->next) {
    if (strcmp(workspace->name, name)) continue;
    if (ask || both) ext_workspace_handle_v1_activate(workspace->handle);
    if (destroy) ext_workspace_handle_v1_destroy(workspace->handle);
  }
  if (commit || both) ext_workspace_manager_v1_commit(workspace_manager);
  return true;
}
static void command(const char *verb, const char *app, const char *extra) {
  struct zwlr_foreign_toplevel_handle_v1 *handle = NULL;
  for (struct window *window = windows; window; window = window->next)
    if (!handle && window->app && !strcmp(window->app, app)) handle = window->handle; /* the newest */
  if (!handle) {
    printf("no window %s\n", app);
    return;
  }
  struct wl_output *output = NULL;
  for (struct output *candidate = outputs; candidate; candidate = candidate->next)
    if (!output && !strcmp(candidate->name, extra)) output = candidate->proxy; /* the newest */
  if (!strcmp(verb, "activate")) zwlr_foreign_toplevel_handle_v1_activate(handle, seat);
  else if (!strcmp(verb, "activate-output")) zwlr_foreign_toplevel_handle_v1_activate(handle, (struct wl_seat *)output);
  else if (!strcmp(verb, "close")) zwlr_foreign_toplevel_handle_v1_close(handle);
  else if (!strcmp(verb, "maximize")) zwlr_foreign_toplevel_handle_v1_set_maximized(handle);
  else if (!strcmp(verb, "unmaximize")) zwlr_foreign_toplevel_handle_v1_unset_maximized(handle);
  else if (!strcmp(verb, "minimize")) zwlr_foreign_toplevel_handle_v1_set_minimized(handle);
  else if (!strcmp(verb, "unminimize")) zwlr_foreign_toplevel_handle_v1_unset_minimized(handle);
  else if (!strcmp(verb, "fullscreen")) zwlr_foreign_toplevel_handle_v1_set_fullscreen(handle, output);
  else if (!strcmp(verb, "unfullscreen")) zwlr_foreign_toplevel_handle_v1_unset_fullscreen(handle);
  else assert(!"unknown command");
}

static void release_output(const char *which) {
  for (struct output **link = &outputs; *link; link = &(*link)->next) {
    struct output *output = *link;
    if (!output->proxy || strcmp(output->name, which)) continue;
    wl_output_release(output->proxy);
    *link = output->next;
    printf("released %s\n", which);
    free(output);
    return;
  }
  assert(!"no such output");
}

int main(int argc, char **argv) {
  late_outputs = argc > 1 && !strcmp(argv[1], "--late");
  setvbuf(stdout, NULL, _IOLBF, 0);
  struct wl_display *display = wl_display_connect(NULL);
  assert(display);
  struct wl_registry *registry = wl_display_get_registry(display);
  wl_registry_add_listener(registry, &registry_events, NULL);
  wl_display_roundtrip(display);
  wl_display_roundtrip(display);
  if (!late_workspaces) puts("no workspaces");
  if (!late_manager) {
    puts("no manager");
    return 0;
  }
  manager = wl_registry_bind(registry, late_manager, &zwlr_foreign_toplevel_manager_v1_interface, 3);
  zwlr_foreign_toplevel_manager_v1_add_listener(manager, &manager_events, NULL);
  if (late_workspaces) {
    workspace_manager = wl_registry_bind(registry, late_workspaces, &ext_workspace_manager_v1_interface, 1);
    ext_workspace_manager_v1_add_listener(workspace_manager, &workspaces_events, NULL);
  }
  char line[256];
  for (int count = 0;; count++) {
    if (wl_display_roundtrip(display) < 0) return 1;
    printf("sync %d\n", count);
    if (!fgets(line, sizeof(line), stdin)) return 0;
    char verb[32] = "", app[128] = "", extra[64] = "";
    sscanf(line, "%31s %127s %63s", verb, app, extra);
    if (!strcmp(verb, "panel")) show_panel();
    else if (!strcmp(verb, "unpanel")) hide_panel();
    else if (!strcmp(verb, "release")) release_output(app);
    else if (!strcmp(verb, "bind")) {
      for (struct output *output = outputs; output; output = output->next)
        if (!output->proxy) bind_output(registry, output);
    } else if (!strcmp(verb, "stop")) zwlr_foreign_toplevel_manager_v1_stop(manager);
    else if (!strcmp(verb, "stop-workspaces")) ext_workspace_manager_v1_stop(workspace_manager);
    else if (*verb && strcmp(verb, "sync") && !workspace_command(verb, app)) command(verb, app, extra);
  }
}
