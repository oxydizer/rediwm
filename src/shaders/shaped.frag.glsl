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
/* across its center line: one finite radial edge covers both sides. */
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
    // Keep both sides inside the drawn quad while the contour moves
    // continuously between adjacent whole-pixel cloth bands.
    float across = cloth_edge.x != 0. ? p.y : p.x;
    float shift = clamp(across * cloth_edge.z + cloth_edge.w, -1., 1.);
    vec2 q = p - size * .5 - cloth_edge.xy * shift;
    float rad = q.x < 0. ? (q.y < 0. ? r.x : r.w) : (q.y < 0. ? r.y : r.z);
    rad = clamp(rad, 0., min(size.x, size.y) * .5);
    vec2 d = abs(q) + abs(cloth_edge.xy) - (size * .5 - vec2(rad));
    return length(max(d, 0.)) + min(max(d.x, d.y), 0.) - rad;
}
float cov(float d) { return clamp(.5 - d, 0., 1.); }
/* Linear passes decode every color they read */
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

// A dimmed window (rediwm_scene_pass_set_dim): color pulled toward its
// luminance, then darker. Linear in the color, so a premultiplied pixel and
// its straight color come out the same, and an undimmed one is not touched.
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
// one over the blur's extent) each give a relative luminance, the same in every
// fragment of the draw, so the whole control turns black or white together.
// The decision follows the dominant luminance: black only when at least three
// of the five samples (the median) exceed 0.179, where black and white text
// have equal contrast, so an isolated bright or dark feature cannot flip it.
// The D3.5 arithmetic mean stays available for comparison: scene_pass_draw.c
// swaps it in (modes 7 and 8) while REDIWM_D3_CONTRAST_MEAN names it, and the
// D3.6b stratified grids (3x3 as modes 9 and 10, 5x3 as 11 and 12) while
// REDIWM_D3_CONTRAST_GRID does; each pair is its decision and its diagnostic.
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
// The median of five taps: the third of them sorted ascending, by the classic
// nine-exchange network. Only the diagnostic grayscale needs the value; the
// production decision counts votes, which no sort can get wrong.
void contrast_exchange(inout float x, inout float y) {
    float lo = min(x, y), hi = max(x, y);
    x = lo;
    y = hi;
}
float contrast_median(float a, float b, float c, float d, float e) {
    contrast_exchange(a, b);
    contrast_exchange(d, e);
    contrast_exchange(c, e);
    contrast_exchange(c, d);
    contrast_exchange(a, d);
    contrast_exchange(a, c);
    contrast_exchange(b, e);
    contrast_exchange(b, d);
    contrast_exchange(b, c);
    return c;
}
#ifndef VULKAN
// The stratified grids D3.6b compares (GLES only: they are selection
// candidates, never drawn on Vulkan). Each tap sits at a cell center:
// 9/10 a 3x3, 11/12 a 5x3 grid of columns x rows. Votes decide exactly as
// the five-point median does — the majority is (count + 1) / 2 — and the
// diagnostic picks the median by counting, which no tie can confuse: the
// tap with (count - 1) / 2 others at or below it and as many at or above.
float contrast_grid_median9(float ys[9]) {
    float m = ys[0];
    for (int i = 0; i < 9; i++) {
        float below = 0., above = 0.;
        for (int j = 0; j < 9; j++) {
            below += ys[j] <= ys[i] ? 1. : 0.;
            above += ys[j] >= ys[i] ? 1. : 0.;
        }
        if (below >= 5. && above >= 5.) m = ys[i];
    }
    return m;
}
float contrast_grid_median15(float ys[15]) {
    float m = ys[0];
    for (int i = 0; i < 15; i++) {
        float below = 0., above = 0.;
        for (int j = 0; j < 15; j++) {
            below += ys[j] <= ys[i] ? 1. : 0.;
            above += ys[j] >= ys[i] ? 1. : 0.;
        }
        if (below >= 8. && above >= 8.) m = ys[i];
    }
    return m;
}
float contrast_grid_level(vec4 fill, float mode) {
    // 11/12: the 5x3 grid; 9/10: the 3x3. Taps at ((i + .5) / columns,
    // (j + .5) / rows), one loop index per flat cell.
    if (mode > 10.5) {
        float ys[15];
        for (int k = 0; k < 15; k++) {
            int i = k / 3, j = k - i * 3;
            ys[k] = contrast_tap(fill, vec2((float(i) + .5) / 5., (float(j) + .5) / 3.));
        }
        if (mode > 11.5) return clamp(.5 + (contrast_grid_median15(ys) - .179) * 10., 0., 1.);
        float votes = 0.;
        for (int k = 0; k < 15; k++) votes += ys[k] > .179 ? 1. : 0.;
        return votes >= 8. ? 0. : 1.;
    }
    float ys[9];
    for (int k = 0; k < 9; k++) {
        int i = k / 3, j = k - i * 3;
        ys[k] = contrast_tap(fill, vec2((float(i) + .5) / 3., (float(j) + .5) / 3.));
    }
    if (mode > 9.5) return clamp(.5 + (contrast_grid_median9(ys) - .179) * 10., 0., 1.);
    float votes = 0.;
    for (int k = 0; k < 9; k++) votes += ys[k] > .179 ? 1. : 0.;
    return votes >= 5. ? 0. : 1.;
}
#endif
float contrast_level() {
    vec4 fill = LIN(color);
#ifndef VULKAN
    // The grids carry their own taps and never read the five-point ones.
    if (mode > 8.5) return contrast_grid_level(fill, mode);
#endif
    float y0 = contrast_tap(fill, vec2(.5, .5)), y1 = contrast_tap(fill, vec2(.2, .3)),
        y2 = contrast_tap(fill, vec2(.8, .3)), y3 = contrast_tap(fill, vec2(.2, .7)),
        y4 = contrast_tap(fill, vec2(.8, .7));
    // A majority against the threshold is the median decision for five taps:
    // black only when at least three exceed 0.179, strictly, so a tap at
    // exactly the threshold does not vote and the median stays white there.
    float votes = (y0 > .179 ? 1. : 0.) + (y1 > .179 ? 1. : 0.) + (y2 > .179 ? 1. : 0.) +
        (y3 > .179 ? 1. : 0.) + (y4 > .179 ? 1. : 0.);
#ifndef VULKAN
    float mean = (y0 + y1 + y2 + y3 + y4) * .2;
    // 8/7: the mean baseline; 5: the median's diagnostic. 0.179 maps to
    // mid-gray and +/- 0.05 spans the full grayscale range, so the threshold
    // neighbourhood is visible continuously.
    if (mode > 7.5) return clamp(.5 + (mean - .179) * 10., 0., 1.);
    if (mode > 6.5) return mean > .179 ? 0. : 1.;
    if (mode > 4.5) return clamp(.5 + (contrast_median(y0, y1, y2, y3, y4) - .179) * 10., 0., 1.);
#endif
    return votes >= 3. ? 0. : 1.;
}

