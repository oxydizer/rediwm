#pragma once
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include "server.h"

// Each applied image owns its attachment until all cached commits and the
// current scene release it. SHM textures have no client storage behind them.
struct texture {
  GLuint name;
  struct dma_buffer *buffer;
  struct timeline_wait *wait;
  bool inverted, copied;
};

EGLDisplay dma_display(const char *node);
struct dma_formats *dma_start(struct server *server, EGLDisplay display);
void dma_finish(struct dma_formats *formats);
bool dma_resource(struct wl_resource *resource);
pixman_image_t *dma_acquire(struct wl_client *client, struct surface *surface);
void gles_sampling(void);
bool gles_materialize(pixman_image_t *image);
