// Production buffer adapter. The shared scene itself only needs libwayland and Pixman.
#pragma once
#include "node_core.h"
#include <wlr/render/color.h>
#include <wlr/render/pass.h>
#include <wlr/util/box.h>

static inline struct wlr_fbox rediwm_wlr_source_box(struct rediwm_source_box box) {
  return (struct wlr_fbox){box.x, box.y, box.width, box.height};
}

// Takes a lock on `buffer` (NULL clears), as wlr_scene_buffer_set_buffer. Nothing is
// damaged here: the caller of a compositor-owned buffer reports its damage to the
// projection.
void rediwm_buffer_set_buffer(struct rediwm_buffer *, struct wlr_buffer *);
// As wlr_scene_buffer_set_buffer_with_damage: `damage` is buffer-local.
void rediwm_buffer_set_buffer_with_damage(struct rediwm_buffer *, struct wlr_buffer *,
                                          const pixman_region32_t *damage);
// Damage (buffer-local, NULL for all of it) plus an acquire point to wait for before
// the buffer is read.
struct rediwm_buffer_options {
  const pixman_region32_t *damage;
  struct wlr_drm_syncobj_timeline *wait_timeline;
  uint64_t wait_point;
};
void rediwm_buffer_set_buffer_with_options(struct rediwm_buffer *, struct wlr_buffer *,
                                           const struct rediwm_buffer_options *);
// Replaces the content without telling the scene or the projection: for a caller that
// reports the damage itself (rediwm_projection_present_owned).
void rediwm_buffer_set_content(struct rediwm_buffer *, struct wlr_buffer *);
// The renderer's texture of the content, kept until the next buffer is set (the pass
// uploads it); NULL drops it.
void rediwm_buffer_set_texture(struct rediwm_buffer *, struct wlr_texture *);
// The buffer the node holds; NULL once the renderer released it after upload.
struct wlr_buffer *rediwm_buffer_get_buffer(const struct rediwm_buffer *);
struct rediwm_buffer *rediwm_buffer_create(struct rediwm_tree *parent, struct wlr_buffer *);
void rediwm_buffer_set_source_box(struct rediwm_buffer *, const struct wlr_fbox *);
void rediwm_buffer_set_filter_mode(struct rediwm_buffer *, enum wlr_scale_filter_mode);
