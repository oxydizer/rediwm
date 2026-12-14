// Exercise the shader before the Gaussian so its footprint can be checked independently.
#include <limits.h>

enum area_pattern { AREA_UNIFORM, AREA_STEP, AREA_HORIZONTAL, AREA_VERTICAL, AREA_DIAGONAL };

static int area_level(enum area_pattern pattern, int thickness, int phase, int x, int y) {
    if (pattern == AREA_VERTICAL) return area_level(AREA_HORIZONTAL, thickness, phase, y, x);
    x -= phase % 4;
    y -= phase / 4;
    switch (pattern) {
    case AREA_UNIFORM: return 93;
    case AREA_STEP: return x + 2 * y >= 15 ? 223 : 21;
    case AREA_HORIZONTAL: return x >= 6 && x < 18 && y >= 8 && y < 8 + thickness ? 255 : 0;
    case AREA_DIAGONAL: return x >= 6 && x < 18 && y >= x && y < x + thickness ? 255 : 0;
    case AREA_VERTICAL: break;
    }
    abort();
}

static int clamp_area_coordinate(int pixel, int start, int length) {
    return pixel < start ? start : pixel >= start + length ? start + length - 1 : pixel;
}

static int area_capture(struct rediwm_scene_renderer *r, struct wlr_buffer *buf, struct wlr_box region,
        enum area_pattern pattern, int thickness, int phase, bool filtered, struct rediwm_backdrop **blur) {
    struct wlr_render_pass *base = rediwm_scene_pass_begin(r, buf, NULL);
    assert(base);
    if (filtered) assert(can_filter_backdrop(owned_pass(base), region, 1));
    begin_backdrop(base, region, 4, filtered);
    struct pass *p = owned_pass(base);
    assert(p->redirected && p->factor == (filtered ? 1 : 4));
    const struct wlr_box valid = p->valid;
    for (int y = valid.y; y < valid.y + valid.height; y++) {
        for (int x = valid.x; x < valid.x + valid.width; x++) {
            const int level = area_level(pattern, thickness, phase, x - region.x, y - region.y);
            if (level == 0) continue;
            const float gray = level / 255.f;
            wlr_render_pass_add_rect(base, &(struct wlr_render_rect_options){
                .box = {x, y, 1, 1}, .color = {gray, gray, gray, 1}});
        }
    }
    rediwm_scene_pass_end_backdrop(base, blur, 8);
    const int w = p->blur_w, h = p->blur_h;
    uint8_t pixels[4 * w * h];
    glBindFramebuffer(GL_FRAMEBUFFER, r->scratch[0].prefix.fbo);
    glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    assert(glGetError() == GL_NO_ERROR);
    assert(wlr_render_pass_submit(base));
    assert((*blur)->x == region.x && (*blur)->y == region.y);
    assert((*blur)->extent_w == 4 * w && (*blur)->extent_h == 4 * h);

    int total = 0;
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            const int actual = pixels[4 * (y * w + x)];
            total += actual;
            if (!filtered) continue;
            int sum = 0;
            for (int dy = 0; dy < 4; dy++) {
                for (int dx = 0; dx < 4; dx++) {
                    const int sx = clamp_area_coordinate(region.x + 4 * x + dx, valid.x, valid.width);
                    const int sy = clamp_area_coordinate(region.y + 4 * y + dy, valid.y, valid.height);
                    sum += area_level(pattern, thickness, phase, sx - region.x, sy - region.y);
                }
            }
            check(abs(16 * actual - sum) <= 32, "area pattern %d phase %d cell %d,%d: %d vs %.2f",
                pattern, phase, x, y, actual, sum / 16.);
        }
    }
    return total;
}

