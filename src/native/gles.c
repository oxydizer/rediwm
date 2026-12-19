// EGL owns a private offscreen context in the opt-in native executable.
// Surface storage and the final readback remain shared with the Pixman path.
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <stdio.h>
#include <stdlib.h>
#include "gles.h"
#include "surface_transform.h"
#include "dmabuf.h"
#include "scene_program_build.h"

struct graphics {
  EGLDisplay display;
  EGLContext context;
  EGLSurface pbuffer;
  struct program shaped;
  struct dma_formats *formats;
  GLuint framebuffer, color;
  int width, height;
  bool disabled;
};

static void report(const char *message) {
  fprintf(stderr, "native GLES: %s\n", message);
}

void gles_finish(struct graphics *graphics) {
  if (!graphics) return;
  dma_finish(graphics->formats);
  if (graphics->display != EGL_NO_DISPLAY) {
    if (graphics->context != EGL_NO_CONTEXT) {
      if (eglGetCurrentContext() == graphics->context) {
        glDeleteProgram(graphics->shaped.id);
        glDeleteFramebuffers(1, &graphics->framebuffer);
        glDeleteTextures(1, &graphics->color);
        eglMakeCurrent(graphics->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
      }
      eglDestroyContext(graphics->display, graphics->context);
    }
    if (graphics->pbuffer != EGL_NO_SURFACE) eglDestroySurface(graphics->display, graphics->pbuffer);
    eglTerminate(graphics->display);
  }
  free(graphics);
}

static bool create_context(struct graphics *graphics) {
  static const EGLint config_attributes[] = {
    EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
    EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
  static const EGLint context_attributes[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
  static const EGLint size[] = {EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE};
  // Never connect to an ambient X11 or Wayland display.
  EGLDisplay display = eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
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

void gles_sampling(void) {
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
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
  graphics->formats = dma_start(server, graphics->display);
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
  glViewport(0, 0, width, height);
  uniform_2f(&graphics->shaped, graphics->shaped.loc.target, width, height);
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
    glBindTexture(GL_TEXTURE_2D, texture->name);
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

static bool paint(struct program *program, const struct surface *surface) {
  bool inverted = false;
  if (!bind_image(surface->buffer->image, &inverted)) return false;
  const struct surface_layout *layout = &surface->layout;
  const struct rediwm_content *content = &surface->item.content;
  const struct rediwm_source_box source = content->src_box;
  const enum wl_output_transform inverse = surface_inverse(content->transform);
  const int width = pixman_image_get_width(surface->buffer->image);
  const int height = pixman_image_get_height(surface->buffer->image);
  float uv[8];
  for (int i = 0; i < 4; i++) {
    double x = (layout->x + positions[2 * i] * layout->width) / surface->item.width;
    double y = (layout->y + positions[2 * i + 1] * layout->height) / surface->item.height;
    double u, v;
    if (!surface_source_uv(inverse, x, y, &u, &v)) return false;
    uv[2 * i] = (source.x + source.width * u) / width;
    double sample_y = (source.y + source.height * v) / height;
    uv[2 * i + 1] = inverted ? 1 - sample_y : sample_y;
  }
  uniform_4fv(program, program->loc.coords, 2, uv);
  uniform_4f(program, program->loc.dst, surface->box.x + layout->x, surface->box.y + layout->y,
             layout->dest_width, layout->dest_height);
  uniform_1f(program, program->loc.alpha, content->opacity);
  uniform_1f(program, program->loc.opaque, pixman_image_get_format(surface->buffer->image) == PIXMAN_x8r8g8b8);
  glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
  return true;
}

static bool read_pixels(pixman_image_t *image) {
  // Row zero is at GL's bottom edge both on upload and readback.
  int width = pixman_image_get_width(image), height = pixman_image_get_height(image);
  uint32_t *pixels = pixman_image_get_data(image);
  glReadPixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
  if (glGetError() != GL_NO_ERROR) return false;
  for (int i = 0; i < width * height; i++) {
    const uint8_t *rgba = (const uint8_t *)&pixels[i];
    pixels[i] = ((uint32_t)rgba[3] << 24) | (rgba[0] << 16) | (rgba[1] << 8) | rgba[2];
  }
  return true;
}

// A frame failure can switch to Pixman while earlier imported buffers are
// still in the tree. Only then populate their software backing.
bool gles_materialize(pixman_image_t *image) {
  struct texture *texture = pixman_image_get_destroy_data(image);
  if (!texture || !texture->buffer || texture->copied) return true;
  GLint previous;
  GLuint framebuffer;
  glGetIntegerv(GL_FRAMEBUFFER_BINDING, &previous);
  glGenFramebuffers(1, &framebuffer);
  glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture->name, 0);
  bool ok = glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE && read_pixels(image);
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

bool gles_frame(struct server *server) {
  struct graphics *graphics = server->graphics;
  if (!graphics || graphics->disabled) return false;
  int width = pixman_image_get_width(server->output), height = pixman_image_get_height(server->output);
  if (!resize(graphics, width, height)) goto failed;
  glClearColor(0, 0, 0, 1);
  glClear(GL_COLOR_BUFFER_BIT);
  struct surface *surface;
  wl_list_for_each(surface, &server->stack, stack_link) {
    if (!surface->on_output || !surface->item.content.opacity) continue;
    if (!paint(&graphics->shaped, surface)) goto failed;
  }

  if (read_pixels(server->output)) return true;
failed:
  glFinish();
  report("frame failed, using Pixman");
  graphics->disabled = true;
  return false;
}
