// The uploader releases its original shm storage. The node may replace its
// texture immediately after drawing, before our independent queue submits.
#include "scene_texture_ref.h"

static void uploaded_texture_lifetime(struct rediwm_scene_renderer *renderer, struct wlr_buffer *output) {
    uint32_t colors[] = {0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffffff};
    struct wlr_texture *texture = wlr_texture_from_pixels(renderer->renderer, DRM_FORMAT_ARGB8888,
        2 * sizeof(uint32_t), 2, 2, colors);
    assert(texture);
    struct rediwm_buffer node = {.texture = texture, .uploaded = malloc(sizeof(*node.uploaded))};
    assert(node.uploaded);
    *node.uploaded = (struct scene_texture_ref){texture, 1};
    struct wlr_render_pass *pass = rediwm_scene_pass_begin(renderer, output, NULL);
    assert(pass);
    rediwm_scene_pass_set_source(pass, &node);
    wlr_render_pass_add_texture(pass, &(struct wlr_render_texture_options){
        .texture = texture, .dst_box = {0, 0, 2, 2}, .filter_mode = WLR_SCALE_FILTER_NEAREST,
        .blend_mode = WLR_RENDER_BLEND_MODE_NONE});
    rediwm_scene_pass_set_source(pass, NULL);
    // Our own uploader retains the texture directly, independently of the node.
    assert(node.uploaded->refs == (rediwm_renderer_is_owned_vulkan(renderer->renderer) ? 1 : 2));
    scene_texture_unref(node.uploaded);
    assert(wlr_render_pass_submit(pass));
    uint8_t pixels[WIDTH * HEIGHT * 4];
    read_pixels(renderer, output, pixels);
    const uint8_t red[] = {255, 0, 0, 255}, blue[] = {0, 0, 255, 255};
    assert(memcmp(pixels, red, sizeof(red)) == 0);
    assert(memcmp(pixels + WIDTH * 4, blue, sizeof(blue)) == 0);
    puts("PASS: uploaded texture survives node replacement, row order is preserved");
}

struct capacity_waiter {
    struct wl_listener ready;
    unsigned notifications;
};

static void note_capacity(struct wl_listener *listener, void *data) {
    (void)data;
    struct capacity_waiter *waiter = wl_container_of(listener, waiter, ready);
    waiter->notifications++;
    wl_list_remove(&listener->link);
}

// Hold real recording resources without delaying the GPU. Once admission
// closes, submit one held pass and dispatch its ordinary completion fence.
static void frame_capacity(struct rediwm_scene_renderer *renderer, struct wlr_buffer *output) {
    struct vk_frame *held[128];
    size_t count = 0;
    struct wl_signal *available;
    while (!(available = rediwm_scene_renderer_busy(renderer))) {
        assert(count < sizeof(held) / sizeof(held[0]));
        held[count] = scene_vk.begin(renderer->vk, output);
        assert(held[count]);
        count++;
    }
    assert(count > 1);
    assert(!rediwm_scene_pass_begin(renderer, output, NULL));
    struct capacity_waiter waiter = {.ready.notify = note_capacity};
    wl_signal_add(available, &waiter.ready);
    assert(scene_vk.submit(&(struct pass){.vk = held[--count]}));
    for (unsigned attempt = 0; attempt < 5 && !waiter.notifications; attempt++)
        assert(wl_event_loop_dispatch(fixture_loop, 1000) >= 0);
    assert(waiter.notifications == 1);
    struct wlr_render_pass *resumed = rediwm_scene_pass_begin(renderer, output, NULL);
    assert(resumed && wlr_render_pass_submit(resumed));
    while (count)
        assert(!scene_vk.submit(&(struct pass){.vk = held[--count], .failed = true}));
    puts("PASS: Vulkan admission resumes on fence completion after exhausting the frame budget");
}

#ifdef REDIWM_HAS_VULKAN
#include "vk/owned.h"
#include "vk/timing.h"

static void frame_timer_slots(struct rediwm_scene_renderer *renderer, struct wlr_buffer *output) {
    struct vk_timer *timer = scene_vk_timer_create(renderer->renderer);
    assert(timer);
    const uint64_t generation = 42;
    for (unsigned frame = 0; frame < GPU_TIMER_SLOTS; ++frame) {
        assert(scene_vk_timer_begin(timer, generation));
        if (frame == 0) {
            struct vk_frame *discarded = scene_vk.begin(renderer->vk, output);
            assert(discarded);
            assert(!scene_vk.submit(&(struct pass){.vk = discarded, .failed = true}));
        }
        struct wlr_render_pass *pass = rediwm_scene_pass_begin(renderer, output, NULL);
        assert(pass);
        wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
            .box = {0, 0, output->width, output->height}, .color = {1, 0, 0, 1}});
        assert(wlr_render_pass_submit(pass));
        scene_vk_timer_end(timer);
    }
    assert(!scene_vk_timer_begin(timer, generation));
    assert(vkDeviceWaitIdle(renderer->vk->dev) == VK_SUCCESS);
    struct gpu_sample samples[GPU_TIMER_SLOTS];
    uint64_t dropped = 0;
    assert(scene_vk_timer_collect(timer, generation, samples, &dropped) == GPU_TIMER_SLOTS);
    assert(dropped == 0);
    for (unsigned i = 0; i < GPU_TIMER_SLOTS; ++i)
        assert(samples[i].generation == generation && samples[i].ns > 0);

    assert(scene_vk_timer_begin(timer, generation));
    struct wlr_render_pass *pass = rediwm_scene_pass_begin(renderer, output, NULL);
    assert(pass && wlr_render_pass_submit(pass));
    scene_vk_timer_destroy(timer);
    timer = scene_vk_timer_create(renderer->renderer);
    assert(timer);
    scene_vk_timer_destroy(timer);
    puts("PASS: Vulkan timer survives discarded recording, slot exhaustion and teardown with work in flight");
}

