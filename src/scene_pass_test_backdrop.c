// Stage 5b backdrop gates: blur, properties, the front surface, redirection
// and dimming.
// Included by scene_pass_test.c, in its one unit with scene_pass.c.

// ---- Stage 5b: backdrops ------------------------------------------------------------
static struct wlr_buffer *target_format(struct wlr_allocator *allocator, int w, int h, uint32_t fmt) {
    struct wlr_buffer *b = rediwm_scene_allocate_buffer(fixture_renderer, allocator, fmt, w, h);
    assert(b);
    return b;
}
static const float BANDS[5][4] = {{1, 0, 0, 1}, {0, .8f, 0, 1}, {0, 0, 1, 1}, {1, 1, 1, 1}, {.1f, .1f, .1f, 1}};
static void bands(struct wlr_render_pass *pass, int width, int height) {
    for (int x = 0, i = 0; x < width; x += 40, i++)
        wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
            .box = {x, 0, 40, height}, .color = {BANDS[i % 5][0], BANDS[i % 5][1], BANDS[i % 5][2], 1}});
}
static void fill(struct wlr_render_pass *pass, const float color[4]) {
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {0, 0, GW, GH}, .color = {color[0], color[1], color[2], color[3]}});
}
// Four source pixels per preview pixel. A lone stem should gain contrast,
// while a run of alternating one-pixel strokes must still average to gray.
static void pane_strokes(struct rediwm_scene_renderer *r, struct wlr_buffer *buf) {
    const float corners[4][2] = {{0, 0}, {32, 0}, {0, 32}, {32, 32}};
    for (int sharpen = 0; sharpen <= 1; sharpen++) {
        struct wlr_render_pass *pass = rediwm_scene_pass_begin(r, buf, NULL);
        assert(pass && rediwm_scene_pass_begin_pane(pass, 128, 32));
        fill(pass, (float[4]){0, 0, 0, 1});
        for (int x = 0; x < 128; x++) {
            if (x != 25 && (x < 64 || x % 2)) continue;
            wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
                .box = {x, 0, 1, 32}, .color = {1, 1, 1, 1}});
        }
        rediwm_scene_pass_end_pane(pass, corners, (float[2]){1, 1}, (float[4]){0}, (float[3]){0}, (float[4]){0, 0, 1, 1}, sharpen, NULL);
        assert(wlr_render_pass_submit(pass));
        uint8_t pixels[WIDTH * HEIGHT * 4];
        read_pixels(r, buf, pixels);
        const uint8_t *row = pixels + 16 * WIDTH * 4;
        if (sharpen) assert(row[6 * 4] > 84 && row[6 * 4] < 160);
        else assert(abs(row[6 * 4] - 64) <= 2);
        assert(row[5 * 4] == 0 && row[7 * 4] == 0);
        for (int x = 17; x < 31; x++) assert(abs(row[x * 4] - 128) <= 2);
    }
    rediwm_scene_renderer_release_pane(r);
    puts("PASS: pane reduction preserves thin strokes and filters repeating detail");
}
// A white card turned away to the right over black, with its reflection: the
// sloped top edge and the far side are antialiased (some pixels between black
// and white), the inside is white, and the reflection is dimmer than the card.
static void card_edges(struct rediwm_scene_renderer *r, struct wlr_buffer *buf) {
    struct wlr_render_pass *pass = rediwm_scene_pass_begin(r, buf, NULL);
    assert(pass);
    fill(pass, (float[4]){0, 0, 0, 1});
    assert(rediwm_scene_pass_begin_card(pass, 64, 64));
    fill(pass, (float[4]){1, 1, 1, 1});
    // The card spans x 4..28; its left side is 16 px tall, its right side 10,
    // both centred on y 12. Its reflection reaches down to about y 28.
    const double left = 4, right = 28.5, lh = 16, rh = 10, mid = 12, pad = .2, low = 1.9;
    struct rediwm_pass_card card = {.uv_rect = {-pad, -pad, 1 + pad, low}, .vanish = .5f,
        .radius = {.1f, .1f}, .reflection = {.5f, .05f, .8f}, .opacity = 1};
    double side[2];
    for (int i = 0; i < 4; i++) {
        const double u = i % 2 ? 1 + pad : -pad, v = i < 2 ? -pad : low;
        const double t = u * lh / (rh + (lh - rh) * u), h = lh + (rh - lh) * t;
        card.corners[i][0] = (float)(left + t * (right - left));
        card.corners[i][1] = (float)(mid + (v - .5) * h);
        side[i % 2] = h;
    }
    card.weights[0] = 1;
    card.weights[1] = (float)(side[0] / side[1]);
    rediwm_scene_pass_end_card(pass, &card, NULL);
    assert(wlr_render_pass_submit(pass));
    uint8_t pixels[WIDTH * HEIGHT * 4];
    read_pixels(r, buf, pixels);
    const uint8_t *px = pixels;
#define AT(x, y) px[((y) * WIDTH + (x)) * 4]
    assert(AT(12, 12) > 250 && AT(24, 12) > 250);
    assert(AT(1, 12) == 0 && AT(31, 12) == 0 && AT(12, 1) == 0);
    int partial = 0;
    for (int y = 0; y < 12; y++) for (int x = 6; x < 28; x++) partial += AT(x, y) > 8 && AT(x, y) < 247;
    assert(partial >= 10);
    const int mirrored = AT(12, 21);
    assert(mirrored > 20 && mirrored < 200);
#undef AT
    // A smaller card in the upper-left of reused storage must sample the
    // same texels as the same card in an exactly-sized allocation.
    pass = rediwm_scene_pass_begin(r, buf, NULL);
    assert(pass && rediwm_scene_pass_begin_card(pass, 128, 128));
    fill(pass, (float[4]){1, 0, 1, 1});
    rediwm_scene_pass_end_card(pass, &card, NULL);
    fill(pass, (float[4]){0, 0, 0, 1});
    assert(rediwm_scene_pass_begin_card(pass, 64, 64));
    fill(pass, (float[4]){1, 1, 1, 1});
    rediwm_scene_pass_end_card(pass, &card, NULL);
    assert(wlr_render_pass_submit(pass));
    uint8_t reused[sizeof(pixels)];
    read_pixels(r, buf, reused);
    assert(memcmp(pixels, reused, sizeof(pixels)) == 0);
    rediwm_scene_renderer_release_cards(r);
    puts("PASS: cover-flow cards have antialiased edges and a fading reflection");
}
// Vertical bands 40 px wide, then a backdrop of `region` composited over `box`.
static float backdrop_factor = 4;
static struct rediwm_backdrop *draw_backdrop(struct rediwm_scene_renderer *r, struct wlr_buffer *buf,
        struct rediwm_backdrop *b, struct wlr_box region, struct wlr_box box, float sigma,
        const struct rediwm_pass_backdrop *opts, const pixman_region32_t *clip) {
    struct wlr_render_pass *pass = begin_fill(r, buf, BG, NULL);
    bands(pass, buf->width, buf->height);
    // What lies below the effect, drawn again into the quarter-size backdrop.
    rediwm_scene_pass_begin_backdrop(pass, region, backdrop_factor);
    bands(pass, buf->width, buf->height);
    rediwm_scene_pass_end_backdrop(pass, &b, sigma);
    struct rediwm_pass_backdrop o = opts ? *opts : (struct rediwm_pass_backdrop){.saturation = 1, .opacity = 1};
    o.backdrop = b;
    o.clip = clip;
    rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = box}, box, &o);
    finish(pass);
    return b;
}
// The exact full-resolution Gaussian of the bands, clamped at the buffer edge, as
// the reference the quarter-size blur approximates.
static double band_channel(int x, int width, int c) {
    x = x < 0 ? 0 : x >= width ? width - 1 : x;
    return BANDS[(x / 40) % 5][c];
}
static void gate_backdrop_blur(struct rediwm_scene_renderer *r, struct wlr_allocator *allocator, struct image *img) {
    const struct wlr_box region = {100, 100, 400, 200}, box = {148, 148, 304, 104};
    int worst[4] = {0};
    for (int f = 0; f < 4; f++) {
        // ARGB and XRGB buffers, reduced by 4 (scale 1) and by 6 (glass at 1.5).
        backdrop_factor = f < 2 ? 4 : 6;
        // Sigma in reduced pixels as glass has it (22 logical px over a quarter of
        // the logical size): the same at every scale.
        const float sigma = 4 * backdrop_factor;
        struct wlr_buffer *buf = target_format(allocator, GW, GH, f % 2 ? DRM_FORMAT_XRGB8888 : DRM_FORMAT_ARGB8888);
        struct rediwm_backdrop *b = draw_backdrop(r, buf, NULL, region, box, sigma, NULL, NULL);
        read_image(r, buf, img);
        for (int x = box.x; x < box.x + box.width; x++) {
            double want[3] = {0};
            double weight = 0;
            for (int k = -96; k <= 96; k++) {
                const double w = exp(-.5 * k * k / (sigma * sigma));
                // Clamped to the copied region, as the blur's limits are.
                int sx = x + k;
                sx = sx < region.x ? region.x : sx >= region.x + region.width ? region.x + region.width - 1 : sx;
                for (int c = 0; c < 3; c++) want[c] += w * band_channel(sx, GW, c);
                weight += w;
            }
            for (int y = box.y; y < box.y + box.height; y += 13)
                for (int c = 0; c < 3; c++) {
                    const int d = diff(at(img, x, y)[c], (int)lround(255 * want[c] / weight));
                    if (d > worst[f]) worst[f] = d;
                }
        }
        rediwm_scene_renderer_destroy_backdrop(r, b);
        wlr_buffer_drop(buf);
    }
    // Reduced by 4 the bands' edges fall on whole pixels of the image; by 6 they do
    // not, and an edge drawn at reduced size moves by up to half a pixel (3 device
    // pixels), which on a blurred step of sigma 24 is 255 / (sqrt(2 pi) 24) levels
    // per pixel: 13. glass.c drew its reduced capture the same way.
    for (int f = 0; f < 4; f++)
        check(worst[f] <= (f < 2 ? 2 : 15), "the reduced blur differs from the exact Gaussian by %d levels (case %d)", worst[f], f);
    backdrop_factor = 4;
    printf("PASS: backdrop blur against the exact Gaussian: %d levels reduced by 4, %d by 6 (edge quantisation), ARGB and XRGB\n",
        worst[0] > worst[1] ? worst[0] : worst[1], worst[2] > worst[3] ? worst[2] : worst[3]);
}
static void gate_backdrop_properties(struct rediwm_scene_renderer *r, struct wlr_allocator *allocator, struct image *img) {
    struct wlr_buffer *buf = target_sized(allocator, GW, GH);
    struct rediwm_backdrop *b = NULL;
    // A red/blue step at x = 320 blurs to an even mix there, monotonic across,
    // unchanged far from it.
    struct wlr_render_pass *pass = begin_fill(r, buf, (float[4]){1, 0, 0, 1}, NULL);
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){.box = {320, 0, 320, GH}, .color = {0, 0, 1, 1}});
    const struct wlr_box region = {120, 100, 400, 200}, box = {168, 148, 304, 104};
    rediwm_scene_pass_begin_backdrop(pass, region, 4);
    fill(pass, (float[4]){1, 0, 0, 1});
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){.box = {320, 0, 320, GH}, .color = {0, 0, 1, 1}});
    rediwm_scene_pass_end_backdrop(pass, &b, 16);
    rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = box}, box,
        &(struct rediwm_pass_backdrop){.backdrop = b, .saturation = 1, .opacity = 1});
    finish(pass);
    read_image(r, buf, img);
    const int y = 200;
    check(diff(at(img, 320, y)[0], 128) <= 12 && diff(at(img, 320, y)[2], 128) <= 12,
        "the step does not blur to an even mix (%d, %d)", at(img, 320, y)[0], at(img, 320, y)[2]);
    for (int x = box.x + 1; x < box.x + box.width; x++)
        check(at(img, x, y)[0] <= at(img, x - 1, y)[0] + 1, "the blurred step is not monotonic at %d", x);
    check(at(img, box.x, y)[0] >= 250 && at(img, box.x + box.width - 1, y)[2] >= 250,
        "the blur reaches too far (%d, %d)", at(img, box.x, y)[0], at(img, box.x + box.width - 1, y)[2]);
    // At the buffer edge the blur replicates it: no black comes in.
    pass = begin_fill(r, buf, (float[4]){0, 1, 0, 1}, NULL);
    const struct wlr_box edge_region = {-60, 100, 200, 200}, edge_box = {0, 148, 92, 104};
    rediwm_scene_pass_begin_backdrop(pass, edge_region, 4);
    fill(pass, (float[4]){0, 1, 0, 1});
    rediwm_scene_pass_end_backdrop(pass, &b, 16);
    rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = edge_box}, edge_box,
        &(struct rediwm_pass_backdrop){.backdrop = b, .saturation = 1, .opacity = 1});
    finish(pass);
    read_image(r, buf, img);
    for (int x = 0; x < 92; x++)
        check(at(img, x, 200)[1] >= 253 && at(img, x, 200)[0] <= 2, "the buffer edge darkens the blur at %d", x);
    // Saturation as glass.c applies it, on a uniform colour the blur keeps.
    const float c[3] = {.2f, .4f, .6f};
    pass = begin_fill(r, buf, (float[4]){c[0], c[1], c[2], 1}, NULL);
    rediwm_scene_pass_begin_backdrop(pass, region, 4);
    fill(pass, (float[4]){c[0], c[1], c[2], 1});
    rediwm_scene_pass_end_backdrop(pass, &b, 16);
    rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = box}, box,
        &(struct rediwm_pass_backdrop){.backdrop = b, .saturation = 1.5f, .opacity = 1});
    finish(pass);
    read_image(r, buf, img);
    const double l = .213 * c[0] + .715 * c[1] + .072 * c[2];
    for (int i = 0; i < 3; i++) {
        const int want = (int)lround(255 * (l + (c[i] - l) * 1.5));
        check(diff(at(img, 300, 200)[i], want) <= 2, "saturation: channel %d is %d, not %d", i, at(img, 300, 200)[i], want);
    }
    rediwm_scene_renderer_destroy_backdrop(r, b);
    wlr_buffer_drop(buf);
    puts("PASS: a blurred step mixes evenly and monotonically, the buffer edge replicates, saturation matches glass");
}
static void gate_backdrop_front(struct rediwm_scene_renderer *r, struct wlr_allocator *allocator, struct image *img) {
    struct wlr_buffer *buf = target_sized(allocator, GW, GH);
    uint32_t half[16 * 16];
    for (int i = 0; i < 16 * 16; i++) half[i] = 0x80000000; // alpha 128, premultiplied black
    struct wlr_texture *front = wlr_texture_from_pixels(r->renderer, DRM_FORMAT_ARGB8888, 16 * 4, 16, 16, half);
    assert(front);
    struct rediwm_backdrop *b = NULL;
    const struct wlr_box region = {100, 100, 200, 200}, box = {150, 150, 100, 100};
    // On a transparent buffer the composite's alpha is what it adds to the front.
    struct wlr_render_pass *pass = begin_fill(r, buf, (float[4]){1, 1, 1, 1}, NULL);
    rediwm_scene_pass_begin_backdrop(pass, region, 4);
    fill(pass, (float[4]){1, 1, 1, 1});
    rediwm_scene_pass_end_backdrop(pass, &b, 8);
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){.box = {0, 0, GW, GH},
        .color = {0, 0, 0, 0}, .blend_mode = WLR_RENDER_BLEND_MODE_NONE});
    rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = box}, box,
        &(struct rediwm_pass_backdrop){.backdrop = b, .saturation = 1, .opacity = .5f,
            .front = front, .front_box = box, .front_opacity = .5f});
    finish(pass);
    read_image(r, buf, img);
    const double f = 128 / 255.0 * .5, want = (.5 - f) / (1 - f);
    check(diff(at(img, 200, 200)[3], (int)lround(255 * want)) <= 1, "front alpha: %d, not %d",
        at(img, 200, 200)[3], (int)lround(255 * want));
    // An opaque front leaves nothing for the effect to add.
    pass = begin_fill(r, buf, (float[4]){1, 1, 1, 1}, NULL);
    rediwm_scene_pass_begin_backdrop(pass, region, 4);
    fill(pass, (float[4]){1, 1, 1, 1});
    rediwm_scene_pass_end_backdrop(pass, &b, 8);
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){.box = {0, 0, GW, GH},
        .color = {0, 0, 0, 0}, .blend_mode = WLR_RENDER_BLEND_MODE_NONE});
    rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = box}, box,
        &(struct rediwm_pass_backdrop){.backdrop = b, .saturation = 1, .opacity = 1,
            .front = front, .front_box = box, .front_opacity = 2.f});
    finish(pass);
    read_image(r, buf, img);
    check(at(img, 200, 200)[3] == 0, "an opaque front still gets a backdrop (%d)", at(img, 200, 200)[3]);
    // A clipped composite equals that part of a full one: the copy and the blur
    // ignore the clip.
    struct image full = {0};
    b = draw_backdrop(r, buf, b, (struct wlr_box){100, 100, 400, 200}, (struct wlr_box){148, 148, 304, 104}, 16, NULL, NULL);
    read_image(r, buf, &full);
    pixman_region32_t clip;
    pixman_region32_init_rect(&clip, 148, 148, 150, 104);
    b = draw_backdrop(r, buf, b, (struct wlr_box){100, 100, 400, 200}, (struct wlr_box){148, 148, 304, 104}, 16, NULL, &clip);
    read_image(r, buf, img);
    for (int y = 148; y < 252; y++) for (int x = 148; x < 298; x++) for (int c = 0; c < 4; c++)
        check(at(img, x, y)[c] == at(&full, x, y)[c], "a clipped composite differs at %d,%d", x, y);
    pixman_region32_fini(&clip);
    free(full.p);
    wlr_texture_destroy(front);
    rediwm_scene_renderer_destroy_backdrop(r, b);
    wlr_buffer_drop(buf);
    puts("PASS: the backdrop makes up the front's alpha to the coverage; a clipped composite equals a full one");
}
// The redirect moves boxes, shape origins and scissors into the quarter-size
// image: a rounded piece and a clipped rect land where they belong in it.
static void gate_backdrop_redirect(struct rediwm_scene_renderer *r, struct wlr_allocator *allocator, struct image *img) {
    struct wlr_buffer *buf = target_sized(allocator, GW, GH);
    struct rediwm_backdrop *b = NULL;
    const struct wlr_box region = {100, 80, 400, 240};
    const float gray[4] = {.5f, .5f, .5f, 1};
    struct wlr_render_pass *pass = begin_fill(r, buf, BG, NULL);
    rediwm_scene_pass_begin_backdrop(pass, region, 4);
    fill(pass, gray);
    const struct rediwm_pass_shape shape = {.box = {148, 120, 200, 120}, .radii = {40, 40, 40, 40}};
    rediwm_scene_pass_add_rect_shaped(pass, &(struct wlr_render_rect_options){
        .box = shape.box, .color = {1, 0, 0, 1}}, &shape);
    pixman_region32_t left;
    pixman_region32_init_rect(&left, 380, 200, 32, 60);
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){
        .box = {380, 200, 64, 60}, .color = {0, 0, 1, 1}, .clip = &left});
    rediwm_scene_pass_end_backdrop(pass, &b, .5f);
    rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = region}, region,
        &(struct rediwm_pass_backdrop){.backdrop = b, .saturation = 1, .opacity = 1});
    finish(pass);
    read_image(r, buf, img);
    struct { int x, y; float c[3]; const char *what; } probes[] = {
        {248, 180, {1, 0, 0}, "inside the rounded piece"},
        {152, 124, {.5f, .5f, .5f}, "a corner the arc cuts away"},
        {392, 230, {0, 0, 1}, "the clipped rect"},
        {432, 230, {.5f, .5f, .5f}, "outside the clip"},
        {110, 90, {.5f, .5f, .5f}, "the region's corner"},
    };
    for (size_t i = 0; i < sizeof(probes) / sizeof(probes[0]); i++)
        for (int c = 0; c < 3; c++)
            check(diff(at(img, probes[i].x, probes[i].y)[c], (int)lround(255 * probes[i].c[c])) <= 10,
                "redirected drawing: %s is %d,%d,%d", probes[i].what, at(img, probes[i].x, probes[i].y)[0],
                at(img, probes[i].x, probes[i].y)[1], at(img, probes[i].x, probes[i].y)[2]);
    pixman_region32_fini(&left);
    rediwm_scene_renderer_destroy_backdrop(r, b);
    wlr_buffer_drop(buf);
    puts("PASS: redirected draws land in the quarter-size image with their shape, offset and clip");
}
// The composite shows what is behind its window, so a dimmed window dims it too.
static void gate_backdrop_dim(struct rediwm_scene_renderer *r, struct wlr_allocator *allocator, struct image *img) {
    struct wlr_buffer *buf = target_sized(allocator, GW, GH);
    struct rediwm_backdrop *b = NULL;
    const struct wlr_box region = {120, 100, 400, 200}, box = {168, 148, 304, 104};
    const float c[3] = {.2f, .4f, .6f};
    const double in[3] = {c[0], c[1], c[2]};
    double want[3];
    struct wlr_render_pass *pass = begin_fill(r, buf, (float[4]){c[0], c[1], c[2], 1}, NULL);
    rediwm_scene_pass_begin_backdrop(pass, region, 4);
    fill(pass, (float[4]){c[0], c[1], c[2], 1});
    rediwm_scene_pass_end_backdrop(pass, &b, 16);
    rediwm_scene_pass_set_dim(pass, .1f, .2f);
    rediwm_scene_pass_add_backdrop(pass, &(struct rediwm_pass_shape){.box = box}, box,
        &(struct rediwm_pass_backdrop){.backdrop = b, .saturation = 1, .opacity = 1});
    rediwm_scene_pass_set_dim(pass, 0, 0);
    finish(pass);
    read_image(r, buf, img);
    graded(in, .1, .2, want);
    check_pixel(img, 300, 200, want, "a dimmed backdrop");
    check_pixel(img, 20, 20, in, "outside it");
    rediwm_scene_renderer_destroy_backdrop(r, b);
    wlr_buffer_drop(buf);
    puts("PASS: a dimmed backdrop composite is graded like the window it backs");
}
// Adaptive contrast (rediwm_scene_pass_add_texture_contrast): gray text over a
// light blur is drawn black, over a dark one white, one colour for the whole draw
// over a mixed one; its alpha, the draw's opacity and transparent pixels are
// kept. Without a usable blur (none, or a box beyond it), the text keeps its own colour.
static void contrast_draw_under(struct rediwm_scene_renderer *r, struct wlr_buffer *buf, struct rediwm_backdrop **b,
        struct wlr_texture *glyph, const float left[4], const float right[4], struct wlr_box box,
        bool use_blur, float alpha, const float under[4]) {
    const struct wlr_box region = {100, 100, 200, 200};
    struct wlr_render_pass *pass = begin_fill(r, buf, left, NULL);
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){.box = {200, 0, GW - 200, GH},
        .color = {right[0], right[1], right[2], right[3]}});
    rediwm_scene_pass_begin_backdrop(pass, region, 4);
    fill(pass, left);
    wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){.box = {200, 0, GW - 200, GH},
        .color = {right[0], right[1], right[2], right[3]}});
    rediwm_scene_pass_end_backdrop(pass, b, 8);
    struct rediwm_pass_contrast contrast = {.backdrop = use_blur ? *b : NULL};
    memcpy(contrast.under, under, sizeof(contrast.under));
    rediwm_scene_pass_add_texture_contrast(pass, &(struct wlr_render_texture_options){.texture = glyph,
        .dst_box = box, .alpha = &alpha, .filter_mode = WLR_SCALE_FILTER_NEAREST,
        .blend_mode = WLR_RENDER_BLEND_MODE_PREMULTIPLIED}, NULL, &contrast);
    finish(pass);
}
static void contrast_draw(struct rediwm_scene_renderer *r, struct wlr_buffer *buf, struct rediwm_backdrop **b,
        struct wlr_texture *glyph, const float left[4], const float right[4], struct wlr_box box,
        bool use_blur, float alpha) {
    contrast_draw_under(r, buf, b, glyph, left, right, box, use_blur, alpha, (float[4]){0, 0, 0, 0});
}
static void gate_backdrop_contrast(struct rediwm_scene_renderer *r, struct wlr_allocator *allocator, struct image *img) {
    struct wlr_buffer *buf = target_sized(allocator, GW, GH);
    // Strokes two texels wide, two apart: opaque mid gray, then transparent.
    uint32_t pixels[16 * 8];
    for (int i = 0; i < 16 * 8; i++) pixels[i] = (i % 16) % 4 < 2 ? 0xff808080 : 0;
    struct wlr_texture *glyph = wlr_texture_from_pixels(r->renderer, DRM_FORMAT_ARGB8888, 16 * 4, 16, 8, pixels);
    assert(glyph);
    struct rediwm_backdrop *b = NULL;
    const float white[4] = {1, 1, 1, 1}, black[4] = {0, 0, 0, 1};
    // Six device pixels a texel: strokes at x 150..161, 174..185, ...
    const struct wlr_box box = {150, 150, 96, 48};
    const int own = 128, light = 0, dark = 255;
    contrast_draw(r, buf, &b, glyph, white, white, box, true, 1);
    read_image(r, buf, img);
    check(diff(at(img, 155, 170)[0], light) <= 1, "text over white is %d, not %d", at(img, 155, 170)[0], light);
    check(at(img, 165, 170)[0] == 255, "a transparent texel over white is %d", at(img, 165, 170)[0]);
    contrast_draw(r, buf, &b, glyph, black, black, box, true, 1);
    read_image(r, buf, img);
    check(diff(at(img, 155, 170)[0], dark) <= 1, "text over black is %d, not %d", at(img, 155, 170)[0], dark);
    check(at(img, 165, 170)[0] == 0, "a transparent texel over black is %d", at(img, 165, 170)[0]);
    // Half opacity over black: white at half strength.
    contrast_draw(r, buf, &b, glyph, black, black, box, true, .5f);
    read_image(r, buf, img);
    check(diff(at(img, 155, 170)[0], 128) <= 1, "half-opaque text over black is %d", at(img, 155, 170)[0]);
    // White left of x 200, black right of it: every stroke takes the same colour.
    contrast_draw(r, buf, &b, glyph, white, black, box, true, 1);
    read_image(r, buf, img);
    const int first = at(img, 155, 170)[0], last = at(img, 225, 170)[0];
    check(first == last && (first == 0 || first == 255),
        "text over a mixed backdrop is %d at its left and %d at its right", first, last);
    for (int c = 0; c < 3; c++)
        check(at(img, 155, 170)[c] == at(img, 155, 190)[c], "text over a mixed backdrop is not one colour");
    // No blur, or a box the blur does not cover: the text's own colour.
    contrast_draw(r, buf, &b, glyph, white, white, box, false, 1);
    read_image(r, buf, img);
    check(diff(at(img, 155, 170)[0], own) <= 1, "text without a blur is %d", at(img, 155, 170)[0]);
    contrast_draw(r, buf, &b, glyph, white, white, (struct wlr_box){20, 20, 96, 48}, true, 1);
    read_image(r, buf, img);
    check(diff(at(img, 25, 40)[0], own) <= 1, "text beyond its blur is %d", at(img, 25, 40)[0]);
    // The control's own fill counts: an opaque light fill over dark glass is light.
    contrast_draw_under(r, buf, &b, glyph, black, black, box, true, 1, (float[4]){.9f, .9f, .9f, .9f});
    read_image(r, buf, img);
    check(diff(at(img, 155, 170)[0], light) <= 1, "text on a light fill over black is %d, not %d", at(img, 155, 170)[0], light);
    // A hover-like ramp of a white fill over glass just below the threshold:
    // one colour at every step, white until the composite crosses 0.179, black
    // after, so it turns at most once. Steps within 0.01 of the crossing (the
    // shader's gamma fit) may go either way.
    const float gray[4] = {.376f, .376f, .376f, 1};
    int turns = 0, previous = -1;
    for (int step = 0; step <= 15; step++) {
        const float a = .3f * step / 15;
        contrast_draw_under(r, buf, &b, glyph, gray, gray, box, true, 1, (float[4]){a, a, a, a});
        read_image(r, buf, img);
        const int ink = at(img, 155, 170)[0];
        check(ink == at(img, 225, 190)[0], "hover step %d: the text is not one colour", step);
        check(ink <= 1 || ink >= 254, "hover step %d: text is %d, neither black nor white", step, ink);
        const double y = pow(a + (1 - a) * .376, 2.2);
        if (fabs(y - .179) > .01) check((ink >= 254) == (y < .179), "hover step %d (Y %.3f): text is %d", step, y, ink);
        const int black_now = ink <= 1;
        if (previous >= 0 && black_now != previous) turns++;
        previous = black_now;
    }
    check(turns <= 1, "the text turned %d times during one hover ramp", turns);
    wlr_texture_destroy(glyph);
    rediwm_scene_renderer_destroy_backdrop(r, b);
    wlr_buffer_drop(buf);
    puts("PASS: adaptive contrast draws text black over light, white over dark, one colour over mixed, follows the control's own fill and turns once in a hover ramp; falls back without a blur");
}

