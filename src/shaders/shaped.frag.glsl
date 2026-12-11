varying vec2 uv;
varying vec2 local;
/* A polygon's distance: the nearest edge, signed by an even-odd crossing count; */
/* the loop of rediwm_sd_polygon (scene_graph.h). poly[npoly] repeats poly[0]. */
/* Only the polygon programs (POLY, built on demand) carry it: the others */
/* compile to what they did before polygons existed. */

#ifdef POLY
float sdpoly(vec2 p) {
    float d = dot(p - poly[0], p - poly[0]);
    float s = 1.;
    for (int i = 0; i < 16; i++) {
        if (float(i) >= npoly)
            break;
        vec2 a = poly[i], b = poly[i + 1];
        vec2 e = b - a, w = p - a;
        float h = clamp(dot(w, e) / max(dot(e, e), 1e-4), 0., 1.);
        vec2 q = w - e * h;
        d = min(d, dot(q, q));
        bool c0 = p.y >= a.y;
        bool c1 = p.y < b.y;
        bool c2 = e.x * w.y > e.y * w.x;
        if ((c0 && c1 && c2) || (!c0 && !c1 && !c2))
            s = -s;
    }
    return s * sqrt(d);
}
/* The same uniforms carry an analytic sector when npoly is -1. Fold */
/* across its centre line: one finite radial edge covers both sides. */
float sdsector(vec2 p) {
    vec2 q = p - poly[0];
    float r = length(q);
    vec2 v = vec2(abs(q.x * poly[2].y - q.y * poly[2].x), dot(q, poly[2]));
    vec2 e = poly[3].yx;
    float t = clamp(dot(v, e), poly[1].x, poly[1].y);
    float d = length(v - e * t);
    bool angle = v.y >= r * poly[3].x;
    if (angle)
        d = min(d, min(abs(r - poly[1].x), abs(r - poly[1].y)));
    return angle && r >= poly[1].x && r <= poly[1].y ? -d : d;
}
vec2 sector_uv(vec2 p) {
    vec2 q = p - poly[0];
    float r = length(q);
    float across = dot(q, vec2(-poly[2].y, poly[2].x)) * sector_map.y;
    float angle = r > .00001 ? atan(across, dot(q, poly[2])) : 0.;
    return vec2(.5 + angle / (2. * atan(poly[3].y, poly[3].x)), (poly[1].y - r) / sector_map.x);
}
/* A draw that fills only sector_rect of the polar image: its coverage at `p`, */
/* in units of that part. The edges are softened over a device pixel: one */
/* unit across is the arc at this radius, one unit down the mapped height. */
float sector_part(vec2 p) {
    vec2 px = vec2(length(local - poly[0]) * 2. * atan(poly[3].y, poly[3].x), sector_map.x) * sector_rect.zw;
    vec2 e = clamp(p * px + .5, 0., 1.) * clamp((1. - p) * px + .5, 0., 1.);
    return e.x * e.y;
}
#endif
float sdf(vec2 p, vec4 r) {
#ifdef POLY
    if (npoly < -.5)
        return sdsector(p);
    if (npoly > .5)
        return sdpoly(p);
#endif
    vec2 q = p - size * .5;
    float rad = q.x < 0. ? (q.y < 0. ? r.x : r.w) : (q.y < 0. ? r.y : r.z);
    rad = clamp(rad, 0., min(size.x, size.y) * .5);
    vec2 d = abs(q) - (size * .5 - vec2(rad));
    return length(max(d, 0.)) + min(max(d.x, d.y), 0.) - rad;
}
float cov(float d) { return clamp(.5 - d, 0., 1.); }
/* Linear passes decode every colour they read */
/* and grade in linear light; elsewhere these are what the code said before. */

#ifdef LINEAR

#include "lin.glsl"

#define LIN(c) lin(c)
#define LUMA vec3(.2627, .678, .0593)
#define DIMMED(b) pow(1. - (b), 2.2)
#define SAT(x) max(x, 0.)
#else
#define LIN(c) (c)
#define LUMA vec3(.213, .715, .072)
#define DIMMED(b) (1. - (b))
#define SAT(x) clamp(x, 0., 1.)
#endif

#include "client_color.glsl"

// A dimmed window (rediwm_scene_pass_set_dim): colour pulled toward its
// luminance, then darker. Linear in the colour, so a premultiplied pixel and
// its straight colour come out the same, and an undimmed one is not touched.
vec3 grade(vec3 c) {
    if (dim.x <= 0. && dim.y <= 0.)
        return c;
    float l = dot(c, LUMA);
    return mix(vec3(l), c, 1. - dim.y) * DIMMED(dim.x);
}
#include "wallpaper_fog.glsl"

