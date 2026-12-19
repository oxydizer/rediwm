varying vec2 uv;
varying vec3 steps;
void main() {
    float w = 1. / gl_FragCoord.w;
    bool isCard = card.x > 0.;
    bool mirror = isCard && uv.y > 1. + .5 * card.z;
    vec2 at = vec2(uv.x, mirror ? 2. + card.z - uv.y : uv.y);
    vec2 dx = vec2(steps.x * w * w, (vanish - uv.y) * steps.y * w), dy = vec2(0., steps.z * w);
    vec2 pixel = vec2(dx.x, length(vec2(dx.y, dy.y)));
    if (mirror) {
        dx.y = -dx.y;
        dy.y = -dy.y;
    }
    vec2 sampleUv = sampleRect.xy + at * sampleRect.zw;
    dx *= sampleRect.zw;
    dy *= sampleRect.zw;
    float nx = clamp(ceil(length(dx * size)), 1., 8.), ny = clamp(ceil(length(dy * size)), 1., 8.);
    // An even column count puts equally many samples in each outer band.
    if (sharpen)
        nx = 2. * ceil(.5 * nx);
    // Samples stay inside the shown part: a card's texture is shared storage.
    vec4 c = vec4(0.), surround = vec4(0.), lo = texture2D(tex, clamp(sampleUv, clampRect.xy, clampRect.zw)),
         hi = lo;
    for (int i = 0; i < 8; i++) {
        if (float(i) >= nx)
            break;
        for (int j = 0; j < 8; j++) {
            if (float(j) >= ny)
                break;
            float x = (float(i) + .5) / nx - .5;
            vec2 pos = sampleUv + dx * x + dy * ((float(j) + .5) / ny - .5);
            vec4 s = texture2D(tex, clamp(pos, clampRect.xy, clampRect.zw));
            c += s;
            if (sharpen) {
                vec4 outer = texture2D(tex, clamp(pos + .5 * sign(x) * dx, clampRect.xy, clampRect.zw));
                surround += outer;
                lo = min(lo, vec4(s.rgb, min(s.a, outer.a)));
                hi = max(hi, vec4(s.rgb, max(s.a, outer.a)));
            }
        }
    }
    c /= nx * ny;
    // Sharpen brightness only, to avoid amplifying subpixel font colors.
    // Clamp to the source range and keep coverage edges and HDR values intact.
    if (sharpen && lo.a == hi.a) {
        float detail = dot(c.rgb - surround.rgb / (nx * ny), vec3(.2126, .7152, .0722));
        c.rgb = clamp(c.rgb + .6 * detail, lo.rgb, hi.rgb);
    }
    pixel = max(pixel, vec2(.000001));
    if (!isCard) {
        float side = min(uv.x / pixel.x - borderGrowth.x, (1. - uv.x) / pixel.x - borderGrowth.y);
        float edge = min(side, min(uv.y, 1. - uv.y) / pixel.y - borderGrowth.z);
        pass_color = mix(c, vec4(accent.rgb, 1.), accent.a * (1. - smoothstep(1., 2., edge)));
    } else {
        // Signed distance to the card's rounded outline in screen pixels (positive
        // outside). Corners are ellipses in card space, as perspective shows them.
        float lv = mirror ? uv.y - 1. - card.z : uv.y;
        vec2 a = vec2(min(uv.x, 1. - uv.x), min(lv, 1. - lv)) / pixel;
        vec2 r = max(radius / pixel, vec2(.0001)), q = r - a;
        float d;
        if (q.x > 0. && q.y > 0.) {
            vec2 n = q / r;
            float k = length(n);
            d = (k - 1.) * k / length(n / r);
        } else
            d = -min(a.x, a.y);
        if (fold != 0.) {
            // Grazing light across a turning face, brightest at the near edge.
            float distanceToFold = fold > 0. ? 1. - uv.x : uv.x;
            float shade = .58 + .42 * smoothstep(0., 1., distanceToFold);
            c.rgb = mix(c.rgb, accent.rgb * c.a, accent.a * shade);
        } else {
            c = mix(c, vec4(accent.rgb, 1.), accent.a * (1. - smoothstep(1.5, 2.5, -d)));
        }
        float cover = clamp(.5 - d, 0., 1.) * opacity;
        if (mirror) {
            float f = clamp(1. - lv / card.w, 0., 1.);
            cover *= card.y * f * f;
        }
        pass_color = c * cover;
    }
}
