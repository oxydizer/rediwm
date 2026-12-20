// A parent wl_buffer and a GPU target share each GBM allocation.
// Parent import is asynchronous. Until a slot is usable the SHM path
// remains available, including for parents that reject every modifier.
#define _POSIX_C_SOURCE 200809L
#include <drm_fourcc.h>
#include <fcntl.h>
#include <gbm.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include "linux-dmabuf-client.h"
#include "nested_dma.h"
#include "dmabuf.h"


struct target {
  struct zwp_linux_buffer_params_v1 *pending;
  struct wl_buffer *buffer;
  struct gbm_bo *bo;
  struct gpu_image *image;
  struct rediwm_snap repair;
  bool busy, rejected;
};

struct nested_dma {
  struct zwp_linux_dmabuf_v1 *manager;
  struct wl_array modifiers;
  struct gbm_device *device;
  int fd;
  struct target targets[3];
  bool disabled, announced;
};

static void modifier(void *data, struct zwp_linux_dmabuf_v1 *manager, uint32_t format,
                     uint32_t high, uint32_t low) {
  struct nested_dma *output = data;
  uint64_t value = (uint64_t)high << 32 | low;
  if (format != DRM_FORMAT_XRGB8888 || value == DRM_FORMAT_MOD_INVALID) return;
  uint64_t *entry = wl_array_add(&output->modifiers, sizeof value);
  if (entry) *entry = value;
}

static void format(void *data, struct zwp_linux_dmabuf_v1 *manager, uint32_t format) {
  // Only explicit modifiers are eligible.
}

struct nested_dma *nested_dma_bind(struct wl_registry *registry, uint32_t name) {
  static const struct zwp_linux_dmabuf_v1_listener listener = {.format = format, .modifier = modifier};
  struct nested_dma *output = calloc(1, sizeof *output);
  if (!output) return NULL;
  output->fd = -1;
  wl_array_init(&output->modifiers);
  output->manager = wl_registry_bind(registry, name, &zwp_linux_dmabuf_v1_interface, 3);
  if (!output->manager || zwp_linux_dmabuf_v1_add_listener(output->manager, &listener, output)) {
    nested_dma_finish(output);
    return NULL;
  }
  return output;
}

static void release(void *data, struct wl_buffer *buffer) {
  struct target *target = data;
  target->busy = false;
}

static void created(void *data, struct zwp_linux_buffer_params_v1 *params, struct wl_buffer *buffer) {
  static const struct wl_buffer_listener listener = {.release = release};
  struct target *target = data;
  zwp_linux_buffer_params_v1_destroy(params);
  target->pending = NULL;
  target->buffer = buffer;
  target->rejected = wl_buffer_add_listener(buffer, &listener, target) != 0;
}

static void failed(void *data, struct zwp_linux_buffer_params_v1 *params) {
  struct target *target = data;
  zwp_linux_buffer_params_v1_destroy(params);
  target->pending = NULL;
  target->rejected = true;
}

static void discard(struct target *target) {
  if (target->pending) zwp_linux_buffer_params_v1_destroy(target->pending);
  if (target->buffer) wl_buffer_destroy(target->buffer);
  gpu_drop(target->image);
  if (target->bo) gbm_bo_destroy(target->bo);
  *target = (struct target){0};
}

// An attachment replaced before wl_surface.commit never gets a release.
void nested_dma_cancel(struct nested_dma *output, struct wl_buffer *buffer) {
  for (size_t i = 0; i < sizeof output->targets / sizeof *output->targets; i++)
    if (output->targets[i].buffer == buffer) output->targets[i].busy = false;
}

void nested_dma_finish(struct nested_dma *output) {
  if (!output) return;
  for (size_t i = 0; i < sizeof output->targets / sizeof *output->targets; i++)
    discard(&output->targets[i]);
  if (output->device) gbm_device_destroy(output->device);
  if (output->fd >= 0) close(output->fd);
  if (output->manager) zwp_linux_dmabuf_v1_destroy(output->manager);
  wl_array_release(&output->modifiers);
  free(output);
}

