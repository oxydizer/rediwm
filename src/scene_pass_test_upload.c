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
    assert(node.uploaded->refs == 2);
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
#include "vk/internal.h"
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
    assert(vkDeviceWaitIdle(wlr_vk_renderer_get_device(renderer->renderer)) == VK_SUCCESS);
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
