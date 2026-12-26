#pragma once
#include <stdbool.h>
#include <wayland-server-core.h>

struct desktop_host;
struct libinput_device;

struct direct_pointers {
  struct wl_list devices;
  const struct desktop_host *host;
};

void direct_pointers_init(struct direct_pointers *, const struct desktop_host *);
bool direct_pointer_added(struct direct_pointers *, struct libinput_device *);
void direct_pointer_removed(struct direct_pointers *, struct libinput_device *);
void direct_pointers_refresh(struct direct_pointers *);
void direct_pointers_finish(struct direct_pointers *);
