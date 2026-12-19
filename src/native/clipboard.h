#pragma once
#include <stdbool.h>
#include <wayland-server-core.h>

struct seat;
struct clipboard {
  struct seat *seat;
  struct wl_client *focus;
  struct selection_source *source;
  struct wl_list devices, offers;
};

bool clipboard_init(struct clipboard *clipboard, struct seat *seat, struct wl_display *display);
void clipboard_focus(struct clipboard *clipboard, struct wl_client *client);
