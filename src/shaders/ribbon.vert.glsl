attribute vec4 position;
varying vec2 ribbon;
void main() {
    vec2 p = dst.xy + position.xy;
    // A strip is a sequence of trapezoids. Perspective-correct interpolation
    // with reciprocal row width prevents each triangle shearing the text in
    // opposite directions (visible as a zipper along every vertical edge).
    float w = 1.;
    if (mode == 2) {
        float along = mix(position.w, 1. - position.w, fade.y);
        float pull = smoothstep(0., 1., (fade.x * 1.5 - (1. - along) * .58) / .92);
        float remain = 1. - pull;
        w = 1. / max(.0001, remain * remain + .015 * pull * (1. - fade.x));
    }
    gl_Position = vec4((p / target * 2. - 1.) * w, 0., w);
    ribbon = position.zw;
}
