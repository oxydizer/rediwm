// Linux DMA-BUF v4. Advertise the rendering EGL device and only 2D-sampleable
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
#include "scene_dma_image.h"
#include <GLES2/gl2ext.h>
#include "linux-dmabuf-server.h"

struct pair {
  uint32_t format, padding;
  uint64_t modifier;
};
_Static_assert(sizeof(struct pair) == 16, "linux-dmabuf format table layout");

struct dma_formats {
  EGLDisplay display;
  PFNEGLCREATEIMAGEKHRPROC create;
  PFNEGLDESTROYIMAGEKHRPROC destroy;
  PFNGLEGLIMAGETARGETTEXTURE2DOESPROC bind;
  struct timeline_manager *timelines;
  dev_t device;
  const char *node;
  struct wl_array pairs, indices;
  int table;
};

struct params {
  struct dma_formats *formats;
  int fd[SCENE_DMA_PLANES];
  uint32_t offset[SCENE_DMA_PLANES], stride[SCENE_DMA_PLANES];
  uint64_t modifier;
  unsigned planes;
  bool used;
};

struct dma_buffer {
  struct wl_resource *resource;
  GLuint texture;
  int width, height;
  pixman_format_code_t format;
  bool inverted;
  unsigned attachments;
  bool implicit_release;
};

static const struct wl_buffer_interface buffer_requests = {.destroy = destroy_request};

static void dispose(struct dma_buffer *buffer) {
  if (buffer->resource || buffer->attachments) return;
  glDeleteTextures(1, &buffer->texture);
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
  texture->name = buffer->texture;
  texture->inverted = buffer->inverted;
  buffer->attachments++;
  pixman_image_set_destroy_function(image, release_image, texture);
  return image;
}

static void close_planes(struct params *params) {
  for (int i = 0; i < SCENE_DMA_PLANES; i++) {
    if (params->fd[i] >= 0) close(params->fd[i]);
    params->fd[i] = -1;
  }
}

static void params_gone(struct wl_resource *resource) {
  struct params *params = wl_resource_get_user_data(resource);
  close_planes(params);
  free(params);
}