// Mode 4, adaptive contrast (rediwm_scene_pass_add_texture_contrast): `front`
// holds a kept blur of what lies below the control, and `color` the control's
// own fill under its glyph (premultiplied, zero for none), composited over each
// sample as the pass would draw it. Five fixed points of the control's box
// (bmap.xy: its corner in the blur's device pixels, fmap.xy: its size, bmap.zw:
// one over the blur's extent) give one relative luminance, the same in every
// fragment of the draw, so the whole control turns black or white together.
// 0.179 is where black and white text have equal contrast.
// Outside linear passes the sample is decoded from gamma 2.2 by a cubic fit
// (within 0.01 of x^2.2 on 0..1 and 0.002 near the threshold, so the choice
// moves by at most one 8-bit gray), not by pow(): llvmpipe's JIT crashes on
// pow() of these samples, and the fit is cheaper.
float relative_y(vec3 c) {
#ifdef LINEAR
    return dot(c, LUMA);
#else
    vec3 s = clamp(c, 0., 1.);
    return dot(s * (s * (s * .305306011 + .682171111) + .012522878), LUMA);
#endif
}
float contrast_tap(vec4 fill, vec2 at) {
    vec3 below = texture2D(front, clamp((bmap.xy + at * fmap.xy) * bmap.zw, 0., 1.)).rgb;
    return relative_y(fill.rgb + (1. - fill.a) * below);
}
float contrast_level() {
    vec4 fill = LIN(color);
    float y = contrast_tap(fill, vec2(.5, .5)) + contrast_tap(fill, vec2(.2, .3)) + contrast_tap(fill, vec2(.8, .3)) +
        contrast_tap(fill, vec2(.2, .7)) + contrast_tap(fill, vec2(.8, .7));
    // GLES diagnostic mode: amplify the threshold neighbourhood continuously.
    // 0.179 maps to mid-gray; +/- 0.05 spans the full grayscale range.
#ifndef VULKAN
    if (mode > 4.5) return clamp(.5 + (y * .2 - .179) * 10., 0., 1.);
#endif
    return y * .2 > .179 ? 0. : 1.;
}

void main() {
    // 3: a backdrop composite (stage 5b). `tex` is the kept blur; the alpha is
    // chosen against the surface drawn over it, so the pair has the coverage.
    if (mode > 2.5 && mode < 3.5) {
        vec3 rgb = texture2D(tex, (local + bmap.xy) * bmap.zw).rgb;
        float l = dot(rgb, LUMA);
        rgb = SAT(vec3(l) + (rgb - vec3(l)) * saturation);
        rgb = grade(rgb);
        float c = cov(sdf(local, radii)) * alpha;
        float f = has_front > .5 ? texture2D(front, (local + fmap.xy) * fmap.zw).a * front_alpha : 0.;
        float a = f >= .99999 ? 0. : clamp((c - f) / (1. - f), 0., 1.);
        pass_color = vec4(rgb * a, a);
        return;
    }
    // 2: a shadow. Mode 4 is a texture draw and must not reach this branch.
    if (mode > 1.5 && mode < 2.5) {
        float s = clamp(1. - sdf(local - offset, radii) / softness, 0., 1.);
        s = s * s * (3. - 2. * s);
        if (hide > .5)
            s *= 1. - cov(sdf(local, radii));
        pass_color = LIN(color) * s;
        return;
    }
    vec4 c = SAMPLE(color);
#ifdef POLY

    // How much of this fragment a draw that fills only part of a polar image
    // (sector_rect) takes part in: the body and the ring over it alike.
    float part = 1.;
#endif
    if (mode < .5 || mode > 3.5) {
        vec2 at = uv;
        float content = 1.;
#ifdef POLY
        if (use_shape > .5 && npoly < -.5 && sector_map.x > 0.) {
            vec2 p = sector_uv(local);
            content = clamp((1. - p.y) * sector_map.x + .5, 0., 1.);
            if (sector_rect.z > 0.) {
                p = (p - sector_rect.xy) / sector_rect.zw;
                part = sector_part(p);
            }
            p = clamp(p, 0., 1.);
            at = mix(mix(sector_coords[0].xy, sector_coords[0].zw, p.x),
                     mix(sector_coords[1].xy, sector_coords[1].zw, p.x), p.y);
        }
#endif
        c = texture2D(tex, at);
        if (opaque > .5)
            c.a = 1.;
        if (mode < -.5) c.rgb = arctic_fog(c.rgb, at);
        c = SAMPLE(c);
        // The texture's alpha is the glyph coverage; its colour is replaced.
        // Black and white are the same in every encoding, so no LIN().
#ifndef VULKAN
        if (mode > 5.5) c = vec4(c.a, 0., c.a, c.a);
        else
#endif
        if (mode > 3.5) c = c.a > 0. ? vec4(vec3(contrast_level() * c.a), c.a) : vec4(0.);
        c *= alpha * content;
    }
    // A colour standing for such a part (a single-pixel buffer) ends with the
    // image and the part too. One that stands for the whole image is unchanged.

#ifdef POLY
    else if (mode < 1.5 && use_shape > .5 && npoly < -.5 && sector_map.x > 0. && sector_rect.z > 0.) {
        vec2 p = sector_uv(local);
        c *= clamp((1. - p.y) * sector_map.x + .5, 0., 1.);
        part = sector_part((p - sector_rect.xy) / sector_rect.zw);
    }
#endif

    // Without a shape (every plain draw) the colour is written as it is: the
    // plain programs are gone (stage 5, D4), and this costs one uniform branch.
    if (use_shape < .5) {
        pass_color = vec4(grade(c.rgb), c.a);
        return;
    }
    float d = sdf(local, radii);
    float w = border > 0. ? 1. - cov(d + border) : 0.;
    vec4 o = c * (1. - bcolor.a * w) + LIN(bcolor) * w;
    // The highlight (a smoothstep of the distance from its point), over the ring
    // and, when it has depth, fading inward past it.
    if (glow.z > 0.) {
        float g = clamp(1. - length(local - glow.xy) / glow.z, 0., 1.);
        g = g * g * (3. - 2. * g);
        float t = glow.w > 0. ? 1. - smoothstep(0., 1., (-d - border) / glow.w) : w;
        o = o * (1. - gcolor.a * g * t) + LIN(gcolor) * (g * t);
    }
    o.rgb = grade(o.rgb);
    pass_color = o * cov(d);
#ifdef POLY
    pass_color *= part;
#endif
}
