// Private to scene_pass*.c and scene_pass_test.c: the renderer's programs and GL
// state, the pass, and the per-draw helpers the parts share (`static inline` when
// small, so a file boundary costs them no inlining). Everyone else uses scene_pass.h.
#ifndef REDIWM_SCENE_PASS_INTERNAL_H
#define REDIWM_SCENE_PASS_INTERNAL_H

#define WLR_USE_UNSTABLE
#define WLR_PRIVATE private
#include "scene_pass.h"
#include "scene_pass_backend.h"
#include <draw_uniforms.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <assert.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <wlr/render/drm_syncobj.h>
#include "gles/interop.h"
#include <wlr/render/interface.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/util/log.h>
#include <wlr/util/transform.h>

// Each program's bit of pass.targets_set, set once the pass has sent it the
// target's size. A program with none sends it with every draw. Every
// scene_pass_*.c shares the set, so all the bits are handed out here.
enum {
    PROGRAM_BIT_NONE = 0, // the pane program
    PROGRAM_BIT_SHAPED = 1u << 3,
    PROGRAM_BIT_SHAPED_EXTERNAL = 1u << 4,
    PROGRAM_BIT_BLUR = 1u << 5,
    PROGRAM_BIT_SHAPED_POLY = 1u << 6,
    PROGRAM_BIT_SHAPED_POLY_EXTERNAL = 1u << 7,
    PROGRAM_BIT_RIBBON = 1u << 8,
    PROGRAM_BIT_LIN = 1u << 9,
    PROGRAM_BIT_LIN_EXTERNAL = 1u << 10,
    PROGRAM_BIT_LIN_POLY = 1u << 11,
    PROGRAM_BIT_LIN_POLY_EXTERNAL = 1u << 12,
    PROGRAM_BIT_ENCODE = 1u << 13,
    PROGRAM_BIT_RIBBON_LIN = 1u << 14,
    // client[i] takes this bit shifted left by i: keep it above all the others.
    PROGRAM_BIT_CLIENT = 1u << 15,
    CLIENT_PROGRAMS = 8,
};
_Static_assert(PROGRAM_BIT_CLIENT > PROGRAM_BIT_RIBBON_LIN &&
    (unsigned long long)PROGRAM_BIT_CLIENT << (CLIENT_PROGRAMS - 1) <= 0xffffffffu,
    "the client programs' bits overlap another or leave the set");

