#ifdef CLIENT_COLOR

#include "sdr_knee.glsl"

/* transfer, BT.2020 primaries, PQ scale, SDR destination */
vec4 client(vec4 pixel) {
    if (pixel.a <= 0.)
        return vec4(0.);
    vec3 c = pixel.rgb / pixel.a;
    if (source_color.x == 2.) {
        /* ST 2084 EOTF; PQ represents absolute nits */
        vec3 p = pow(clamp(c, 0., 1.), vec3(1. / 78.84375));
        c = pow(max(p - .8359375, 0.) / (.1640625 + 18.6875 * (1. - p)), vec3(1. / .1593017578125)) *
            source_color.z;
    } else if (source_color.x == 1.) {
        /* IEC 61966-2-1 compound power 2.4 */
        c = mix(c / 12.92, pow(max((c + .055) / 1.055, 0.), vec3(2.4)), step(vec3(.04045), c));
    } else if (source_color.x != 4.)
        c = pow(max(c, 0.), vec3(2.2));
    /* extended linear passes through */
    if (source_color.w > .5) {
        if (source_color.y > .5)
            c = BT2020_TO_BT709 * c;
        if (source_color.x == 2. || source_color.x == 4.)
            c = knee(c);
        c = clamp(c, 0., 1.);
#ifdef LINEAR
        c = BT709_TO_BT2020 * c;
#else
        c = pow(c, vec3(1. / 2.2));
#endif
    } else if (source_color.y < .5)
        c = BT709_TO_BT2020 * c;
    return vec4(c * pixel.a, pixel.a);
}
#define SAMPLE(c) client(c)
#else
#define SAMPLE(c) LIN(c)
#endif
