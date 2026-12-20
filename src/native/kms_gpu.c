// Each CRTC owns its back buffer and optional fullscreen client reference.
// Never recycle either one until the page flip removes it from scanout.
#include <drm_fourcc.h>
#include <gbm.h>
#include <stdlib.h>
#include <string.h>
#include <xf86drm.h>
#include "kms_gpu.h"
#include "dmabuf.h"

struct scan_image {
  struct gbm_bo *bo;
  uint32_t fb;
  struct gpu_image *image;
  pixman_image_t *client;
};

struct kms_gpu {
  struct server *server;
  int fd;
  unsigned head;
  uint32_t crtc;
  float hdr_white;
  struct gbm_device *device;
  struct scan_image targets[2], clients[2];
  struct gbm_bo *cursor;
  struct cursor_stamp stamp;
  uint32_t cursor_width, cursor_height;
};

static void drop(struct kms_gpu *gpu, struct scan_image *image) {
  if (image->fb) drmModeRmFB(gpu->fd, image->fb);
  gpu_drop(image->image);
  if (image->bo) gbm_bo_destroy(image->bo);
  if (image->client) pixman_image_unref(image->client);
  *image = (struct scan_image){0};
}

void kms_gpu_release(struct kms_gpu *gpu, unsigned slot) {
  if (gpu) drop(gpu, &gpu->clients[slot]);
}

bool kms_cursor_hide(struct kms_gpu *gpu) {
  if (!gpu || !gpu->cursor) return true;
  if (drmModeSetCursor(gpu->fd, gpu->crtc, 0, 0, 0)) return false;
  gbm_bo_destroy(gpu->cursor);
  gpu->cursor = NULL;
  return true;
}

void kms_gpu_destroy(struct kms_gpu *gpu) {
  if (!gpu) return;
  if (!kms_cursor_hide(gpu)) gbm_bo_destroy(gpu->cursor);
  for (unsigned i = 0; i < 2; i++) {
    drop(gpu, &gpu->clients[i]);
    drop(gpu, &gpu->targets[i]);
  }
  if (gpu->device) gbm_device_destroy(gpu->device);
  free(gpu);
}

static bool register_fb(struct kms_gpu *gpu, struct scan_image *image) {
  struct gbm_bo *bo = image->bo;
  uint32_t handles[DMA_PLANES] = {0}, strides[DMA_PLANES] = {0}, offsets[DMA_PLANES] = {0};
  uint64_t modifiers[DMA_PLANES] = {0};
  int count = gbm_bo_get_plane_count(bo);
  if (count < 1 || count > DMA_PLANES || gbm_bo_get_modifier(bo) == DRM_FORMAT_MOD_INVALID) return false;
  for (int i = 0; i < count; i++) {
    handles[i] = gbm_bo_get_handle_for_plane(bo, i).u32;
    strides[i] = gbm_bo_get_stride_for_plane(bo, i);
    offsets[i] = gbm_bo_get_offset(bo, i);
    modifiers[i] = gbm_bo_get_modifier(bo);
  }
  return !drmModeAddFB2WithModifiers(gpu->fd, gbm_bo_get_width(bo), gbm_bo_get_height(bo),
      gbm_bo_get_format(bo), handles, strides, offsets, modifiers, &image->fb, DRM_MODE_FB_MODIFIERS);
}

struct kms_gpu *kms_gpu_create(struct server *server, int fd, const struct kms_path *path, unsigned head) {
  uint64_t modifiers = 0;
  if (path->mode.transform || !gpu_formats(server->graphics) ||
      drmGetCap(fd, DRM_CAP_ADDFB2_MODIFIERS, &modifiers) || !modifiers) return NULL;
  struct kms_gpu *gpu = calloc(1, sizeof *gpu);
  if (!gpu) return NULL;
  gpu->server = server;
  gpu->fd = fd;
  gpu->crtc = path->crtc;
  gpu->head = head;
  gpu->hdr_white = path->hdr_white;
  gpu->device = gbm_create_device(fd);
  if (!gpu->device) goto failed;
  for (unsigned i = 0; i < 2; i++) {
    struct scan_image *target = &gpu->targets[i];
    target->bo = gbm_bo_create(gpu->device, path->mode.width, path->mode.height,
        path->hdr_white ? DRM_FORMAT_XRGB2101010 : DRM_FORMAT_XRGB8888, GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING);
    if (!target->bo || !register_fb(gpu, target)) goto failed;
    struct dma_layout layout;
    if (!dma_export(target->bo, &layout)) goto failed;
    target->image = gpu_import(server->graphics, &layout, true);
    dma_close(&layout);
    if (!target->image) goto failed;
  }
  uint64_t width, height;
  if (!drmGetCap(fd, DRM_CAP_CURSOR_WIDTH, &width) && !drmGetCap(fd, DRM_CAP_CURSOR_HEIGHT, &height) &&
      width <= MAX_SIDE && height <= MAX_SIDE) {
    gpu->cursor_width = width;
    gpu->cursor_height = height;
  }
  return gpu;
failed:
  kms_gpu_destroy(gpu);
  return NULL;
}

