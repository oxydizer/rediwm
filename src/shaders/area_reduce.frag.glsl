varying highp vec2 uv;

vec4 pair_average(vec2 center) {
    return texture2D(tex, clamp(center, limits.xy, limits.zw) * step_uv);
}

void main() {
    // Each center lies between four texels. Clamp in source pixels to replicate
    // the true edge, including where a 2x2 block straddles it by one pixel.
    vec2 block = floor(uv * src_scale) * 4.;
    pass_color = .25 * (pair_average(block + vec2(1., 1.)) + pair_average(block + vec2(3., 1.)) +
        pair_average(block + vec2(1., 3.)) + pair_average(block + vec2(3., 3.)));
}
