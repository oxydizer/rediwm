// Compare both kernels on their cached backdrop images before compositing.
enum gaussian_pattern { GAUSSIAN_UNIFORM, GAUSSIAN_IMPULSE, GAUSSIAN_STEP,
    GAUSSIAN_HORIZONTAL, GAUSSIAN_VERTICAL, GAUSSIAN_DIAGONAL };

static void gaussian_readback(struct rediwm_scene_renderer *r, struct wlr_buffer *buf,
        struct rediwm_linear_target *linear, struct wlr_box region, float factor, bool filtered,
        float sigma, enum gaussian_pattern pattern, struct rediwm_backdrop **blur, float *pixels) {
    struct wlr_render_pass *pass = linear ? rediwm_scene_pass_begin_linear(r, buf, NULL, linear) :
        rediwm_scene_pass_begin(r, buf, NULL);
    assert(pass && (!filtered || can_filter_backdrop(owned_pass(pass), region, 1)));
    begin_backdrop(pass, region, factor, filtered);
    const struct wlr_box valid = owned_pass(pass)->valid;
    const int x = valid.x + valid.width / 2, y = valid.y + valid.height / 2;
    const float background = pattern == GAUSSIAN_UNIFORM ? .61f : .06f;
    solid(pass, valid, background, background * .8f, background * .6f, 1);
    struct wlr_box feature = {x, y, 1, 1};
    switch (pattern) {
    case GAUSSIAN_UNIFORM: break;
    case GAUSSIAN_IMPULSE:
        // One Gaussian-input texel, independent of the capture sampling phase.
        feature.x = region.x + floorf((x - region.x) / factor) * factor;
        feature.y = region.y + floorf((y - region.y) / factor) * factor;
        feature.width = feature.height = (int)factor;
        break;
    case GAUSSIAN_STEP:
        feature = (struct wlr_box){valid.x, valid.y, x - valid.x, y - valid.y};
        break;
    case GAUSSIAN_HORIZONTAL:
        feature = (struct wlr_box){valid.x, y, valid.width, 2};
        break;
    case GAUSSIAN_VERTICAL:
        feature = (struct wlr_box){x, valid.y, 2, valid.height};
        break;
    case GAUSSIAN_DIAGONAL:
        for (int i = 0; i < valid.height && i < valid.width; i++)
            solid(pass, (struct wlr_box){valid.x + i, valid.y + i, 1, 1}, 1, .7f, .4f, 1);
        break;
    }
    if (pattern != GAUSSIAN_UNIFORM && pattern != GAUSSIAN_DIAGONAL)
        solid(pass, feature, 1, .7f, .4f, 1);
    rediwm_scene_pass_end_backdrop(pass, blur, sigma);
    const struct rediwm_linear_target *image = &(*blur)->image;
    const int channels = image->width * image->height * 4;
    uint8_t codes[WIDTH * HEIGHT * 4];
    if (!r->vk) {
        glBindFramebuffer(GL_FRAMEBUFFER, image->fbo);
        glReadPixels(0, 0, image->width, image->height, GL_RGBA, linear ? GL_FLOAT : GL_UNSIGNED_BYTE,
            linear ? (void *)pixels : codes);
        check(glGetError() == GL_NO_ERROR, "could not read the %s Gaussian texture", linear ? "FP16" : "SDR");
        assert(wlr_render_pass_submit(pass));
    } else {
        // Copy at texel centers to an exportable texture with the same encoding.
        // The reference kernel has only its center weight at this sigma.
        struct pass *p = owned_pass(pass);
        const float w = image->width, h = image->height;
        scene_pass_target(p, NULL, w, h);
        scene_pass_bind(p, &r->blur, WLR_RENDER_BLEND_MODE_NONE);
        scene_pass_sample_target(p, image, true);
        uniform_2f(&r->blur, r->blur.loc.src_scale, 1, 1);
        uniform_2f(&r->blur, r->blur.loc.step_uv, 0, 0);
        uniform_1f(&r->blur, r->blur.loc.sigma, .01f);
        uniform_4f(&r->blur, r->blur.loc.limits, .5f / w, .5f / h, 1 - .5f / w, 1 - .5f / h);
        scene_pass_draw(p, NULL);
        assert(wlr_render_pass_submit(pass));
        _Float16 half[WIDTH * HEIGHT * 4];
        struct wlr_texture *texture = wlr_texture_from_buffer(r->renderer, buf);
        assert(texture && wlr_texture_read_pixels(texture, &(struct wlr_texture_read_pixels_options){
            .data = linear ? (void *)half : codes,
            .format = linear ? DRM_FORMAT_ABGR16161616F : DRM_FORMAT_ABGR8888,
            .stride = (uint32_t)image->width * 4 * (linear ? sizeof(*half) : sizeof(*codes)),
            .src_box = {0, 0, image->width, image->height},
        }));
        wlr_texture_destroy(texture);
        wl_event_loop_dispatch(fixture_loop, 0);
        if (linear) for (int i = 0; i < channels; i++) pixels[i] = half[i];
    }
    if (!linear) for (int i = 0; i < channels; i++) pixels[i] = codes[i];
}