bool kms_cursor_update(struct kms_gpu *gpu, const struct direct_cursor *cursor) {
  if (!cursor->image) return kms_cursor_hide(gpu);
  struct rediwm_snap box = cursor->stamp.position;
  if ((unsigned)box.width > gpu->cursor_width || (unsigned)box.height > gpu->cursor_height) return false;
  if (!gpu->cursor || gpu->stamp.revision != cursor->stamp.revision ||
      gpu->stamp.position.width != box.width || gpu->stamp.position.height != box.height) {
    uint32_t width = gpu->cursor_width, height = gpu->cursor_height;
    struct gbm_bo *bo = gbm_bo_create(gpu->device, width, height, DRM_FORMAT_ARGB8888,
                                      GBM_BO_USE_CURSOR | GBM_BO_USE_WRITE);
    if (!bo) return false;
    struct direct_cursor local = *cursor;
    local.stamp.position.x = local.stamp.position.y = 0;
    pixman_image_t *pixels = pixman_image_create_bits(PIXMAN_a8r8g8b8, width, height, NULL, 0);
    bool ok = pixels && gbm_bo_get_stride(bo) == width * 4 && direct_cursor_paint(&local, pixels) &&
              !gbm_bo_write(bo, pixman_image_get_data(pixels), (size_t)width * height * 4) &&
              !drmModeSetCursor(gpu->fd, gpu->crtc, gbm_bo_get_handle(bo).u32, width, height);
    if (pixels) pixman_image_unref(pixels);
    if (!ok) {
      gbm_bo_destroy(bo);
      return false;
    }
    if (gpu->cursor) gbm_bo_destroy(gpu->cursor);
    gpu->cursor = bo;
  }
  gpu->stamp = cursor->stamp;
  return !drmModeMoveCursor(gpu->fd, gpu->crtc, box.x, box.y);
}

// Direct scanout is restricted to the exact, opaque, unconverted image.
// A visible popup, cursor baked into the scene, crop or transform needs composition.
static pixman_image_t *fullscreen(struct kms_gpu *gpu) {
  struct server *server = gpu->server;
  struct rediwm_snap box = server->heads[gpu->head].pixels;
  struct scene_draw *draw, *only = NULL;
  wl_array_for_each(draw, &server->draws) {
    if (draw->head != gpu->head) continue;
    if (only) return NULL;
    only = draw;
  }
  if (!only || memcmp(&only->target, &box, sizeof box)) return NULL;
  struct scene_view *view = only->view;
  struct surface *surface = view->surface;
  const struct rediwm_content *content = &view->item.content;
  const struct rediwm_source_box source = content->src_box;
  float conversion[4];
  if (!surface || !surface->fullscreen || view->mask || content->opacity != 1 || content->transform ||
      color_uniforms(view, conversion, 0) || only->source.x || only->source.y ||
      only->source.width != view->item.width || only->source.height != view->item.height ||
      source.x || source.y || source.width != box.width || source.height != box.height) return NULL;
  pixman_image_t *pixels = view->buffer->image;
  if (pixman_image_get_width(pixels) != box.width || pixman_image_get_height(pixels) != box.height ||
      pixman_image_get_format(pixels) != PIXMAN_x8r8g8b8) return NULL;
  return pixels;
}

uint32_t kms_client_frame(struct kms_gpu *gpu, unsigned slot) {
  pixman_image_t *pixels = fullscreen(gpu);
  const struct dma_layout *layout = pixels ? dma_scanout(pixels) : NULL;
  if (!layout || layout->modifier == DRM_FORMAT_MOD_INVALID) return 0;
  struct gbm_import_fd_modifier_data data = {.width = layout->width, .height = layout->height,
      .format = layout->format, .num_fds = layout->planes, .modifier = layout->modifier};
  for (unsigned i = 0; i < layout->planes; i++) {
    data.fds[i] = layout->fd[i];
    data.strides[i] = layout->stride[i];
    data.offsets[i] = layout->offset[i];
  }
  struct scan_image *client = &gpu->clients[slot];
  client->bo = gbm_bo_import(gpu->device, GBM_BO_IMPORT_FD_MODIFIER, &data, GBM_BO_USE_SCANOUT);
  if (!client->bo || !register_fb(gpu, client)) {
    drop(gpu, client);
    return 0;
  }
  client->client = pixman_image_ref(pixels);
  return client->fb;
}

uint32_t kms_gpu_frame(struct kms_gpu *gpu, unsigned slot, const struct direct_cursor *cursor) {
  struct scan_image *target = &gpu->targets[slot];
  struct rediwm_snap area = gpu->server->heads[gpu->head].pixels;
  area.x = area.y = 0;
  struct wl_array *draws = &gpu->server->draws;
  size_t original = draws->size;
  struct rediwm_buffer buffer = {0};
  struct scene_view view = {.buffer = &buffer};
  if (cursor && cursor->image) {
    struct direct_cursor local = *cursor;
    struct rediwm_snap box = cursor->stamp.position;
    if (box.width > MAX_SIDE || box.height > MAX_SIDE) return 0;
    local.stamp.position.x = local.stamp.position.y = 0;
    buffer.image = pixman_image_create_bits(PIXMAN_a8r8g8b8, box.width, box.height, NULL, 0);
    if (!buffer.image) return 0;
    struct scene_draw *draw = wl_array_add(draws, sizeof *draw);
    if (!draw || !direct_cursor_paint(&local, buffer.image)) {
      pixman_image_unref(buffer.image);
      draws->size = original;
      return 0;
    }
    view.item.width = box.width;
    view.item.height = box.height;
    view.item.content.opacity = 1;
    view.item.content.src_box = (struct rediwm_source_box){0, 0, box.width, box.height};
    box.x += gpu->server->heads[gpu->head].pixels.x;
    box.y += gpu->server->heads[gpu->head].pixels.y;
    *draw = (struct scene_draw){.view = &view, .head = gpu->head, .target = box,
        .source = {0, 0, box.width, box.height, box.width, box.height}};
  }
  bool ok = gpu_render(gpu->server, target->image, gpu->head, area, gpu->hdr_white);
  draws->size = original;
  if (buffer.image) pixman_image_unref(buffer.image);
  return ok ? target->fb : 0;
}
