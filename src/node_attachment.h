// Extensions owned by a RediWM scene node. Protocol surfaces and imported
// buffers have their own lifetimes and keep their backend-specific bindings.
#pragma once
#include <assert.h>
#include <wayland-server-core.h>

struct rediwm_attachment;

struct rediwm_attachment_type {
  const char *name;
  // Must detach before freeing the containing object.
  void (*destroy)(struct rediwm_attachment *);
};

struct rediwm_attachment {
  struct wl_list link;
  const void *owner;
  const struct rediwm_attachment_type *type;
};

static inline struct rediwm_attachment *rediwm_attachment_find(struct wl_list *list,
    const void *owner, const struct rediwm_attachment_type *type) {
  struct rediwm_attachment *item;
  wl_list_for_each(item, list, link)
    if (item->owner == owner && item->type == type) return item;
  return NULL;
}

static inline void rediwm_attachment_init(struct rediwm_attachment *item, struct wl_list *list,
    const void *owner, const struct rediwm_attachment_type *type) {
  assert(!rediwm_attachment_find(list, owner, type));
  item->owner = owner;
  item->type = type;
  wl_list_insert(list, &item->link);
}

static inline void rediwm_attachment_finish(struct rediwm_attachment *item) {
  wl_list_remove(&item->link);
}

static inline void rediwm_attachments_destroy(struct wl_list *list) {
  // Destruction of one extension may also detach another.
  while (!wl_list_empty(list)) {
    struct rediwm_attachment *item = wl_container_of(list->next, item, link);
    item->type->destroy(item);
  }
}
