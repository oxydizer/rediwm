#pragma once
#include "window.h"

struct server;
struct positioner {
  struct rediwm_snap anchor_rect;
  int32_t width, height, dx, dy;
  uint32_t anchor, gravity, adjustments;
  int32_t parent_width, parent_height;
  uint32_t parent_serial;
  bool reactive;
};

struct popup {
  struct wl_resource *resource;
  struct wl_event_source *dismiss;
  struct surface *parent;
  struct wl_list link;
  struct positioner rules;
  struct rediwm_snap configured;
  bool grabbed;
};

void create_positioner(struct wl_client *, struct wl_resource *, uint32_t);
void get_popup(struct wl_client *, struct wl_resource *, uint32_t, struct wl_resource *, struct wl_resource *);
struct rediwm_snap popup_placement(struct surface *);
void popup_refresh(struct server *);
void popup_close_children(struct surface *);
void popup_detach(struct surface *);
void popup_attach(struct surface *, struct surface *);
struct surface *popup_grab(struct server *);
void popup_dismiss(struct surface *);
