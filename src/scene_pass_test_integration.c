// Production projection, collection and drawing, using the existing GPU fixture.
#include "scene_output_internal.h"
#include <wlr/types/wlr_output_layout.h>

static void integration_draw(struct rediwm_scene_renderer *r, struct wlr_buffer *target,
        struct rediwm_output_renderer *output_renderer, struct rediwm_scene_output *out,
        const struct output_view *view, pixman_region32_t *damage, bool backdrop) {
    pixman_region32_t covered;
    pixman_region32_init(&covered);
    assert(scene_output_collect_frame(output_renderer, out, view, &covered));
    struct wlr_render_pass *pass = rediwm_scene_pass_begin(r, target, NULL);
    assert(pass);
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, WIDTH, HEIGHT}, .color = {.11, .23, .37, 1},
        .blend_mode = WLR_RENDER_BLEND_MODE_NONE, .clip = damage});
    struct entry *entries = output_renderer->entries.data;
    for (size_t i = output_renderer->entries.size / sizeof(*entries); i > 0; i--)
        assert(scene_output_render_entry(output_renderer, &entries[i-1], out, pass, view, damage, backdrop));
    assert(wlr_render_pass_submit(pass));
    scene_output_clear_entries(output_renderer);
    pixman_region32_fini(&covered);
}

