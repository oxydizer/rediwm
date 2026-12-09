// Fixed-geometry scissor oracle. Included by scene_pass_test.c.
// Reference pixels are rendered without any reveal scissor.
static void reveal_paint(struct rediwm_scene_renderer *r, struct wlr_buffer *buffer,
        struct wlr_texture *texture, struct wlr_box dst, float alpha,
        pixman_region32_t *damage, pixman_region32_t *reveal, bool shaped) {
    struct wlr_render_pass *pass = rediwm_scene_pass_begin(r, buffer, NULL);
    assert(pass);
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, WIDTH, HEIGHT}, .color = {.11, .23, .37, 1},
        .blend_mode = WLR_RENDER_BLEND_MODE_NONE, .clip = damage});
    if (texture) {
        pixman_region32_t clip;
        pixman_region32_init(&clip);
        pixman_region32_copy(&clip, damage);
        if (reveal) pixman_region32_intersect(&clip, &clip, reveal);
        struct wlr_render_texture_options t = {
            .texture = texture, .dst_box = dst, .alpha = &alpha,
            .filter_mode = WLR_SCALE_FILTER_BILINEAR, .clip = &clip,
        };
        if (shaped) {
            const struct rediwm_pass_shape shape = {.box = dst, .radii = {7, 9, 5, 11}};
            rediwm_scene_pass_add_texture_shaped(pass, &t, &shape);
        } else {
            wlr_render_pass_add_texture(pass, &t);
        }
        pixman_region32_fini(&clip);
    }
    assert(wlr_render_pass_submit(pass));
}
static void reveal_pixels(struct rediwm_scene_renderer *r, struct wlr_buffer *actual,
        struct wlr_buffer *expected) {
    uint8_t background[WIDTH * HEIGHT * 4], full[sizeof(background)], shown[sizeof(background)];
    pixman_region32_t screen;
    pixman_region32_init_rect(&screen, 0, 0, WIDTH, HEIGHT);
    const double scales[] = {1, 1.25, 1.5, 2};
    const int steps[] = {0, 1, 7, 19, 31, 19, 7, 0, 31};
    unsigned cases = 0;
    for (int opaque = 0; opaque < 2; opaque++) {
        struct wlr_texture *texture = texture_create(r->renderer, opaque);
        for (int shaped = 0; shaped < 2; shaped++)
        for (size_t z = 0; z < sizeof(scales)/sizeof(scales[0]); z++) {
            const double scale = scales[z];
            const int x = round(5 * scale), y = round(7 * scale);
            const struct wlr_box dst = {x, y, round(36 * scale)-x, round(38 * scale)-y};
            const float alpha = opaque ? 1.f : .61f;
            reveal_paint(r, expected, NULL, dst, alpha, &screen, NULL, shaped);
            read_pixels(r, expected, background);
            reveal_paint(r, expected, texture, dst, alpha, &screen, NULL, shaped);
            read_pixels(r, expected, full);
            assert(memcmp(background, full, sizeof(full)) != 0);
            for (int edge = 0; edge < 4; edge++) {
                pixman_region32_t old, now, damage;
                pixman_region32_init(&old);
                pixman_region32_init(&now);
                pixman_region32_init(&damage);
                reveal_paint(r, actual, NULL, dst, alpha, &screen, NULL, shaped);
                for (size_t k = 0; k < sizeof(steps)/sizeof(steps[0]); k++) {
                    struct wlr_box cut = dst;
                    const int n = steps[k];
                    if (edge == 0) cut.width = round((5+n)*scale)-x;
                    if (edge == 1) { cut.x = round((36-n)*scale); cut.width = dst.x+dst.width-cut.x; }
                    if (edge == 2) cut.height = round((7+n)*scale)-y;
                    if (edge == 3) { cut.y = round((38-n)*scale); cut.height = dst.y+dst.height-cut.y; }
                    pixman_region32_clear(&now);
                    if (cut.width > 0 && cut.height > 0)
                        pixman_region32_union_rect(&now, &now, cut.x, cut.y, cut.width, cut.height);
                    pixman_region32_subtract(&damage, &old, &now);
                    pixman_region32_t added;
                    pixman_region32_init(&added);
                    pixman_region32_subtract(&added, &now, &old);
                    pixman_region32_union(&damage, &damage, &added);
                    pixman_region32_fini(&added);
                    reveal_paint(r, actual, texture, dst, alpha, &damage, &now, shaped);
                    reveal_paint(r, expected, texture, dst, alpha, &screen, &now, shaped);
                    assert(compare(r, actual, expected) == 0);
                    read_pixels(r, actual, shown);
                    for (int py = 0; py < HEIGHT; py++) for (int px = 0; px < WIDTH; px++) {
                        const size_t at = 4 * (py * WIDTH + px);
                        const uint8_t *reference = pixman_region32_contains_point(&now, px, py, NULL) ? full : background;
                        if (memcmp(shown + at, reference + at, 4) != 0) {
                            fprintf(stderr, "reveal oracle: scale=%g edge=%d step=%d opaque=%d shaped=%d pixel=%d,%d\n",
                                scale, edge, n, opaque, shaped, px, py);
                            abort();
                        }
                    }
                    pixman_region32_copy(&old, &now);
                    cases++;
                }
                pixman_region32_fini(&damage);
                pixman_region32_fini(&now);
                pixman_region32_fini(&old);
            }
        }
        wlr_texture_destroy(texture);
    }
    pixman_region32_fini(&screen);
    printf("PASS: %u fixed-geometry reveal frames match full redraw and independent pixel references\n", cases);
}
