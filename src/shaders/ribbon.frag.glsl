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
// Projection smoke: u across, v from source to surface. The separate
// rim carries distance around the edge and outward. Material rows use 12+.
float beam_hash(vec2 p) {
    p = fract(p * vec2(0.1031, 0.1030));
    p += dot(p, p.yx + 33.33);
    return fract((p.x + p.y) * p.x);
}
float beam_noise(vec2 p) {
    vec2 i = floor(p), f = fract(p);
    f = f * f * (3. - 2. * f);
    return mix(mix(beam_hash(i), beam_hash(i + vec2(1., 0.)), f.x),
               mix(beam_hash(i + vec2(0., 1.)), beam_hash(i + vec2(1., 1.)), f.x), f.y);
}
// Four octaves, bounded to [0, 0.9375].
float beam_fbm(vec2 p) {
    float sum = 0., amp = .5;
    for (int i = 0; i < 4; i++) {
        sum += amp * beam_noise(p);
        p = p * 2.03 + vec2(1.7, 9.2);
        amp *= .5;
    }
    return sum;
}
// A popup's background material (`popup_material.zig`, w 12 + v): a fill
// in the theme's popup colour (color, alpha the tint) under procedural smoke
// (bcolor, alpha its density), faded with the popup by fade.x; fade.y drifts.
void popup_material() {
    vec2 uv = vec2(ribbon.x, ribbon.y - 12.);
    float tint = clamp(color.a, 0., 1.);
    float amount = clamp(bcolor.a, 0., 1.);
    float smoke_a = 0.;
    if (amount > 0.) {
        vec2 swirl = 2.5 * vec2(cos(fade.y), sin(fade.y));
        vec2 field = uv * vec2(4.5, 3.5);
        vec2 warp = vec2(
            beam_fbm(field * .65 + swirl),
            beam_fbm(field * .65 - swirl + vec2(5.2, 1.3))
        );
        float smoke = beam_fbm(field + 2.2 * warp + swirl);
        float density = smoothstep(.22, .65, smoke);
        float wisps = smoothstep(.18, .7, beam_fbm(field * 1.7 - swirl * .6 + warp));
        smoke_a = amount * (.05 + .35 * density * wisps);
    }
    // Smoke over the fill, premultiplied.
    float a = smoke_a + tint * (1. - smoke_a);
    vec3 rgb = bcolor.rgb * smoke_a + color.rgb * tint * (1. - smoke_a);
    float f = clamp(fade.x, 0., 1.);
    pass_color = vec4(rgb * f, a * f);
}
void projection_beam() {
    if (ribbon.y >= 11.5) {
        popup_material();
        return;
    }
    float shimmer = step(2., fade.x);
    float progress = clamp(fade.x - 2. * shimmer, 0., 1.);
    float alpha;
    vec3 rgb;
    if (ribbon.y <= 1.001) {
        if (bcolor.a <= 0.) {
            pass_color = vec4(0.);
            return;
        }
        float u = clamp(ribbon.x, 0., 1.);
        float v = clamp(ribbon.y, 0., 1.);
        float feather = smoothstep(0., .25, min(u, 1. - u));
        // No edge rays or hot aperture. Keep the narrow tip soft as well.
        float taper = smoothstep(0., .17, v) * (1. - smoothstep(.65, 1., v));
        vec2 swirl = .8 * vec2(cos(fade.y), sin(fade.y));
        float density = smoothstep(.23, .75, beam_fbm(vec2(u * 3.2, v * 2.4) + swirl));
        float illumination = 1. - .10 * shimmer * (.5 + .5 * cos(fade.y + v * 2.));
        alpha = .14 * bcolor.a * density * feather * taper * illumination;
        rgb = mix(color.rgb, bcolor.rgb, .32);
    } else {
        float s = ribbon.x;
        bool outer = ribbon.y >= 7.5;
        float t = clamp(ribbon.y - (outer ? 8. : 2.), 0., 1.);
        if (outer) {
            float line = filament(t, .07);
            float halo = .22 * exp(-5. * t);
            float dot_light = 0.;
            if (motion.z >= 0.) {
                float behind = fract(motion.z - s);
                float around = min(behind, 1. - behind);
                dot_light = motion.w * (.80 * ridge(around, .005) * ridge(t, .17)
                    + .12 * exp(-90. * behind) * line);
            }
            vec3 gold = vec3(1., .72, .24);
            rgb = mix(gold, vec3(1., .96, .83), clamp(dot_light, 0., 1.));
            alpha = min(.85, color.a * (.70 * line + halo + dot_light));
        } else {
            float line = filament(t, .11);
            alpha = color.a * (.34 * line + .10 * exp(-6. * t));
            rgb = color.rgb;
        }
    }
    alpha *= smoothstep(0., .2, progress);
    pass_color = vec4(rgb * alpha, alpha);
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
    if (mode == 5) {
        projection_beam();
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
