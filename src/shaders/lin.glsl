vec4 lin(vec4 c) {
    if (c.a <= 0.)
        return vec4(0.);
    vec3 s = pow(clamp(c.rgb / c.a, 0., 1.), vec3(2.2));
    return vec4(BT709_TO_BT2020 * s * c.a, c.a);
}
