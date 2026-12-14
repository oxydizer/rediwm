varying vec2 uv;

vec3 sample_pair(vec2 near_at, vec2 far_at, float fraction) {
    // A fractional limit can clip part of an interval between texel centers.
    // Interpolate inside that interval after applying both original clamps.
    vec2 near_sample = clamp(near_at, limits.xy, limits.zw);
    vec2 far_sample = clamp(far_at, limits.xy, limits.zw);
    return texture2D(tex, mix(near_sample, far_sample, fraction)).rgb;
}

void main() {
    vec2 at = uv * src_scale;
    vec3 sum = texture2D(tex, clamp(at, limits.xy, limits.zw)).rgb * center_weight;
    for (int i = 0; i < 12; i++) {
        vec2 near_delta = float(2 * i + 1) * step_uv;
        vec2 far_delta = float(2 * i + 2) * step_uv;
        vec2 pair = tap_pairs[i];
        sum += (sample_pair(at + near_delta, at + far_delta, pair.y) +
                sample_pair(at - near_delta, at - far_delta, pair.y)) * pair.x;
    }
    pass_color = vec4(sum, 1.);
}
