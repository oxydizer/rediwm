// Compare the actual owned drawing backend with wlroots, independently of
// scene traversal and output policy. A noninstalled, real-GPU fixture.
// The D3.6 contrast gate toggles REDIWM_D3_GPU around its diagnostic draws.
#define _POSIX_C_SOURCE 200809L
#include "scene_pass.c"
#include "scene_pass_sync.c"
#include "scene_pass_draw.c"
#include "scene_pass_target.c"
#include "scene_pass_backdrop.c"
#include "scene_pass_ribbon.c"
#include "scene_pass_linear.c"
#include "scene_pass_color.c"
#include "scene_pass_yuv.c"
#include "scene_graph.h"
#include "gles/internal.h"
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <drm_fourcc.h>
#include <drm.h>
#include <gbm.h>
#include <linux/dma-buf.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <wlr/backend.h>
#include <wlr/backend/headless.h>
#include <wlr/render/allocator.h>
#include <wlr/render/drm_format_set.h>

enum { WIDTH = 127, HEIGHT = 93, TW = 23, TH = 17 };
static struct rediwm_scene_renderer *fixture_renderer;
static struct wl_event_loop *fixture_loop;
static struct wlr_allocator *fixture_allocator;
// The SDR pass blends electrically premultiplied channels. wlroots' Vulkan
// renderer blends in linear light. Use the existing GLES reference for the
// tests whose expected image comes from wlroots rather than a CPU model.
static struct wlr_renderer *reference_renderer;
static struct wlr_buffer *target(struct wlr_allocator *allocator) {
    struct wlr_buffer *buffer = rediwm_scene_allocate_buffer(fixture_renderer, allocator, DRM_FORMAT_ARGB8888, WIDTH, HEIGHT);
    assert(buffer);
    return buffer;
}
static void read_pixels(struct rediwm_scene_renderer *r, struct wlr_buffer *b, uint8_t *pixels) {
    if (r->vk) {
        struct wlr_texture *texture = wlr_texture_from_buffer(r->renderer, b);
        assert(texture && wlr_texture_read_pixels(texture, &(struct wlr_texture_read_pixels_options){
            .data = pixels, .format = DRM_FORMAT_ABGR8888, .stride = (uint32_t)b->width * 4}));
        wlr_texture_destroy(texture);
        wl_event_loop_dispatch(fixture_loop, 0);
        return;
    }
    struct gl_state state;
    assert(scene_pass_enter(r, &state));
    glBindFramebuffer(GL_FRAMEBUFFER, gles_buffer_fbo(r->renderer, b));
    glReadPixels(0, 0, b->width, b->height, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    assert(glGetError() == GL_NO_ERROR);
    scene_pass_leave(r, &state);
}
static int compare(struct rediwm_scene_renderer *r, struct wlr_buffer *a, struct wlr_buffer *b) {
    uint8_t actual[WIDTH * HEIGHT * 4], expected[sizeof(actual)];
    read_pixels(r, a, actual);
    read_pixels(r, b, expected);
    int worst = 0;
    for (size_t i = 0; i < sizeof(actual); i++) {
        int d = abs(actual[i] - expected[i]);
        if (d > worst) worst = d;
    }
    return worst;
}
static void clear(struct wlr_render_pass *pass) {
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, WIDTH, HEIGHT}, .color = {.11, .23, .37, 1},
        .blend_mode = WLR_RENDER_BLEND_MODE_NONE,
    });
}
// With a shape the owned pass draws through its shaped programs; wlroots' pass,
// which has no such thing, is always given NULL.
// The crop puts no pixel center on a texel boundary under any transform. There,
// nearest filtering's choice is left to rounding, and the two passes can round
// apart: wlroots draws the clip as geometry, ours scissors one quad. src.x = 2.25
// put six rows on one.
static void paint(struct wlr_render_pass *pass, struct wlr_texture *texture,
        int transform, int filter, int crop, float alpha, const pixman_region32_t *clip,
        const struct rediwm_pass_shape *shape) {
    struct wlr_render_rect_options rects[2] = {
        {.box = {8, -7, 49, 63}, .color = {.3, .06, .17, .5}, .clip = clip},
        {.box = {41, 29, 37, 53}, .color = {.1, .2, .05, .4}, .clip = clip},
    };
    struct wlr_render_texture_options t = {
        .texture = texture, .dst_box = {-3, 11, 112, 77},
        .src_box = crop ? (struct wlr_fbox){2.28125, 3.5, 16.5, 11.25} : (struct wlr_fbox){0},
        .transform = transform, .filter_mode = filter, .alpha = &alpha, .clip = clip,
    };
    if (shape) rediwm_scene_pass_add_rect_shaped(pass, &rects[0], shape);
    else wlr_render_pass_add_rect(pass, &rects[0]);
    if (shape) rediwm_scene_pass_add_texture_shaped(pass, &t, shape);
    else wlr_render_pass_add_texture(pass, &t);
    if (shape) rediwm_scene_pass_add_rect_shaped(pass, &rects[1], shape);
    else wlr_render_pass_add_rect(pass, &rects[1]);
}
static uint32_t fixture_texel(int x, int y, bool opaque) {
    unsigned alpha = opaque ? (x * 47 + y * 19) % 256 : 80 + (x * 11 + y * 17) % 176;
    unsigned limit = opaque ? 256 : alpha + 1;
    return alpha << 24 | ((x * 13 + y * 3) % limit) << 16 |
        ((x * 3 + y * 13) % limit) << 8 | ((x * 7 + y * 11) % limit);
}
static struct wlr_texture *texture_create(struct wlr_renderer *renderer, bool opaque) {
    uint32_t pixels[TW * TH];
    for (int y = 0; y < TH; y++) for (int x = 0; x < TW; x++)
        pixels[y * TW + x] = fixture_texel(x, y, opaque);
    struct wlr_texture *t = wlr_texture_from_pixels(renderer,
        opaque ? DRM_FORMAT_XRGB8888 : DRM_FORMAT_ARGB8888, TW * 4, TW, TH, pixels);
    assert(t);
    return t;
}
// `shaped` runs every case through the shaped programs, with a shape that covers
// the whole buffer and has no corners: it must still equal wlroots exactly.