static void integration_reveal(struct rediwm_scene_renderer *r, struct wlr_backend *backend,
        struct wl_display *display, struct wlr_buffer *actual, struct wlr_buffer *expected) {
    struct wlr_output *output = wlr_headless_add_output(backend, WIDTH, HEIGHT);
    assert(output);
    assert(wlr_output_init_render(output, fixture_allocator, r->renderer));
    struct wlr_output_state state;
    wlr_output_state_init(&state);
    wlr_output_state_set_enabled(&state, true);
    assert(wlr_output_commit_state(output, &state));
    wlr_output_state_finish(&state);
    struct wlr_output_layout *layout = wlr_output_layout_create(display);
    assert(layout);
    struct rediwm_scene_outputs *outputs = rediwm_scene_outputs_create(layout);
    assert(outputs);
    struct rediwm_scene_output *out = rediwm_scene_output_create(outputs, output, NULL);
    struct rediwm_scene *scene = rediwm_scene_create(NULL, NULL);
    assert(out && scene);
    struct rediwm_tree *world = rediwm_tree_create(&scene->tree);
    assert(world);
    struct rediwm_projection *p = rediwm_projection_create(scene, world, outputs);
    assert(p);
    struct rediwm_output_renderer renderer = {.projection = p, .pass = r, .wlr_renderer = r->renderer};
    wl_array_init(&renderer.entries);
    const float color[4] = {.35f, .12f, .07f, .61f};
    struct rediwm_rect *rect = rediwm_rect_create(world, 31, 31, color);
    assert(rect);
    rediwm_node_set_position(&rect->node, 5, 7);
    struct rediwm_tree *frame = rediwm_tree_create(world);
    assert(frame);
    rediwm_node_set_position(&frame->node, 5, 7);
    struct rediwm_buffer *buffer = rediwm_buffer_create(frame, NULL);
    assert(buffer);
    rediwm_buffer_set_dest_size(buffer, 31, 31);
    pixman_region32_t screen, damage;
    pixman_region32_init_rect(&screen, 0, 0, WIDTH, HEIGHT);
    pixman_region32_init(&damage);
    const float scales[] = {1, 1.25f, 1.5f, 2};
    const int steps[] = {0, 1, 7, 19, 31, 19, 7, 0, 31};
    unsigned cases = 0;
    for (size_t z = 0; z < sizeof(scales)/sizeof(scales[0]); z++) {
        const float scale = scales[z];
        wlr_output_state_init(&state);
        wlr_output_state_set_scale(&state, scale);
        assert(wlr_output_commit_state(output, &state));
        wlr_output_state_finish(&state);
        struct output_view view = {.scale = scale, .width = WIDTH, .height = HEIGHT,
            .trans_width = WIDTH, .trans_height = HEIGHT};
        wlr_output_effective_resolution(output, &view.logical.width, &view.logical.height);
        for (int variant = 0; variant < 5; variant++) {
        const bool textured = variant != 0;
        const bool shaped = variant >= 3;
        const bool opaque = variant == 2 || variant == 4;
        rediwm_node_set_enabled(&rect->node, !textured);
        rediwm_node_set_enabled(&frame->node, textured);
        struct rediwm_node *node = textured ? &buffer->node : &rect->node;
        if (textured) {
            rediwm_buffer_set_texture(buffer, texture_create(r->renderer, opaque));
            rediwm_buffer_set_opacity(buffer, opaque ? 1.f : .61f);
            const struct rediwm_clip_spec spec = {
                .width = 31, .height = 31, .radii = {7, 9, 5, 11}};
            assert(rediwm_projection_set_tree_clip(&frame->node, shaped ? &spec : NULL));
        }
        for (int backdrop = 0; backdrop < 2; backdrop++)
        for (int edge = 0; edge < 4; edge++) {
            // Capture unrestricted and background references before any reveal.
            uint8_t full[WIDTH * HEIGHT * 4], background[sizeof(full)], shown[sizeof(full)];
            assert(rediwm_projection_set_reveal_clip(node, NULL));
            rediwm_projection_sync(p, 1, 0, 0, 0, 0);
            integration_draw(r, expected, &renderer, out, &view, &screen, backdrop);
            read_pixels(r, expected, full);
            struct wlr_render_pass *reference = rediwm_scene_pass_begin(r, expected, NULL);
            assert(reference);
            clear(reference);
            assert(wlr_render_pass_submit(reference));
            read_pixels(r, expected, background);
            assert(memcmp(full, background, sizeof(full)) != 0);
            assert(rediwm_projection_set_reveal_clip(node, &(struct wlr_box){0,0,0,0}));
            rediwm_projection_sync(p, 1, 0, 0, 0, 0);
            integration_draw(r, actual, &renderer, out, &view, &screen, backdrop);
            for (size_t k = 0; k < sizeof(steps)/sizeof(steps[0]); k++) {
                const int n = steps[k];
                struct wlr_box cut = {0,0,31,31};
                if (edge == 0) cut.width = n;
                if (edge == 1) { cut.x = 31-n; cut.width = n; }
                if (edge == 2) cut.height = n;
                if (edge == 3) { cut.y = 31-n; cut.height = n; }
                pixman_region32_clear(&out->damage_ring.current);
                pixman_region32_clear(&out->pending_commit_damage);
                assert(rediwm_projection_set_reveal_clip(node, &cut));
                rediwm_projection_sync(p, 1, 0, 0, 0, 0);
                pixman_region32_copy(&damage, &out->pending_commit_damage);
                integration_draw(r, actual, &renderer, out, &view, &damage, backdrop);
                // Independent reveal bounds select unrestricted or background pixels.
                const int x = round((5+cut.x)*scale), y = round((7+cut.y)*scale);
                const int x2 = round((5+cut.x+cut.width)*scale);
                const int y2 = round((7+cut.y+cut.height)*scale);
                integration_draw(r, expected, &renderer, out, &view, &screen, backdrop);
                assert(compare(r, actual, expected) == 0);
                read_pixels(r, actual, shown);
                for (int py = 0; py < HEIGHT; py++) for (int px = 0; px < WIDTH; px++) {
                    const size_t at = 4 * (py * WIDTH + px);
                    const uint8_t *ref = px >= x && px < x2 && py >= y && py < y2 ? full : background;
                    if (memcmp(shown + at, ref + at, 4) != 0) {
                        fprintf(stderr, "scene reveal: scale=%g variant=%d backdrop=%d edge=%d step=%d pixel=%d,%d\n",
                            scale, variant, backdrop, edge, n, px, py);
                        abort();
                    }
                }
                cases++;
            }
        }
    }
    }
    pixman_region32_fini(&damage);
    pixman_region32_fini(&screen);
    wl_array_release(&renderer.entries);
    rediwm_projection_destroy(p);
    rediwm_scene_destroy(scene);
    rediwm_scene_outputs_destroy(outputs);
    wlr_output_layout_destroy(layout);
    wlr_output_destroy(output);
    printf("PASS: %u production scene reveal frames\n", cases);
}
