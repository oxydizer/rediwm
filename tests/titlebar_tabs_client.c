// rediwm_titlebar_tabs_v1 peer driven by always_on_top_protocol.py and
// tab_groups.py: binds the manager at the version given as argv[2], prints
// each always_on_top event as "on_top N", asks for a change on "set N" and
// publishes a one-tab strip on "publish TITLE".
//
// "tabs T1 T2 ..." publishes a detachable strip of several tabs instead, and
// then behaves like an app with tabs in several windows: `select` selects,
// `tear_off` moves the tab into a new window (titled "APP_ID #N", its strip
// committed before its first buffer, as the apps do), and `drop_on` moves it
// into the target strip, closing a window left without tabs. Every commit
// prints "strip W ID:TITLE ... sel ID", W being 0 for the first window.
#define main zoom_fixture_main
#include "zoom_client.c"
#undef main
#include "rediwm-titlebar-tabs-v1-client-protocol.h"
#include <poll.h>

static struct rediwm_titlebar_tabs_manager_v1 *tabs_manager;
static uint32_t wanted_version = 5;

#define MAX_WINDOWS 8
#define MAX_TABS 16
struct tab { uint32_t id; char title[64]; };
struct window {
  int number, used, w, h;
  struct wl_surface *surface;  // the first window's are zoom_client.c's
  struct xdg_surface *xdg;
  struct xdg_toplevel *top;
  struct zxdg_toplevel_decoration_v1 *decoration;
  struct rediwm_titlebar_tabs_v1 *strip;
  struct tab tabs[MAX_TABS];
  int count;
  uint32_t selected;
};
static struct window windows[MAX_WINDOWS];
static int next_number = 1;
static uint32_t next_id = 100;

static void publish_window(struct window *win) {
  printf("strip %d", win->number);
  for (int i = 0; i < win->count; i++) {
    rediwm_titlebar_tabs_v1_add_tab(win->strip, win->tabs[i].id, win->tabs[i].title, NULL, 0);
    printf(" %u:%s", win->tabs[i].id, win->tabs[i].title);
  }
  if (win->count) rediwm_titlebar_tabs_v1_set_selected(win->strip, win->selected);
  rediwm_titlebar_tabs_v1_commit(win->strip);
  printf(" sel %u\n", win->selected);
}

static struct window *window_of(struct rediwm_titlebar_tabs_v1 *s) {
  for (int i = 0; i < MAX_WINDOWS; i++)
    if (windows[i].used && windows[i].strip == s) return &windows[i];
  return NULL;
}

static int tab_index(struct window *win, uint32_t id) {
  for (int i = 0; i < win->count; i++)
    if (win->tabs[i].id == id) return i;
  return -1;
}

// Takes tab `at` out of `win`; selects a neighbor if it was selected.
static struct tab take_tab(struct window *win, int at) {
  struct tab taken = win->tabs[at];
  memmove(&win->tabs[at], &win->tabs[at + 1], (size_t)(win->count - at - 1) * sizeof(struct tab));
  win->count--;
  if (win->selected == taken.id && win->count) win->selected = win->tabs[at < win->count ? at : win->count - 1].id;
  return taken;
}

static void put_tab(struct window *win, int at, struct tab tab) {
  if (at > win->count) at = win->count;
  memmove(&win->tabs[at + 1], &win->tabs[at], (size_t)(win->count - at) * sizeof(struct tab));
  win->tabs[at] = tab;
  win->count++;
  win->selected = tab.id;
}

static void close_window(struct window *win) {
  if (win->number == 0) exit(0);
  rediwm_titlebar_tabs_v1_destroy(win->strip);
  if (win->decoration) zxdg_toplevel_decoration_v1_destroy(win->decoration);
  xdg_toplevel_destroy(win->top);
  xdg_surface_destroy(win->xdg);
  wl_surface_destroy(win->surface);
  printf("closed %d\n", win->number);
  win->used = 0;
}

