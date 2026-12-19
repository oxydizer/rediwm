// A wave expands along the normals of each previous window outline.
// Measure in logical pixels even on a cropped or scaled background.
vec2 refract_wallpaper(vec2 point, out float slope) {
    vec2 shift = vec2(0.);
    slope = 0.;
    for (int i = 0; i < 5; i++) {
        vec4 wave = ripples[i];
        if (wave.w <= 0.) continue;
        vec4 frame = wave_frames[i];
        vec2 delta = (point - wave.xy) * wall_extent;
        vec2 edge = abs(delta) - frame.xy + frame.z;
        vec2 outer = max(edge, 0.);
        float radius = length(outer);
        float distance_to_front = radius + min(max(edge.x, edge.y), 0.) - frame.z - wave.z;
        if (abs(distance_to_front) >= frame.w) continue;
        vec2 normal = radius > .001 ? outer / radius :
            (edge.x > edge.y ? vec2(1., 0.) : vec2(0., 1.));
        float height = wave.w * (1. - smoothstep(0., frame.w, abs(distance_to_front)));
        // Vary the wave along the edge to break up long straight crests.
        vec2 flow = point * wall_extent;
        float swell = sin(dot(flow, vec2(.043, .032)) + wave.z * .052)
                    + .42 * sin(dot(flow, vec2(.095, -.081)) - wave.z * .067);
        float phase = distance_to_front * .145 + swell * .86;
        shift += sign(delta) * normal * (sin(phase) * height);
        slope += cos(phase) * height * .07;
    }
    slope = clamp(slope, -1., 1.);
    return clamp(point + shift / wall_extent, 0., 1.);
}

// Periodic value noise so the wind can wrap without a seam.
float fog_hash(vec2 cell) {
    vec2 p = fract(mod(cell, 32.) * vec2(.1031, .11369));
    p += dot(p, p.yx + 19.19);
    return fract(p.x * p.y);
}

float fog_noise(vec2 p) {
    vec2 cell = floor(p), f = fract(p);
    vec2 w = f * f * (3. - 2. * f);
    return mix(mix(fog_hash(cell), fog_hash(cell + vec2(1., 0.)), w.x),
               mix(fog_hash(cell + vec2(0., 1.)), fog_hash(cell + 1.), w.x), w.y);
}

vec3 arctic_fog(vec3 mountain, vec2 uv) {
    // Overcast sky and pale blue shadows, with the summits clear of the fog.
    float gray = dot(mountain, vec3(.213, .715, .072));
    vec3 pale = mix(mountain, vec3(gray), .59);
    vec3 air = mix(vec3(.91, .94, .99), vec3(.99, .99, 1.),
                   .8 * (1. - smoothstep(.02, .9, uv.x)));
    pale = mix(pale, air, mix(.33, .86, 1. - smoothstep(.18, .48, uv.y)));
    // Keep the moving part below the middle of the photo. This is also the
    // source-space damage bound in output/wallpaper.zig.
    if (uv.y <= .50) return pale;

    vec2 wake = (uv - fog_wake.xy) * vec2(5., 4.);
    vec2 p = uv - fog_wake.zw * (1. - smoothstep(0., 1., dot(wake, wake)));
    float drift = fog_phase * 32.;
    float bank = fog_noise(p * vec2(8., 19.) - vec2(drift, 0.));
    float wisps = fog_noise(p * vec2(22., 43.) - vec2(drift * 2., 0.) + vec2(5., 11.));
    // The noise lifts the bank into the gullies. A softer layer of wisps
    // reaches higher up the slopes while the bank hides the foreground.
    float height = uv.y + .27 * (bank - .5) + .09 * (wisps - .5);
    float bank_opacity = smoothstep(.64, .83, height);
    float wisps_opacity = smoothstep(.53, .86, .76 * bank + .24 * wisps);
    float depth = smoothstep(.5, .60, uv.y);
    return mix(pale, air, depth * max(.98 * bank_opacity, .61 * wisps_opacity));
}
