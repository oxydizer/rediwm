// rediwm_titlebar_tabs_v1 peer driven by always_on_top_protocol.py and
// tab_groups.py: binds the manager at the version given as argv[2], prints
// each always_on_top event as "on_top N", asks for a change on "set N" and
// publishes a one-tab strip on "publish TITLE".
#define main zoom_fixture_main
#include "zoom_client.c"
#undef main
#include "rediwm-titlebar-tabs-v1-client-protocol.h"
#include <poll.h>

static struct rediwm_titlebar_tabs_manager_v1 *tabs_manager;
static struct rediwm_titlebar_tabs_v1 *strip;
static uint32_t wanted_version = 5;

static void ignore_id(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t id) { (void)d; (void)s; (void)id; }
static void ignore_new_tab(void *d, struct rediwm_titlebar_tabs_v1 *s) { (void)d; (void)s; }
static void ignore_move(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t id, uint32_t index) {
  (void)d; (void)s; (void)id; (void)index;
}
static void ignore_tear_off(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t id, int32_t x, int32_t y) {
  (void)d; (void)s; (void)id; (void)x; (void)y;
}
static void ignore_drop_on(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t id,
                           struct rediwm_titlebar_tabs_v1 *target, uint32_t index) {
  (void)d; (void)s; (void)id; (void)target; (void)index;
}
static void ignore_leading(void *d, struct rediwm_titlebar_tabs_v1 *s, int32_t x, int32_t y, int32_t w, int32_t h) {
  (void)d; (void)s; (void)x; (void)y; (void)w; (void)h;
}
static void on_top(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t enabled) {
  (void)d; (void)s;
  printf("on_top %u\n", enabled);
}
static const struct rediwm_titlebar_tabs_v1_listener strip_listener = {
  .select = ignore_id,
  .close = ignore_id,
  .new_tab = ignore_new_tab,
  .move = ignore_move,
  .tear_off = ignore_tear_off,
  .drop_on = ignore_drop_on,
  .leading_activated = ignore_leading,
  .always_on_top = on_top,
};

static void tabs_global(void *d, struct wl_registry *r, uint32_t id, const char *iface, uint32_t version) {
  if (!strcmp(iface, "rediwm_titlebar_tabs_manager_v1")) {
    printf("global %s %u\n", iface, version);
    tabs_manager = wl_registry_bind(r, id, &rediwm_titlebar_tabs_manager_v1_interface,
                                    version < wanted_version ? version : wanted_version);
  } else global(d, r, id, iface, version);
}
static const struct wl_registry_listener tabs_registry = {tabs_global, removed};

static void command(char *line) {
  unsigned enabled;
  if (sscanf(line, "set %u", &enabled) == 1) {
    rediwm_titlebar_tabs_v1_set_always_on_top(strip, enabled);
  } else if (!strncmp(line, "publish ", 8)) {
    // One tab titled by the rest of the line, as an app with one tab shows it.
    rediwm_titlebar_tabs_v1_add_tab(strip, 1, line + 8, NULL, 0);
    rediwm_titlebar_tabs_v1_set_selected(strip, 1);
    rediwm_titlebar_tabs_v1_commit(strip);
  } else if (strcmp(line, "sync")) {
    fprintf(stderr, "Unknown command: %s\n", line);
    abort();
  }
  assert(wl_display_roundtrip(display) >= 0);
  printf("ack %s\n", line);
}

int main(int argc, char **argv) {
  setbuf(stdout, NULL);
  app_id = argc > 1 ? argv[1] : "rediwm.titlebar-tabs";
  if (argc > 2) wanted_version = (uint32_t)atoi(argv[2]);
  display = wl_display_connect(NULL); assert(display);
  wl_registry_add_listener(wl_display_get_registry(display), &tabs_registry, NULL);
  assert(wl_display_roundtrip(display) >= 0);
  assert(wl_display_roundtrip(display) >= 0);
  assert(tabs_manager);
  surface = wl_compositor_create_surface(compositor);
  // Before the shell role, as the apps do.
  strip = rediwm_titlebar_tabs_manager_v1_get_titlebar_tabs(tabs_manager, surface);
  rediwm_titlebar_tabs_v1_add_listener(strip, &strip_listener, NULL);
  printf("bound %u\n", rediwm_titlebar_tabs_v1_get_version(strip));
  xdg = xdg_wm_base_get_xdg_surface(wm, surface); xdg_surface_add_listener(xdg, &xdg_listener, NULL);
  toplevel = xdg_surface_get_toplevel(xdg); xdg_toplevel_add_listener(toplevel, &top_listener, NULL);
  xdg_toplevel_set_title(toplevel, app_id); xdg_toplevel_set_app_id(toplevel, app_id);
  wl_surface_commit(surface);
  puts("ready");
  struct pollfd fds[2] = {{.fd = wl_display_get_fd(display), .events = POLLIN}, {.fd = STDIN_FILENO, .events = POLLIN}};
  char line[1024]; size_t used = 0;
  while (1) {
    assert(wl_display_dispatch_pending(display) >= 0);
    wl_display_flush(display);
    if (poll(fds, 2, -1) < 0) break;
    if (fds[0].revents & POLLIN) { if (wl_display_dispatch(display) < 0) break; }
    if (fds[1].revents & POLLIN) {
      char ch; if (read(STDIN_FILENO, &ch, 1) != 1) break;
      if (ch == '\n') { line[used] = 0; command(line); used = 0; }
      else { assert(used + 1 < sizeof(line)); line[used++] = ch; }
    }
    if (fds[1].revents & POLLHUP) break;
  }
  wl_display_disconnect(display);
  return 0;
}
