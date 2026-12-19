#pragma once
#include "server.h"

struct touch {
  struct server *server;
  struct wl_touch *parent;
  struct wl_list devices;
};

void touch_capability(struct touch *touch, struct wl_seat *parent, bool present);
void touch_bind(struct touch *touch, struct wl_client *client, struct wl_resource *binding, uint32_t id);
void touch_sync(struct touch *touch);
bool seat_touch_focus(struct seat *seat, struct surface *target);
void remember_input(struct seat *seat, struct wl_resource *device, uint32_t serial);
