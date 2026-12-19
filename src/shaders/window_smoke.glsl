// Window smoke. Coordinates and wake samples are in logical output pixels.
// Advect the same noise field through the eroding image and its detached wake.
vec2 smoke_flow(vec2 p, float time) {
    vec2 roll = vec2(fog_noise(p + vec2(.31, -.53) * time),
                     fog_noise(p.yx + vec2(17., .42 * time))) - .5;
    vec2 q = p * 2.27 + roll.yx * 1.86;
    vec2 curl = vec2(fog_noise(q + time * .48), fog_noise(q.yx - time * .64)) - .5;
    return roll + .46 * curl;
}

float smoke_trail(vec2 p, float noise) {
    float density = 0.;
    vec4 previous = smoke[5];
    for (int i = 6; i < 21; i++) {
        vec4 knot = smoke[i];
        if (knot.w <= 0.) break;
        vec2 segment = knot.xy - previous.xy;
        float t = clamp(dot(p - previous.xy, segment) / max(dot(segment, segment), .001), 0., 1.);
        vec4 at = mix(previous, knot, t);
        float d = length(p - at.xy) / max(1., at.z);
        float neck = 4. * t * (1. - t) * smoothstep(at.z, 4. * at.z + 1., length(segment));
        float mass = 1. - smoothstep(.12, 1.54, d + neck * .54 - noise * .65);
        density = max(density, mass * at.w);
        previous = knot;
    }
    return density;
}

vec4 window_smoke(vec2 coord) {
    vec2 point = smoke[0].xy + coord * smoke[0].zw;
    vec4 frame = smoke[1], body = smoke[2], timing = smoke[3];
    float amount = timing.x, time = timing.y;
    float span = min(frame.z, frame.w);
    vec2 pos = (point - frame.xy) / frame.zw;
    vec2 flow = smoke_flow(point * (4.2 / span), time);
    vec2 folded = point / span + .27 * flow;
    float detail = fog_noise(folded * 12. + vec2(.53, -.75) * time) - .5;
    float noise = flow.x * .83 + flow.y * .62 + detail * .44;
    vec2 warped = point + (flow + .084 * detail) * (.30 * span);
    vec2 center = (point - body.xy) / body.zw;
    float fringe = smoothstep(.08, .54, length(center));
    vec2 local_body = (mix(point, warped, (.30 + .70 * amount) * (.24 + .76 * fringe)) - body.xy) / body.zw;
    vec2 edge = abs(pos) * 2.;
    float rim = max(edge.x, edge.y);
    float threshold = .54 + noise * .76 - .15 * dot(edge, edge);
    if (timing.z == 2.) threshold += pos.y * .84;
    if (timing.z == 1.) threshold += .22 - .34 * dot(edge, edge);
    float dissolve = smoothstep(threshold - .15, threshold + .18, amount);
    if (amount < .06) dissolve *= amount / .06;
    if (amount > .82) dissolve = mix(dissolve, 1., smoothstep(.82, .97, amount));
    if (timing.z == 2.) dissolve = mix(dissolve, 1., smoothstep(.63, .87, amount));
    float blur = dissolve * (.35 + .65 * amount);
    vec2 sample_at = pos + .5 + flow * (.32 * blur);
    vec2 extent = min(sample_at, 1. - sample_at) * frame.zw;
    float inside = clamp(min(extent.x, extent.y) + .5, 0., 1.);
    vec4 surface = SAMPLE(texture2D(tex, clamp(sample_at, 0., 1.))) * inside;
    if (blur > .025 && blur < .99) {
        vec2 smear = flow * (.043 * blur);
        vec4 ahead = SAMPLE(texture2D(tex, clamp(sample_at + smear, 0., 1.)));
        vec4 behind = SAMPLE(texture2D(tex, clamp(sample_at - smear, 0., 1.)));
        surface = mix(surface, (ahead + behind) * (.5 * inside), .58 * blur);
    }
    float front = length(local_body * 1.66) - .40 * noise * fringe;
    float core = 1. - smoothstep(.46, 1.34, front);
    float cover = (1. - smoothstep(.76, 1.18, rim - .28 * noise)) * (1. - smoothstep(.32, .87, amount));
    if (timing.z == 2.) {
        cover *= 1. - smoothstep(.20, .40, timing.w);
        core *= 1. - smoothstep(.59, .95, timing.w);
    }
    float fill = max(cover, core) * dissolve;
    float trail = smoke_trail(warped, noise);
    float cloud = clamp(max(fill, trail) * (1.07 + .18 * noise), 0., 1.) * smoke[4].a;
    vec4 tint = LIN(vec4(smoke[4].rgb, 1.));
    vec3 dye = SAMPLE(texture2D(tex, clamp(local_body * .48 + .5, .01, .99))).rgb;
    vec3 pigment = mix(tint.rgb * (.92 + .15 * noise), dye, .029 + .042 * abs(noise));
    vec4 image = surface * (1. - dissolve);
    return image + vec4(pigment, 1.) * cloud * (1. - image.a);
}
