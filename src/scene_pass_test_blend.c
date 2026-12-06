// An independent, double-precision oracle for the bilinear partial-opacity
// fixture. Two hardware implementations can round its interpolation and the
// subsequent source-over blend in opposite directions.
static double fixture_over(double dst, double src, double alpha) {
    return round(fmin(255., src + dst * (1. - alpha)));
}
static int bilinear_channel(int px, int py, int channel, bool opaque, int transform, bool crop, double alpha) {
    const double clear_color[] = {.11, .23, .37, 1};
    const double first[] = {.3, .06, .17, .5}, last[] = {.1, .2, .05, .4};
    double dst = round(clear_color[channel] * 255.);
    if (px >= 8 && px < 57 && py < 56) dst = fixture_over(dst, first[channel] * 255., first[3]);
    if (py >= 11 && py < 88 && px < 109) {
        const double x = (px + 3.5) / 112., y = (py - 10.5) / 77.;
        const double corners[8][2] = {{x,y},{1-y,x},{1-x,1-y},{y,1-x},{1-x,y},{y,x},{x,1-y},{1-y,1-x}};
        const double u = (crop ? 2.28125 : 0) + corners[transform][0] * (crop ? 16.5 : TW) - .5;
        const double v = (crop ? 3.5 : 0) + corners[transform][1] * (crop ? 11.25 : TH) - .5;
        double sample = 0, coverage = 0;
        for (int dy = 0; dy < 2; dy++) for (int dx = 0; dx < 2; dx++) {
            const int ix = fmin(TW - 1, fmax(0, floor(u) + dx)), iy = fmin(TH - 1, fmax(0, floor(v) + dy));
            const double weight = (dx ? u-floor(u) : 1-u+floor(u)) * (dy ? v-floor(v) : 1-v+floor(v));
            const uint32_t texel = fixture_texel(ix, iy, opaque);
            const unsigned shift[] = {16, 8, 0, 24};
            sample += weight * ((opaque && channel == 3) ? 255 : (texel >> shift[channel]) & 255);
            coverage += weight * (opaque ? 255 : texel >> 24);
        }
        dst = fixture_over(dst, sample * alpha, coverage * alpha / 255.);
    }
    if (px >= 41 && px < 78 && py >= 29 && py < 82) dst = fixture_over(dst, last[channel] * 255., last[3]);
    return (int)dst;
}

static bool both_match_bilinear_reference(struct rediwm_scene_renderer *r, struct wlr_buffer *actual,
        struct wlr_buffer *expected, bool opaque, int transform, bool crop, float alpha, pixman_region32_t *clip) {
    uint8_t got[WIDTH * HEIGHT * 4], ref[sizeof(got)];
    read_pixels(r, actual, got);
    read_pixels(r, expected, ref);
    for (size_t i = 0; i < sizeof(got); i++) {
        if (abs(got[i] - ref[i]) <= 1) continue;
        const int x = (i / 4) % WIDTH, y = (i / 4) / WIDTH;
        if (!pixman_region32_contains_point(clip, x, y, NULL)) return false;
        int level = bilinear_channel(x, y, i % 4, opaque, transform, crop, alpha);
        if (abs(got[i] - level) > 1 || abs(ref[i] - level) > 1) return false;
    }
    return true;
}