#include "window_smoke.glsl"

// Undo the curved side displacement before undoing the corner lift.
// Extend the edge translation outside the frame so the shadow follows it.
vec2 liquid_source(vec2 p, out float lift) {
    vec2 along = liquid[1].xy, across = liquid[1].zw;
    vec2 delta = p - liquid[0].xy;
    float u = dot(delta, along) / dot(along, along);
    float v = dot(delta, across) / dot(across, across);
    vec2 t = clamp(v / (1. - liquid[3].xy), 0., 1.);
    t *= t;
    float arch = 4. * max(0., v * (1. - v));
    vec2 edge = mix(liquid[2].xy, liquid[2].zw, t * t) + liquid[3].zw * (arch * arch);
    float x = (u - edge.x) / (1. + edge.y - edge.x);
    float dx = mix(edge.x, edge.y, clamp(x, 0., 1.));
    lift = mix(liquid[3].x, liquid[3].y, smoothstep(0., 1., x));
    return p - dx * along + lift * clamp(v / (1. - lift), 0., 1.) * across;
}

// Convert each sampled luma/chroma location before averaging a spread.
vec4 sample_content(vec2 at) {
    vec4 c = texture2D(tex, at);
#ifdef EXTERNAL
    if (yuv_coefficients.x > 0.) c = decode_planes(c.r, at);
#endif
    return c;
}

