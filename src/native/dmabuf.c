// Linux DMA-BUF v4. Advertise the rendering device and only 2D-sampleable
// RGB layouts. The native path does not claim direct scanout.
#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include "dmabuf.h"
#include "sync.h"
#include <drm_fourcc.h>
#include <gbm.h>
#include "../platform/dmabuf_sync.h"
#include "linux-dmabuf-server.h"

struct pair {
  uint32_t format, padding;
  uint64_t modifier;
};
_Static_assert(sizeof(struct pair) == 16, "linux-dmabuf format table layout");

struct dma_formats {
  struct graphics *gpu;
  struct wl_list reads;
  struct timeline_manager *timelines;
  dev_t device;
  const char *node;
  struct wl_array pairs, indices;
  int table;
};

struct params {
  struct dma_formats *formats;
  struct dma_layout layout;
  bool used;
};

struct dma_buffer {
  struct wl_resource *resource;
  struct gpu_image *image;
  struct dma_layout layout;
  int width, height;
  pixman_format_code_t format;
  bool inverted;
  unsigned attachments;
  bool implicit_release;
};

static const struct wl_buffer_interface buffer_requests = {.destroy = destroy_request};

static void dispose(struct dma_buffer *buffer) {
  if (buffer->resource || buffer->attachments) return;
  gpu_drop(buffer->image);
  dma_close(&buffer->layout);
  free(buffer);
}

static void buffer_gone(struct wl_resource *resource) {
  struct dma_buffer *buffer = wl_resource_get_user_data(resource);
  buffer->resource = NULL;
  dispose(buffer);
}

static void release_image(pixman_image_t *image, void *data) {
  struct texture *texture = data;
  struct dma_buffer *buffer = texture->buffer;
  timeline_release(texture->wait);
  free(texture);
  // Output rendering has completed all texture reads before a replacement
  // can drop the last reference. A destroyed wl_buffer gets no event.
  if (--buffer->attachments == 0 && buffer->resource && buffer->implicit_release) {
    wl_buffer_send_release(buffer->resource);
    buffer->implicit_release = false;
  }
  dispose(buffer);
}

bool dma_resource(struct wl_resource *resource) {
  return wl_resource_instance_of(resource, &wl_buffer_interface, &buffer_requests);
}

pixman_image_t *dma_acquire(struct wl_client *client, struct surface *surface) {
  struct dma_buffer *buffer = wl_resource_get_user_data(surface->pending);
  struct texture *texture = calloc(1, sizeof *texture);
  pixman_image_t *image = texture ? pixman_image_create_bits_no_clear(
      buffer->format, buffer->width, buffer->height, NULL, 0) : NULL;
  if (!image) {
    free(texture);
    wl_client_post_no_memory(client);
    return NULL;
  }
  if (!timeline_attach(surface, &texture->wait)) {
    pixman_image_unref(image);
    free(texture);
    wl_client_post_implementation_error(client, "cannot wait for DMA-BUF acquire point");
    return NULL;
  }
  if (!texture->wait) buffer->implicit_release = true;
  texture->buffer = buffer;
  texture->image = buffer->image;
  texture->inverted = buffer->inverted;
  buffer->attachments++;
  pixman_image_set_destroy_function(image, release_image, texture);
  return image;
}

void dma_close(struct dma_layout *layout) {
  for (unsigned i = 0; i < DMA_PLANES; i++) {
    if (layout->fd[i] >= 0) close(layout->fd[i]);
    layout->fd[i] = -1;
  }
}

bool dma_export(struct gbm_bo *bo, struct dma_layout *layout) {
  *layout = (struct dma_layout){.width = gbm_bo_get_width(bo), .height = gbm_bo_get_height(bo),
      .format = gbm_bo_get_format(bo), .modifier = gbm_bo_get_modifier(bo), .planes = gbm_bo_get_plane_count(bo)};
  for (unsigned i = 0; i < DMA_PLANES; i++) layout->fd[i] = -1;
  if (!layout->planes || layout->planes > DMA_PLANES || layout->modifier == DRM_FORMAT_MOD_INVALID) return false;
  for (unsigned i = 0; i < layout->planes; i++) {
    layout->fd[i] = gbm_bo_get_fd_for_plane(bo, i);
    if (layout->fd[i] < 0) {
      dma_close(layout);
      return false;
    }
    layout->offset[i] = gbm_bo_get_offset(bo, i);
    layout->stride[i] = gbm_bo_get_stride_for_plane(bo, i);
  }
  return true;
}