static void on_select(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t id) {
  (void)d;
  struct window *win = window_of(s);
  if (!win || tab_index(win, id) < 0 || !win->count) return;
  win->selected = id;
  publish_window(win);
}
static void ignore_id(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t id) { (void)d; (void)s; (void)id; }
static void ignore_new_tab(void *d, struct rediwm_titlebar_tabs_v1 *s) { (void)d; (void)s; }
static void ignore_move(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t id, uint32_t index) {
  (void)d; (void)s; (void)id; (void)index;
}
static void ignore_leading(void *d, struct rediwm_titlebar_tabs_v1 *s, int32_t x, int32_t y, int32_t w, int32_t h) {
  (void)d; (void)s; (void)x; (void)y; (void)w; (void)h;
}
static void on_top(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t enabled) {
  (void)d; (void)s;
  printf("on_top %u\n", enabled);
}

static void extra_configure(void *data, struct xdg_surface *s, uint32_t serial) {
  struct window *win = data;
  xdg_surface_ack_configure(s, serial);
  paint(win->surface, win->w, win->h, 0xff336699);
  wl_surface_commit(win->surface);
}
static const struct xdg_surface_listener extra_surface_listener = {extra_configure};
static void extra_size(void *data, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *states) {
  struct window *win = data;
  (void)t; (void)states;
  if (w > 0) win->w = w;
  if (h > 0) win->h = h;
}
static void extra_close(void *data, struct xdg_toplevel *t) {
  (void)t;
  close_window(data);
}
static const struct xdg_toplevel_listener extra_top_listener = {
    .configure = extra_size, .close = extra_close, .configure_bounds = bounds, .wm_capabilities = capabilities};
static const struct rediwm_titlebar_tabs_v1_listener strip_listener;