// D3.6b: the sampling strategies, as the gate sees them. The box equals its
// capture region, so every tap sits at the centre of its own cell (the
// five-point layout's cells are the midpoints between its taps, the grids'
// are their own columns x rows); per-cell colours set the taps independently,
// the base colour fills everything else, and a tap is never less than 20 px
// from a cell edge, so the sigma-8 blur moves it by at most a few percent (2 %
// at 5 image px: the 5x3 columns). A solid glyph makes the box itself show
// the decision (or the diagnostic grayscale), and without a blur the glyph's
// own gray.
struct contrast_taps {
    int count, majority;
    struct wlr_box cell[15];
    int x[15], y[15];
};
static struct contrast_taps contrast_taps_five(void) {
    struct contrast_taps t = {.count = 5, .majority = 3};
    static const struct wlr_box cell[5] = {
        {100, 100, 70, 80}, {230, 100, 70, 80}, {170, 180, 60, 40}, {100, 220, 70, 80}, {230, 220, 70, 80},
    };
    static const int x[5] = {140, 260, 200, 140, 260}, y[5] = {160, 160, 200, 240, 240};
    memcpy(t.cell, cell, sizeof(cell));
    memcpy(t.x, x, sizeof(x));
    memcpy(t.y, y, sizeof(y));
    return t;
}
static struct contrast_taps contrast_taps_grid(int columns) {
    struct contrast_taps t = {.count = columns * 3, .majority = (columns * 3 + 1) / 2};
    int bx[6] = {100}, by[4] = {100};
    for (int i = 1; i <= columns; i++) bx[i] = 100 + (int)roundf(200.f * i / columns);
    for (int j = 1; j <= 3; j++) by[j] = 100 + (int)roundf(200.f * j / 3.f);
    for (int k = 0, i = 0; i < columns; i++)
        for (int j = 0; j < 3; j++, k++) {
            t.cell[k] = (struct wlr_box){bx[i], by[j], bx[i + 1] - bx[i], by[j + 1] - by[j]};
            t.x[k] = 100 + (int)roundf(200.f * (i + .5f) / columns);
            t.y[k] = 100 + (int)roundf(200.f * (j + .5f) / 3.f);
        }
    return t;
}
static void contrast_draw_cells(struct rediwm_scene_renderer *r, struct wlr_buffer *buf,
        struct rediwm_backdrop **b, struct wlr_texture *glyph, struct wlr_box box,
        const struct contrast_taps *taps, const float base[4], const float cells[][4],
        bool use_blur, const float under[4]) {
    const struct wlr_box region = {100, 100, 200, 200};
    struct wlr_render_pass *pass = begin_fill(r, buf, base, NULL);
    for (int i = 0; i < taps->count; i++)
        wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){.box = taps->cell[i],
            .color = {cells[i][0], cells[i][1], cells[i][2], cells[i][3]}});
    rediwm_scene_pass_begin_backdrop(pass, region, 4);
    fill(pass, base);
    for (int i = 0; i < taps->count; i++)
        wlr_render_pass_add_rect(pass, &(struct wlr_render_rect_options){.box = taps->cell[i],
            .color = {cells[i][0], cells[i][1], cells[i][2], cells[i][3]}});
    rediwm_scene_pass_end_backdrop(pass, b, 8);
    float alpha = 1;
    struct rediwm_pass_contrast contrast = {.backdrop = use_blur ? *b : NULL};
    memcpy(contrast.under, under, sizeof(contrast.under));
    rediwm_scene_pass_add_texture_contrast(pass, &(struct wlr_render_texture_options){.texture = glyph,
        .dst_box = box, .alpha = &alpha, .filter_mode = WLR_SCALE_FILTER_NEAREST,
        .blend_mode = WLR_RENDER_BLEND_MODE_PREMULTIPLIED}, NULL, &contrast);
    finish(pass);
}
static void cells_all(float cells[][4], const float color[4], int count) {
    for (int i = 0; i < count; i++) memcpy(cells[i], color, sizeof(cells[i]));
}
// What the whole box drew: one value everywhere, or the check has failed.
static int box_ink(struct rediwm_scene_renderer *r, struct wlr_buffer *buf, struct image *img,
        const struct contrast_taps *taps) {
    read_image(r, buf, img);
    static const int spread_x[4] = {170, 120, 280, 200}, spread_y[4] = {120, 200, 200, 280};
    const int ink = at(img, taps->x[0], taps->y[0])[0];
    for (int i = 1; i < taps->count; i++)
        check(at(img, taps->x[i], taps->y[i])[0] == ink, "the contrast box is not one colour: %d at %d,%d",
            at(img, taps->x[i], taps->y[i])[0], taps->x[i], taps->y[i]);
    for (int i = 0; i < 4; i++)
        check(at(img, spread_x[i], spread_y[i])[0] == ink, "the contrast box is not one colour: %d at %d,%d",
            at(img, spread_x[i], spread_y[i])[0], spread_x[i], spread_y[i]);
    return ink;
}
// The shader's gamma fit and luminance weights (shaped.frag.glsl), this gate's
// oracle: the hover ramp's pow() plays the same role for the crossing point.
static float fit_luminance(float gray) {
    const float v = gray * (gray * (gray * .305306011f + .682171111f) + .012522878f);
    return v * .213f + v * .715f + v * .072f;
}
// The diagnostic's amplification: 0.179 maps to mid-gray, +/- 0.05 spans the range.
static int diagnostic_gray(float y) {
    const float g = fminf(1.f, fmaxf(0.f, .5f + (y - .179f) * 10.f));
    return (int)roundf(g * 255.f);
}
// The decision's host oracle, in IEEE single precision as the shader computes it:
// black iff a majority of the taps exceed 0.179 strictly — (count + 1) / 2 —
// so a tap at exactly the threshold never votes.
static int votes_above(const float *taps, int n) {
    int votes = 0;
    for (int i = 0; i < n; i++) votes += taps[i] > .179f;
    return votes;
}
// Every arrangement of one multiset votes identically (the sum cannot see
// order), and the vote majority always agrees with the true median's
// comparison. `visits` caps the enumerated arrangements: all 120 for five
// taps, a deterministic prefix for the grids.
static void check_arrangements(const float *taps, int n, int visits) {
    float v[15], sorted[15];
    memcpy(v, taps, sizeof(float) * n);
    memcpy(sorted, v, sizeof(float) * n);
    for (int i = 1; i < n; i++) {
        const float key = sorted[i];
        int j = i - 1;
        while (j >= 0 && sorted[j] > key) { sorted[j + 1] = sorted[j]; j--; }
        sorted[j + 1] = key;
    }
    const int majority = (n + 1) / 2;
    const int want = votes_above(v, n);
    check((sorted[n / 2] > .179f) == (want >= majority),
        "the vote majority and the median disagree: %d votes, median %.9g", want, sorted[n / 2]);
    check(visits >= 1, "no arrangements to check");
    int seen = 0;
    int c[15] = {0};
    for (int i = 0; i < n && seen < visits; ) { // Heap's algorithm.
        if (c[i] < i) {
            const int j = i % 2 ? c[i] : 0;
            const float tmp = v[j];
            v[j] = v[i];
            v[i] = tmp;
            if (++seen <= visits)
                check(votes_above(v, n) == want, "an arrangement of the same taps votes %d", votes_above(v, n));
            c[i]++;
            i = 0;
        } else c[i++] = 0;
    }
}
static void gate_contrast_votes_oracle(void) {
    const float threshold = .179f, dark = .051f, bright = .75f;
    const float t = threshold;
    const float up = nextafterf(t, 1.f), down = nextafterf(t, 0.f);
    for (int which = 0; which < 3; which++) {
        const int n = (const int[3]){5, 9, 15}[which];
        const int majority = (n + 1) / 2;
        float taps[15];
        // Uniform backgrounds, and k bright taps among dark: the majority
        // transition sits exactly at (count + 1) / 2.
        for (int i = 0; i < n; i++) taps[i] = dark;
        check(votes_above(taps, n) == 0, "%d taps on uniform dark vote", n);
        for (int i = 0; i < n; i++) taps[i] = bright;
        check(votes_above(taps, n) == n, "%d taps on uniform bright vote", n);
        for (int k = 0; k <= n; k++) {
            for (int i = 0; i < n; i++) taps[i] = i < k ? bright : dark;
            check(votes_above(taps, n) == k, "%d bright taps cast %d votes", k, votes_above(taps, n));
        }
        // Exact threshold equality: the threshold itself never votes, so a
        // minority of bright taps over a background at exactly 0.179 stays
        // white, and one ulp above it, a majority, turns black.
        for (int i = 0; i < n; i++) taps[i] = t;
        check(votes_above(taps, n) == 0, "a background at exactly the threshold votes");
        for (int k = 1; k <= n; k++) {
            for (int i = 0; i < n; i++) taps[i] = i < k ? bright : t;
            check(votes_above(taps, n) == k, "%d bright taps over the exact threshold cast %d votes",
                k, votes_above(taps, n));
        }
        for (int i = 0; i < n; i++) taps[i] = t;
        for (int i = 0; i < majority; i++) taps[i] = up;
        check(votes_above(taps, n) == majority, "a majority one ulp above votes %d", votes_above(taps, n));
        for (int i = 0; i < n; i++) taps[i] = t;
        taps[0] = taps[1] = down;
        check(votes_above(taps, n) == 0, "taps below the threshold vote");
        // Sample-order independence and the median/vote equivalence: all 120
        // arrangements for five taps, a 128-arrangement prefix for the grids,
        // each multiset including an exact-threshold tap.
        for (int half = 0; half < majority; half++) {
            int k = 0;
            for (; k < half; k++) taps[k] = dark;
            taps[k++] = t;
            for (; k < n; k++) taps[k] = bright;
            check_arrangements(taps, n, n == 5 ? 120 : 128);
            for (k = 0; k < half; k++) taps[k] = dark;
            taps[k++] = bright;
            for (; k < n; k++) taps[k] = t;
            check_arrangements(taps, n, n == 5 ? 120 : 128);
        }
    }
    puts("PASS: every strategy's decision is a strict majority against 0.179, equal at the threshold to white, order-independent and equivalent to the median");
}
static void gate_backdrop_contrast_sampling(struct rediwm_scene_renderer *r, struct wlr_allocator *allocator, struct image *img) {
    struct wlr_buffer *buf = target_sized(allocator, GW, GH);
    const uint32_t solid = 0xff808080;
    struct wlr_texture *glyph = wlr_texture_from_pixels(r->renderer, DRM_FORMAT_ARGB8888, 4, 1, 1, &solid);
    assert(glyph);
    struct rediwm_backdrop *b = NULL;
    // The mean baseline and the D3.6b grids stay selectable for comparison; the
    // gate asserts whichever strategy the process selected. Its grays are
    // chosen so one or two bright taps cross the mean's threshold but never
    // any median majority's.
    const bool mean = !r->vk && contrast_mean_baseline();
    const int grid = !r->vk && !mean ? contrast_grid() : 0;
    const struct contrast_taps taps = mean || grid == 0 ? contrast_taps_five() : contrast_taps_grid(grid == 1 ? 3 : 5);
    const char *name = mean ? "the mean baseline" : grid == 1 ? "the 3x3 median" : grid == 2 ? "the 5x3 median" : "the five-point median";
    const float none[4] = {0, 0, 0, 0};
    const float dark[4] = {64 / 255.f, 64 / 255.f, 64 / 255.f, 1};
    const float bright[4] = {1, 1, 1, 1};
    const int own = 128;
    const struct wlr_box box = {100, 100, 200, 200};
    float cells[15][4];
    {
        // Uniform backgrounds: white over dark, black over bright.
        cells_all(cells, dark, taps.count);
        contrast_draw_cells(r, buf, &b, glyph, box, &taps, dark, cells, true, none);
        int ink = box_ink(r, buf, img, &taps);
        check(ink == 255, "uniform dark: ink is %d", ink);
        cells_all(cells, bright, taps.count);
        contrast_draw_cells(r, buf, &b, glyph, box, &taps, bright, cells, true, none);
        ink = box_ink(r, buf, img, &taps);
        check(ink == 0, "uniform bright: ink is %d", ink);
        // The majority transition: k bright taps among dark, k = 0..count.
        // A median turns exactly at its majority; the mean baseline at one.
        for (int k = 0; k <= taps.count; k++) {
            cells_all(cells, dark, taps.count);
            for (int i = 0; i < k; i++) memcpy(cells[i], bright, sizeof(bright));
            contrast_draw_cells(r, buf, &b, glyph, box, &taps, dark, cells, true, none);
            ink = box_ink(r, buf, img, &taps);
            check(ink == (mean ? (k >= 1 ? 0 : 255) : (k >= taps.majority ? 0 : 255)),
                "%d bright taps: ink is %d", k, ink);
        }
        // The same count at different positions decides the same: a lone bright
        // tap at each position in turn, then adjacent, opposite and straddling
        // pairs.
        for (int i = 0; i < taps.count; i++) {
            cells_all(cells, dark, taps.count);
            memcpy(cells[i], bright, sizeof(bright));
            contrast_draw_cells(r, buf, &b, glyph, box, &taps, dark, cells, true, none);
            ink = box_ink(r, buf, img, &taps);
            check(ink == (mean ? 0 : 255), "one bright tap at position %d: ink is %d", i, ink);
        }
        static const int pair_kinds[3][2] = {{0, 1}, {0, -1}, {-2, -1}};
        for (int p = 0; p < 3; p++) {
            const int first = pair_kinds[p][0] < 0 ? taps.count + pair_kinds[p][0] : pair_kinds[p][0];
            const int second = pair_kinds[p][1] < 0 ? taps.count + pair_kinds[p][1] : pair_kinds[p][1];
            cells_all(cells, dark, taps.count);
            memcpy(cells[first], bright, sizeof(bright));
            memcpy(cells[second], bright, sizeof(bright));
            contrast_draw_cells(r, buf, &b, glyph, box, &taps, dark, cells, true, none);
            ink = box_ink(r, buf, img, &taps);
            check(ink == (mean ? 0 : 255), "two bright taps at %d and %d: ink is %d", first, second, ink);
        }
        // The inverse: one or two dark taps among bright keep it black.
        for (int i = 0; i < taps.count; i++) {
            cells_all(cells, bright, taps.count);
            memcpy(cells[i], dark, sizeof(dark));
            contrast_draw_cells(r, buf, &b, glyph, box, &taps, bright, cells, true, none);
            ink = box_ink(r, buf, img, &taps);
            check(ink == 0, "one dark tap at position %d: ink is %d", i, ink);
        }
        cells_all(cells, bright, taps.count);
        memcpy(cells[0], dark, sizeof(dark));
        memcpy(cells[taps.count - 1], dark, sizeof(dark));
        contrast_draw_cells(r, buf, &b, glyph, box, &taps, bright, cells, true, none);
        ink = box_ink(r, buf, img, &taps);
        check(ink == 0, "dark taps at both ends among bright: ink is %d", ink);
        // The premultiplied fill composites into every tap: two bright taps
        // stay white without one (the mean baseline turns), a 30 % white fill
        // lifts the dark taps over the threshold, and an opaque dark fill
        // decides alone whatever the glass below.
        cells_all(cells, dark, taps.count);
        memcpy(cells[0], bright, sizeof(bright));
        memcpy(cells[1], bright, sizeof(bright));
        contrast_draw_cells(r, buf, &b, glyph, box, &taps, dark, cells, true, none);
        ink = box_ink(r, buf, img, &taps);
        check(ink == (mean ? 0 : 255), "two bright taps without a fill: ink is %d", ink);
        const float fill30[4] = {.3f, .3f, .3f, .3f};
        contrast_draw_cells(r, buf, &b, glyph, box, &taps, dark, cells, true, fill30);
        ink = box_ink(r, buf, img, &taps);
        check(ink == 0, "a 30%% white fill over two bright taps: ink is %d", ink);
        cells_all(cells, bright, taps.count);
        const float opaque_dark[4] = {64 / 255.f, 64 / 255.f, 64 / 255.f, 1};
        contrast_draw_cells(r, buf, &b, glyph, box, &taps, bright, cells, true, opaque_dark);
        ink = box_ink(r, buf, img, &taps);
        check(ink == 255, "an opaque dark fill over bright glass: ink is %d", ink);
    }
    if (!r->vk) {
        // The diagnostic grayscale (mode 5/8/10/12, REDIWM_D3_GPU=1) shows the
        // active statistic's own value: read it at the threshold-adjacent gray,
        // then over a mixed box whose median is that gray but whose mean is
        // bright, twice, in two arrangements of the same multiset.
        setenv("REDIWM_D3_GPU", "1", 1);
        const float mid[4] = {117 / 255.f, 117 / 255.f, 117 / 255.f, 1};
        cells_all(cells, mid, taps.count);
        contrast_draw_cells(r, buf, &b, glyph, box, &taps, mid, cells, true, none);
        const int uniform_mid = box_ink(r, buf, img, &taps);
        check(diff(uniform_mid, diagnostic_gray(fit_luminance(117 / 255.f))) <= 4,
            "the uniform diagnostic over threshold gray reads %d", uniform_mid);
        const float y_dark = fit_luminance(64 / 255.f), y_mid = fit_luminance(117 / 255.f), y_bright = fit_luminance(1.f);
        const float want_y = mean ? (2 * y_dark + y_mid + 2 * y_bright) / 5 : y_mid;
        // The median-value cell's immediate neighbours stay the base colour in
        // both arrangements (the sigma-8 kernel still carries 2 % of a step at
        // 5 image px, and the 5x3's narrow columns put every tap that far from
        // an edge), so its readout is arrangement-independent up to the same
        // small tail. First arrangement: the mid at the first cell, the bright
        // half at the far end; second: the mid at the last cell, the bright
        // half moved to the near end.
        const int half = (taps.count - 1) / 2;
        const int mixed_tolerance = grid == 2 ? 16 : 8;
        cells_all(cells, dark, taps.count);
        memcpy(cells[0], mid, sizeof(mid));
        for (int i = taps.count - half; i < taps.count; i++) memcpy(cells[i], bright, sizeof(bright));
        contrast_draw_cells(r, buf, &b, glyph, box, &taps, dark, cells, true, none);
        const int first_arrangement = box_ink(r, buf, img, &taps);
        check(diff(first_arrangement, diagnostic_gray(want_y)) <= mixed_tolerance,
            "the mixed diagnostic reads %d, expected near %d", first_arrangement, diagnostic_gray(want_y));
        cells_all(cells, dark, taps.count);
        memcpy(cells[taps.count - 1], mid, sizeof(mid));
        for (int i = 0; i < half; i++) memcpy(cells[i], bright, sizeof(bright));
        contrast_draw_cells(r, buf, &b, glyph, box, &taps, dark, cells, true, none);
        const int second_arrangement = box_ink(r, buf, img, &taps);
        check(diff(first_arrangement, second_arrangement) <= 3,
            "the same multiset reads %d and %d in two arrangements", first_arrangement, second_arrangement);
        unsetenv("REDIWM_D3_GPU");
    }
    // Fallbacks: no blur, and a box beyond it, keep the glyph's own colour.
    cells_all(cells, dark, taps.count);
    contrast_draw_cells(r, buf, &b, glyph, box, &taps, dark, cells, false, none);
    read_image(r, buf, img);
    check(diff(at(img, 200, 200)[0], own) <= 1, "without a blur the box is %d", at(img, 200, 200)[0]);
    contrast_draw_cells(r, buf, &b, glyph, (struct wlr_box){20, 20, 96, 48}, &taps, dark, cells, true, none);
    read_image(r, buf, img);
    check(diff(at(img, 68, 44)[0], own) <= 1, "beyond its blur the box is %d", at(img, 68, 44)[0]);
    wlr_texture_destroy(glyph);
    rediwm_scene_renderer_destroy_backdrop(r, b);
    wlr_buffer_drop(buf);
    printf("PASS: %s resists isolated bright and dark taps, turns exactly at its majority, follows fills and falls back without a blur\n", name);
}
#include "scene_pass_test_backdrop_area.c"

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

static void backdrop_gates(struct rediwm_scene_renderer *r, struct wlr_allocator *allocator) {
    struct image img = {0};
    gate_backdrop_blur(r, allocator, &img);
    gate_backdrop_properties(r, allocator, &img);
    gate_backdrop_front(r, allocator, &img);
    gate_backdrop_redirect(r, allocator, &img);
    gate_backdrop_area(r, allocator);
    gate_backdrop_dim(r, allocator, &img);
    gate_backdrop_contrast(r, allocator, &img);
    gate_contrast_votes_oracle();
    gate_backdrop_contrast_sampling(r, allocator, &img);
    gate_backdrop_contrast_linear(r, allocator, &img);
    free(img.p);
}