struct program {
    GLuint id;
    GLint yuv_coefficients, chroma_sampler; // GLES external samplers only
    unsigned bit; // which bit of pass.targets_set tracks this program's target size
    enum shader_family family;
    unsigned flags;
    bool packed;
    union shader_params params;
    struct shader_locations loc;
    float dim_brightness, dim_saturation;
};
// The same storage serves blur, pane, card and retained linear targets.
struct rediwm_linear_target {
    GLuint tex, fbo;
    int width, height;
    bool linear;
    struct vk_image *vk;
};
struct rediwm_backdrop {
    struct rediwm_linear_target image;
    int x, y;              // device pixel the image starts at
    float extent_w, extent_h; // device pixels it covers (width * factor)
};
struct attrib_state {
    GLint enabled, size, type, normalized, stride, buffer;
    void *pointer;
};
struct gl_state {
    EGLDisplay display, previous_display;
    EGLContext context;
    EGLSurface draw, read;
    GLint fbo, program, array_buffer, vertex_array, active_texture, texture, external;
    GLint viewport[4], scissor_box[4];
    GLint src_rgb, dst_rgb, src_alpha, dst_alpha, equation_rgb, equation_alpha;
    GLboolean blend, scissor;
    struct attrib_state attrib;
};
struct rediwm_scene_renderer {
    struct vk_device *vk;
    struct wlr_renderer *renderer;
    struct gles_context egl;
    // Rounded-rectangle shapes (stage 4b), built with the renderer: one program for
    // a 2D texture, a solid colour and the shape's shadow (they differ in a mode
    // uniform, which every fragment of a draw reads the same). The one for external
    // textures is built by enable_external.
    struct program shaped, shaped_external;
    struct program client[CLIENT_PROGRAMS]; // managed source draws, by destination, polygon and sampler
    bool yuv_warned;
    struct wl_list yuv_images; // EGL images for client buffers with declared YCbCr representation
    bool external_tried, external_ok;
    // The same, with the polygon distance compiled in (POLY), built on demand by
    // enable_polygons the first time a theme gives a window or the bar an outline.
    // Draws of a polygon shape use these; every other draw the programs above,
    // which are what they were before polygons.
    struct program shaped_poly, shaped_poly_external;
    bool polys_tried, has_polys;
    // Backdrops (stage 5b), built by enable_backdrops: the blur, and scratch the
    // size of the largest region so far: the copy, and the horizontal pass.
    struct program blur, blur_paired, area_reduce, ribbon;
    struct blur_kernel {
        float sigma, center_weight, pairs[12][2];
    } blur_kernels[16];
    unsigned next_blur_kernel;
    float uploaded_blur_sigma;
    bool area_reduce_tried;
    GLint target_limit[2];
    struct program pane;
    // The center pane and the narrower side panes each keep a texture of
    // their own size, so drawing all three reallocates neither.
    struct rediwm_linear_target *pane_targets[2];
    unsigned pane_current;
    // Cover-flow cards are composed one after another into one texture, grown
    // to the largest card so far, each from its origin.
    struct rediwm_linear_target *card_target;
    // What the last begin_pane or begin_card redirected into, and how much of it.
    struct rediwm_linear_target *pane_source;
    int pane_used_w, pane_used_h;
    GLuint ribbon_vertices;
    struct blur_scratch {
        struct rediwm_linear_target capture, prefix, temp;
        bool capture_failed;
    } scratch[2];
    bool has_backdrops, backdrops_tried;
    // Linear-light programs, built by enable_linear the first time an
    // output blends in linear light and never otherwise: the shaped programs
    // with LINEAR defined (every input decoded to linear BT.2020, 1.0 = SDR
    // white), the ribbon likewise, the encode from the FP16 target into the
    // output's buffer, and FP16 scratch for glass. A base program built later
    // (external, polygons, ribbons) gets its linear twin then.
    struct program lin, lin_external, lin_poly, lin_poly_external, ribbon_lin, encode;
    bool split_linear_yuv, exchange_fences;
    GLint half_internal;   // the FP16 texture format that renders here
    GLenum half_type;
    bool has_linear, linear_tried;
    bool active, has_external, has_sync, has_vao, has_shapes, shapes_tried;
    GLuint vertex_array, vertices;
    PFNGLGENVERTEXARRAYSOESPROC gen_vertex_arrays;
    PFNGLBINDVERTEXARRAYOESPROC bind_vertex_array;
    PFNGLDELETEVERTEXARRAYSOESPROC delete_vertex_arrays;
    PFNEGLCREATESYNCKHRPROC create_sync;
    PFNEGLDESTROYSYNCKHRPROC destroy_sync;
    PFNEGLWAITSYNCKHRPROC wait_sync;
    PFNEGLDUPNATIVEFENCEFDANDROIDPROC dup_fence;
};
struct pass {
    struct wlr_render_pass base;
    struct vk_frame *vk;
    struct program *bound;
    struct rediwm_scene_renderer *renderer;
    struct wlr_buffer *buffer;
    struct gl_state state;
    struct wlr_drm_syncobj_timeline *signal_timeline;
    uint64_t signal_point;
    struct wl_array implicit_reads; // locked until fence publication
    bool failed;
    GLuint program;
    unsigned targets_set;
    int blend_mode;
    float dim_brightness, dim_saturation; // rediwm_scene_pass_set_dim
    // Backdrops, panes and cards redirect draws into the active capture viewport.
    // Boxes move by the region origin and scissors shrink by the capture factor.
    bool redirected;
    struct wlr_box region, valid; // device pixels; `valid` is the part in the buffer
    float factor;                 // device pixels per capture pixel
    int small_w, small_h;         // active capture viewport
    float blur_factor;            // device pixels per Gaussian input pixel
    int blur_w, blur_h;            // active Gaussian viewport
    // A linear pass (rediwm_scene_pass_begin_linear) draws into this FP16 image
    // of the buffer and reaches the buffer only through rediwm_scene_pass_encode,
    // after which nothing more may be drawn.
    struct rediwm_linear_target *linear;
    bool encoded, hdr, convert;
    float sdr_white;
    const struct rediwm_buffer *source;
    GLuint yuv_texture, chroma_texture; // temporary bindings for this pass
    GLint saved_chroma;
    GLfloat yuv_coefficients[4];
};