static void attachment_backing(struct wlr_buffer *output, struct wlr_buffer *other) {
    struct wlr_dmabuf_attributes dma, separate;
    assert(wlr_buffer_get_dmabuf(output, &dma) && wlr_buffer_get_dmabuf(other, &separate));
    assert(vk_attachment_backing(&dma));
    dma.n_planes = 2;
    dma.fd[1] = dup(dma.fd[0]);
    assert(dma.fd[1] >= 0 && vk_attachment_backing(&dma));
    close(dma.fd[1]);
    dma.fd[1] = separate.fd[0];
    assert(!vk_attachment_backing(&dma));
    dma.fd[1] = -1;
    assert(!vk_attachment_backing(&dma));
    puts("PASS: RGB attachment planes must refer to one backing object");
}
#endif

// Unlike the static textures in parity(), exercise in-place damage and the
// readback destination offsets used by capture clients with padded rows.
struct padded_shm {
    struct wlr_buffer base;
    uint32_t pixels[4][7];
    bool mapped;
};

static bool map_pixels(struct wlr_buffer *base, uint32_t flags, void **data, uint32_t *format, size_t *stride) {
    struct padded_shm *shm = wl_container_of(base, shm, base);
    assert(!shm->mapped && flags == WLR_BUFFER_DATA_PTR_ACCESS_READ);
    shm->mapped = true;
    *data = shm->pixels;
    *stride = sizeof(shm->pixels[0]);
    *format = DRM_FORMAT_ARGB8888;
    return true;
}

static void unmap_pixels(struct wlr_buffer *base) {
    struct padded_shm *shm = wl_container_of(base, shm, base);
    assert(shm->mapped);
    shm->mapped = false;
}

static void check_shm_damage(struct wlr_renderer *renderer, struct wlr_buffer *output) {
    struct padded_shm shm = {0};
    const struct wlr_buffer_impl impl = {.destroy = wlr_buffer_finish,
        .begin_data_ptr_access = map_pixels, .end_data_ptr_access = unmap_pixels};
    wlr_buffer_init(&shm.base, &impl, 5, 4);
    const uint32_t original = 0xff123456, updated = 0xffdabc12;
    for (int y = 0; y < 4; y++) for (int x = 0; x < 5; x++) shm.pixels[y][x] = original;
    struct wlr_texture *texture = wlr_texture_from_buffer(renderer, &shm.base);
    assert(texture && !shm.mapped && shm.base.n_locks == 0);
    for (int y = 0; y < 4; y++) for (int x = 0; x < 5; x++) shm.pixels[y][x] = updated;
    pixman_region32_t damage;
    if (rediwm_renderer_is_owned_gles(renderer)) {
        // Exercise the callback directly, before any clipping by wlroots.
        pixman_region32_init_rect(&damage, -1, 0, 2, 1);
        assert(!texture->impl->update_from_buffer(texture, &shm.base, &damage));
        pixman_region32_translate(&damage, shm.base.width, 0);
        assert(!texture->impl->update_from_buffer(texture, &shm.base, &damage));
        assert(!shm.mapped);
        pixman_region32_fini(&damage);
    }
    pixman_region32_init_rect(&damage, 1, 1, 1, 1);
    pixman_region32_union_rect(&damage, &damage, 3, 2, 2, 1);
    if (rediwm_renderer_is_owned_vulkan(renderer)) {
        // A discarded draw must leave the initial upload intact. Replacing
        // pixels underneath a live sample is unsafe, even before submission.
        struct wlr_render_pass *pass = wlr_renderer_begin_buffer_pass(renderer, output, NULL);
        assert(pass);
        wlr_render_pass_add_texture(pass, &(struct wlr_render_texture_options){
            .texture = texture, .dst_box = {0, 0, 5, 4}, .blend_mode = WLR_RENDER_BLEND_MODE_NONE});
        assert(!wlr_texture_update_from_buffer(texture, &shm.base, &damage));
        struct pass *recording = wl_container_of(pass, recording, base);
        assert(!recording->failed);
        recording->failed = true;
        assert(!wlr_render_pass_submit(pass));
        uint32_t first[4][5] = {0};
        assert(wlr_texture_read_pixels(texture, &(struct wlr_texture_read_pixels_options){
            .data = first, .format = DRM_FORMAT_ARGB8888, .stride = sizeof(first[0])}));
        for (int y = 0; y < 4; y++) for (int x = 0; x < 5; x++) assert(first[y][x] == original);
        // Merge two updates before the next submission. Only their exact
        // union can differ from the initialized texture.
        pixman_region32_t first_update;
        pixman_region32_init_rect(&first_update, 1, 1, 1, 1);
        assert(wlr_texture_update_from_buffer(texture, &shm.base, &first_update));
        pixman_region32_subtract(&damage, &damage, &first_update);
        pixman_region32_fini(&first_update);
        puts("PASS: discarded Vulkan draw preserves uploads and busy textures reject mutation");
    }
    assert(wlr_texture_update_from_buffer(texture, &shm.base, &damage));
    assert(!shm.mapped && shm.base.n_locks == 0);
    pixman_region32_fini(&damage);
    wlr_buffer_drop(&shm.base);
    uint32_t pixels[4][9] = {0};
    struct wlr_texture_read_pixels_options read = {.data = pixels, .format = DRM_FORMAT_ARGB8888,
        .src_box = {1, 1, 4, 2}, .stride = sizeof(pixels[0]), .dst_x = 2, .dst_y = 1};
    assert(wlr_texture_read_pixels(texture, &read));
    for (int y = 0; y < 4; y++) for (int x = 0; x < 9; x++) {
        bool inside = y >= 1 && y < 3 && x >= 2 && x < 6;
        bool painted = (y == 1 && x == 2) || (y == 2 && x >= 4);
        assert(pixels[y][x] == (inside ? (painted ? updated : original) : 0));
    }
    read.stride = 5 * sizeof(uint32_t);
    assert(!wlr_texture_read_pixels(texture, &read));
    read.stride = sizeof(pixels[0]);
    read.dst_x = UINT32_MAX;
    assert(!wlr_texture_read_pixels(texture, &read));
    wlr_texture_destroy(texture);
    puts("PASS: padded shm damage, immediate release, cropped readback and destination bounds");
}

