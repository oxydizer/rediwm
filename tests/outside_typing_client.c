/* All ends of typing from outside. "window" shows a text field and prints what
 * its keys mean by the layout it was given. On stdin, "inhibit" asks for the
 * shell's shortcuts, "drop" gives them back and "hide" unmaps it. "method" is an input method that
 * prints the keys it gets and hands them on. "keyboard" types without
 * hardware: each character of a line on stdin, through a layout made up for
 * it. "ok" answers each line once the compositor saw it. Instead of text:
 *   @key NAME, @super NAME   one key by its name, with Super
 *   @down                    x, which stays down
 *   @raw CODE STATE          no new layout
 *   @mods DOWN LATCHED LOCKED GROUP
 *   @bad, @short, @pipe      layouts that are none */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <poll.h>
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
#include "input-method-client-protocol.h"
#include "text-input-client-protocol.h"
#include "shortcuts-inhibit-client-protocol.h"

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct xdg_wm_base *wm;
static struct zwp_virtual_keyboard_manager_v1 *keyboards;
static struct zwp_input_method_manager_v2 *methods;
static struct zwp_text_input_manager_v3 *fields;
static struct zwp_keyboard_shortcuts_inhibit_manager_v1 *shortcuts;
static struct zwp_keyboard_shortcuts_inhibitor_v1 *inhibitor;
/* Of the input method: its own, and one from before it was that. */
static struct zwp_virtual_keyboard_v1 *echo, *early;
static struct xkb_context *context;
static struct xkb_keymap *map;
static struct xkb_state *state;
static struct wl_surface *surface;

static void take_layout(uint32_t format, int fd, uint32_t size) {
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
static void keymap(void *d, struct wl_keyboard *k, uint32_t format, int fd, uint32_t size) {
  (void)d, (void)k;
  take_layout(format, fd, size);
}
static void enter(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *w, struct wl_array *a) { (void)d, (void)k, (void)s, (void)w, (void)a; puts("focus"); }
static void leave(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *w) { (void)d, (void)k, (void)s, (void)w; puts("blur"); }
static void key(void *d, struct wl_keyboard *k, uint32_t s, uint32_t t, uint32_t code, uint32_t pressed) {
  (void)d, (void)k, (void)s, (void)t;
  char text[16];
  xkb_state_key_get_utf8(state, code + 8, text, sizeof(text));
  printf("%s %s\n", pressed ? "typed" : "released", text);
}

static void field_enter(void *d, struct zwp_text_input_v3 *f, struct wl_surface *w) {
  (void)d, (void)w;
  zwp_text_input_v3_enable(f);
  zwp_text_input_v3_commit(f);
}
static void field_leave(void *d, struct zwp_text_input_v3 *f, struct wl_surface *w) {
  (void)d, (void)w;
  zwp_text_input_v3_disable(f);
  zwp_text_input_v3_commit(f);
}
static void field_preedit(void *d, struct zwp_text_input_v3 *f, const char *t, int32_t a, int32_t b) { (void)d, (void)f, (void)t, (void)a, (void)b; }
static void field_commit(void *d, struct zwp_text_input_v3 *f, const char *t) { (void)d, (void)f, (void)t; }
static void field_delete(void *d, struct zwp_text_input_v3 *f, uint32_t a, uint32_t b) { (void)d, (void)f, (void)a, (void)b; }
static void field_done(void *d, struct zwp_text_input_v3 *f, uint32_t s) { (void)d, (void)f, (void)s; }
/* The fixture binds the text-input manager at version 1. Named callbacks
 * also compile with newer generated headers, whose v2 events are not delivered. */
static const struct zwp_text_input_v3_listener field_events = {
  .enter = field_enter,
  .leave = field_leave,
  .preedit_string = field_preedit,
  .commit_string = field_commit,
  .delete_surrounding_text = field_delete,
  .done = field_done,
};

static void heard_layout(void *d, struct zwp_input_method_keyboard_grab_v2 *g, uint32_t format, int fd, uint32_t size) {
  (void)d, (void)g;
  zwp_virtual_keyboard_v1_keymap(echo, format, fd, size);
  zwp_virtual_keyboard_v1_keymap(early, format, fd, size);
  take_layout(format, fd, size);
}
static void heard(void *d, struct zwp_input_method_keyboard_grab_v2 *g, uint32_t s, uint32_t time, uint32_t code, uint32_t pressed) {
  (void)d, (void)g, (void)s;
  char text[16];
  xkb_state_key_get_utf8(state, code + 8, text, sizeof(text));
  printf("%s %s\n", pressed ? "heard" : "released", text);
  zwp_virtual_keyboard_v1_key(echo, time, code, pressed);
  zwp_virtual_keyboard_v1_key(early, time, code, pressed); /* back to us? */
}
static void heard_modifiers(void *d, struct zwp_input_method_keyboard_grab_v2 *g, uint32_t s, uint32_t down, uint32_t latched, uint32_t locked, uint32_t group) {
  (void)d, (void)g, (void)s;
  xkb_state_update_mask(state, down, latched, locked, 0, 0, group);
  zwp_virtual_keyboard_v1_modifiers(echo, down, latched, locked, group);
}
static void heard_repeat(void *d, struct zwp_input_method_keyboard_grab_v2 *g, int32_t r, int32_t w) { (void)d, (void)g, (void)r, (void)w; }
static const struct zwp_input_method_keyboard_grab_v2_listener grab_events = {heard_layout, heard, heard_modifiers, heard_repeat};
static void method_on(void *d, struct zwp_input_method_v2 *m) { (void)d, (void)m; puts("active"); }
static void method_off(void *d, struct zwp_input_method_v2 *m) { (void)d, (void)m; puts("inactive"); }
static void method_text(void *d, struct zwp_input_method_v2 *m, const char *t, uint32_t a, uint32_t b) { (void)d, (void)m, (void)t, (void)a, (void)b; }
static void method_cause(void *d, struct zwp_input_method_v2 *m, uint32_t a) { (void)d, (void)m, (void)a; }
static void method_content(void *d, struct zwp_input_method_v2 *m, uint32_t a, uint32_t b) { (void)d, (void)m, (void)a, (void)b; }
static void method_done(void *d, struct zwp_input_method_v2 *m) { (void)d, (void)m; }
static void method_none(void *d, struct zwp_input_method_v2 *m) { (void)d, (void)m; assert(!"another input method"); }
static const struct zwp_input_method_v2_listener method_events = {method_on, method_off, method_text, method_cause, method_content, method_done, method_none};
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
  if (!strcmp(interface, zwp_input_method_manager_v2_interface.name)) methods = wl_registry_bind(r, id, &zwp_input_method_manager_v2_interface, 1);
  if (!strcmp(interface, zwp_text_input_manager_v3_interface.name)) fields = wl_registry_bind(r, id, &zwp_text_input_manager_v3_interface, 1);
  if (!strcmp(interface, zwp_keyboard_shortcuts_inhibit_manager_v1_interface.name)) shortcuts = wl_registry_bind(r, id, &zwp_keyboard_shortcuts_inhibit_manager_v1_interface, 1);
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

static void granted(void *d, struct zwp_keyboard_shortcuts_inhibitor_v1 *i) { (void)d, (void)i; puts("shortcuts mine"); }
static void taken(void *d, struct zwp_keyboard_shortcuts_inhibitor_v1 *i) { (void)d, (void)i; puts("shortcuts lost"); }
static const struct zwp_keyboard_shortcuts_inhibitor_v1_listener inhibitor_events = {granted, taken};

static void order(const char *line) {
  if (!strcmp(line, "inhibit")) {
    if (!shortcuts) puts("no shortcuts");
    else {
      inhibitor = zwp_keyboard_shortcuts_inhibit_manager_v1_inhibit_shortcuts(shortcuts, surface, seat);
      zwp_keyboard_shortcuts_inhibitor_v1_add_listener(inhibitor, &inhibitor_events, NULL);
    }
  } else if (!strcmp(line, "drop")) {
    zwp_keyboard_shortcuts_inhibitor_v1_destroy(inhibitor);
  } else if (!strcmp(line, "hide")) {
    wl_surface_attach(surface, NULL, 0, 0);
    wl_surface_commit(surface);
  } else assert(!"unknown order");
}

static int serve(void) {
  struct pollfd ends[] = {{wl_display_get_fd(display), POLLIN, 0}, {STDIN_FILENO, POLLIN, 0}};
  char line[64];
  size_t used = 0;
  while (wl_display_flush(display) >= 0) {
    if (poll(ends, 2, -1) < 0 && errno != EINTR) return 1;
    if (ends[0].revents && wl_display_dispatch(display) < 0) break;
    if (ends[1].revents) {
      char byte;
      if (read(STDIN_FILENO, &byte, 1) != 1) ends[1].fd = -1;
      else if (byte != '\n') assert(used < sizeof(line) - 1), line[used++] = byte;
      else line[used] = 0, used = 0, order(line);
    }
  }
  const struct wl_interface *what = NULL;
  uint32_t id, code = wl_display_get_protocol_error(display, &what, &id);
  if (what) printf("error %s %u\n", what->name, code);
  return 0;
}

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
  zwp_text_input_v3_add_listener(zwp_text_input_manager_v3_get_text_input(fields, seat), &field_events, NULL);
  return serve();
}