// The unit quad every draw is made of.
static const GLfloat positions[] = {0, 0, 1, 0, 0, 1, 1, 1};

// The program a draw of `shape` (NULL: none) uses: the polygon variant for an
// outline, the linear one in a linear pass.
static inline struct program *shaped_for(struct rediwm_scene_renderer *r,
        const struct rediwm_pass_shape *shape, bool external, bool linear) {
    const bool poly = shape && (shape->poly_count > 0 || shape->sector.radii[1] > 0);
    if (linear) {
        if (external) return poly ? &r->lin_poly_external : &r->lin_external;
        return poly ? &r->lin_poly : &r->lin;
    }
    if (external) return poly ? &r->shaped_poly_external : &r->shaped_external;
    return poly ? &r->shaped_poly : &r->shaped;
}
bool scene_target_size(struct rediwm_scene_renderer *, struct rediwm_linear_target *, bool linear, bool nearest, int w, int h);
void scene_target_finish(struct rediwm_scene_renderer *, struct rediwm_linear_target *);
void scene_pass_target(struct pass *, struct rediwm_linear_target *, int w, int h);
void scene_pass_clear(struct pass *, float alpha);
void scene_pass_sample_target(struct pass *, const struct rediwm_linear_target *, bool nearest);
#include "scene_pass_uniform.h"
#include "scene_pass_front.h"
// The pass's dim for a draw of `g`. The uniform keeps its value, so it is set only
// when this program last held something else (a program starts at 0, as a pass does).
static inline void apply_dim(struct pass *p, struct program *g) {
    if (g->dim_brightness == p->dim_brightness && g->dim_saturation == p->dim_saturation) return;
    uniform_2f(g, g->loc.dim, p->dim_brightness, p->dim_saturation);
    g->dim_brightness = p->dim_brightness;
    g->dim_saturation = p->dim_saturation;
}
extern const struct wlr_render_pass_impl scene_pass_impl;
// Only a pass from rediwm_scene_pass_begin carries these: handing in a wlroots
// pass is a programming error, not something to degrade around.
static inline struct pass *owned_pass(struct wlr_render_pass *base) {
    assert(base->impl == &scene_pass_impl);
    struct pass *p = wl_container_of(base, p, base);
    return p;
}

// Shared between the parts (scene_pass_*.c).
bool scene_pass_program_init(struct rediwm_scene_renderer *, struct program *, unsigned, enum shader_family, unsigned);
// Makes the renderer's EGL context current, saving the caller's context and GL
// state in `s`.
bool scene_pass_enter(struct rediwm_scene_renderer *r, struct gl_state *s);
// Restores what scene_pass_enter saved.
void scene_pass_leave(struct rediwm_scene_renderer *r, struct gl_state *s);
// Uses `program` for a draw of `box` (device pixels) with `blend`; scene_pass_draw
// then draws the quad, scissored to `clip` (NULL: all of it).
void scene_pass_bind(struct pass *, struct program *, enum wlr_render_blend_mode);
void scene_pass_mesh(struct pass *, const pixman_region32_t *, const float *, unsigned);
void scene_pass_setup(struct pass *p, struct program *program, struct wlr_box box,
        enum wlr_render_blend_mode blend);
void scene_pass_draw(struct pass *p, const pixman_region32_t *clip);
void scene_pass_set_shape(const struct pass *p, struct program *g, const struct rediwm_pass_shape *s);
struct program *scene_pass_color_program(struct pass *, const struct rediwm_pass_shape *, bool external);
void scene_pass_color_uniform(const struct pass *, struct program *);
bool scene_pass_wait_target(struct pass *, struct wlr_buffer *);
bool scene_pass_wait_texture(struct pass *, struct wlr_texture *, struct wlr_drm_syncobj_timeline *, uint64_t);
bool scene_pass_finish_gles(struct pass *);
bool scene_pass_yuv_texture(struct pass *, struct wlr_gles2_texture_attribs *, enum wlr_scale_filter_mode);
void scene_pass_yuv_finish(struct rediwm_scene_renderer *);

// Builds the linear twin of every base program that exists and lacks one, inside
// scene_pass_enter (scene_pass_linear.c); false when one failed to build.
bool scene_pass_linear_build(struct rediwm_scene_renderer *r);
bool scene_pass_ribbon_build_linear(struct rediwm_scene_renderer *r);
void scene_pass_linear_destroy(struct rediwm_scene_renderer *r);

#endif