#include "scene_pass_test_color.c"
#include "scene_pass_test_upload.c"
#include "scene_pass_test_blend.c"
#include "scene_pass_test_parity.c"
#include "scene_pass_test_gles_failure.c"
#include "scene_pass_test_reveal.c"
#include "scene_pass_test_integration.c"
#include "scene_pass_test_shapes.c"
#include "scene_pass_test_sector.c"
#include "scene_pass_test_shading.c"
#include "scene_pass_test_backdrop.c"
#include "scene_pass_test_ribbon.c"
#include "scene_pass_test_linear.c"
#include "scene_pass_test_gaussian.c"

// A separate process for leak checking. The reference renderer and the
// YUV fixture open third-party EGL/GBM devices of their own.
static void check_owned_lifetimes(bool vulkan) {
    enum { cycles = 50 };
    for (int i = 0; i < cycles; i++) {
        struct wl_display *display = wl_display_create();
        assert(display);
        struct wl_event_loop *loop = wl_display_get_event_loop(display);
        struct wlr_backend *backend = wlr_headless_backend_create(loop);
        assert(backend);
        struct wlr_renderer *renderer = vulkan ? rediwm_owned_vulkan_create(backend) : rediwm_owned_gles_create(backend);
        assert(renderer);
        struct wlr_allocator *allocator = vulkan ? rediwm_owned_vulkan_allocator(renderer) :
            rediwm_owned_gles_allocator(renderer);
        assert(allocator);
        struct rediwm_scene_renderer *scene = rediwm_scene_renderer_create_for_output(renderer, allocator, loop);
        assert(scene);
        struct wlr_buffer *output = rediwm_scene_allocate_buffer(scene, allocator, DRM_FORMAT_XRGB8888, WIDTH, HEIGHT);
        assert(output);
        struct wlr_render_pass *pass = wlr_renderer_begin_buffer_pass(renderer, output, NULL);
        assert(pass);
        clear(pass);
        assert(wlr_render_pass_submit(pass));
        struct wlr_texture *texture = wlr_texture_from_buffer(renderer, output);
        if (vulkan) {
            // The last output may go away while a reader still owns a texture.
            rediwm_scene_renderer_destroy(scene);
            assert(!wlr_renderer_begin_buffer_pass(renderer, output, NULL));
        }
        uint8_t pixel[4];
        assert(texture && wlr_texture_read_pixels(texture, &(struct wlr_texture_read_pixels_options){
            .src_box = {0, 0, 1, 1}, .data = pixel, .stride = sizeof(pixel), .format = DRM_FORMAT_ABGR8888}));
        assert(abs(pixel[0] - 28) <= 1 && abs(pixel[1] - 59) <= 1 && abs(pixel[2] - 94) <= 1);
        wlr_texture_destroy(texture);
        if (vulkan) {
            scene = rediwm_scene_renderer_create_for_output(renderer, allocator, loop);
            assert(scene);
            pass = wlr_renderer_begin_buffer_pass(renderer, output, NULL);
            assert(pass);
            clear(pass);
            assert(wlr_render_pass_submit(pass));
        }
        wlr_buffer_drop(output);
        rediwm_scene_renderer_destroy(scene);
        wlr_allocator_destroy(allocator);
        wlr_renderer_destroy(renderer);
        wlr_backend_destroy(backend);
        wl_display_destroy(display);
    }
    if (!vulkan) eglReleaseThread();
    printf("PASS: %d owned %s device, output, capture and teardown cycles\n", cycles, vulkan ? "Vulkan" : "EGL");
}

