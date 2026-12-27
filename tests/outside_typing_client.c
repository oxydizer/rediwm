/* Both ends of typing from outside. "window" shows a window and prints the
 * text that its keys mean by the layout it was given. "keyboard" types without
 * hardware: each character of a line on stdin, through a layout made up for
 * it. "@down" leaves a key down and "@bad" sends a broken
 * layout. "@key <name>" types one key by its name, "@super <name>" with Super. "ok" answers each line once the compositor saw it. */
#define _GNU_SOURCE
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>
#include <xkbcommon/xkbcommon.h>

#include "virtual-keyboard-client-protocol.h"
#include "xdg-shell-client-protocol.h"

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct xdg_wm_base *wm;
static struct zwp_virtual_keyboard_manager_v1 *keyboards;
static struct xkb_context *context;
static struct xkb_keymap *map;
static struct xkb_state *state;
static struct wl_surface *surface;

static void keymap(void *d, struct wl_keyboard *k, uint32_t format, int fd, uint32_t size) {
  (void)d, (void)k;
  assert(format == WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1);
  char *text = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
  assert(text != MAP_FAILED);
  xkb_state_unref(state);
  xkb_keymap_unref(map);
  map = xkb_keymap_new_from_string(context, text, XKB_KEYMAP_FORMAT_TEXT_V1, 0);
  assert(map);
  state = xkb_state_new(map);
  munmap(text, size);
  close(fd);
  puts("layout");
}
static void enter(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *w, struct wl_array *a) { (void)d, (void)k, (void)s, (void)w, (void)a; puts("focus"); }
static void leave(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *w) { (void)d, (void)k, (void)s, (void)w; puts("blur"); }
static void key(void *d, struct wl_keyboard *k, uint32_t s, uint32_t t, uint32_t code, uint32_t pressed) {
  (void)d, (void)k, (void)s, (void)t;
  char text[16];
  xkb_state_key_get_utf8(state, code + 8, text, sizeof(text));
  printf("%s %s\n", pressed ? "typed" : "released", text);
}
static void modifiers(void *d, struct wl_keyboard *k, uint32_t s, uint32_t down, uint32_t latched, uint32_t locked, uint32_t group) {
  (void)d, (void)k, (void)s;
  xkb_state_update_mask(state, down, latched, locked, 0, 0, group);
}
static void repeat(void *d, struct wl_keyboard *k, int32_t r, int32_t w) { (void)d, (void)k, (void)r, (void)w; }
static const struct wl_keyboard_listener keyboard_events = {keymap, enter, leave, key, modifiers, repeat};

static struct wl_keyboard *hardware;
static void capabilities(void *d, struct wl_seat *s, uint32_t flags) {
  (void)d;
  if ((flags & WL_SEAT_CAPABILITY_KEYBOARD) && !hardware && surface) {
    hardware = wl_seat_get_keyboard(s);
    wl_keyboard_add_listener(hardware, &keyboard_events, NULL);
  }
}
static void seat_name(void *d, struct wl_seat *s, const char *n) { (void)d, (void)s, (void)n; }
static const struct wl_seat_listener seat_events = {capabilities, seat_name};
static void ping(void *d, struct xdg_wm_base *b, uint32_t s) { (void)d, xdg_wm_base_pong(b, s); }
static const struct xdg_wm_base_listener wm_events = {ping};

static void global(void *d, struct wl_registry *r, uint32_t id, const char *interface, uint32_t version) {
  (void)d, (void)version;
  if (!strcmp(interface, wl_compositor_interface.name)) compositor = wl_registry_bind(r, id, &wl_compositor_interface, 4);
  if (!strcmp(interface, wl_shm_interface.name)) shm = wl_registry_bind(r, id, &wl_shm_interface, 1);
  if (!strcmp(interface, wl_seat_interface.name)) seat = wl_registry_bind(r, id, &wl_seat_interface, 4);
  if (!strcmp(interface, zwp_virtual_keyboard_manager_v1_interface.name)) keyboards = wl_registry_bind(r, id, &zwp_virtual_keyboard_manager_v1_interface, 1);
  if (!strcmp(interface, xdg_wm_base_interface.name)) {
    wm = wl_registry_bind(r, id, &xdg_wm_base_interface, 1);
    xdg_wm_base_add_listener(wm, &wm_events, NULL);
  }
}
static void global_remove(void *d, struct wl_registry *r, uint32_t id) { (void)d, (void)r, (void)id; }
static const struct wl_registry_listener registry_events = {global, global_remove};

