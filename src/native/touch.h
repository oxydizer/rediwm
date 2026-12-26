#pragma once
#include "server.h"

struct touch {
  struct server *server;
  struct wl_touch *parent;
  struct wl_list devices;
  bool emulating, pointer_inside;
  int32_t pointer_id;
  wl_fixed_t pointer_x, pointer_y;
  uint32_t time;
};

void touch_capability(struct touch *touch, struct wl_seat *parent, bool present);
void touch_bind(struct touch *touch, struct wl_client *client, struct wl_resource *binding, uint32_t id);
void touch_interrupt(struct touch *touch);
void touch_sync(struct touch *touch);
bool touch_active(struct touch *touch);
bool seat_touch_focus(struct seat *seat, struct surface *target);
void remember_input(struct seat *seat, struct wl_resource *device, uint32_t serial);