int main(int argc, char **argv) {
    const bool vk_lifetime = argc == 2 && strcmp(argv[1], "--owned-vulkan-lifetime") == 0;
    if (vk_lifetime || (argc == 2 && strcmp(argv[1], "--owned-lifetime") == 0)) {
        check_owned_lifetimes(vk_lifetime);
        return 0;
    }
    const bool hdr_only = argc == 2 && strcmp(argv[1], "--hdr") == 0;
    const bool owned_vk = argc == 2 && strcmp(argv[1], "--owned-vulkan") == 0;
    const bool owned = owned_vk || (argc == 2 && strcmp(argv[1], "--owned-gles") == 0);
    const bool vulkan = owned_vk || (argc == 2 && strcmp(argv[1], "--vulkan") == 0);
    wlr_log_init(owned ? WLR_INFO : WLR_ERROR, NULL);
    struct wl_display *display = wl_display_create();
    assert(display);
    struct wlr_backend *backend = wlr_headless_backend_create(wl_display_get_event_loop(display));
    assert(backend);
    struct wlr_renderer *renderer = owned_vk ? rediwm_owned_vulkan_create(backend) :
        owned ? rediwm_owned_gles_create(backend) : wlr_renderer_autocreate(backend);
    assert(renderer && (owned_vk ? rediwm_renderer_is_owned_vulkan(renderer) :
        owned ? rediwm_renderer_is_owned_gles(renderer) :
        vulkan ? rediwm_renderer_is_vulkan(renderer) : wlr_renderer_is_gles2(renderer)));
    struct wlr_allocator *allocator = owned_vk ? rediwm_owned_vulkan_allocator(renderer) :
        owned ? rediwm_owned_gles_allocator(renderer) :
        wlr_allocator_autocreate(backend, renderer);
    assert(allocator);
    fixture_loop = wl_display_get_event_loop(display);
    struct rediwm_scene_renderer *r = rediwm_scene_renderer_create_for_output(renderer, allocator, fixture_loop);
    fixture_renderer = r;
    fixture_allocator = allocator;
    reference_renderer = vulkan || owned ? wlr_gles2_renderer_create_with_drm_fd(wlr_renderer_get_drm_fd(renderer)) : renderer;
    assert(reference_renderer);
    assert(r);
    assert(rediwm_scene_renderer_enable_external(r));
    assert(rediwm_scene_renderer_enable_external(r)); // idempotent
    struct wlr_buffer *actual = target(allocator), *expected = target(allocator);
    if (owned) {
        check_shm_damage(renderer, actual);
        check_output_storage(renderer, allocator, actual);
    }
    if (vulkan) {
#ifdef REDIWM_HAS_VULKAN
        attachment_backing(actual, expected);
        frame_timer_slots(r, actual);
#endif
        uploaded_texture_lifetime(r, actual);
        frame_capacity(r, actual);
    }
    if (hdr_only) {
        linear_gates(r, allocator);
        external_yuv(r, actual, expected, false, false);
        external_yuv(r, actual, expected, true, false);
        if (r->has_vao) {
            r->has_vao = false;
            linear_gates(r, allocator);
            r->has_vao = true;
        }
        goto done;
    }
    parity(r, actual, expected, false);
    shapes_fail_closed(r, actual);
    assert(rediwm_scene_renderer_enable_shapes(r));
    assert(rediwm_scene_renderer_enable_shapes(r)); // idempotent
    parity(r, actual, expected, true);
    damage(r, actual, expected);
    reveal_pixels(r, actual, expected);
    integration_reveal(r, backend, display, actual, expected);
    if (!vulkan) state_restoration(r, actual);
    pane_strokes(r, actual);
    card_edges(r, actual);
    linear_gates(r, allocator);
    external_yuv(r, actual, expected, false, false);
    external_yuv(r, actual, expected, true, false);
    if (owned_vk) {
        external_yuv(r, actual, expected, false, true);
        external_yuv(r, actual, expected, true, true);
    }
    ribbon_gate(r, actual);
    if (!vulkan) external_texture(r, allocator, actual, expected);
    synchronization(r, actual);
    gles_binding_failure(r, allocator);
    gles_completion_failure(r, allocator, actual);
    shaped_gates(r, allocator);
    assert(rediwm_scene_renderer_enable_backdrops(r));
    assert(rediwm_scene_renderer_enable_backdrops(r)); // idempotent
    backdrop_gates(r, allocator);
    // The ordinary wlroots pass must still work after owned GL has run.
    parity(r, actual, expected, false);
    if (r->has_vao) {
        // Exercise the GLES2 fallback even on hosts with vertex arrays.
        r->has_vao = false;
        parity(r, actual, expected, false);
        parity(r, actual, expected, true);
        if (!vulkan) state_restoration(r, actual);
        linear_gates(r, allocator);
        ribbon_gate(r, actual);
        r->has_vao = true;
    }
    gate_paired_gaussian(r, actual, allocator);
done:
    if (owned) {
        // A backend can keep presenting after we discard a swapchain.
        // Check pixels through a fresh renderer after renderer teardown.
        struct wlr_render_pass *pass = wlr_renderer_begin_buffer_pass(renderer, actual, NULL);
        assert(pass);
        wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
            .box = {0, 0, WIDTH, HEIGHT}, .color = {1, 0, 1, 1}, .blend_mode = WLR_RENDER_BLEND_MODE_NONE});
        assert(wlr_render_pass_submit(pass));
        wlr_buffer_lock(actual);
    }
    rediwm_scene_renderer_destroy(r);
    wlr_buffer_drop(actual);
    wlr_buffer_drop(expected);
    wlr_allocator_destroy(allocator);
    if (reference_renderer != renderer) wlr_renderer_destroy(reference_renderer);
    wlr_renderer_destroy(renderer);
    if (owned) {
        struct wlr_dmabuf_attributes dma;
        assert(wlr_buffer_get_dmabuf(actual, &dma));
        for (int i = 0; i < dma.n_planes; i++) assert(fcntl(dma.fd[i], F_GETFD) >= 0);
        struct wlr_renderer *reader = owned_vk ? rediwm_owned_vulkan_create(backend) : rediwm_owned_gles_create(backend);
        assert(reader);
        struct wlr_texture *image = wlr_texture_from_buffer(reader, actual);
        uint8_t pixel[4];
        assert(image && wlr_texture_read_pixels(image, &(struct wlr_texture_read_pixels_options){
            .src_box = {WIDTH / 2, HEIGHT / 2, 1, 1}, .format = DRM_FORMAT_ABGR8888,
            .data = pixel, .stride = sizeof(pixel)}));
        assert(pixel[0] == 255 && pixel[1] == 0 && pixel[2] == 255 && pixel[3] == 255);
        wlr_texture_destroy(image);
        wlr_renderer_destroy(reader);
        wlr_buffer_unlock(actual);
        for (int i = 0; i < dma.n_planes; i++) assert(fcntl(dma.fd[i], F_GETFD) == -1);
        puts("PASS: presentation retains storage across allocator and renderer teardown");
    }
    wlr_backend_destroy(backend);
    wl_display_destroy(display);
    puts("scene pass gates passed");
    return 0;
}
