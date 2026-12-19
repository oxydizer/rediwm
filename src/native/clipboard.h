#pragma once
#include <stdbool.h>
#include <wayland-server-core.h>

// This seat's selection never leaves the nested display. Retain a short
// history because key release can precede a client's reply to the press.
enum { SELECTION_SERIALS = 32 };
struct clipboard {
  struct wl_client *focus;
  struct selection_source *source;
  struct wl_list devices, offers;
  uint32_t serials[SELECTION_SERIALS];
  unsigned next, count;
};

bool clipboard_init(struct clipboard *clipboard, struct wl_display *display);
void clipboard_focus(struct clipboard *clipboard, struct wl_client *client);
void clipboard_input(struct clipboard *clipboard, struct wl_resource *device, uint32_t serial);
