/* A pointer without hardware, as remote control has it. Each line on stdin is
 * one request and its frame, and "ok" answers it once the compositor has seen
 * it. "collect" is a wheel without the frame, and "frame" that alone. "create"
 * starts over with a display, even one that went away. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wayland-client.h>

#include "wlr-virtual-pointer-client-protocol.h"

struct output {
  struct wl_output *proxy;
  char name[64];
  struct output *next;
};
static struct output *outputs;
static struct zwlr_virtual_pointer_manager_v1 *manager;

static void geometry(void *d, struct wl_output *o, int32_t x, int32_t y, int32_t w, int32_t h, int32_t s, const char *a, const char *b, int32_t t) {
  (void)d, (void)o, (void)x, (void)y, (void)w, (void)h, (void)s, (void)a, (void)b, (void)t;
}
static void mode(void *d, struct wl_output *o, uint32_t f, int32_t w, int32_t h, int32_t r) { (void)d, (void)o, (void)f, (void)w, (void)h, (void)r; }
static void done(void *d, struct wl_output *o) { (void)d, (void)o; }
static void scale(void *d, struct wl_output *o, int32_t f) { (void)d, (void)o, (void)f; }
static void called(void *data, struct wl_output *proxy, const char *text) {
  (void)proxy;
  struct output *output = data;
  snprintf(output->name, sizeof(output->name), "%s", text);
}
static void description(void *d, struct wl_output *o, const char *t) { (void)d, (void)o, (void)t; }
static const struct wl_output_listener output_events = {geometry, mode, done, scale, called, description};

static void global(void *data, struct wl_registry *registry, uint32_t id, const char *interface, uint32_t version) {
  (void)data;
  if (!strcmp(interface, wl_output_interface.name)) {
    struct output *output = calloc(1, sizeof(*output));
    assert(output && version >= 4);
    output->proxy = wl_registry_bind(registry, id, &wl_output_interface, 4);
    output->next = outputs;
    outputs = output;
    wl_output_add_listener(output->proxy, &output_events, output);
  } else if (!strcmp(interface, zwlr_virtual_pointer_manager_v1_interface.name)) {
    assert(version == 2);
    manager = wl_registry_bind(registry, id, &zwlr_virtual_pointer_manager_v1_interface, 2);
  }
}
static void global_remove(void *data, struct wl_registry *registry, uint32_t id) { (void)data, (void)registry, (void)id; }
static const struct wl_registry_listener registry_events = {global, global_remove};

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  struct wl_display *display = wl_display_connect(NULL);
  assert(display);
  wl_registry_add_listener(wl_display_get_registry(display), &registry_events, NULL);
  wl_display_roundtrip(display);
  wl_display_roundtrip(display);
  if (!manager) return puts("no manager"), 0;
  struct wl_output *target = NULL;
  for (struct output *output = outputs; output && argc > 1; output = output->next)
    if (!strcmp(output->name, argv[1])) target = output->proxy;
  struct zwlr_virtual_pointer_v1 *pointer = argc > 1
      ? zwlr_virtual_pointer_manager_v1_create_virtual_pointer_with_output(manager, NULL, target)
      : zwlr_virtual_pointer_manager_v1_create_virtual_pointer(manager, NULL);
  char line[128];
  for (uint32_t time = 1;; time++) {
    if (wl_display_roundtrip(display) < 0) return 1;
    puts("ok");
    if (!fgets(line, sizeof(line), stdin)) return 0; /* whatever is still down */
    char verb[32] = "", name[64] = "";
    int a = 0, b = 0, c = 0, d = 0;
    sscanf(line, "%31s %d %d %d %d", verb, &a, &b, &c, &d);
    sscanf(line, "%*s %63s", name);
    if (!strcmp(verb, "create")) {
      zwlr_virtual_pointer_v1_destroy(pointer);
      for (struct output *output = outputs; output; output = output->next)
        if (!strcmp(output->name, name)) target = output->proxy; /* the oldest */
      pointer = zwlr_virtual_pointer_manager_v1_create_virtual_pointer_with_output(manager, NULL, target);
      continue;
    }
    if (!strcmp(verb, "collect")) {
      zwlr_virtual_pointer_v1_axis_discrete(pointer, time, WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_int(a), b);
      continue;
    }
    if (!strcmp(verb, "frame")) {
    } else if (!strcmp(verb, "axis")) zwlr_virtual_pointer_v1_axis(pointer, time, (uint32_t)a, wl_fixed_from_int(b));
    else if (!strcmp(verb, "move")) zwlr_virtual_pointer_v1_motion(pointer, time, wl_fixed_from_int(a), wl_fixed_from_int(b));
    else if (!strcmp(verb, "to")) zwlr_virtual_pointer_v1_motion_absolute(pointer, time, (uint32_t)a, (uint32_t)b, (uint32_t)c, (uint32_t)d);
    else if (!strcmp(verb, "button")) zwlr_virtual_pointer_v1_button(pointer, time, (uint32_t)a, (uint32_t)b);
    else if (!strcmp(verb, "wheel")) zwlr_virtual_pointer_v1_axis_discrete(pointer, time, WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_int(a), b);
    else assert(!"unknown request");
    zwlr_virtual_pointer_v1_frame(pointer);
  }
}
