#pragma once
#include <stdbool.h>
#include <wayland-server-core.h>

struct seat;
struct clipboard {
  struct seat *seat;
  struct wl_client *focus;
  struct data_source *source;
  struct wl_list devices, offers;
};

struct data_source {
  struct clipboard *clipboard;
  struct wl_resource *resource;
  struct wl_array types;
  struct data_drag *transfer;
  uint32_t actions;
  bool used, actions_set;
};

struct wl_data_offer_interface;
struct wl_resource *source_offer(struct data_source *, struct wl_resource *,
                                 const struct wl_data_offer_interface *, void *, wl_resource_destroy_func_t);
bool source_advertised(struct data_source *, const char *mime);
void source_send(struct data_source *, const char *mime, int32_t fd);
bool clipboard_init(struct clipboard *clipboard, struct seat *seat, struct wl_display *display);
void clipboard_focus(struct clipboard *clipboard, struct wl_client *client);