static bool allocate(struct nested_dma *output, struct target *target, struct graphics *gpu,
                     struct rediwm_snap extent) {
  static const struct zwp_linux_buffer_params_v1_listener listener = {.created = created, .failed = failed};
  // Parent sampling support alone does not guarantee that the local
  // renderer can import the allocator's preferred layout as a target.
  uint64_t *modifiers = output->modifiers.data;
  unsigned count = output->modifiers.size / sizeof *modifiers;
  struct dma_layout layout;
  while (count) {
    struct gbm_bo *bo = gbm_bo_create_with_modifiers2(output->device, extent.width, extent.height,
        DRM_FORMAT_XRGB8888, modifiers, count, GBM_BO_USE_RENDERING);
    if (!bo) return false;
    if (dma_export(bo, &layout)) {
      target->image = gpu_import(gpu, &layout, true);
      if (target->image) {
        target->bo = bo;
        break;
      }
      dma_close(&layout);
    }
    uint64_t rejected = gbm_bo_get_modifier(bo);
    gbm_bo_destroy(bo);
    unsigned index = 0;
    while (index < count && modifiers[index] != rejected) index++;
    if (index == count) return false;
    modifiers[index] = modifiers[--count];
    output->modifiers.size = count * sizeof *modifiers;
  }
  if (!target->image) return false;
  target->repair = extent;
  target->pending = zwp_linux_dmabuf_v1_create_params(output->manager);
  if (!target->pending || zwp_linux_buffer_params_v1_add_listener(target->pending, &listener, target)) {
    dma_close(&layout);
    return false;
  }
  for (unsigned i = 0; i < layout.planes; i++)
    zwp_linux_buffer_params_v1_add(target->pending, layout.fd[i], i, layout.offset[i], layout.stride[i],
                                   layout.modifier >> 32, layout.modifier);
  dma_close(&layout);
  zwp_linux_buffer_params_v1_create(target->pending, extent.width, extent.height, DRM_FORMAT_XRGB8888, 0);
  return true;
}

struct wl_buffer *nested_dma_draw(struct nested_dma *output, struct server *server) {
  struct dma_formats *formats = gpu_formats(server->graphics);
  if (!output || output->disabled || !formats || !output->modifiers.size) return NULL;
  if (!output->device) {
    output->fd = open(dma_node(formats), O_RDWR | O_CLOEXEC);
    if (output->fd < 0 || !(output->device = gbm_create_device(output->fd))) goto fallback;
  }
  struct rediwm_snap extent = full_frame(server);
  struct target *next = NULL;
  for (size_t i = 0; i < sizeof output->targets / sizeof *output->targets; i++) {
    struct target *target = &output->targets[i];
    if (target->rejected) goto fallback;
    // A busy buffer can survive a resize and then return to its original
    // dimensions. Never retain a repair rectangle outside today's extent.
    if (server->damage.width == extent.width && server->damage.height == extent.height)
      target->repair = extent;
    else damage_include(&target->repair, server->damage);
    if (target->busy || target->pending) continue;
    if (target->bo && (gbm_bo_get_width(target->bo) != (unsigned)extent.width ||
                       gbm_bo_get_height(target->bo) != (unsigned)extent.height)) {
      discard(target);
    }
    if (!target->bo) {
      if (!allocate(output, target, server->graphics, extent)) goto fallback;
    } else if (!next) next = target;
  }
  if (!next) return NULL;
  if (!gpu_render(server, next->image, 0, next->repair, 0)) goto fallback;
  next->busy = true;
  next->repair = (struct rediwm_snap){0};
  if (!output->announced) {
    fprintf(stderr, "native nested DMA-BUF output: XRGB8888\n");
    output->announced = true;
  }
  return next->buffer;
fallback:
  fprintf(stderr, "native nested output: using shared memory\n");
  output->disabled = true;
  for (size_t i = 0; i < sizeof output->targets / sizeof *output->targets; i++) {
    struct target *target = &output->targets[i];
    discard(target);
  }
  return NULL;
}