static bool gaussian_enable_paired(struct rediwm_scene_renderer *r) {
    if (r->blur_paired.id) return true;
    struct gl_state state;
    assert(scene_pass_enter(r, &state));
    GLint precision = 23;
    if (!r->vk) {
        GLint range[2];
        glGetShaderPrecisionFormat(GL_FRAGMENT_SHADER, GL_HIGH_FLOAT, range, &precision);
    }
    if (precision >= 23)
        assert(scene_pass_program_init(r, &r->blur_paired, PROGRAM_BIT_NONE, SHADER_BLUR_PAIRED, 0));
    scene_pass_leave(r, &state);
    return r->blur_paired.id != 0;
}

static void gate_paired_gaussian(struct rediwm_scene_renderer *r, struct wlr_buffer *buf,
        struct wlr_allocator *allocator) {
    if (!gaussian_enable_paired(r)) {
        puts("SKIP: paired Gaussian requires 23-bit fragment precision");
        return;
    }
    struct rediwm_scene_renderer *renderers[2] = {r, NULL};
    struct wlr_buffer *buffers[2] = {buf, NULL};
    const int renderer_count = r->vk ? 2 : 1;
    if (r->vk) {
        struct rediwm_scene_renderer *gles = rediwm_scene_renderer_create(reference_renderer);
        assert(gles && rediwm_scene_renderer_enable_shapes(gles) && rediwm_scene_renderer_enable_backdrops(gles));
        assert(rediwm_scene_renderer_enable_linear(gles) && gaussian_enable_paired(gles));
        renderers[1] = gles;
        buffers[1] = rediwm_scene_allocate_buffer(gles, allocator, DRM_FORMAT_ABGR8888, WIDTH, HEIGHT);
        assert(buffers[1]);
    }
    const GLuint paired[] = {r->blur_paired.id, renderers[1] ? renderers[1]->blur_paired.id : 0};
    const struct wlr_box regions[] = {
        {1, 1, WIDTH - 2, HEIGHT - 2}, {9, 13, 57, 39},
        {-3, -5, 59, 41}, {WIDTH - 49, HEIGHT - 29, 57, 39},
    };
    const struct { const char *name; float factor; bool filtered; } modes[] = {
        {"reduced", 4, false}, {"half", 2, false}, {"full", 1, false},
        {"filtered", 4, true}, {"fractional-scale reduced", 6, false},
    };
    const float sigmas[] = {.5f, 8, 18, 22, 24, 26, 32, 48};
    float pixels[4][WIDTH * HEIGHT * 4];
    struct rediwm_linear_target *linear[2] = {0};
    const struct { const char *name; int a, b; } comparisons[] = {
        {r->vk ? "Vulkan original/paired" : "GLES2 original/paired", 0, 1},
        {"GLES2 original/paired", 2, 3},
        {"Vulkan/GLES2 original", 0, 2},
        {"Vulkan/GLES2 paired", 1, 3},
    };
    const size_t comparison_count = r->vk ? sizeof(comparisons) / sizeof(comparisons[0]) : 1;
    for (int encoding = 0; encoding <= r->has_linear; encoding++) {
        struct wlr_buffer *readback = NULL;
        if (encoding) {
            for (int backend = 0; backend < renderer_count; backend++) {
                bool fresh;
                assert(rediwm_scene_renderer_ensure_linear_target(renderers[backend], &linear[backend], WIDTH, HEIGHT, &fresh));
            }
            if (r->vk) {
                readback = rediwm_scene_allocate_buffer(r, allocator, DRM_FORMAT_ABGR16161616F, WIDTH, HEIGHT);
                assert(readback);
                buffers[0] = readback;
            }
        }
        for (size_t mode = 0; mode < sizeof(modes) / sizeof(modes[0]); mode++) {
            if (r->vk && modes[mode].filtered) continue;
            struct rediwm_backdrop *blur[4] = {0};
            double total[4] = {0}, worst[4] = {0};
            size_t samples = 0;
            for (size_t region = 0; region < sizeof(regions) / sizeof(regions[0]); region++) {
                for (size_t sigma = 0; sigma < sizeof(sigmas) / sizeof(sigmas[0]); sigma++) {
                    for (int pattern = GAUSSIAN_UNIFORM; pattern <= GAUSSIAN_DIAGONAL; pattern++) {
                        for (int backend = 0; backend < renderer_count; backend++) {
                            struct rediwm_scene_renderer *renderer = renderers[backend];
                            for (int kernel = 0; kernel < 2; kernel++) {
                                const int index = 2 * backend + kernel;
                                renderer->blur_paired.id = kernel ? paired[backend] : 0;
                                gaussian_readback(renderer, buffers[backend], linear[backend], regions[region],
                                    modes[mode].factor, modes[mode].filtered, sigmas[sigma], pattern, &blur[index], pixels[index]);
                                assert(blur[index]->image.width == blur[0]->image.width &&
                                    blur[index]->image.height == blur[0]->image.height);
                            }
                            assert(renderer->uploaded_blur_sigma == sigmas[sigma] / modes[mode].factor);
                        }
                        const struct rediwm_linear_target *image = &blur[0]->image;
                        for (int i = 0; i < image->width * image->height * 4; i++) {
                            if (i % 4 == 3) continue;
                            for (size_t c = 0; c < comparison_count; c++) {
                                const double error = fabs(pixels[comparisons[c].a][i] - pixels[comparisons[c].b][i]);
                                check(error <= (encoding ? .003 : 2),
                                    "%s %s Gaussian %s error %.8g (region %zu, sigma %.2f, pattern %d, channel %d)",
                                    comparisons[c].name, encoding ? "FP16" : "SDR", modes[mode].name,
                                    error, region, sigmas[sigma], pattern, i);
                                total[c] += error;
                                worst[c] = fmax(worst[c], error);
                            }
                            samples++;
                        }
                    }
                }
            }
            for (int i = 0; i < renderer_count * 2; i++)
                rediwm_scene_renderer_destroy_backdrop(renderers[i / 2], blur[i]);
            for (size_t c = 0; c < comparison_count; c++)
                printf("PASS: %s Gaussian %s %s: max %.8g, mean %.8g (%zu RGB channels)\n", comparisons[c].name,
                    encoding ? "FP16" : "SDR codes", modes[mode].name, worst[c], total[c] / samples, samples);
        }
        if (readback) wlr_buffer_drop(readback);
    }
    for (int backend = 0; backend < renderer_count; backend++)
        rediwm_scene_renderer_destroy_linear_target(renderers[backend], linear[backend]);
    if (renderers[1]) {
        wlr_buffer_drop(buffers[1]);
        rediwm_scene_renderer_destroy(renderers[1]);
    }
}
