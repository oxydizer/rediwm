// EGL owns a private offscreen context in the opt-in native executable.
// Nested output can render into a parent-imported texture instead of reading pixels back.
#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <unistd.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <sys/stat.h>
#include <stdio.h>
#include "scene_dma_image.h"
#include <stdlib.h>
#include <string.h>
#include "gles.h"
#include "texture_mapping.h"
#include "dmabuf.h"
#include "scene_program_build.h"

// GLES2 headers need not define the GLES3 core token. Enable this
// pixel-store operation only when pack_rows confirms a GLES3 context.
#ifndef GL_PACK_ROW_LENGTH
#define GL_PACK_ROW_LENGTH 0x0D02
#endif

struct gpu_image { GLuint name; int fd; };

struct graphics {
  EGLDisplay display;
  PFNEGLCREATEIMAGEKHRPROC create;
  PFNEGLDESTROYIMAGEKHRPROC destroy;
  PFNGLEGLIMAGETARGETTEXTURE2DOESPROC bind;
  PFNEGLDUPNATIVEFENCEFDANDROIDPROC export_fence;
  EGLContext context;
  EGLSurface pbuffer;
  struct program shaped, converted, linear, linear_color, encode;
  GLuint linear_texture;
  int linear_width, linear_height;
  float hdr_white;
  struct dma_formats *formats;
  GLuint framebuffer, color;
  uint32_t *readback;
  size_t capacity;
  int width, height;
  bool disabled, pack_rows, read_bgra;
};

static void report(const char *message) {
  fprintf(stderr, "native GLES: %s\n", message);
}

