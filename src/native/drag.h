#pragma once
#include "clipboard.h"

void start_drag(struct wl_client *, struct wl_resource *, struct wl_resource *,
                struct wl_resource *, struct wl_resource *, uint32_t);
void drag_motion(struct seat *seat, uint32_t time);
void drag_release(struct seat *seat);
void drag_cancel(struct seat *seat);
struct surface *drag_test_origin(struct seat *seat);
void drag_source_gone(struct data_source *);
void drag_device_gone(struct clipboard *, struct wl_resource *);
void drag_sync(struct seat *);
void seat_begin_drag(struct seat *);
