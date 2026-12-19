#pragma once
#include "server.h"

struct wl_registry;
bool seat_take_serial(struct seat *seat, struct wl_client *client, uint32_t serial);
bool seat_init(struct server *server);
void seat_bind_parent(struct seat *seat, struct wl_registry *registry, uint32_t name, uint32_t version);
void seat_remove_parent(struct seat *seat, uint32_t name);
void seat_desktop_ready(struct seat *seat);
void seat_finish(struct seat *seat);
