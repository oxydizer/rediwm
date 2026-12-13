// Compare both kernels on their cached backdrop images before compositing.
enum gaussian_pattern { GAUSSIAN_UNIFORM, GAUSSIAN_IMPULSE, GAUSSIAN_STEP,
    GAUSSIAN_HORIZONTAL, GAUSSIAN_VERTICAL, GAUSSIAN_DIAGONAL };

static void gaussian_readback(struct rediwm_scene_renderer *r, struct wlr_buffer *buf,
        struct rediwm_linear_target *linear, struct wlr_box region, float factor, bool filtered,
        float sigma, enum gaussian_pattern pattern, struct rediwm_backdrop **blur, void *pixels) {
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
    glBindFramebuffer(GL_FRAMEBUFFER, image->fbo);
    glReadPixels(0, 0, image->width, image->height, GL_RGBA, linear ? GL_FLOAT : GL_UNSIGNED_BYTE, pixels);
    check(glGetError() == GL_NO_ERROR, "could not read the %s Gaussian texture", linear ? "FP16" : "SDR");
    assert(wlr_render_pass_submit(pass));
}

static void gate_paired_gaussian(struct rediwm_scene_renderer *r, struct wlr_buffer *buf) {
    if (r->vk) return;
    if (!r->blur_paired.id) {
        struct gl_state state;
        assert(scene_pass_enter(r, &state));
        GLint range[2], precision;
        glGetShaderPrecisionFormat(GL_FRAGMENT_SHADER, GL_HIGH_FLOAT, range, &precision);
        if (precision >= 23)
            assert(scene_pass_program_init(r, &r->blur_paired, PROGRAM_BIT_NONE, SHADER_BLUR_PAIRED, 0));
        scene_pass_leave(r, &state);
        if (precision < 23) { puts("SKIP: paired Gaussian requires 23-bit fragment precision"); return; }
    }
    const GLuint paired = r->blur_paired.id;
    const struct wlr_box regions[] = {
        {1, 1, WIDTH - 2, HEIGHT - 2}, {9, 13, 57, 39},
        {-3, -5, 59, 41}, {WIDTH - 49, HEIGHT - 29, 57, 39},
    };
    const struct { const char *name; float factor; bool filtered; } modes[] = {
        {"reduced", 4, false}, {"half", 2, false}, {"full", 1, false},
        {"filtered", 4, true}, {"fractional-scale reduced", 6, false},
    };
    const float sigmas[] = {.5f, 8, 18, 22, 24, 26, 32, 48};
    float pixels[2][WIDTH * HEIGHT * 4];
    struct rediwm_linear_target *linear = NULL;
    for (int encoding = 0; encoding <= r->has_linear; encoding++) {
        if (encoding) {
            bool fresh;
            assert(rediwm_scene_renderer_ensure_linear_target(r, &linear, WIDTH, HEIGHT, &fresh));
        }
        for (size_t mode = 0; mode < sizeof(modes) / sizeof(modes[0]); mode++) {
            struct rediwm_backdrop *blur[2] = {0};
            double total = 0, worst = 0;
            size_t samples = 0;
            for (size_t region = 0; region < sizeof(regions) / sizeof(regions[0]); region++) {
                for (size_t sigma = 0; sigma < sizeof(sigmas) / sizeof(sigmas[0]); sigma++) {
                    for (int pattern = GAUSSIAN_UNIFORM; pattern <= GAUSSIAN_DIAGONAL; pattern++) {
                        for (int kernel = 0; kernel < 2; kernel++) {
                            r->blur_paired.id = kernel ? paired : 0;
                            gaussian_readback(r, buf, linear, regions[region], modes[mode].factor,
                                modes[mode].filtered, sigmas[sigma], pattern, &blur[kernel], pixels[kernel]);
                        }
                        const struct rediwm_linear_target *image = &blur[1]->image;
                        assert(image->width == blur[0]->image.width && image->height == blur[0]->image.height);
                        assert(r->uploaded_blur_sigma == sigmas[sigma] / modes[mode].factor);
                        for (int i = 0; i < image->width * image->height * 4; i++) {
                            if (i % 4 == 3) continue;
                            const double error = encoding ? fabs(pixels[0][i] - pixels[1][i]) :
                                abs(((const uint8_t *)pixels[0])[i] - ((const uint8_t *)pixels[1])[i]);
                            check(error <= (encoding ? .003 : 2),
                                "%s Gaussian %s error %.8g (region %zu, sigma %.2f, pattern %d, channel %d)",
                                encoding ? "FP16" : "SDR", modes[mode].name, error, region, sigmas[sigma], pattern, i);
                            total += error;
                            worst = fmax(worst, error);
                            samples++;
                        }
                    }
                }
            }
            for (int kernel = 0; kernel < 2; kernel++) rediwm_scene_renderer_destroy_backdrop(r, blur[kernel]);
            printf("PASS: paired Gaussian %s %s: max %.8g, mean %.8g (%zu RGB channels)\n",
                encoding ? "FP16" : "SDR codes", modes[mode].name, worst, total / samples, samples);
        }
    }
    rediwm_scene_renderer_destroy_linear_target(r, linear);
}
