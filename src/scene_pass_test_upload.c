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
