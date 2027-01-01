// Rings xdg_system_bell_v1 as often as the first argument says.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wayland-client.h>
#include "xdg-system-bell-client-protocol.h"

static struct xdg_system_bell_v1 *bell;

static void global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
  (void)data; (void)version;
  if (strcmp(interface, "xdg_system_bell_v1") == 0) bell = wl_registry_bind(registry, name, &xdg_system_bell_v1_interface, 1);
}
static void global_remove(void *data, struct wl_registry *registry, uint32_t name) { (void)data; (void)registry; (void)name; }
static const struct wl_registry_listener listener = { global, global_remove };

int main(int argc, char **argv) {
  struct wl_display *display = wl_display_connect(NULL);
  if (!display || argc != 2) return 1;
  wl_registry_add_listener(wl_display_get_registry(display), &listener, NULL);
  if (wl_display_roundtrip(display) < 0 || !bell) return 2;
  for (int i = atoi(argv[1]); i > 0; i--) xdg_system_bell_v1_ring(bell, NULL);
  xdg_system_bell_v1_destroy(bell);
  int result = wl_display_roundtrip(display);
  wl_display_disconnect(display);
  return result < 0 ? 3 : 0;
}