// A window of its own for `tab`, as an app opens a torn-off tab.
static void open_window(struct tab tab) {
  struct window *win = NULL;
  for (int i = 1; i < MAX_WINDOWS; i++)
    if (!windows[i].used) { win = &windows[i]; break; }
  assert(win);
  *win = (struct window){.number = next_number++, .used = 1, .w = 400, .h = 260};
  win->surface = wl_compositor_create_surface(compositor);
  win->strip = rediwm_titlebar_tabs_manager_v1_get_titlebar_tabs(tabs_manager, win->surface);
  rediwm_titlebar_tabs_v1_add_listener(win->strip, &strip_listener, NULL);
  rediwm_titlebar_tabs_v1_set_detachable(win->strip, 1);
  win->xdg = xdg_wm_base_get_xdg_surface(wm, win->surface);
  xdg_surface_add_listener(win->xdg, &extra_surface_listener, win);
  win->top = xdg_surface_get_toplevel(win->xdg);
  xdg_toplevel_add_listener(win->top, &extra_top_listener, win);
  char name[128];
  snprintf(name, sizeof name, "%s #%d", app_id, win->number);
  xdg_toplevel_set_title(win->top, name);
  xdg_toplevel_set_app_id(win->top, app_id);
  if (decoration_manager) {
    win->decoration = zxdg_decoration_manager_v1_get_toplevel_decoration(decoration_manager, win->top);
    zxdg_toplevel_decoration_v1_set_mode(win->decoration, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
  }
  put_tab(win, 0, tab);
  // The strip goes first, so the window has its tab when it maps.
  publish_window(win);
  wl_surface_commit(win->surface);
  printf("opened %d\n", win->number);
}

static void on_tear_off(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t id, int32_t x, int32_t y) {
  (void)d;
  struct window *win = window_of(s);
  int at = win ? tab_index(win, id) : -1;
  printf("tear_off %u %d %d\n", id, x, y);
  if (at < 0 || win->count < 2) return;
  struct tab tab = take_tab(win, at);
  publish_window(win);
  open_window(tab);
}
static void on_drop_on(void *d, struct rediwm_titlebar_tabs_v1 *s, uint32_t id,
                       struct rediwm_titlebar_tabs_v1 *target, uint32_t index) {
  (void)d;
  struct window *from = window_of(s), *to = window_of(target);
  int at = from ? tab_index(from, id) : -1;
  printf("drop_on %u %d %u\n", id, to ? to->number : -1, index);
  if (at < 0 || !to || to == from || to->count >= MAX_TABS) return;
  put_tab(to, (int)index, take_tab(from, at));
  publish_window(to);
  if (from->count) publish_window(from); else close_window(from);
}
static const struct rediwm_titlebar_tabs_v1_listener strip_listener = {
  .select = on_select,
  .close = ignore_id,
  .new_tab = ignore_new_tab,
  .move = ignore_move,
  .tear_off = on_tear_off,
  .drop_on = on_drop_on,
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

// Hold a size configure for the first surface, without blocking roundtrips.
static int hold_size, painted_w, painted_h, held_w, held_h;
static uint32_t held_serial;
static void holdable_configure(void *data, struct xdg_surface *xs, uint32_t serial) {
  if (hold_size && painted_w > 0 && (width != painted_w || height != painted_h)) {
    held_serial = serial;
    held_w = width;
    held_h = height;
    printf("held_size %u %d %d\n", serial, width, height);
    return;
  }
  held_serial = 0;  // This configure supersedes the held serial.
  configured(data, xs, serial);
  painted_w = width;
  painted_h = height;
}

static const struct xdg_surface_listener holdable_listener = {holdable_configure};

static void command(char *line) {
  unsigned enabled;
  struct window *first = &windows[0];
  if (sscanf(line, "set %u", &enabled) == 1) {
    rediwm_titlebar_tabs_v1_set_always_on_top(first->strip, enabled);
  } else if (!strcmp(line, "hold-size")) {
    hold_size = 1;
    held_serial = 0;
    held_w = held_h = 0;
  } else if (!strcmp(line, "ack-held-size")) {
    assert(held_serial);
    xdg_surface_ack_configure(xdg, held_serial);
    held_serial = 0;
    wl_surface_commit(surface);  // ACK only, keep the existing buffer.
  } else if (!strcmp(line, "release-held-size")) {
    assert(held_w > 0 && held_h > 0);
    hold_size = 0;
    if (held_serial) xdg_surface_ack_configure(xdg, held_serial);
    width = painted_w = held_w;
    height = painted_h = held_h;
    held_serial = 0;
    paint(surface, width, height, test_fill);
    wl_surface_commit(surface);
  } else if (!strncmp(line, "publish ", 8)) {
    // One tab titled by the rest of the line, as an app with one tab shows it.
    rediwm_titlebar_tabs_v1_add_tab(first->strip, 1, line + 8, NULL, 0);
    rediwm_titlebar_tabs_v1_set_selected(first->strip, 1);
    rediwm_titlebar_tabs_v1_commit(first->strip);
  } else if (!strncmp(line, "tabs ", 5)) {
    rediwm_titlebar_tabs_v1_set_detachable(first->strip, 1);
    first->count = 0;
    // Split a copy: `line` is echoed whole in the ack.
    char titles[1024];
    snprintf(titles, sizeof titles, "%s", line + 5);
    for (char *title = strtok(titles, " "); title; title = strtok(NULL, " ")) {
      assert(first->count < MAX_TABS);
      struct tab tab = {.id = next_id++};
      snprintf(tab.title, sizeof tab.title, "%s", title);
      first->tabs[first->count++] = tab;
    }
    assert(first->count);
    first->selected = first->tabs[0].id;
    publish_window(first);
  } else if (!strcmp(line, "cycle-shortcut")) {
    rediwm_titlebar_tabs_v1_set_cycle_shortcut(first->strip, 1);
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
  struct window *first = &windows[0];
  *first = (struct window){.number = 0, .used = 1, .surface = surface};
  first->strip = rediwm_titlebar_tabs_manager_v1_get_titlebar_tabs(tabs_manager, surface);
  rediwm_titlebar_tabs_v1_add_listener(first->strip, &strip_listener, NULL);
  printf("bound %u\n", rediwm_titlebar_tabs_v1_get_version(first->strip));
  xdg = xdg_wm_base_get_xdg_surface(wm, surface); xdg_surface_add_listener(xdg, &holdable_listener, NULL);
  toplevel = xdg_surface_get_toplevel(xdg); xdg_toplevel_add_listener(toplevel, &top_listener, NULL);
  first->xdg = xdg;
  first->top = toplevel;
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