void gles_finish(struct graphics *graphics) {
  if (!graphics) return;
  if (graphics->formats) glFinish();
  dma_finish(graphics->formats);
  if (graphics->display != EGL_NO_DISPLAY) {
    if (graphics->context != EGL_NO_CONTEXT) {
      if (eglGetCurrentContext() == graphics->context) {
        glDeleteProgram(graphics->shaped.id);
        glDeleteProgram(graphics->converted.id);
        glDeleteProgram(graphics->linear.id);
        glDeleteProgram(graphics->linear_color.id);
        glDeleteProgram(graphics->encode.id);
        glDeleteTextures(1, &graphics->linear_texture);
        glDeleteFramebuffers(1, &graphics->framebuffer);
        glDeleteTextures(1, &graphics->color);
        eglMakeCurrent(graphics->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
      }
      eglDestroyContext(graphics->display, graphics->context);
    }
    if (graphics->pbuffer != EGL_NO_SURFACE) eglDestroySurface(graphics->display, graphics->pbuffer);
    eglTerminate(graphics->display);
  }
  free(graphics->readback);
  free(graphics);
}

static bool collect(struct graphics *gpu, struct dma_formats *formats, PFNEGLQUERYDMABUFMODIFIERSEXTPROC query, uint32_t format) {
  EGLint count = 0;
  if (!query(gpu->display, format, 0, NULL, NULL, &count) || count <= 0) return true;
  EGLuint64KHR *modifiers = calloc(count, sizeof *modifiers);
  EGLBoolean *external = calloc(count, sizeof *external);
  bool ok = modifiers && external && query(gpu->display, format, count, modifiers, external, &count);
  for (int i = 0; ok && i < count; i++) {
    if (!external[i]) ok = dma_offer(formats, format, modifiers[i]);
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
static EGLDisplay dma_display(const char *node) {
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

const char *gpu_enumerate(struct graphics *gpu, struct dma_formats *formats) {
  EGLDisplay display = gpu->display;
  const char *extensions = eglQueryString(display, EGL_EXTENSIONS);
  if (!extensions || !strstr(extensions, "EGL_EXT_image_dma_buf_import_modifiers")) return NULL;
  PFNEGLQUERYDISPLAYATTRIBEXTPROC query = (PFNEGLQUERYDISPLAYATTRIBEXTPROC)eglGetProcAddress("eglQueryDisplayAttribEXT");
  PFNEGLQUERYDMABUFMODIFIERSEXTPROC modifiers =
      (PFNEGLQUERYDMABUFMODIFIERSEXTPROC)eglGetProcAddress("eglQueryDmaBufModifiersEXT");
  gpu->create = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
  gpu->destroy = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
  gpu->bind = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
  if (strstr(extensions, "EGL_ANDROID_native_fence_sync"))
    gpu->export_fence = (PFNEGLDUPNATIVEFENCEFDANDROIDPROC)eglGetProcAddress("eglDupNativeFenceFDANDROID");
  EGLAttrib device = 0;
  if (!query || !modifiers || !gpu->create || !gpu->destroy || !gpu->bind ||
      !query(display, EGL_DEVICE_EXT, &device) || !device) return NULL;
  struct stat info;
  const char *path = render_node((EGLDeviceEXT)device, &info);
  if (!path) return NULL;
  const uint32_t rgb[] = {DRM_FORMAT_ARGB8888, DRM_FORMAT_XRGB8888, DRM_FORMAT_ABGR8888, DRM_FORMAT_XBGR8888};
  for (size_t i = 0; i < sizeof rgb / sizeof *rgb; i++)
    if (!collect(gpu, formats, modifiers, rgb[i])) return NULL;
  return path;
}

static bool create_context(struct graphics *graphics) {
  static const EGLint config_attributes[] = {
    EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
    EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
  static const EGLint context_attributes[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
  static const EGLint size[] = {EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE};
  // Never connect to an ambient X11 or Wayland display.
  const char *node = getenv("REDIWM_RENDER_DRM_DEVICE");
  EGLDisplay display = dma_display(node);
  if (display == EGL_NO_DISPLAY && node && *node) report("requested DRM render node unavailable");
  if (display == EGL_NO_DISPLAY || !eglInitialize(display, NULL, NULL)) return false;
  graphics->display = display;
  EGLConfig config;
  EGLint count;
  if (!eglBindAPI(EGL_OPENGL_ES_API) ||
      !eglChooseConfig(display, config_attributes, &config, 1, &count) || !count) return false;
  graphics->pbuffer = eglCreatePbufferSurface(display, config, size);
  graphics->context = eglCreateContext(display, config, EGL_NO_CONTEXT, context_attributes);
  return graphics->pbuffer != EGL_NO_SURFACE && graphics->context != EGL_NO_CONTEXT &&
         eglMakeCurrent(display, graphics->pbuffer, graphics->pbuffer, graphics->context);
}

static void gles_sampling(void) {
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
}

struct gpu_image *gpu_import(struct graphics *gpu, const struct dma_layout *params, bool target) {
  // Some GLES drivers cannot attach an X2R10G10B10 texture. The encode
  // writes opaque alpha, so expose the two unused bits as alpha to EGL.
  uint32_t format = target && params->format == DRM_FORMAT_XRGB2101010 ?
                    DRM_FORMAT_ARGB2101010 : params->format;
  EGLImageKHR image = scene_dma_image(gpu->create, gpu->display, params->width, params->height, format,
      params->modifier, params->planes, params->fd, params->offset, params->stride, EGL_NONE, EGL_NONE);
  if (image == EGL_NO_IMAGE_KHR) return 0;
  GLuint texture;
  glGenTextures(1, &texture);
  glBindTexture(GL_TEXTURE_2D, texture);
  gles_sampling();
  gpu->bind(GL_TEXTURE_2D, image);
  gpu->destroy(gpu->display, image);
  if (glGetError() != GL_NO_ERROR) {
    glDeleteTextures(1, &texture);
    return 0;
  }
  struct gpu_image *result = malloc(sizeof *result);
  if (result) {
    result->name = texture;
    result->fd = target ? fcntl(params->fd[0], F_DUPFD_CLOEXEC, 0) : -1;
  }
  else glDeleteTextures(1, &texture);
  return result;
}

void gpu_drop(struct gpu_image *image) {
  if (!image) return;
  if (image->fd >= 0) close(image->fd);
  glDeleteTextures(1, &image->name);
  free(image);
}

struct graphics *gles_start(struct server *server) {
  struct graphics *graphics = calloc(1, sizeof *graphics);
  const uint32_t one = 1;
  if (*(const uint8_t *)&one != 1 || !graphics || !create_context(graphics)) goto failed;
  if (!scene_program_build(&graphics->shaped, 0, SHADER_SHAPED, 0, false, report)) goto failed;
  glUseProgram(graphics->shaped.id);
  glGenFramebuffers(1, &graphics->framebuffer);
  glGenTextures(1, &graphics->color);
  glBindFramebuffer(GL_FRAMEBUFFER, graphics->framebuffer);
  glBindTexture(GL_TEXTURE_2D, graphics->color);
  gles_sampling();
  glEnableVertexAttribArray(0);
  glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, positions);
  glEnable(GL_BLEND);
  glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
  glDisable(GL_DITHER);
  if (glGetError() != GL_NO_ERROR) goto failed;
  fprintf(stderr, "native GLES renderer: %s\n", glGetString(GL_RENDERER));
  const char *extensions = (const char *)glGetString(GL_EXTENSIONS);
  graphics->read_bgra = extensions && strstr(extensions, "GL_EXT_read_format_bgra");
  const char *version = (const char *)glGetString(GL_VERSION);
  graphics->pack_rows = version && !strncmp(version, "OpenGL ES 3.", 12);
  graphics->formats = dma_start(server, graphics);
  return graphics;
failed:
  fprintf(stderr, "native GLES unavailable (EGL %#x), using Pixman\n", eglGetError());
  gles_finish(graphics);
  return NULL;
}

static bool resize(struct graphics *graphics, int width, int height) {
  if (graphics->width == width && graphics->height == height) return true;
  glBindTexture(GL_TEXTURE_2D, graphics->color);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, graphics->color, 0);
  if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return false;
  graphics->width = width;
  graphics->height = height;
  return true;
}

static void forget_texture(pixman_image_t *image, void *data) {
  struct texture *texture = data;
  glDeleteTextures(1, &texture->name);
  free(data);
}

static bool bind_image(pixman_image_t *image, bool *inverted) {
  struct texture *texture = pixman_image_get_destroy_data(image);
  if (texture) {
    *inverted = texture->inverted;
    glBindTexture(GL_TEXTURE_2D, texture->image ? texture->image->name : texture->name);
    return true;
  }
  texture = calloc(1, sizeof *texture);
  if (!texture) return false;
  glGenTextures(1, &texture->name);
  glBindTexture(GL_TEXTURE_2D, texture->name);
  gles_sampling();
  // Owned images are tight ARGB words. GL_BGRA_EXT describes their byte
  // order on little-endian hosts. A rejected format falls back for this frame.
  glTexImage2D(GL_TEXTURE_2D, 0, GL_BGRA_EXT, pixman_image_get_width(image),
      pixman_image_get_height(image), 0, GL_BGRA_EXT, GL_UNSIGNED_BYTE, pixman_image_get_data(image));
  pixman_image_set_destroy_function(image, forget_texture, texture);
  return glGetError() == GL_NO_ERROR;
}

static bool paint(struct graphics *graphics, const struct scene_draw *draw) {
  const struct scene_view *view = draw->view;
  float color[4];
  bool convert = color_uniforms(view, color, graphics->hdr_white);
  struct program *program = convert ? &graphics->converted : &graphics->shaped;
  unsigned flags = convert ? SHADER_CLIENT_COLOR : 0;
  if (graphics->hdr_white) {
    program = convert ? &graphics->linear_color : &graphics->linear;
    flags |= SHADER_LINEAR;
  }
  if (!program->id && !scene_program_build(program, 0, SHADER_SHAPED, flags, false, report))
    return false;
  glUseProgram(program->id);
  uniform_2f(program, program->loc.target, graphics->width, graphics->height);
  if (convert) uniform_4fv(program, program->loc.source_color, 1, color);
  bool inverted = false;
  if (!bind_image(view->buffer->image, &inverted)) return false;
  float uv[8], dst[4];
  if (!texture_mapping(draw, inverted, uv, dst)) return false;
  const struct rediwm_content *content = &view->item.content;
  uniform_4fv(program, program->loc.coords, 2, uv);
  uniform_4fv(program, program->loc.dst, 1, dst);
  uniform_1f(program, program->loc.alpha, content->opacity);
  uniform_1f(program, program->loc.opaque, pixman_image_get_format(view->buffer->image) == PIXMAN_x8r8g8b8);
  glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
  return true;
}

static bool read_pixels(pixman_image_t *image, struct rediwm_snap area, struct graphics *graphics) {
  // The private context uses a zero pack row length outside readback.
  // On little-endian hosts BGRA bytes already form Pixman ARGB words.
  int stride = pixman_image_get_stride(image) / 4;
  uint32_t *dest = pixman_image_get_data(image) + area.y * stride + area.x;
  uint32_t *packed = dest;
  bool partial = area.width != stride && area.height > 1;
  bool bgra = graphics && graphics->read_bgra;
  bool strided = partial && bgra && graphics->pack_rows;
  if (partial && !strided) {
    if (!graphics) return false;
    size_t count = (size_t)area.width * area.height;
    if (count > graphics->capacity) {
      uint32_t *next = realloc(graphics->readback, count * sizeof *next);
      if (!next) return false;
      graphics->readback = next;
      graphics->capacity = count;
    }
    packed = graphics->readback;
  }
  if (strided) glPixelStorei(GL_PACK_ROW_LENGTH, stride);
  glReadPixels(area.x, area.y, area.width, area.height, bgra ? GL_BGRA_EXT : GL_RGBA, GL_UNSIGNED_BYTE, packed);
  if (strided) glPixelStorei(GL_PACK_ROW_LENGTH, 0);
  GLenum error = glGetError();
  // Some drivers advertise BGRA but restrict the format/type pair on
  // this attachment. Retry once using the portable GLES pair.
  if (bgra && (error == GL_INVALID_OPERATION || error == GL_INVALID_ENUM)) {
    graphics->read_bgra = false;
    return read_pixels(image, area, graphics);
  }
  if (error != GL_NO_ERROR) return false;
  if (bgra) {
    if (packed != dest)
      for (int y = 0; y < area.height; y++)
        memcpy(dest + y * stride, packed + y * area.width, area.width * sizeof *dest);
    return true;
  }
  for (int y = 0; y < area.height; y++) {
    for (int x = 0; x < area.width; x++) {
      const uint8_t *rgba = (const uint8_t *)&packed[y * area.width + x];
      dest[y * stride + x] = ((uint32_t)rgba[3] << 24) | (rgba[0] << 16) | (rgba[1] << 8) | rgba[2];
    }
  }
  return true;
}

// A frame failure can switch to Pixman while earlier imported buffers are
// still in the tree. Only then populate their software backing.
bool gpu_materialize(pixman_image_t *image) {
  struct texture *texture = pixman_image_get_destroy_data(image);
  if (!texture || !texture->buffer || texture->copied) return true;
  GLint previous;
  GLuint framebuffer;
  glGetIntegerv(GL_FRAMEBUFFER_BINDING, &previous);
  glGenFramebuffers(1, &framebuffer);
  glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture->image->name, 0);
  struct rediwm_snap extent = {0, 0, pixman_image_get_width(image), pixman_image_get_height(image)};
  bool ok = glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE && read_pixels(image, extent, NULL);
  glBindFramebuffer(GL_FRAMEBUFFER, previous);
  glDeleteFramebuffers(1, &framebuffer);
  if (!ok) return false;
  if (texture->inverted) {
    int width = pixman_image_get_width(image), height = pixman_image_get_height(image);
    uint32_t *pixels = pixman_image_get_data(image);
    for (int y = 0; y < height / 2; y++) {
      uint32_t *top = pixels + y * width, *bottom = pixels + (height - y - 1) * width;
      for (int x = 0; x < width; x++) {
        uint32_t swap = top[x];
        top[x] = bottom[x];
        bottom[x] = swap;
      }
    }
  }
  texture->copied = true;
  return true;
}

struct dma_formats *gpu_formats(struct graphics *graphics) {
  return graphics && !graphics->disabled ? graphics->formats : NULL;
}

static bool draw_area(struct server *server, struct rediwm_snap area, const struct output_head *head) {
  struct graphics *graphics = server->graphics;
  glViewport(0, 0, graphics->width, graphics->height);
  glEnable(GL_SCISSOR_TEST);
  glScissor(area.x, area.y, area.width, area.height);
  glClearColor(0, 0, 0, 1);
  glClear(GL_COLOR_BUFFER_BIT);
  struct scene_draw *draw;
  wl_array_for_each(draw, &server->draws) {
    struct scene_draw local = *draw;
    if (head) {
      if (draw->head != head->index) continue;
      local.target.x -= head->pixels.x;
      local.target.y -= head->pixels.y;
    }
    if (draw_intersects(&local, area) && !paint(graphics, &local)) goto failed;
  }

  glDisable(GL_SCISSOR_TEST);
  return glGetError() == GL_NO_ERROR;
failed:
  glDisable(GL_SCISSOR_TEST);
  return false;
}

static bool publish_fence(struct server *server, struct gpu_image *target) {
  struct graphics *gpu = server->graphics;
  if (!gpu->export_fence || target->fd < 0) return false;
  EGLSync sync = eglCreateSync(gpu->display, EGL_SYNC_NATIVE_FENCE_ANDROID, NULL);
  if (sync == EGL_NO_SYNC) return false;
  glFlush();
  int fd = gpu->export_fence(gpu->display, sync);
  eglDestroySync(gpu->display, sync);
  return dma_publish(server, target->fd, fd);
}

// Blend in the same FP16 BT.2020 space as the production pass. The
// separate encode pass maps one unit of linear white to the configured nits.
static bool hdr_frame(struct server *server, unsigned head, GLuint destination) {
  struct graphics *gpu = server->graphics;
  struct program *encode = &gpu->encode;
  if (!encode->id && !scene_program_build(encode, 0, SHADER_ENCODE, 0, false, report)) return false;
  if (!gpu->linear_texture) glGenTextures(1, &gpu->linear_texture);
  glBindTexture(GL_TEXTURE_2D, gpu->linear_texture);
  if (gpu->linear_width != gpu->width || gpu->linear_height != gpu->height) {
    gles_sampling();
    enum { half_float = 0x140b };
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA16F_EXT, gpu->width, gpu->height, 0, GL_RGBA, half_float, NULL);
    if (glGetError() != GL_NO_ERROR) return false;
    gpu->linear_width = gpu->width;
    gpu->linear_height = gpu->height;
  }
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, gpu->linear_texture, 0);
  struct rediwm_snap extent = {0, 0, gpu->width, gpu->height};
  if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE ||
      !draw_area(server, extent, &server->heads[head])) return false;
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, destination, 0);
  if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return false;
  static const float identity[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
  glDisable(GL_BLEND);
  glUseProgram(encode->id);
  glBindTexture(GL_TEXTURE_2D, gpu->linear_texture);
  uniform_2f(encode, encode->loc.target, gpu->width, gpu->height);
  uniform_mat3(encode, encode->loc.adjust, identity);
  uniform_1f(encode, encode->loc.mode, 1);
  uniform_1f(encode, encode->loc.white, gpu->hdr_white / 10000.f);
  glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
  glEnable(GL_BLEND);
  return glGetError() == GL_NO_ERROR;
}

