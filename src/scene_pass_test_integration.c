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
    output->renderer = r->renderer;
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
    struct rediwm_output_renderer renderer = {.projection = p, .pass = r};
    wl_array_init(&renderer.entries);
    const float color[4] = {.35f, .12f, .07f, .61f};
    struct rediwm_rect *rect = rediwm_rect_create(world, 31, 31, color);
    assert(rect);
    rediwm_node_set_position(&rect->node, 5, 7);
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
        struct output_view view = {.scale = scale, .trans_width = WIDTH, .trans_height = HEIGHT};
        wlr_output_effective_resolution(output, &view.logical.width, &view.logical.height);
        for (int backdrop = 0; backdrop < 2; backdrop++)
        for (int edge = 0; edge < 4; edge++) {
            assert(rediwm_projection_set_reveal_clip(&rect->node, &(struct wlr_box){0,0,0,0}));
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
                assert(rediwm_projection_set_reveal_clip(&rect->node, &cut));
                rediwm_projection_sync(p, 1, 0, 0, 0, 0);
                pixman_region32_copy(&damage, &out->pending_commit_damage);
                integration_draw(r, actual, &renderer, out, &view, &damage, backdrop);
                // Independent reference: draw only the analytically expected rectangle.
                const int x = round((5+cut.x)*scale), y = round((7+cut.y)*scale);
                const int x2 = round((5+cut.x+cut.width)*scale);
                const int y2 = round((7+cut.y+cut.height)*scale);
                struct wlr_render_pass *pass = rediwm_scene_pass_begin(r, expected, NULL);
                assert(pass);
                clear(pass);
                if (x2 > x && y2 > y)
                    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
                        .box = {x,y,x2-x,y2-y}, .color = {color[0],color[1],color[2],color[3]}});
                assert(wlr_render_pass_submit(pass));
                if (compare(r, actual, expected) != 0) {
                    fprintf(stderr, "scene reveal integration: scale=%g backdrop=%d edge=%d step=%d\n",
                        scale, backdrop, edge, n);
                    abort();
                }
                cases++;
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
    output->renderer = NULL;
    wlr_output_destroy(output);
    printf("PASS: %u production scene reveal frames\n", cases);
}
