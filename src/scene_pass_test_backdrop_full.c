// Linear adaptive contrast and full-resolution allocation recovery fixtures.

static void gate_backdrop_contrast_linear(struct rediwm_scene_renderer *r,
        struct wlr_allocator *allocator, struct image *img) {
    struct wlr_buffer *buf = target_sized(allocator, GW, GH);
    struct rediwm_linear_target *linear = NULL;
    bool fresh;
    assert(rediwm_scene_renderer_ensure_linear_target(r, &linear, GW, GH, &fresh));
    const uint32_t gray = 0xff808080;
    struct wlr_texture *glyph = wlr_texture_from_pixels(r->renderer, DRM_FORMAT_ARGB8888, 4, 1, 1, &gray);
    assert(glyph);
    struct rediwm_pass_contrast contrast = {0};
    struct rediwm_backdrop *backdrop = NULL;
    pixman_region32_t whole;
    pixman_region32_init_rect(&whole, 0, 0, GW, GH);
    const struct { float gray, white_fill; int ink; } cases[] = {
        {.35f, 0, 255}, {.55f, 0, 0}, {.35f, .25f, 0},
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        struct wlr_render_pass *pass = rediwm_scene_pass_begin_linear(r, buf, NULL, linear);
        assert(pass);
        const float gray_level = cases[i].gray;
        fill(pass, (float[4]){gray_level, gray_level, gray_level, 1});
        rediwm_scene_pass_begin_effect_backdrop(pass, (struct wlr_box){40, 40, 110, 110}, 1);
        fill(pass, (float[4]){gray_level, gray_level, gray_level, 1});
        rediwm_scene_pass_end_backdrop(pass, &backdrop, 24);
        contrast.backdrop = backdrop;
        for (int channel = 0; channel < 4; channel++) contrast.under[channel] = cases[i].white_fill;
        rediwm_scene_pass_add_texture_contrast(pass, &(struct wlr_render_texture_options){.texture = glyph,
            .dst_box = {70, 70, 50, 50}, .blend_mode = WLR_RENDER_BLEND_MODE_PREMULTIPLIED}, NULL, &contrast);
        rediwm_scene_pass_encode(pass, &whole, NULL);
        finish(pass);
        read_image(r, buf, img);
        for (int channel = 0; channel < 3; channel++)
            check(diff(at(img, 95, 95)[channel], cases[i].ink) <= 1, "linear backdrop contrast case %zu", i);
    }
    pixman_region32_fini(&whole);
    rediwm_scene_renderer_destroy_backdrop(r, backdrop);
    rediwm_scene_renderer_destroy_linear_target(r, linear);
    wlr_texture_destroy(glyph);
    wlr_buffer_drop(buf);
    puts("PASS: linear backdrop contrast chooses polarity from the linear blur and glyph fill");
}

static void gate_backdrop_recovery(struct rediwm_scene_renderer *r,
        struct wlr_allocator *allocator, struct image *img) {
    struct wlr_buffer *buf = target_sized(allocator, GW, GH);
    struct blur_scratch *scratch = &r->scratch[0];
    const struct wlr_box small = {48, 48, 24, 24}, large = {48, 48, 48, 48};
    const float black[4] = {0, 0, 0, 1}, green[4] = {0, 1, 0, 1}, red[4] = {1, 0, 0, 1};
    struct wlr_render_pass *pass = begin_fill(r, buf, black, NULL);
    scene_target_finish(r, &scratch->prefix);
    scene_target_finish(r, &scratch->temp);
    struct rediwm_pass_backdrop glass = {.saturation = 1, .opacity = 1};
    struct rediwm_backdrop *cache = NULL;
    rediwm_scene_pass_begin_backdrop(pass, small, 1);
    fill(pass, green);
    rediwm_scene_pass_end_backdrop(pass, &cache, 8);
    glass.backdrop = cache;
    rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = small}, small, &glass);
    finish(pass);
    read_image(r, buf, img);
    check(at(img, 55, 55)[1] >= 254, "initial green blur is absent");

    const GLint gl_limit[] = {r->target_limit[0], r->target_limit[1]};
#ifdef REDIWM_HAS_VULKAN
    const VkExtent2D vk_limit = r->vk ? r->vk->max_target_extent : (VkExtent2D){0};
#endif
    for (int fail_cache = 0; fail_cache <= 1; fail_cache++) {
        pass = rediwm_scene_pass_begin(r, buf, NULL);
        assert(pass);
        if (fail_cache) {
            rediwm_scene_pass_begin_backdrop(pass, large, 1);
            fill(pass, red);
        }
        // Restrict creation after the output is bound. Fail the scratch pair
        // first, then the kept image after successfully recording into scratch.
#ifdef REDIWM_HAS_VULKAN
        if (r->vk) r->vk->max_target_extent = (VkExtent2D){32, 32};
#endif
        r->target_limit[0] = r->target_limit[1] = 32;
        if (!fail_cache) rediwm_scene_pass_begin_backdrop(pass, large, 1);
        rediwm_scene_pass_end_backdrop(pass, &cache, 8);
        check(!wlr_render_pass_submit(pass), "capture with a rejected allocation was submitted");
        if (fail_cache)
            check(!cache->image.width, "failed cache resize retained stale pixels");
        else
            check(!scratch->prefix.width && !scratch->temp.width, "failed scratch growth retained storage");
#ifdef REDIWM_HAS_VULKAN
        if (r->vk) r->vk->max_target_extent = vk_limit;
#endif
        memcpy(r->target_limit, gl_limit, sizeof(gl_limit));
    }

    pass = begin_fill(r, buf, black, NULL);
    rediwm_scene_pass_begin_backdrop(pass, large, 1);
    fill(pass, red);
    rediwm_scene_pass_end_backdrop(pass, &cache, 8);
    glass.backdrop = cache;
    rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = large}, large, &glass);
    finish(pass);
    // Drop the cache before the readback dispatches the Vulkan fence event.
    rediwm_scene_renderer_destroy_backdrop(r, cache);
    read_image(r, buf, img);
    check(at(img, 55, 55)[0] >= 254 && at(img, 55, 55)[1] <= 1, "recovery displayed stale backdrop pixels");
    wlr_buffer_drop(buf);
    puts("PASS: full-resolution backdrop recovers from rejected scratch and cache allocations");
}
