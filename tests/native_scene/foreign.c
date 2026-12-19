// Report complete list updates so the parent test can compare identities.
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wayland-client.h>
#include "ext-foreign-list-client.h"

struct handle {
  char id[33], app[128], title[128];
};

static void title(void *data, struct ext_foreign_toplevel_handle_v1 *handle, const char *value) {
  struct handle *item = data;
  snprintf(item->title, sizeof item->title, "%s", value);
}

static void app_id(void *data, struct ext_foreign_toplevel_handle_v1 *handle, const char *value) {
  struct handle *item = data;
  snprintf(item->app, sizeof item->app, "%s", value);
}

static void identifier(void *data, struct ext_foreign_toplevel_handle_v1 *handle, const char *value) {
  struct handle *item = data;
  assert(!item->id[0] && *value && strlen(value) < sizeof item->id);
  strcpy(item->id, value);
}

static void done(void *data, struct ext_foreign_toplevel_handle_v1 *handle) {
  struct handle *item = data;
  assert(item->id[0]);
  printf("mapped %s %s %s\n", item->app, item->id, item->title);
}

static void closed(void *data, struct ext_foreign_toplevel_handle_v1 *handle) {
  struct handle *item = data;
  printf("closed %s\n", item->id);
  ext_foreign_toplevel_handle_v1_destroy(handle);
  free(item);
}

static void toplevel(void *data, struct ext_foreign_toplevel_list_v1 *list,
                     struct ext_foreign_toplevel_handle_v1 *handle) {
  static const struct ext_foreign_toplevel_handle_v1_listener events = {
    .title = title, .app_id = app_id, .identifier = identifier, .done = done, .closed = closed};
  struct handle *item = calloc(1, sizeof *item);
  assert(item && !ext_foreign_toplevel_handle_v1_add_listener(handle, &events, item));
}

static void global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
  static const struct ext_foreign_toplevel_list_v1_listener events = {.toplevel = toplevel};
  assert(strcmp(interface, "xwayland_shell_v1"));
  if (strcmp(interface, ext_foreign_toplevel_list_v1_interface.name)) return;
  struct ext_foreign_toplevel_list_v1 *list = wl_registry_bind(registry, name, &ext_foreign_toplevel_list_v1_interface, 1);
  assert(list && !ext_foreign_toplevel_list_v1_add_listener(list, &events, NULL));
  puts("watching");
}

int main(void) {
  setbuf(stdout, NULL);
  struct wl_display *display = wl_display_connect(NULL);
  assert(display);
  static const struct wl_registry_listener events = {.global = global};
  wl_registry_add_listener(wl_display_get_registry(display), &events, NULL);
  while (wl_display_dispatch(display) >= 0) {}
  return 0;
}