static void check_output_storage(struct wlr_renderer *renderer, struct wlr_allocator *allocator,
        struct wlr_buffer *output) {
    struct wlr_dmabuf_attributes dma;
    assert(wlr_buffer_get_dmabuf(output, &dma));
    assert(dma.format == DRM_FORMAT_ARGB8888 && dma.n_planes > 0);
    assert(dma.modifier != DRM_FORMAT_MOD_INVALID);
    assert(wlr_drm_format_set_has(wlr_renderer_get_texture_formats(renderer, WLR_BUFFER_CAP_DMABUF),
        dma.format, dma.modifier));
    uint64_t modifier = dma.modifier;
    struct wlr_drm_format request = {.format = dma.format, .modifiers = &modifier, .len = 1};
    struct wlr_buffer *second = wlr_allocator_create_buffer(allocator, WIDTH, HEIGHT, &request);
    assert(second && wlr_buffer_get_dmabuf(second, &dma) && dma.modifier == modifier);
    struct wlr_texture *texture = wlr_texture_from_buffer(renderer, second);
    assert(texture && second->n_locks == 1);
    struct wlr_texture *other = wlr_texture_from_buffer(renderer, second);
    assert(other && second->n_locks == 2);
    wlr_buffer_drop(second);
    wlr_texture_destroy(texture);
    assert(second->n_locks == 1 && wlr_buffer_get_dmabuf(second, &dma));
    wlr_texture_destroy(other);
    if (rediwm_renderer_is_owned_vulkan(renderer)) {
        modifier = DRM_FORMAT_MOD_LINEAR;
        if (wlr_drm_format_set_has(wlr_renderer_get_texture_formats(renderer, WLR_BUFFER_CAP_DMABUF),
                request.format, modifier)) {
            // Borrow a live FD, then supply impossible row and offset values.
            assert(wlr_buffer_get_dmabuf(output, &dma));
            dma.modifier = modifier;
            dma.n_planes = 1;
            dma.stride[0] = WIDTH * 4 - 1;
            assert(!wlr_texture_from_dmabuf(renderer, &dma));
            dma.stride[0] = WIDTH * 4;
            dma.offset[0] = INT32_MAX;
            assert(!wlr_texture_from_dmabuf(renderer, &dma));
            assert(fcntl(dma.fd[0], F_GETFD) >= 0);
            puts("PASS: truncated linear DMA-BUF rows and out-of-range offsets are rejected");
        }
    }
    modifier = UINT64_MAX;
    assert(!wlr_allocator_create_buffer(allocator, WIDTH, HEIGHT, &request));
    puts("PASS: explicit allocation modifiers, rejected unsupported layout and independent import locks");
}