const struct dma_layout *dma_scanout(pixman_image_t *pixels) {
  struct texture *texture = pixman_image_get_destroy_data(pixels);
  if (!texture || !texture->buffer || texture->inverted) return NULL;
  return &texture->buffer->layout;
}

static void params_gone(struct wl_resource *resource) {
  struct params *params = wl_resource_get_user_data(resource);
  dma_close(&params->layout);
  free(params);
}

static void add(struct wl_client *client, struct wl_resource *resource, int fd, uint32_t index,
                uint32_t offset, uint32_t stride, uint32_t high, uint32_t low) {
  struct params *params = wl_resource_get_user_data(resource);
  uint64_t modifier = (uint64_t)high << 32 | low;
  if (wl_resource_get_version(resource) < 3) modifier = DRM_FORMAT_MOD_INVALID;
  if (params->used)
    wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_ALREADY_USED, "params used");
  else if (index >= DMA_PLANES)
    wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_PLANE_IDX, "invalid plane");
  else if (params->layout.fd[index] >= 0)
    wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_PLANE_SET, "duplicate plane");
  else if (params->layout.planes && modifier != params->layout.modifier)
    wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT, "mixed modifiers");
  else if (offset > INT_MAX || !stride || stride > INT_MAX)
    wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_OUT_OF_BOUNDS, "invalid plane layout");
  else {
    params->layout.fd[index] = fd;
    params->layout.offset[index] = offset;
    params->layout.stride[index] = stride;
    params->layout.modifier = modifier;
    params->layout.planes++;
    return;
  }
  close(fd);
}

static bool supported(struct dma_formats *formats, uint32_t format, uint64_t modifier, bool legacy) {
  struct pair *pair;
  wl_array_for_each(pair, &formats->pairs)
    if (pair->format == format && (legacy || pair->modifier == modifier)) return true;
  return false;
}

const char *dma_node(struct dma_formats *formats) {
  return formats ? formats->node : NULL;
}

static void create_buffer(struct wl_client *client, struct wl_resource *resource, uint32_t id,
                          int32_t width, int32_t height, uint32_t format, uint32_t flags) {
  struct params *params = wl_resource_get_user_data(resource);
  if (params->used)
    return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_ALREADY_USED, "params used");
  params->used = true;
  if (width <= 0 || height <= 0)
    return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_DIMENSIONS, "empty buffer");
  if (!params->layout.planes || params->layout.fd[0] < 0)
    return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INCOMPLETE, "missing first plane");
  for (unsigned i = 0; i < params->layout.planes; i++)
    if (params->layout.fd[i] < 0)
      return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INCOMPLETE, "missing plane");
  if (!supported(params->formats, format, params->layout.modifier, wl_resource_get_version(resource) < 3))
    return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT, "unsupported layout");

  if (params->layout.modifier == DRM_FORMAT_MOD_LINEAR && width <= MAX_SIDE && height <= MAX_SIDE) {
    uint64_t row_bytes = (uint64_t)width * 4;
    uint64_t end = params->layout.offset[0] + (uint64_t)(height - 1) * params->layout.stride[0] + row_bytes;
    struct stat info;
    if (params->layout.stride[0] < row_bytes || (fstat(params->layout.fd[0], &info) == 0 &&
        info.st_size > 0 && end > (uint64_t)info.st_size))
      return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_OUT_OF_BOUNDS, "short linear plane");
  }
  struct dma_layout *layout = &params->layout;
  layout->width = width;
  layout->height = height;
  layout->format = format;
  struct gpu_image *image = NULL;
  if (width <= MAX_SIDE && height <= MAX_SIDE && !(flags & ~ZWP_LINUX_BUFFER_PARAMS_V1_FLAGS_Y_INVERT))
    image = gpu_import(params->formats->gpu, layout, false);
  if (!image) {
    dma_close(layout);
    if (!id) return zwp_linux_buffer_params_v1_send_failed(resource);
    return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_WL_BUFFER, "GPU import failed");
  }
  struct dma_buffer *buffer = calloc(1, sizeof *buffer);
  if (!buffer) {
    gpu_drop(image);
    dma_close(layout);
    return wl_client_post_no_memory(client);
  }
  buffer->image = image;
  buffer->layout = *layout;
  for (unsigned i = 0; i < layout->planes; i++) layout->fd[i] = -1;
  buffer->width = width;
  buffer->height = height;
  buffer->inverted = flags & ZWP_LINUX_BUFFER_PARAMS_V1_FLAGS_Y_INVERT;
  buffer->format = format == DRM_FORMAT_XRGB8888 || format == DRM_FORMAT_XBGR8888 ?
      PIXMAN_x8r8g8b8 : PIXMAN_a8r8g8b8;
  buffer->resource = create_resource(client, id, &wl_buffer_interface, &buffer_requests, buffer, buffer_gone);
  if (!buffer->resource) return dispose(buffer);
  if (!id) zwp_linux_buffer_params_v1_send_created(resource, buffer->resource);
}