bool gpu_render(struct server *server, struct gpu_image *target, unsigned head, struct rediwm_snap repair, float hdr_white) {
  GLuint texture = target->name;
  struct graphics *graphics = server->graphics;
  if (!gpu_formats(graphics)) return false;
  // The private color buffer is stale after a direct frame. Reset its
  // extent so the next CPU-backed frame recreates the attachment.
  graphics->width = server->heads[head].pixels.width;
  graphics->height = server->heads[head].pixels.height;
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
  graphics->hdr_white = hdr_white;
  bool ok = glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE &&
            (hdr_white ? hdr_frame(server, head, texture) : draw_area(server, repair, &server->heads[head]));
  graphics->hdr_white = 0;
  if (!ok || !publish_fence(server, target)) glFinish();
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
  graphics->width = graphics->height = 0;
  return glGetError() == GL_NO_ERROR && ok;
}

bool gles_frame(struct server *server) {
  struct graphics *graphics = server->graphics;
  if (!graphics || graphics->disabled) return false;
  int width = pixman_image_get_width(server->output), height = pixman_image_get_height(server->output);
  if (!resize(graphics, width, height)) goto failed;
  if (draw_area(server, server->damage, NULL) && read_pixels(server->output, server->damage, graphics)) return true;
failed:
  glDisable(GL_SCISSOR_TEST);
  server->damage = full_frame(server);
  glFinish();
  report("frame failed, using Pixman");
  graphics->disabled = true;
  return false;
}
