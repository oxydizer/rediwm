varying vec2 uv;
void main() {
    vec4 sum = vec4(0.);
    float weight = 0.;
    vec2 at = uv * src_scale;
    for (int i = -24; i <= 24; i++) {
        float x = float(i);
        float w = exp(-.5 * x * x / (sigma * sigma));
        sum += texture2D(tex, clamp(at + x * step_uv, limits.xy, limits.zw)) * w;
        weight += w;
    }
    pass_color = vec4(sum.rgb / weight, 1.);
}
