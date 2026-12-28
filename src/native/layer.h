#pragma once
#include <stdbool.h>
#include <stdint.h>
#include "../scene_graph.h"

struct surface;
struct server;
struct output_head;
struct update;

// Mirrors layer_layout.Request. Edge flags have their protocol values.
struct layer_request {
  uint32_t width, height, anchor, edge;
  int32_t zone, top, right, bottom, left;
};

struct layer_state {
  struct layer_request request;
  uint32_t level, keyboard;
  bool initialized;
};

struct layer {
  struct wl_resource *role;
  char *namespace_name;
  struct output_head *head;
  struct layer_state current, pending;
  uint32_t initial_level;
  struct rediwm_snap configured;
};

bool layer_init(struct server *);
bool layer_commit(struct surface *);
void layer_apply(struct surface *, struct update *);
void layer_forget(struct surface *);
void layer_output_gone(struct output_head *);
void layer_arrange(struct server *, bool resizing);
void layer_order(struct server *);
struct surface *layer_keyboard(struct server *);
bool layer_accepts_focus(struct surface *);
