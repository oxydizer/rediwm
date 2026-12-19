#pragma once
#include <pixman.h>
#include <stdbool.h>
#include <wayland-server-core.h>

enum { WIDTH = 320, HEIGHT = 240, MAX_SIDE = 4096 };
struct server {
  struct wl_display *display;
  struct wl_list surfaces;
  pixman_image_t *output;
  const char *socket;
  char path[128], temporary[128];
  int failed;
  struct nested *nested;
  bool (*publish)(struct server *);
};

void ready(struct server *server);
void repaint(struct server *server);
int run_server(const char *socket, struct nested *nested,
               bool (*start)(struct server *), void (*finish)(struct nested *));