static void gate_backdrop_area_linear(struct rediwm_scene_renderer *r, struct wlr_buffer *buf) {
    if (!r->has_linear) return;
    struct rediwm_linear_target *target = NULL;
    bool fresh;
    assert(rediwm_scene_renderer_ensure_linear_target(r, &target, buf->width, buf->height, &fresh));
    struct wlr_render_pass *base = rediwm_scene_pass_begin_linear(r, buf, NULL, target);
    const struct wlr_box region = {0, 0, buf->width, buf->height};
    assert(base && can_filter_backdrop(owned_pass(base), region, 1));
    begin_backdrop(base, region, 4, true);
    for (int x = 0; x < region.width; x += 4) {
        wlr_render_pass_add_rect(base, &(struct wlr_render_rect_options){
            .box = {x, 0, 1, region.height}, .color = {1, 1, 1, 1}});
    }
    struct rediwm_backdrop *blur = NULL;
    rediwm_scene_pass_end_backdrop(base, &blur, 8);
    assert(blur && blur->image.linear && r->scratch[1].capture.linear);
    rediwm_scene_pass_add_backdrop(base, &(struct rediwm_pass_shape){.box = region}, region,
        &(struct rediwm_pass_backdrop){.backdrop = blur, .saturation = 1, .opacity = 1});
    pixman_region32_t whole;
    pixman_region32_init_rect(&whole, 0, 0, region.width, region.height);
    rediwm_scene_pass_encode(base, &whole, NULL);
    pixman_region32_fini(&whole);
    assert(wlr_render_pass_submit(base));

    uint8_t pixels[4 * buf->width * buf->height];
    read_pixels(r, buf, pixels);
    const int expected = lroundf(255 * powf(.25f, 1 / 2.2f));
    for (size_t i = 0; i < sizeof(pixels); i += 4)
        check(abs(pixels[i] - expected) <= 1, "linear area average encoded to %d, expected %d", pixels[i], expected);
    rediwm_scene_renderer_destroy_backdrop(r, blur);
    rediwm_scene_renderer_destroy_linear_target(r, target);
    puts("PASS: the filtered backdrop averages in linear light and encodes that result");
}

static void gate_backdrop_area(struct rediwm_scene_renderer *r, struct wlr_allocator *allocator) {
    struct wlr_buffer *buf = target_format(allocator, 64, 64, DRM_FORMAT_ARGB8888);
    struct wlr_render_pass *base = rediwm_scene_pass_begin(r, buf, NULL);
    const struct wlr_box interior = {9, 7, 28, 28};
    assert(base && !can_filter_backdrop(owned_pass(base), interior, 1.5f));
    if (r->vk) assert(!can_filter_backdrop(owned_pass(base), interior, 1));
    assert(wlr_render_pass_submit(base));
    if (r->vk) { wlr_buffer_drop(buf); return; }

    struct rediwm_backdrop *blur = NULL;
    area_capture(r, buf, (struct wlr_box){-1, -3, 67, 70}, AREA_UNIFORM, 0, 0, true, &blur);
    const struct rediwm_linear_target capture = r->scratch[0].capture;
    area_capture(r, buf, (struct wlr_box){-3, -1, 19, 17}, AREA_STEP, 0, 0, true, &blur);
    area_capture(r, buf, (struct wlr_box){51, 57, 17, 13}, AREA_STEP, 0, 0, true, &blur);
    area_capture(r, buf, (struct wlr_box){63, 55, 7, 13}, AREA_STEP, 0, 0, true, &blur);
    area_capture(r, buf, (struct wlr_box){18, 11, 13, 19}, AREA_STEP, 0, 0, true, &blur);
    assert(r->scratch[0].capture.tex == capture.tex && r->scratch[0].capture.width == capture.width &&
        r->scratch[0].capture.height == capture.height);

    for (enum area_pattern pattern = AREA_HORIZONTAL; pattern <= AREA_DIAGONAL; pattern++) {
        for (int thickness = 1; thickness <= 2; thickness++) {
            int variation[2];
            for (int filtered = 0; filtered <= 1; filtered++) {
                int min = INT_MAX, max = 0;
                for (int phase = 0; phase < 16; phase++) {
                    const int total = area_capture(r, buf, interior, pattern, thickness, phase, filtered, &blur);
                    if (total < min) min = total;
                    if (total > max) max = total;
                }
                variation[filtered] = max - min;
                if (filtered) check(min > 0, "area feature disappeared: pattern %d width %d", pattern, thickness);
            }
            check(variation[1] <= 8 && variation[1] < variation[0], "area phase variation %d vs reduced %d",
                variation[1], variation[0]);
            const char *names[] = {"horizontal", "vertical", "diagonal"};
            printf("AREA %s %dpx: integrated gray-level range reduced %d, filtered %d\n",
                names[pattern - AREA_HORIZONTAL], thickness, variation[0], variation[1]);
        }
    }
    rediwm_scene_renderer_destroy_backdrop(r, blur);
    gate_backdrop_area_linear(r, buf);
    wlr_buffer_drop(buf);
    puts("PASS: area reduction matches the CPU oracle and preserves thin-feature coverage across sampling phases");
}
