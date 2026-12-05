varying vec2 ribbon;
// Dense coloured sheets with restrained creases and narrow, faint halos.
// Divide before squaring so the finest widths do not underflow on mediump.
float ridge(float x, float w) {
    float q = min(abs(x) / w, 8.);
    return exp(-q * q);
}
// Approximate pixel coverage without fattening subpixel creases into tubes.
float filament(float x, float w) {
#if defined(GL_OES_standard_derivatives) || defined(VULKAN)
    float pixel = length(vec2(dFdx(x), dFdy(x)));
    float filtered = sqrt(w * w + pixel * pixel / 6.);
    return ridge(x, filtered) * w / filtered;
#else
    return ridge(x, w);
#endif
}
// Both the flames and their connecting sheet erase from tail to sources.
float trailOpacity(float t) {
    float front = mix(-.12, 1.12, 1. - fade.y);
    return mix(fade.x, 1., t) * smoothstep(front - .10, front + .10, t) * smoothstep(0., .14, t) *
           (1. - smoothstep(1., 2., ribbon.y));
}
void ribbon_main() {
    float x = ribbon.x, d = abs(x), t = clamp(ribbon.y, 0., 1.);
    if (mode == 2) {
        vec2 uv = ribbon;
        float p = fade.x;
        float along = mix(uv.y, 1. - uv.y, fade.y);
        float wave = .018 * sin(uv.x * 23. + p * 17.) + .012 * sin(uv.x * 51. - p * 11.);
        // Consume the full sheet while it still has width, before the pull
        // collapses it into the destination. Both side creases ignite with it.
        float front = 1.04 - 1.85 * p + wave * sin(p * 3.141593);
        float burn = along - front;
        float alive = 1. - smoothstep(-.035, .035, burn);
        float inside = step(0., uv.x) * step(uv.x, 1.);
        vec4 body = texture2D(tex, clamp(uv, 0., 1.)) * inside;
        float edge = min(abs(uv.x), abs(1. - uv.x));
        float lit = smoothstep(-.10, .02, burn);
        float hot = filament(edge, .0028) * lit + filament(burn, .006) * inside;
        float glow = .10 * ridge(edge, .012) * lit + .12 * ridge(burn, .025) * inside;
        float band = .65 * ridge(edge, .006) * lit + .70 * ridge(burn, .014) * inside;
        float light =
            clamp(.25 * hot + band + glow, 0., 1.) * smoothstep(0., .12, p) * (1. - smoothstep(.82, 1., p));
        vec4 fire = mix(color, bcolor, clamp(hot, 0., 1.) * .22);
        float a = light * fire.a;
        float fold = .12 * sin(along * 15. - p * 9.) * sin(p * 3.141593);
        float ghost = .10 * (1. - alive) * (1. - smoothstep(.04, .20, burn));
        body *= (alive + ghost) * (1. - smoothstep(.78, 1., p)) *
                (1. - .38 * smoothstep(.15, .85, along) * p) * alpha;
        body.rgb *= 1. + fold;
        body.rgb = min(body.rgb, vec3(body.a));
        pass_color = vec4(fire.rgb * a, a) + body * (1. - a);
        return;
    }
    float core, light, opacity = t;
    if (mode == 1) {
        core = ridge(d, .055);
        light = .12 * exp(-7. * d) + .72 * ridge(d, .19) + .18 * core;
    } else if (mode == 3) {
        float rim = d - .90;
        float f = .40 * sin(t * 12.566371 + fade.y);
        core = .35 * filament(rim, .009) + .16 * filament(x - f, .007);
        // Fade the inner edge of the narrow band into the window or backdrop.
        light = .35 * core + .36 + .06 * ridge(rim, .025) + .18 * ridge(x, .65) + .08 * ridge(x - f, .10) +
                .05 * ridge(x + f * .7, .20);
        opacity = fade.x * smoothstep(-1., -.15, x);
    } else if (mode == 4) {
        // A low-opacity colour wash, stronger near the window and softly
        // feathered into the two flames. No hot creases in the middle.
        core = 0.;
        light = .10 * (.55 + .45 * d * d) * smoothstep(0., 1., t);
        opacity = trailOpacity(t);
    } else {
        // Two attachment points (x = +/- .55) feed the edges of one sheet.
        // The edges meet farther down the trail, retaining a single tapered tail.
        float split = smoothstep(.30, .92, t);
        float center = .16 * sin(t * 7.) * (1. - t);
        float spread = .55 * split;
        float a = x - center - spread, b = x - center + spread;
        // Fine roots and a hairline tail, swelling gently through the fold.
        // Different profiles keep the two creases from reading as parallel tubes.
        float swell = sin(t * 3.141593);
        float wa = .009 + .015 * swell * swell;
        float wb = .008 + .012 * swell * (.7 + .3 * sin(t * 5. + .6));
        core = .45 * clamp(filament(a, wa) + .82 * filament(b, wb), 0., 1.);
        float sheet = .58 * ridge(x - center, .12 + spread);
        float fold = .10 * ridge(x - center - .12 * sin(t * 9.) * (1. - t), .045);
        light = .025 * ridge(x - center, .55) + sheet + fold + .07 * ridge(a, wa * 2. + .01) +
                .06 * ridge(b, wb * 2. + .01) + .35 * core;
        // Advance a soft erasing front from the frozen tail to its sources.
        // At rest only coverage changes; the surviving folds stay in place.
        opacity = trailOpacity(t);
    }
    float coverage = mode == 3 ? 1. : 1. - smoothstep(.78, 1., d);
    float a = opacity * clamp(light, 0., 1.) * coverage;
    vec4 c = mix(color, bcolor, core * .22);
    pass_color = vec4(c.rgb * c.a * a, c.a * a);
}
#ifdef LINEAR
#include "lin.glsl"
#endif
void main() {
    ribbon_main();
#ifdef LINEAR
    pass_color = lin(pass_color);
#endif
}
