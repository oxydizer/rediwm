#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <wayland-server-core.h>

struct seat;
struct clipboard {
  struct seat *seat;
  struct wl_client *focus;
  struct data_source *source;
  struct wl_list devices, offers, control_devices, control_offers;
  bool control_available;
  bool primary;
  uint32_t owner_serial;
  uint64_t revision;
  struct xselection *bridge;
  void (*changed)(struct clipboard *);
  void (*focus_changed)(struct clipboard *);
};

struct data_source {
  struct clipboard *clipboard;
  struct wl_resource *resource;
  struct wl_array types;
  struct data_drag *transfer;
  void (*receive)(struct data_source *, int fd);
  // Internal desktop selections own their bytes. Transfer takes the descriptor.
  void (*send_local)(struct data_source *, const char *mime, int fd);
  void (*retire_local)(struct data_source *);
  uint32_t actions;
  bool used, actions_set, control;
  // Unlike a drag source, an ordinary selection may be reasserted by clients
  // after cancellation. Keep that resource inert without a second error.
  bool ordinary_selection_used;
};

struct wl_resource *source_offer(struct data_source *, struct wl_resource *,
                                 const void *, void *, wl_resource_destroy_func_t);
bool source_advertised(struct data_source *, const char *mime);
void source_send(struct data_source *, const char *mime, int32_t fd);
void clipboard_replace(struct clipboard *, struct data_source *);
bool clipboard_init(struct seat *seat, struct wl_display *display);
void clipboard_focus(struct seat *seat, struct wl_client *client);
