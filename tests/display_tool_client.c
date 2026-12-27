/* A display tool like wlr-randr, through wlr-output-management. It prints what
 * it learns about each display. Lines on stdin:
 *   apply|test NAME off|on [mode W H R] [pos X Y] [scale S] [turn N] [vrr] ; NAME ...
 *   stale NAME ...   applies with an old serial
 *   sync
 * "sync" follows once everything before was answered. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wayland-client.h>

#include "wlr-output-management-client-protocol.h"

struct mode {
  struct zwlr_output_mode_v1 *proxy;
  int width, height, refresh;
  struct mode *next;
};
struct head {
  struct zwlr_output_head_v1 *proxy;
  char name[64];
  struct mode *modes;
  struct head *next;
};
static struct zwlr_output_manager_v1 *manager;
static struct head *heads;
static uint32_t serial;
static int answered;

static void size(void *data, struct zwlr_output_mode_v1 *m, int32_t w, int32_t h) { (void)m; ((struct mode *)data)->width = w; ((struct mode *)data)->height = h; }
static void refresh(void *data, struct zwlr_output_mode_v1 *m, int32_t rate) { (void)m; ((struct mode *)data)->refresh = rate; }
static void preferred(void *d, struct zwlr_output_mode_v1 *m) { (void)d, (void)m; }
static void mode_finished(void *data, struct zwlr_output_mode_v1 *m) { zwlr_output_mode_v1_release(m); ((struct mode *)data)->proxy = NULL; }
static const struct zwlr_output_mode_v1_listener mode_events = {size, refresh, preferred, mode_finished};

static void name(void *data, struct zwlr_output_head_v1 *h, const char *text) { (void)h; snprintf(((struct head *)data)->name, 64, "%s", text); printf("head %s\n", text); }
#define TEXT(what) static void what(void *data, struct zwlr_output_head_v1 *h, const char *text) { (void)h; printf(#what " %s %s\n", ((struct head *)data)->name, text); }
TEXT(description)
TEXT(make)
TEXT(model)
TEXT(serial_number)
static void physical(void *d, struct zwlr_output_head_v1 *h, int32_t w, int32_t t) { (void)d, (void)h, (void)w, (void)t; }
static void mode(void *data, struct zwlr_output_head_v1 *h, struct zwlr_output_mode_v1 *proxy) {
  (void)h;
  struct head *head = data;
  struct mode *new = calloc(1, sizeof(*new));
  assert(new);
  new->proxy = proxy;
  new->next = head->modes;
  head->modes = new;
  zwlr_output_mode_v1_add_listener(proxy, &mode_events, new);
}
static void enabled(void *data, struct zwlr_output_head_v1 *h, int32_t on) { (void)h; printf("enabled %s %d\n", ((struct head *)data)->name, on); }
static void current(void *data, struct zwlr_output_head_v1 *h, struct zwlr_output_mode_v1 *proxy) {
  (void)h;
  struct mode *now = zwlr_output_mode_v1_get_user_data(proxy);
  printf("mode %s %d %d %d\n", ((struct head *)data)->name, now->width, now->height, now->refresh);
}
static void position(void *data, struct zwlr_output_head_v1 *h, int32_t x, int32_t y) { (void)h; printf("position %s %d %d\n", ((struct head *)data)->name, x, y); }
static void transform(void *data, struct zwlr_output_head_v1 *h, int32_t t) { (void)h; printf("transform %s %d\n", ((struct head *)data)->name, t); }
static void scale(void *data, struct zwlr_output_head_v1 *h, wl_fixed_t s) { (void)h; printf("scale %s %.3f\n", ((struct head *)data)->name, wl_fixed_to_double(s)); }
static void head_finished(void *data, struct zwlr_output_head_v1 *h) {
  struct head *head = data;
  printf("finished %s\n", head->name);
  for (struct head **link = &heads; *link; link = &(*link)->next) if (*link == head) { *link = head->next; break; }
  zwlr_output_head_v1_release(h);
}
static void vrr(void *data, struct zwlr_output_head_v1 *h, uint32_t on) { (void)h; printf("vrr %s %u\n", ((struct head *)data)->name, on); }
static const struct zwlr_output_head_v1_listener head_events = {name, description, physical, mode, enabled, current, position, transform, scale, head_finished, make, model, serial_number, vrr};

static void new_head(void *data, struct zwlr_output_manager_v1 *m, struct zwlr_output_head_v1 *proxy) {
  (void)data, (void)m;
  struct head *head = calloc(1, sizeof(*head));
  assert(head);
  head->proxy = proxy;
  head->next = heads;
  heads = head;
  zwlr_output_head_v1_add_listener(proxy, &head_events, head);
}
static void done(void *data, struct zwlr_output_manager_v1 *m, uint32_t now) { (void)data, (void)m; serial = now; puts("done"); }
static void finished(void *data, struct zwlr_output_manager_v1 *m) { (void)data, (void)m; }
static const struct zwlr_output_manager_v1_listener manager_events = {new_head, done, finished};

static void succeeded(void *d, struct zwlr_output_configuration_v1 *c) { (void)d, (void)c; answered = 1; puts("succeeded"); }
static void failed(void *d, struct zwlr_output_configuration_v1 *c) { (void)d, (void)c; answered = 1; puts("failed"); }
static void cancelled(void *d, struct zwlr_output_configuration_v1 *c) { (void)d, (void)c; answered = 1; puts("cancelled"); }
static const struct zwlr_output_configuration_v1_listener answers = {succeeded, failed, cancelled};

static void global(void *data, struct wl_registry *registry, uint32_t id, const char *interface, uint32_t version) {
  (void)data;
  if (strcmp(interface, zwlr_output_manager_v1_interface.name)) return;
  assert(version == 4);
  manager = wl_registry_bind(registry, id, &zwlr_output_manager_v1_interface, 4);
  zwlr_output_manager_v1_add_listener(manager, &manager_events, NULL);
}
static void global_remove(void *data, struct wl_registry *registry, uint32_t id) { (void)data, (void)registry, (void)id; }
static const struct wl_registry_listener registry_events = {global, global_remove};

static int number(void) {
  char *word = strtok(NULL, " \n");
  assert(word);
  return atoi(word);
}

static void configure(struct wl_display *display, char *verb) {
  struct zwlr_output_configuration_v1 *wanted = zwlr_output_manager_v1_create_configuration(manager, strcmp(verb, "stale") ? serial : serial - 1);
  zwlr_output_configuration_v1_add_listener(wanted, &answers, NULL);
  for (char *word = strtok(NULL, " \n"); word;) {
    struct head *head = heads;
    while (head && strcmp(head->name, word)) head = head->next;
    assert(head);
    word = strtok(NULL, " \n");
    assert(word);
    if (!strcmp(word, "off")) {
      zwlr_output_configuration_v1_disable_head(wanted, head->proxy);
      word = strtok(NULL, " \n");
    } else {
      struct zwlr_output_configuration_head_v1 *change = zwlr_output_configuration_v1_enable_head(wanted, head->proxy);
      for (word = strtok(NULL, " \n"); word && *word != ';'; word = strtok(NULL, " \n")) {
        if (!strcmp(word, "mode")) {
          int w = number(), h = number(), r = number();
          struct mode *found = head->modes;
          while (found && (!found->proxy || found->width != w || found->height != h || found->refresh != r)) found = found->next;
          if (found) zwlr_output_configuration_head_v1_set_mode(change, found->proxy);
          else zwlr_output_configuration_head_v1_set_custom_mode(change, w, h, r);
        } else if (!strcmp(word, "pos")) {
          int x = number();
          zwlr_output_configuration_head_v1_set_position(change, x, number());
        } else if (!strcmp(word, "scale")) {
          zwlr_output_configuration_head_v1_set_scale(change, wl_fixed_from_double(atof(strtok(NULL, " \n"))));
        } else if (!strcmp(word, "turn")) {
          zwlr_output_configuration_head_v1_set_transform(change, number());
        } else {
          assert(!strcmp(word, "vrr"));
          zwlr_output_configuration_head_v1_set_adaptive_sync(change, ZWLR_OUTPUT_HEAD_V1_ADAPTIVE_SYNC_STATE_ENABLED);
        }
      }
    }
    if (word && *word == ';') word = strtok(NULL, " \n");
  }
  if (strcmp(verb, "test")) zwlr_output_configuration_v1_apply(wanted);
  else zwlr_output_configuration_v1_test(wanted);
  answered = 0;
  while (!answered) assert(wl_display_dispatch(display) >= 0);
  zwlr_output_configuration_v1_destroy(wanted);
}

int main(void) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  struct wl_display *display = wl_display_connect(NULL);
  assert(display);
  wl_registry_add_listener(wl_display_get_registry(display), &registry_events, NULL);
  wl_display_roundtrip(display);
  assert(manager);
  char line[512];
  for (;;) {
    if (wl_display_roundtrip(display) < 0) return 1;
    puts("sync");
    if (!fgets(line, sizeof(line), stdin)) return 0;
    char *verb = strtok(line, " \n");
    if (verb && strcmp(verb, "sync")) configure(display, verb);
  }
}