static void add(struct wl_client *client, struct wl_resource *resource, int fd, uint32_t index,
                uint32_t offset, uint32_t stride, uint32_t high, uint32_t low) {
  struct params *params = wl_resource_get_user_data(resource);
  uint64_t modifier = (uint64_t)high << 32 | low;
  if (wl_resource_get_version(resource) < 3) modifier = DRM_FORMAT_MOD_INVALID;
  if (params->used)
    wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_ALREADY_USED, "params used");
  else if (index >= SCENE_DMA_PLANES)
    wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_PLANE_IDX, "invalid plane");
  else if (params->fd[index] >= 0)
    wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_PLANE_SET, "duplicate plane");
  else if (params->planes && modifier != params->modifier)
    wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT, "mixed modifiers");
  else if (offset > INT_MAX || !stride || stride > INT_MAX)
    wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_OUT_OF_BOUNDS, "invalid plane layout");
  else {
    params->fd[index] = fd;
    params->offset[index] = offset;
    params->stride[index] = stride;
    params->modifier = modifier;
    params->planes++;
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

static GLuint import_texture(struct params *params, int width, int height, uint32_t format) {
  struct dma_formats *formats = params->formats;
  EGLImageKHR image = scene_dma_image(formats->create, formats->display, width, height, format,
      params->modifier, params->planes, params->fd, params->offset, params->stride, EGL_NONE, EGL_NONE);
  if (image == EGL_NO_IMAGE_KHR) return 0;
  GLuint texture;
  glGenTextures(1, &texture);
  glBindTexture(GL_TEXTURE_2D, texture);
  gles_sampling();
  formats->bind(GL_TEXTURE_2D, image);
  formats->destroy(formats->display, image);
  if (glGetError() != GL_NO_ERROR) {
    glDeleteTextures(1, &texture);
    return 0;
  }
  return texture;
}

const char *dma_node(struct dma_formats *formats) {
  return formats ? formats->node : NULL;
}

GLuint dma_target(struct dma_formats *formats, int width, int height, uint64_t modifier,
                  unsigned planes, const int *fd, const uint32_t *offset, const uint32_t *stride) {
  if (!formats || !planes || planes > SCENE_DMA_PLANES) return 0;
  struct params params = {.formats = formats, .modifier = modifier, .planes = planes};
  for (unsigned i = 0; i < planes; i++) {
    params.fd[i] = fd[i];
    params.offset[i] = offset[i];
    params.stride[i] = stride[i];
  }
  return import_texture(&params, width, height, DRM_FORMAT_XRGB8888);
}

static void create_buffer(struct wl_client *client, struct wl_resource *resource, uint32_t id,
                          int32_t width, int32_t height, uint32_t format, uint32_t flags) {
  struct params *params = wl_resource_get_user_data(resource);
  if (params->used)
    return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_ALREADY_USED, "params used");
  params->used = true;
  if (width <= 0 || height <= 0)
    return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_DIMENSIONS, "empty buffer");
  if (!params->planes || params->fd[0] < 0)
    return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INCOMPLETE, "missing first plane");
  for (unsigned i = 0; i < params->planes; i++)
    if (params->fd[i] < 0)
      return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INCOMPLETE, "missing plane");
  if (!supported(params->formats, format, params->modifier, wl_resource_get_version(resource) < 3))
    return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT, "unsupported layout");

  if (params->modifier == DRM_FORMAT_MOD_LINEAR && width <= MAX_SIDE && height <= MAX_SIDE) {
    uint64_t row_bytes = (uint64_t)width * 4;
    uint64_t end = params->offset[0] + (uint64_t)(height - 1) * params->stride[0] + row_bytes;
    struct stat info;
    if (params->stride[0] < row_bytes || (fstat(params->fd[0], &info) == 0 &&
        info.st_size > 0 && end > (uint64_t)info.st_size))
      return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_OUT_OF_BOUNDS, "short linear plane");
  }
  GLuint texture = 0;
  if (width <= MAX_SIDE && height <= MAX_SIDE && !(flags & ~ZWP_LINUX_BUFFER_PARAMS_V1_FLAGS_Y_INVERT))
    texture = import_texture(params, width, height, format);
  close_planes(params);
  if (!texture) {
    if (!id) return zwp_linux_buffer_params_v1_send_failed(resource);
    return wl_resource_post_error(resource, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_WL_BUFFER, "EGL import failed");
  }
  struct dma_buffer *buffer = calloc(1, sizeof *buffer);
  if (!buffer) {
    glDeleteTextures(1, &texture);
    return wl_client_post_no_memory(client);
  }
  buffer->texture = texture;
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
  for (int i = 0; i < SCENE_DMA_PLANES; i++) params->fd[i] = -1;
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

static bool collect(struct dma_formats *formats, PFNEGLQUERYDMABUFMODIFIERSEXTPROC query, uint32_t format) {
  EGLint count = 0;
  if (!query(formats->display, format, 0, NULL, NULL, &count) || count <= 0) return true;
  EGLuint64KHR *modifiers = calloc(count, sizeof *modifiers);
  EGLBoolean *external = calloc(count, sizeof *external);
  bool ok = modifiers && external && query(formats->display, format, count, modifiers, external, &count);
  for (int i = 0; ok && i < count; i++) {
    if (external[i] || supported(formats, format, modifiers[i], false)) continue;
    size_t index = formats->pairs.size / sizeof(struct pair);
    struct pair *pair = wl_array_add(&formats->pairs, sizeof *pair);
    uint16_t *entry = wl_array_add(&formats->indices, sizeof *entry);
    if (!pair || !entry || index > UINT16_MAX) {
      ok = false;
      break;
    }
    *pair = (struct pair){.format = format, .modifier = modifiers[i]};
    *entry = index;
  }
  free(modifiers);
  free(external);
  return ok;
}

