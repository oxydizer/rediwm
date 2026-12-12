// Private to the opt-in renderer. All GL objects belong to this EGL context.
#pragma once
#define WLR_USE_UNSTABLE
#define WLR_PRIVATE private
#include "interop.h"
#include <GLES2/gl2ext.h>
#include <drm_fourcc.h>
#include <gbm.h>
#include <stdlib.h>
#include <wlr/render/drm_format_set.h>
#include <wlr/render/interface.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/util/log.h>

struct owned_device {
    struct gbm_device *gbm;
    struct owned_gles *exporter; // borrowed until renderer teardown
    int fd;
    unsigned refs;
    int max_size;
    struct wlr_drm_format_set render;
};

struct owned_device *owned_device_create(int fd);
void owned_device_unref(struct owned_device *);

struct owned_gles {
    struct wlr_renderer base;
    struct gles_context egl;
    struct owned_device *device;
    struct rediwm_scene_renderer *scene; // borrowed while the output renderer is alive
    struct wlr_drm_format_set shm, sample, external;
    const char *extensions;
    bool es3;
    GLint max_texture_size;
    PFNEGLEXPORTDMABUFIMAGEQUERYMESAPROC export_query;
    PFNEGLEXPORTDMABUFIMAGEMESAPROC export_image;
    PFNEGLCREATEIMAGEKHRPROC create_image;
    PFNEGLDESTROYIMAGEKHRPROC destroy_image;
    PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC bind_storage;
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC bind_texture;
    struct wl_list images;
    struct wl_list textures;
};

struct owned_texture {
    struct wlr_texture base;
    struct wl_list link;
    struct wlr_gles2_texture_attribs gl;
    uint32_t format;
    struct wlr_buffer *buffer; // locked for imported images only
};

struct owned_gles *owned_gles_from_renderer(struct wlr_renderer *);
uint32_t owned_gles_preferred_read_format(struct wlr_texture *);
bool owned_gles_read(struct wlr_texture *, const struct wlr_texture_read_pixels_options *);
bool owned_gles_init_formats(struct owned_gles *);
bool owned_gles_has_alpha(uint32_t format);
bool owned_gles_bind_image(struct owned_gles *, struct wlr_buffer *, const struct wlr_dmabuf_attributes *,
    struct owned_texture *);
bool owned_gles_init_shm(struct owned_gles *);
struct wlr_texture *owned_gles_texture(struct wlr_renderer *, struct wlr_buffer *);
GLuint owned_gles_fbo(struct owned_gles *, struct wlr_buffer *);
void owned_gles_finish_images(struct owned_gles *);
EGLDisplay owned_gles_device_display(struct owned_gles *, PFNEGLGETPLATFORMDISPLAYEXTPROC);
bool owned_gles_allocatable(struct owned_device *, uint32_t format);
bool owned_gles_export(struct owned_gles *, const uint64_t *, unsigned, struct wlr_dmabuf_attributes *);
bool owned_device_ensure_gbm(struct owned_device *);