static int buffer_file(const void *data, size_t size) {
  int fd = memfd_create("outside-typing", MFD_CLOEXEC);
  assert(fd >= 0 && ftruncate(fd, (off_t)size) == 0);
  if (data) assert(pwrite(fd, data, size, 0) == (ssize_t)size);
  return fd;
}

static void configure(void *data, struct xdg_surface *shell, uint32_t serial) {
  struct wl_buffer *buffer = data;
  xdg_surface_ack_configure(shell, serial);
  wl_surface_attach(surface, buffer, 0, 0);
  wl_surface_commit(surface);
}
static const struct xdg_surface_listener shell_events = {configure};
static void size(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *s) { (void)d, (void)t, (void)w, (void)h, (void)s; }
static void closed(void *d, struct xdg_toplevel *t) { (void)d, (void)t, exit(0); }
static const struct xdg_toplevel_listener top_events = {.configure = size, .close = closed};

static int window(void) {
  surface = wl_compositor_create_surface(compositor);
  int fd = buffer_file(NULL, 300 * 200 * 4);
  struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, 300 * 200 * 4);
  struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, 300, 200, 1200, WL_SHM_FORMAT_XRGB8888);
  struct xdg_surface *shell = xdg_wm_base_get_xdg_surface(wm, surface);
  xdg_surface_add_listener(shell, &shell_events, buffer);
  struct xdg_toplevel *top = xdg_surface_get_toplevel(shell);
  xdg_toplevel_add_listener(top, &top_events, NULL);
  xdg_toplevel_set_app_id(top, "test.typing");
  wl_surface_commit(surface);
  wl_seat_add_listener(seat, &seat_events, NULL);
  while (wl_display_dispatch(display) >= 0) {}
  return 0;
}

static void layout(struct zwp_virtual_keyboard_v1 *keyboard, const char *text) {
  int fd = buffer_file(text, strlen(text) + 1);
  zwp_virtual_keyboard_v1_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, (uint32_t)strlen(text) + 1);
  close(fd);
}

static int keyboard(void) {
  assert(keyboards);
  struct zwp_virtual_keyboard_v1 *keyboard = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(keyboards, seat);
  char line[128];
  for (uint32_t time = 1;; time++) {
    if (wl_display_roundtrip(display) < 0) return 1;
    puts("ok");
    if (!fgets(line, sizeof(line), stdin)) return 0;
    line[strcspn(line, "\n")] = 0;
    if (!strcmp(line, "@bad")) {
      layout(keyboard, "xkb_keymap { nonsense");
      zwp_virtual_keyboard_v1_key(keyboard, time, 1, 1);
      zwp_virtual_keyboard_v1_key(keyboard, time, 1, 0);
      continue;
    }
    char name[64] = "";
    bool super = sscanf(line, "@super %63s", name) == 1;
    bool named = super || sscanf(line, "@key %63s", name) == 1;
    const char *text = named || !strcmp(line, "@down") ? "x" : line;
    char codes[2048] = "", symbols[2048] = "", whole[8192];
    unsigned count = 0;
    for (const char *at = text; *at; at++) {
      count++;
      sprintf(codes + strlen(codes), "<K%u> = %u;\n", count, count + 8);
      if (named) sprintf(symbols, "key <K%u> {[%s]};\n", count, name);
      else sprintf(symbols + strlen(symbols), "key <K%u> {[U%04X]};\n", count, (unsigned char)*at);
    }
    snprintf(whole, sizeof(whole), "xkb_keymap {\nxkb_keycodes \"t\" {\nminimum = 8;\nmaximum = %u;\n%s};\n"
        "xkb_types \"t\" { include \"complete\" };\nxkb_compatibility \"t\" { include \"complete\" };\n"
        "xkb_symbols \"t\" {\n%s};\n};\n", count + 9, codes, symbols);
    layout(keyboard, whole);
    if (super) zwp_virtual_keyboard_v1_modifiers(keyboard, 1u << 6, 0, 0, 0); /* Mod4 */
    for (uint32_t code = 1; code <= count; code++) {
      zwp_virtual_keyboard_v1_key(keyboard, time, code, WL_KEYBOARD_KEY_STATE_PRESSED);
      if (strcmp(line, "@down")) zwp_virtual_keyboard_v1_key(keyboard, time, code, WL_KEYBOARD_KEY_STATE_RELEASED);
    }
    if (super) zwp_virtual_keyboard_v1_modifiers(keyboard, 0, 0, 0, 0);
  }
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
  display = wl_display_connect(NULL);
  assert(argc == 2 && display && context);
  wl_registry_add_listener(wl_display_get_registry(display), &registry_events, NULL);
  wl_display_roundtrip(display);
  assert(compositor && shm && seat && wm);
  return !strcmp(argv[1], "window") ? window() : keyboard();
}