static void create(struct wl_client *client, struct wl_resource *resource,
                   int32_t width, int32_t height, uint32_t format, uint32_t flags) {
  create_buffer(client, resource, 0, width, height, format, flags);
}

static void create_params(struct wl_client *client, struct wl_resource *manager, uint32_t id) {
  static const struct zwp_linux_buffer_params_v1_interface requests = {
    .destroy = destroy_request, .add = add, .create = create, .create_immed = create_buffer};
  struct params *params = calloc(1, sizeof *params);
  if (!params) return wl_client_post_no_memory(client);
  params->formats = wl_resource_get_user_data(manager);
  for (int i = 0; i < DMA_PLANES; i++) params->layout.fd[i] = -1;
  struct wl_resource *resource = wl_resource_create(client, &zwp_linux_buffer_params_v1_interface,
                                                     wl_resource_get_version(manager), id);
  if (!resource) {
    free(params);
    return wl_client_post_no_memory(client);
  }
  wl_resource_set_implementation(resource, &requests, params, params_gone);
}

static void feedback(struct wl_client *client, struct wl_resource *manager, uint32_t id) {
  static const struct zwp_linux_dmabuf_feedback_v1_interface requests = {.destroy = destroy_request};
  struct dma_formats *formats = wl_resource_get_user_data(manager);
  struct wl_resource *resource = wl_resource_create(client, &zwp_linux_dmabuf_feedback_v1_interface,
                                                     wl_resource_get_version(manager), id);
  if (!resource) return wl_client_post_no_memory(client);
  wl_resource_set_implementation(resource, &requests, NULL, NULL);
  struct wl_array device = {.data = &formats->device, .size = sizeof formats->device};
  zwp_linux_dmabuf_feedback_v1_send_format_table(resource, formats->table, formats->pairs.size);
  zwp_linux_dmabuf_feedback_v1_send_main_device(resource, &device);
  zwp_linux_dmabuf_feedback_v1_send_tranche_target_device(resource, &device);
  zwp_linux_dmabuf_feedback_v1_send_tranche_flags(resource, 0);
  zwp_linux_dmabuf_feedback_v1_send_tranche_formats(resource, &formats->indices);
  zwp_linux_dmabuf_feedback_v1_send_tranche_done(resource);
  zwp_linux_dmabuf_feedback_v1_send_done(resource);
}

static void surface_feedback(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                             struct wl_resource *surface) {
  // One render device, with the same sampling capabilities for every surface.
  feedback(client, manager, id);
}

static void bind_manager(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct zwp_linux_dmabuf_v1_interface requests = {
    .destroy = destroy_request, .create_params = create_params,
    .get_default_feedback = feedback, .get_surface_feedback = surface_feedback};
  struct dma_formats *formats = data;
  struct wl_resource *manager = wl_resource_create(client, &zwp_linux_dmabuf_v1_interface, version, id);
  if (!manager) return wl_client_post_no_memory(client);
  wl_resource_set_implementation(manager, &requests, formats, NULL);
  if (version >= 4) return;
  uint32_t previous = 0;
  struct pair *pair;
  wl_array_for_each(pair, &formats->pairs) {
    if (version >= 3)
      zwp_linux_dmabuf_v1_send_modifier(manager, pair->format, pair->modifier >> 32, pair->modifier);
    else if (pair->format != previous) zwp_linux_dmabuf_v1_send_format(manager, pair->format);
    previous = pair->format;
  }
}

bool dma_offer(struct dma_formats *formats, uint32_t format, uint64_t modifier) {
  if (supported(formats, format, modifier, false)) return true;
  size_t index = formats->pairs.size / sizeof(struct pair);
  struct pair *pair = wl_array_add(&formats->pairs, sizeof *pair);
  uint16_t *entry = wl_array_add(&formats->indices, sizeof *entry);
  if (!pair || !entry || index > UINT16_MAX) return false;
  *pair = (struct pair){.format = format, .modifier = modifier};
  *entry = index;
  return true;
}

