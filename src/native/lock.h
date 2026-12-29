#pragma once
#include <stdbool.h>
#include <stdint.h>

struct server;
struct surface;
struct update;
struct output_head;

enum lock_origin { LOCK_BUILTIN, LOCK_CLIENT };

struct lock {
  enum lock_origin origin;
  struct wl_resource *client;
  uint64_t epoch, restore_id;
  bool covered;
};

bool lock_key(struct server *, uint32_t code, bool pressed);
bool lock_press(struct server *, double x, double y);
void lock_local(struct server *);
bool lock_init(struct server *);
bool lock_validate(struct surface *, const struct update *);
void lock_forget(struct surface *);
void lock_resize(struct server *);
void lock_output_gone(struct output_head *);
uint64_t lock_ticket(struct server *);
void lock_presented(struct server *, uint64_t epoch);
