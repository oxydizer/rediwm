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
    vec2 attr = position.zw;
    // Curtain rows (w 0-1) and pass fans (w 4-5, 6-7); the rim is w 2-3.
    if (mode == 5 && (position.w < 1.5 || (position.w > 3.5 && position.w < 7.5))) {
        // A projection curtain row carries its length in z (u + 1 + 4 *
        // length): weighting by it keeps u straight across each trapezoid.
        float q = mod(position.z, 4.);
        w = 1. / max(1., (position.z - q) * .25);
        attr.x = q - 1.;
    }
    gl_Position = vec4((p / target * 2. - 1.) * w, 0., w);
    ribbon = attr;
}