static bool init_formats(struct dma_formats *formats, struct server *server) {
  const char *path = gpu_enumerate(formats->gpu, formats);
  struct stat info;
  if (!path || stat(path, &info) || !S_ISCHR(info.st_mode)) return false;
  formats->device = info.st_rdev;
  formats->node = path;
  if (!formats->pairs.size) return false;

  // Only the read-only description crosses the Wayland connection.
  char table[] = ".native-formats-XXXXXX";
  int fd = mkstemp(table);
  if (fd < 0) return false;
  if (write(fd, formats->pairs.data, formats->pairs.size) == (ssize_t)formats->pairs.size)
    formats->table = open(table, O_RDONLY | O_CLOEXEC);
  close(fd);
  if (unlink(table) || formats->table < 0) return false;
  if (!wl_global_create(server->display, &zwp_linux_dmabuf_v1_interface, 4, formats, bind_manager)) return false;
  formats->timelines = timeline_start(server, path);
  fprintf(stderr, "native DMA-BUF: %s, %zu RGB layouts\n", path, formats->pairs.size / sizeof(struct pair));
  return true;
}

// Keep imported images and their client release points alive until
// sampling finishes. The parent or display waits on the target's write
// fence. A driver without sync-file support uses a synchronous finish.
struct pending_reads {
  struct server *server;
  struct wl_list link;
  struct wl_event_source *source;
  int fd;
  size_t count;
  pixman_image_t *images[];
};

static int retire_reads(int fd, uint32_t mask, void *data) {
  struct pending_reads *reads = data;
  wl_event_source_remove(reads->source);
  wl_list_remove(&reads->link);
  close(reads->fd);
  struct server *server = reads->server;
  if (server->gpu_ready && server->publish && !server->failed) {
    server->gpu_pending = false;
    if (mask & WL_EVENT_READABLE) server->gpu_ready(server);
    else {
      server->failed = 1;
      wl_display_terminate(server->display);
    }
  }
  for (size_t i = 0; i < reads->count; i++) pixman_image_unref(reads->images[i]);
  free(reads);
  return 0;
}

bool dma_publish(struct server *server, int target, int fence) {
  struct dma_formats *formats = gpu_formats(server->graphics);
  if (fence < 0) return false;
  if (!formats || !dmabuf_import_fence(target, fence, true)) goto failed;
  size_t count = server->draws.size / sizeof(struct scene_draw);
  struct pending_reads *reads = calloc(1, sizeof *reads + count * sizeof *reads->images);
  if (!reads) goto failed;
  reads->source = wl_event_loop_add_fd(wl_display_get_event_loop(server->display), fence,
                                       WL_EVENT_READABLE, retire_reads, reads);
  if (!reads->source) {
    free(reads);
    goto failed;
  }
  reads->server = server;
  reads->fd = fence;
  if (server->gpu_ready) server->gpu_pending = true;
  wl_list_insert(&formats->reads, &reads->link);
  struct scene_draw *draw;
  wl_array_for_each(draw, &server->draws) {
    pixman_image_t *image = draw->view->buffer->image;
    struct texture *texture = pixman_image_get_destroy_data(image);
    if (texture && texture->buffer) reads->images[reads->count++] = pixman_image_ref(image);
  }
  return true;
failed:
  close(fence);
  return false;
}

void dma_finish(struct dma_formats *formats) {
  if (!formats) return;
  // The caller has drained the device before destroying its context.
  struct pending_reads *reads, *next;
  wl_list_for_each_safe(reads, next, &formats->reads, link) retire_reads(reads->fd, 0, reads);
  timeline_finish(formats->timelines);
  if (formats->table >= 0) close(formats->table);
  wl_array_release(&formats->pairs);
  wl_array_release(&formats->indices);
  free(formats);
}

struct dma_formats *dma_start(struct server *server, struct graphics *gpu) {
  struct dma_formats *formats = calloc(1, sizeof *formats);
  if (!formats) return NULL;
  formats->gpu = gpu;
  wl_list_init(&formats->reads);
  formats->table = -1;
  wl_array_init(&formats->pairs);
  wl_array_init(&formats->indices);
  if (!init_formats(formats, server)) {
    dma_finish(formats);
    return NULL;
  }
  return formats;
}
