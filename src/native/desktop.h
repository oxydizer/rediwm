#pragma once
#include <stdbool.h>
#include <stdint.h>

// The host retains its App and worker until the Wayland loop returns.
struct desktop_host {
  void *context;
  int (*start)(void *context);
  bool (*step)(void *context, int width, int height, bool wake, int *delay);
  bool (*paint)(void *context, uint32_t *pixels);
  void (*motion)(void *context, double x, double y, bool inside);
};

int run_nested(const char *parent, const char *socket, const struct desktop_host *host);
