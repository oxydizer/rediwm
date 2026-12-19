#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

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
  void (*key)(void *context, uint32_t key, bool pressed);
  void (*blur)(void *context);
};

int run_nested(const char *parent, const char *socket, const struct desktop_host *host);

uint64_t desktop_newest_window(void *server);
bool desktop_window_appeared(void *server, int32_t pid, const uint8_t *app_id, size_t length, uint64_t after);