void main() {
    vec2 source = local;
    vec2 sample_uv = uv;
    vec2 spread = vec2(0.);
    if (use_shape > 1.5) {
        float lift;
        source = liquid_source(local, lift);
        vec2 part_uv = (source + origin - dst.xy) / dst.zw;
        if (any(lessThan(part_uv, vec2(0.))) || any(greaterThanEqual(part_uv, vec2(1.)))) discard;
        // The raised corner compresses more than two source rows into a
        // pixel. Sample across that footprint so thin lines stay continuous.
        vec2 radius = abs(normalize(liquid[1].zw)) * (.5 * lift / (1. - lift)) / dst.zw;
        radius = min(radius, min(part_uv, 1. - part_uv));
        spread = radius.x * (coords[0].zw - coords[0].xy) + radius.y * (coords[1].xy - coords[0].xy);
        sample_uv = mix(mix(coords[0].xy, coords[0].zw, part_uv.x),
                        mix(coords[1].xy, coords[1].zw, part_uv.x), part_uv.y);
    }
    if (mode < -1.5) {
        vec4 cloud = window_smoke(uv);
        pass_color = vec4(grade(cloud.rgb), cloud.a) * alpha;
        return;
    }
    // 3: a backdrop composite (stage 5b). `tex` is the kept blur; the alpha is
    // chosen against the surface drawn over it, so the pair has the coverage.
    if (mode > 2.5 && mode < 3.5) {
        vec3 rgb = texture2D(tex, (source + bmap.xy) * bmap.zw).rgb;
        float l = dot(rgb, LUMA);
        rgb = SAT(vec3(l) + (rgb - vec3(l)) * saturation);
        rgb = grade(rgb);
        float c = cov(sdf(source, radii)) * alpha;
        float f = has_front > .5 ? texture2D(front, (source + fmap.xy) * fmap.zw).a * front_alpha : 0.;
        float a = f >= .99999 ? 0. : clamp((c - f) / (1. - f), 0., 1.);
        pass_color = vec4(rgb * a, a);
        return;
    }
    // 2: a shadow. Mode 4 is a texture draw and must not reach this branch.
    if (mode > 1.5 && mode < 2.5) {
        float s = clamp(1. - sdf(source - offset, radii) / softness, 0., 1.);
        s = s * s * (3. - 2. * s);
        if (hide > .5)
            s *= 1. - cov(sdf(source, radii));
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
        vec2 at = sample_uv;
        float content = 1.;
#ifdef POLY
        if (use_shape > .5 && npoly < -.5 && sector_map.x > 0.) {
            vec2 p = sector_uv(source);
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
        float slope = 0.;
        if (mode < -.5 && wall_extent.x > 0.) at = refract_wallpaper(at, slope);
        if (use_shape > 1.5)
            c = .5 * (sample_content(at - spread) + sample_content(at + spread));
        else
            c = sample_content(at);
        if (opaque > .5)
            c.a = 1.;
        if (mode < -.5 && fog_phase >= 0.) c.rgb = arctic_fog(c.rgb, at);
        if (slope != 0.) {
            // Crests catch the theme light even over a flat wallpaper.
            c.rgb *= 1. + .21 * min(slope, 0.);
            c.rgb = mix(c.rgb, wave_light.rgb * c.a, clamp(slope * wave_light.a * 1.9, 0., 1.));
        }
        c = SAMPLE(c);
        // The texture's alpha is the glyph coverage; its color is replaced.
        // Black and white are the same in every encoding, so no LIN().
        // Mode 6 is the fallback diagnostic; 7 and 8 (the mean baseline)
        // take the contrast path below like 4 and 5.
#ifndef VULKAN
        if (mode > 5.5 && mode < 6.5) c = vec4(c.a, 0., c.a, c.a);
        else
#endif
        if (mode > 3.5) c = c.a > 0. ? vec4(vec3(contrast_level() * c.a), c.a) : vec4(0.);
        c *= alpha * content;
    }
    // A color standing for such a part (a single-pixel buffer) ends with the
    // image and the part too. One that stands for the whole image is unchanged.

#ifdef POLY
    else if (mode < 1.5 && use_shape > .5 && npoly < -.5 && sector_map.x > 0. && sector_rect.z > 0.) {
        vec2 p = sector_uv(source);
        c *= clamp((1. - p.y) * sector_map.x + .5, 0., 1.);
        part = sector_part((p - sector_rect.xy) / sector_rect.zw);
    }
#endif

    // Without a shape (every plain draw) the color is written as it is: the
    // plain programs are gone (stage 5, D4), and this costs one uniform branch.
    if (use_shape < .5) {
        pass_color = vec4(grade(c.rgb), c.a);
        return;
    }
    float d = sdf(source, radii);
    float w = border > 0. ? 1. - cov(d + border) : 0.;
    vec4 o = c * (1. - bcolor.a * w) + LIN(bcolor) * w;
    // The highlight (a smoothstep of the distance from its point), over the ring
    // and, when it has depth, fading inward past it.
    if (glow.z > 0.) {
        float g = clamp(1. - length(source - glow.xy) / glow.z, 0., 1.);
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