static void layout(struct zwp_virtual_keyboard_v1 *keyboard, const char *text) {
  int fd = buffer_file(text, strlen(text) + 1);
  zwp_virtual_keyboard_v1_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, (uint32_t)strlen(text) + 1);
  close(fd);
}

static int method(void) {
  early = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(keyboards, seat);
  struct zwp_input_method_v2 *self = zwp_input_method_manager_v2_get_input_method(methods, seat);
  zwp_input_method_v2_add_listener(self, &method_events, NULL);
  echo = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(keyboards, seat);
  zwp_input_method_keyboard_grab_v2_add_listener(zwp_input_method_v2_grab_keyboard(self), &grab_events, NULL);
  while (wl_display_dispatch(display) >= 0) {}
  return 1;
}

static int keyboard(void) {
  if (!keyboards) return puts("no manager"), 0;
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
    unsigned v[4];
    if (!strcmp(line, "@short")) {
      int fd = buffer_file("xkb_keymap {", 12);
      zwp_virtual_keyboard_v1_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, 1 << 16);
      close(fd);
      continue;
    }
    if (!strcmp(line, "@pipe")) {
      int ends[2];
      assert(pipe(ends) == 0);
      zwp_virtual_keyboard_v1_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, ends[0], 100);
      close(ends[0]), close(ends[1]);
      continue;
    }
    if (sscanf(line, "@raw %u %u", v, v + 1) == 2) {
      zwp_virtual_keyboard_v1_key(keyboard, time, v[0], v[1]);
      continue;
    }
    if (sscanf(line, "@mods %u %u %u %u", v, v + 1, v + 2, v + 3) == 4) {
      zwp_virtual_keyboard_v1_modifiers(keyboard, v[0], v[1], v[2], v[3]);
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
      else sprintf(symbols + strlen(symbols), "key <K%u> {[U%04X, asterisk]};\n", count, (unsigned char)*at);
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
  return !strcmp(argv[1], "window") ? window() : !strcmp(argv[1], "method") ? method() : keyboard();
}
