#include "sdr_knee.glsl"
void main() {
    vec3 c = adjust * texture2D(tex, gl_FragCoord.xy / target).rgb;
    if (mode == 1.) {
        vec3 p = pow(clamp(c * white, 0., 1.), vec3(.1593017578125));
        vec3 d = .1640625 * (1. - p) / (1. + 18.6875 * p);
        vec3 x = d / (2. - d), x2 = x * x;
        pass_color = vec4(exp2(-227.49497426 * x * (1. + x2 * (1. / 3. + x2 * .2))), 1.);
        return;
    }
    c = BT2020_TO_BT709 * c;
    if (mode == 2.)
        c = knee(c);
    c = clamp(c, 0., 1.);
    pass_color = vec4(pow(c, vec3(1. / 2.2)), 1.);
}
