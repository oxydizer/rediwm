#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

enum desktop_shortcut { SHORTCUT_NONE, SHORTCUT_NEXT, SHORTCUT_PREVIOUS, SHORTCUT_CLOSE };

struct panel_box {
  int x, y, width, height;
  int menu_x, menu_y, menu_width, menu_height;
  int work_x, work_y, work_width, work_height;
};

struct desktop_window {
  uint64_t id;
  const char *title, *app_id;
  bool active, minimized;
};

// The host retains its App and worker until the Wayland loop returns.
struct desktop_host {
  void *context;
  int (*start)(void *context, void *loop, void *server);
  void (*stop)(void *context);
  bool (*step)(void *context, int width, int height, bool wake, int *delay);
  bool (*paint)(void *context, uint32_t *pixels);
  void (*motion)(void *context, double x, double y, bool inside);
  void (*button)(void *context, uint32_t code, bool pressed);
  void (*keymap)(void *context, int fd, uint32_t size);
  void (*modifiers)(void *context, uint32_t depressed, uint32_t latched, uint32_t locked, uint32_t group);
  void (*repeat)(void *context, int rate, int delay);
  int (*shortcut)(void *context, uint32_t key);
  void (*key)(void *context, uint32_t key, bool pressed);
  void (*blur)(void *context);
  bool (*panel_step)(void *context, int width, int height, uint64_t revision,
                     struct panel_box *box, int *delay);
  void (*panel_visibility)(void *context, bool visible);
  bool (*panel_paint)(void *context, uint32_t *pixels);
  bool (*menu_open)(void *context);
  bool (*menu_paint)(void *context, uint32_t *pixels);
  bool (*panel_motion)(void *context, double x, double y, bool inside, bool *changed);
  uint64_t (*panel_button)(void *context, uint32_t code, bool pressed);
  void (*bind)(void *context, void *registry, uint32_t name, const char *interface, uint32_t version);
  void (*attach)(void *context, void *surface);
  void (*unbind)(void *context);
};

int run_kms(int fd, const char *path, const char *socket, const struct desktop_host *host);
int run_nested(const char *parent, const char *socket, const struct desktop_host *host);

uint64_t desktop_newest_window(void *server);
bool desktop_window_appeared(void *server, int32_t pid, const uint8_t *app_id, size_t length, uint64_t after);

// Window strings are borrowed for the duration of the synchronous layout pass.
size_t desktop_windows(void *server, struct desktop_window *out, size_t capacity);