static const char *render_node(EGLDeviceEXT device, struct stat *info) {
  PFNEGLQUERYDEVICESTRINGEXTPROC query = (PFNEGLQUERYDEVICESTRINGEXTPROC)eglGetProcAddress("eglQueryDeviceStringEXT");
  if (!query) return NULL;
  const char *path = query(device, EGL_DRM_RENDER_NODE_FILE_EXT);
  return path && !stat(path, info) && S_ISCHR(info->st_mode) ? path : NULL;
}

// Choose the device before creating a context. Offloading a surfaceless
// display can otherwise leave EGL reporting a different device for feedback.
EGLDisplay dma_display(const char *node) {
  if (!node || !*node)
    return eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
  PFNEGLQUERYDEVICESEXTPROC enumerate = (PFNEGLQUERYDEVICESEXTPROC)eglGetProcAddress("eglQueryDevicesEXT");
  struct stat wanted;
  EGLint count = 0;
  if (!enumerate || stat(node, &wanted) || !S_ISCHR(wanted.st_mode) ||
      !enumerate(0, NULL, &count) || count <= 0) return EGL_NO_DISPLAY;
  EGLDeviceEXT *devices = calloc(count, sizeof *devices);
  if (!devices) return EGL_NO_DISPLAY;
  EGLDisplay display = EGL_NO_DISPLAY;
  if (enumerate(count, devices, &count)) {
    for (int i = 0; i < count; i++) {
      struct stat candidate;
      if (!render_node(devices[i], &candidate) || candidate.st_rdev != wanted.st_rdev) continue;
      display = eglGetPlatformDisplay(EGL_PLATFORM_DEVICE_EXT, devices[i], NULL);
      break;
    }
  }
  free(devices);
  return display;
}

static bool init_formats(struct dma_formats *formats, struct server *server) {
  EGLDisplay display = formats->display;
  const char *extensions = eglQueryString(display, EGL_EXTENSIONS);
  if (!extensions || !strstr(extensions, "EGL_EXT_image_dma_buf_import_modifiers")) return false;
  PFNEGLQUERYDISPLAYATTRIBEXTPROC query = (PFNEGLQUERYDISPLAYATTRIBEXTPROC)eglGetProcAddress("eglQueryDisplayAttribEXT");
  PFNEGLQUERYDMABUFMODIFIERSEXTPROC modifiers =
      (PFNEGLQUERYDMABUFMODIFIERSEXTPROC)eglGetProcAddress("eglQueryDmaBufModifiersEXT");
  formats->create = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
  formats->destroy = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
  formats->bind = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
  EGLAttrib device = 0;
  if (!query || !modifiers || !formats->create || !formats->destroy || !formats->bind ||
      !query(display, EGL_DEVICE_EXT, &device) || !device) return false;
  struct stat info;
  const char *path = render_node((EGLDeviceEXT)device, &info);
  if (!path) return false;
  formats->device = info.st_rdev;
  formats->node = path;
  const uint32_t rgb[] = {DRM_FORMAT_ARGB8888, DRM_FORMAT_XRGB8888, DRM_FORMAT_ABGR8888, DRM_FORMAT_XBGR8888};
  for (size_t i = 0; i < sizeof rgb / sizeof *rgb; i++)
    if (!collect(formats, modifiers, rgb[i])) return false;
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

void dma_finish(struct dma_formats *formats) {
  if (!formats) return;
  timeline_finish(formats->timelines);
  if (formats->table >= 0) close(formats->table);
  wl_array_release(&formats->pairs);
  wl_array_release(&formats->indices);
  free(formats);
}

struct dma_formats *dma_start(struct server *server, EGLDisplay display) {
  struct dma_formats *formats = calloc(1, sizeof *formats);
  if (!formats) return NULL;
  formats->display = display;
  formats->table = -1;
  wl_array_init(&formats->pairs);
  wl_array_init(&formats->indices);
  if (!init_formats(formats, server)) {
    dma_finish(formats);
    return NULL;
  }
  return formats;
}
