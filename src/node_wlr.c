// Production content locks, upload lifetime and explicit synchronization.
#define WLR_USE_UNSTABLE
#include "node.h"
#include "scene_texture_ref.h"
#include <stdlib.h>
#include <string.h>
#include <wlr/render/drm_syncobj.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/render/wlr_texture.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_single_pixel_buffer_v1.h>

_Static_assert((int)WLR_SCALE_FILTER_BILINEAR == REDIWM_FILTER_BILINEAR &&
               (int)WLR_SCALE_FILTER_NEAREST == REDIWM_FILTER_NEAREST, "scene filter mapping");

static void buffer_set_buffer(struct rediwm_buffer *b, struct wlr_buffer *buffer);
static void buffer_set_texture(struct rediwm_buffer *b, struct wlr_texture *texture);
static void buffer_set_wait_timeline(struct rediwm_buffer *b, struct wlr_drm_syncobj_timeline *timeline,
                                     uint64_t point);

static void buffer_released(struct wl_listener *listener, void *data) {
  (void)data;
  struct rediwm_buffer *b = wl_container_of(listener, b, buffer_release);
  b->buffer = NULL;
  wl_list_remove(&b->buffer_release.link);
  wl_list_init(&b->buffer_release.link);
}

// As wlr_scene's scene_buffer_set_buffer: the node locks what it shows, and lets it
// go if the buffer is released first.
static void buffer_set_buffer(struct rediwm_buffer *b, struct wlr_buffer *buffer) {
  wl_list_remove(&b->buffer_release.link);
  wl_list_init(&b->buffer_release.link);
  if (b->own_buffer) wlr_buffer_unlock(b->buffer);
  b->buffer = NULL;
  b->own_buffer = false;
  b->buffer_width = b->buffer_height = 0;
  b->buffer_is_opaque = false;

  if (!buffer) return;

  b->own_buffer = true;
  b->buffer = wlr_buffer_lock(buffer);
  b->buffer_width = buffer->width;
  b->buffer_height = buffer->height;
  b->buffer_is_opaque = wlr_buffer_is_opaque(buffer);

  b->buffer_release.notify = buffer_released;
  wl_signal_add(&buffer->events.release, &b->buffer_release);
}

static void texture_renderer_destroyed(struct wl_listener *listener, void *data) {
  (void)data;
  struct rediwm_buffer *b = wl_container_of(listener, b, renderer_destroy);
  buffer_set_texture(b, NULL);
}

static void buffer_set_texture(struct rediwm_buffer *b, struct wlr_texture *texture) {
  wl_list_remove(&b->renderer_destroy.link);
  if (b->uploaded) scene_texture_unref(b->uploaded);
  else wlr_texture_destroy(b->texture);
  b->uploaded = NULL;
  b->texture = texture;

  if (texture != NULL) {
    b->renderer_destroy.notify = texture_renderer_destroyed;
    wl_signal_add(&texture->renderer->events.destroy, &b->renderer_destroy);
  } else {
    wl_list_init(&b->renderer_destroy.link);
  }
}

void rediwm_buffer_set_texture(struct rediwm_buffer *b, struct wlr_texture *texture) {
  buffer_set_texture(b, texture);
}

static void buffer_set_wait_timeline(struct rediwm_buffer *b, struct wlr_drm_syncobj_timeline *timeline,
                                     uint64_t point) {
  wlr_drm_syncobj_timeline_unref(b->wait_timeline);
  if (timeline != NULL) {
    b->wait_timeline = wlr_drm_syncobj_timeline_ref(timeline);
    b->wait_point = point;
  } else {
    b->wait_timeline = NULL;
    b->wait_point = 0;
  }
}

void rediwm_buffer_set_buffer_with_options(struct rediwm_buffer *b, struct wlr_buffer *buffer,
                                           const struct rediwm_buffer_options *options) {
  static const struct rediwm_buffer_options none = {0};
  if (!options) options = &none;

  // If this is a buffer change, check if it's a single pixel buffer. Cache that so the
  // pass can still draw it as a color when the original buffer has been freed after
  // texture upload.
  if (buffer != b->buffer) {
    b->is_single_pixel_buffer = false;
    struct wlr_client_buffer *client_buffer = buffer ? wlr_client_buffer_get(buffer) : NULL;
    if (client_buffer != NULL && client_buffer->source != NULL) {
      struct wlr_single_pixel_buffer_v1 *spb = wlr_single_pixel_buffer_v1_try_from_buffer(client_buffer->source);
      if (spb != NULL) {
        b->is_single_pixel_buffer = true;
        b->single_pixel_buffer_color[0] = spb->r;
        b->single_pixel_buffer_color[1] = spb->g;
        b->single_pixel_buffer_color[2] = spb->b;
        b->single_pixel_buffer_color[3] = spb->a;
      }
    }
  }

  // A buffer set again is new content even if the pointer matches: a compositor-owned
  // buffer is redrawn in place, and the projection is told its damage separately.
  buffer_set_buffer(b, buffer);
  buffer_set_texture(b, NULL);
  buffer_set_wait_timeline(b, options->wait_timeline, options->wait_point);
  rediwm_buffer_damage(b, options->damage);
}

void rediwm_buffer_set_buffer(struct rediwm_buffer *b, struct wlr_buffer *buffer) {
  rediwm_buffer_set_buffer_with_options(b, buffer, NULL);
}

void rediwm_buffer_set_content(struct rediwm_buffer *b, struct wlr_buffer *buffer) {
  buffer_set_buffer(b, buffer);
  buffer_set_texture(b, NULL);
  buffer_set_wait_timeline(b, NULL, 0);
}

void rediwm_buffer_set_buffer_with_damage(struct rediwm_buffer *b, struct wlr_buffer *buffer,
                                          const pixman_region32_t *damage) {
  const struct rediwm_buffer_options options = {.damage = damage};
  rediwm_buffer_set_buffer_with_options(b, buffer, &options);
}

struct wlr_buffer *rediwm_buffer_get_buffer(const struct rediwm_buffer *b) { return b->buffer; }

static void init_content(struct rediwm_buffer *b, void *content) {
  b->filter_mode = WLR_SCALE_FILTER_BILINEAR;
  if (content) rediwm_buffer_set_buffer(b, content);
}

static void finish_content(struct rediwm_buffer *b) {
  rediwm_buffer_set_content(b, NULL);
}

struct rediwm_buffer *rediwm_buffer_create(struct rediwm_tree *parent, struct wlr_buffer *buffer) {
  static const struct rediwm_buffer_binding binding = {init_content, finish_content};
  return rediwm_buffer_create_bound(parent, &binding, buffer);
}

void rediwm_buffer_set_source_box(struct rediwm_buffer *b, const struct wlr_fbox *box) {
  struct rediwm_source_box source = {0};
  if (box) source = (struct rediwm_source_box){box->x, box->y, box->width, box->height};
  rediwm_buffer_set_source(b, source);
}

void rediwm_buffer_set_filter_mode(struct rediwm_buffer *b, enum wlr_scale_filter_mode mode) {
  rediwm_buffer_set_filter(b, mode);
}
