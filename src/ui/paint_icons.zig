//! UI icon rasterization: signed-distance shapes for the built-in icon set.

const std = @import("std");
const layout = @import("layout.zig");
const IconId = layout.IconId;
const sdf = @import("paint.zig").sdf;

pub fn iconDistance(id: IconId, px: f32, py: f32, cx: f32, cy: f32, half: f32, thickness: f32) f32 {
    const half_width = thickness / 2;
    return switch (id) {
        .file_modified => blk: {
            const frame = @abs(sdf.sdRoundedBox(px, py, cx - half * 0.86, cy - half * 0.66, half * 1.72, half * 1.50, half * 0.18)) - half_width;
            const seam = sdSegment(px, py, cx - half * 0.82, cy - half * 0.17, cx + half * 0.82, cy - half * 0.17, half_width);
            const l = sdSegment(px, py, cx - half * 0.42, cy - half * 0.9, cx - half * 0.42, cy - half * 0.43, half_width);
            const r = sdSegment(px, py, cx + half * 0.42, cy - half * 0.9, cx + half * 0.42, cy - half * 0.43, half_width);
            break :blk @min(frame, seam, l, r);
        },
        .file_size => blk: {
            const stem = sdSegment(px, py, cx, cy - half * 0.88, cx, cy + half * 0.74, half_width);
            const base = sdSegment(px, py, cx - half * 0.48, cy + half * 0.74, cx + half * 0.48, cy + half * 0.74, half_width);
            const beam = sdSegment(px, py, cx - half * 0.82, cy - half * 0.53, cx + half * 0.82, cy - half * 0.53, half_width);
            var pans: f32 = std.math.inf(f32);
            for ([_]f32{ -1, 1 }) |side| {
                const x = cx + side * half * 0.56;
                const left = x - half * 0.33;
                const right = x + half * 0.33;
                const top = cy - half * 0.48;
                const bottom = cy + half * 0.28;
                pans = @min(pans, sdSegment(px, py, left, bottom, x, top, half_width), sdSegment(px, py, x, top, right, bottom, half_width), sdSegment(px, py, left, bottom, right, bottom, half_width));
            }
            break :blk @min(stem, base, beam, pans);
        },
        .more => @min(sdCircle(px, py, cx, cy - half, half_width), @min(sdCircle(px, py, cx, cy, half_width), sdCircle(px, py, cx, cy + half, half_width))),
        .checkmark => @min(
            sdSegment(px, py, cx - half, cy + half * 0.1, cx - half * 0.25, cy + half * 0.6, half_width),
            sdSegment(px, py, cx - half * 0.25, cy + half * 0.6, cx + half, cy - half * 0.6, half_width),
        ),
        .close => @min(
            sdSegment(px, py, cx - half, cy - half, cx + half, cy + half, half_width),
            sdSegment(px, py, cx - half, cy + half, cx + half, cy - half, half_width),
        ),
        .chevron_down => @min(
            sdSegment(px, py, cx - half, cy - half * 0.3, cx, cy + half * 0.5, half_width),
            sdSegment(px, py, cx, cy + half * 0.5, cx + half, cy - half * 0.3, half_width),
        ),
        .chevron_left => @min(
            sdSegment(px, py, cx + half * 0.3, cy - half, cx - half * 0.5, cy, half_width),
            sdSegment(px, py, cx - half * 0.5, cy, cx + half * 0.3, cy + half, half_width),
        ),
        .camera => blk: {
            const body = sdRoundedBoxCentered(px, py, cx, cy + half * 0.08, half * 1.08, half * 0.78, half * 0.16);
            const finder = sdRoundedBoxCentered(px, py, cx, cy - half * 0.74, half * 0.40, half * 0.23, half * 0.10);
            const lens = sdCircle(px, py, cx, cy + half * 0.08, half * 0.43);
            break :blk @max(@min(body, finder), -lens);
        },
        .video_camera => blk: {
            const body = sdRoundedBoxCentered(px, py, cx - half * 0.30, cy, half * 0.80, half * 0.72, half * 0.16);
            const lens = sdf.sdQuad(px, py, cx + half * 0.27, cy - half * 0.28, cx + half * 1.08, cy - half * 0.74, cx + half * 1.08, cy + half * 0.74, cx + half * 0.27, cy + half * 0.28);
            break :blk @min(body, lens);
        },
        .region => blk: {
            // Corner brackets a third of the side long.
            const arm = half * 0.66;
            var distance: f32 = std.math.floatMax(f32);
            for ([_]f32{ -1, 1 }) |sx| for ([_]f32{ -1, 1 }) |sy| {
                const x0 = cx + sx * half;
                const y0 = cy + sy * half;
                distance = @min(distance, sdSegment(px, py, x0, y0, x0 - sx * arm, y0, half_width));
                distance = @min(distance, sdSegment(px, py, x0, y0, x0, y0 - sy * arm, half_width));
            };
            break :blk distance;
        },
        .chevron_right => @min(
            sdSegment(px, py, cx - half * 0.3, cy - half, cx + half * 0.5, cy, half_width),
            sdSegment(px, py, cx + half * 0.5, cy, cx - half * 0.3, cy + half, half_width),
        ),
        .chevron_up => @min(
            sdSegment(px, py, cx - half, cy + half * 0.3, cx, cy - half * 0.5, half_width),
            sdSegment(px, py, cx, cy - half * 0.5, cx + half, cy + half * 0.3, half_width),
        ),
        .play => sdf.sdQuad(px, py, cx - half * 0.65, cy - half, cx + half, cy, cx - half * 0.65, cy + half, cx - half * 0.65, cy),
        // `.play` rotated a quarter turn: same degenerate quad, tip at the top.
        .caret_up => sdf.sdQuad(px, py, cx - half, cy + half * 0.65, cx, cy - half, cx + half, cy + half * 0.65, cx, cy + half * 0.65),
        .skip_next => @min(
            sdf.sdQuad(px, py, cx - half * 0.9, cy - half * 0.9, cx + half * 0.45, cy, cx - half * 0.9, cy + half * 0.9, cx - half * 0.9, cy),
            sdBox(px, py, cx + half * 0.72, cy, half * 0.18, half * 0.9),
        ),
        .skip_previous => @min(
            sdf.sdQuad(px, py, cx + half * 0.9, cy - half * 0.9, cx - half * 0.45, cy, cx + half * 0.9, cy + half * 0.9, cx + half * 0.9, cy),
            sdBox(px, py, cx - half * 0.72, cy, half * 0.18, half * 0.9),
        ),
        .stop => sdRoundedBoxCentered(px, py, cx, cy, half * 0.75, half * 0.75, half * 0.15),
        .captions => blk: {
            const w = half * 1.55;
            const frame = @abs(sdRoundedBoxCentered(px, py, cx, cy, w, w * 0.70, w * 0.16)) - half_width * 0.65;
            // Two open rings form the CC mark inside the frame.
            const dx = px - cx + (if (px < cx) w * 0.37 else -w * 0.37);
            const dy = py - cy;
            const ring = @abs(@sqrt(dx * dx + dy * dy) - w * 0.23) - half_width * 0.57;
            break :blk @min(frame, @max(ring, dx - @abs(dy)));
        },
        .pause => @min(sdBox(px, py, cx - half * 0.45, cy, half * 0.22, half), sdBox(px, py, cx + half * 0.45, cy, half * 0.22, half)),
        .minimize => sdSegment(px, py, cx - half, cy, cx + half, cy, half_width),
        .drag_handle => @min(
            sdSegment(px, py, cx - half, cy - half * 0.7, cx + half, cy - half * 0.7, half_width),
            @min(
                sdSegment(px, py, cx - half, cy, cx + half, cy, half_width),
                sdSegment(px, py, cx - half, cy + half * 0.7, cx + half, cy + half * 0.7, half_width),
            ),
        ),
        .plus => @min(
            sdSegment(px, py, cx - half, cy, cx + half, cy, half_width),
            sdSegment(px, py, cx, cy - half, cx, cy + half, half_width),
        ),
        // Bundled open.svg is preferred; this matching vector fallback
        // remains an arrow leaving a square if the icon cache is unavailable.
        .open => blk: {
            const left = cx - half * 0.83;
            const right = cx + half * 0.65;
            const top = cy - half * 0.65;
            const bottom = cy + half * 0.83;
            const edge = @min(sdSegment(px, py, left, top, left, bottom, half_width),
                sdSegment(px, py, left, bottom, right, bottom, half_width),
                sdSegment(px, py, right, bottom, right, cy + half * 0.12, half_width),
                sdSegment(px, py, left, top, cx - half * 0.18, top, half_width));
            const arrow = @min(sdSegment(px, py, cx - half * 0.12, cy + half * 0.12, cx + half * 0.83, cy - half * 0.83, half_width),
                sdSegment(px, py, cx + half * 0.15, cy - half * 0.83, cx + half * 0.83, cy - half * 0.83, half_width),
                sdSegment(px, py, cx + half * 0.83, cy - half * 0.83, cx + half * 0.83, cy - half * 0.15, half_width));
            break :blk @min(edge, arrow);
        },
        .maximize => @max(sdBox(px, py, cx, cy, half, half), -sdBox(px, py, cx, cy, half - thickness, half - thickness)),
        // Speaker housing + cone + waves. Same silhouette as Taskbar.zig's
        // `volumeGlyphSd` (an independent SDF glyph set — this engine has
        // no shared primitives with the taskbar's own raster loop) but
        // through this function's px/py/cx/cy/half/thickness
        // parameterization rather than tile-local gx/gy.
        .volume_muted => blk: {
            const body = sdf.sdQuad(
                px,
                py,
                cx - half,
                cy - half * 0.4,
                cx + half * 0.3,
                cy - half * 0.95,
                cx + half * 0.3,
                cy + half * 0.95,
                cx - half,
                cy + half * 0.4,
            );
            const strike = sdSegment(px, py, cx - half, cy - half, cx + half, cy + half, half_width);
            break :blk @min(body, strike);
        },
        .volume_zero, .volume_low, .volume_medium, .volume => blk: {
            const body = sdf.sdQuad(px, py, cx - half, cy - half * 0.4, cx + half * 0.1, cy - half * 0.95, cx + half * 0.1, cy + half * 0.95, cx - half, cy + half * 0.4);
            const inner_radius: f32 = if (id == .volume_zero) 0.43 else 0.60;
            const inner_circle = sdCircle(px, py, cx, cy, half * inner_radius);
            const inner = if (id == .volume_medium) inner_circle else @abs(inner_circle) - half_width * 0.7;
            var distance = @min(body, @max(inner, cx + half * 0.30 - px));
            if (id == .volume_medium or id == .volume) {
                const outer_radius: f32 = if (id == .volume_medium) 0.76 else 0.88;
                const outer = @abs(sdCircle(px, py, cx, cy, half * outer_radius)) - half_width * 0.7;
                distance = @min(distance, @max(outer, cx + half * 0.30 - px));
            }
            break :blk distance;
        },
        // Shared outline microphone and mute slash for Settings and the OSD.
        .mic_muted => @min(iconDistance(.mic_outline, px, py, cx, cy, half, thickness), sdSegment(px, py, cx - half, cy - half, cx + half, cy + half, half_width)),
        .mic_outline => blk: {
            const capsule = @abs(sdf.sdRoundedBox(px, py, cx - half * 0.3, cy - half * 0.9, half * 0.6, half * 1.2, half * 0.3)) - half_width;
            const ring = @abs(sdCircle(px, py, cx, cy + half * 0.05, half * 0.58)) - half_width;
            const arc = @max(ring, cy - half * 0.05 - py);
            const stand = sdSegment(px, py, cx, cy + half * 0.62, cx, cy + half, half_width);
            const base = sdSegment(px, py, cx - half * 0.35, cy + half, cx + half * 0.35, cy + half, half_width);
            break :blk @min(capsule, @min(arc, @min(stand, base)));
        },
        .caps_lock => blk: {
            const arrow = @min(sdSegment(px, py, cx - half * 0.7, cy, cx, cy - half * 0.7, half_width * 0.6), sdSegment(px, py, cx, cy - half * 0.7, cx + half * 0.7, cy, half_width * 0.6));
            const stem = sdSegment(px, py, cx, cy - half * 0.5, cx, cy + half * 0.35, half_width * 0.6);
            const base = sdSegment(px, py, cx - half * 0.55, cy + half * 0.75, cx + half * 0.55, cy + half * 0.75, half_width * 0.6);
            break :blk @min(arrow, @min(stem, base));
        },
        .brightness => blk: {
            var distance = @abs(sdCircle(px, py, cx, cy, half * 0.4)) - half_width * 0.5;
            for (0..8) |i| {
                const angle = @as(f32, @floatFromInt(i)) * std.math.pi / 4;
                const dx = @cos(angle);
                const dy = @sin(angle);
                distance = @min(distance, sdSegment(px, py, cx + dx * half * 0.7, cy + dy * half * 0.7, cx + dx * half, cy + dy * half, half_width * 0.5));
            }
            break :blk distance;
        },
        .mic => blk: {
            const capsule = sdf.sdRoundedBox(px, py, cx - half * 0.3, cy - half * 0.9, half * 0.6, half * 1.1, half * 0.3);
            const stand = sdSegment(px, py, cx, cy + half * 0.3, cx, cy + half * 0.9, half_width);
            const base = sdSegment(px, py, cx - half * 0.4, cy + half * 0.9, cx + half * 0.4, cy + half * 0.9, half_width);
            break :blk @min(capsule, @min(stand, base));
        },
        .grid => blk: {
            const step = half * 0.45;
            const dot_r = thickness * 0.85;
            const first_dot = sdCircle(px, py, cx - step, cy - step, dot_r);
            const second_dot = sdCircle(px, py, cx + step, cy - step, dot_r);
            const third_dot = sdCircle(px, py, cx - step, cy + step, dot_r);
            const fourth_dot = sdCircle(px, py, cx + step, cy + step, dot_r);
            break :blk @min(@min(first_dot, second_dot), @min(third_dot, fourth_dot));
        },
        .search => @min(
            @abs(sdCircle(px, py, cx - half * 0.2, cy - half * 0.2, half * 0.65)) - half_width,
            sdSegment(px, py, cx + half * 0.28, cy + half * 0.28, cx + half, cy + half, half_width),
        ),
        // Power-menu glyphs (start menu footer button + power_menu.zig's
        // action tiles). Each is built by carving a notch out of a ring or
        // box with `@max(shape, -cutter)` — the same boolean-subtract trick
        // used below for `.maximize` — since this glyph set has no analytic
        // arc primitive.
        .power => blk: {
            const ring = @abs(sdCircle(px, py, cx, cy + half * 0.08, half * 0.62)) - half_width;
            const gap = sdBox(px, py, cx, cy - half * 0.5, half * 0.24, half * 0.3);
            const bar = sdSegment(px, py, cx, cy - half * 0.95, cx, cy - half * 0.05, half_width);
            break :blk @min(@max(ring, -gap), bar);
        },
        .clock, .hourglass, .stopwatch, .divide, .cpu, .ram => 1000, // Embedded SVG; no procedural fallback.
        .power_saver, .power_balanced, .power_performance => blk: {
            // Upper three quarters of a ring, open at the bottom, with a
            // needle from the hub.
            const hub_y = cy + half * 0.2;
            const radius = half * 1.15;
            const ring = @abs(sdCircle(px, py, cx, hub_y, radius)) - half_width;
            const dial = @max(ring, -sdBox(px, py, cx, hub_y + radius, radius * 0.72, radius));
            const angle: f32 = switch (id) {
                .power_saver => -0.75 * std.math.pi,
                .power_balanced => -0.5 * std.math.pi,
                else => -0.25 * std.math.pi,
            };
            const needle = sdSegment(px, py, cx, hub_y, cx + @cos(angle) * radius * 0.62, hub_y + @sin(angle) * radius * 0.62, half_width);
            break :blk @min(dial, @min(needle, sdCircle(px, py, cx, hub_y, half_width * 1.6)));
        },
        .@"suspend" => blk: {
            const moon_radius = half * 0.65;
            const outer = sdCircle(px, py, cx - moon_radius * 0.1, cy, moon_radius);
            const cutout = sdCircle(px, py, cx + moon_radius * 0.35, cy - moon_radius * 0.25, moon_radius * 0.85);
            break :blk @max(outer, -cutout);
        },
        .lock => blk: {
            const shackle_cy = cy - half * 0.26;
            const shackle = @abs(sdCircle(px, py, cx, shackle_cy, half * 0.38)) - half_width;
            const shackle_cut = sdBox(px, py, cx, shackle_cy + half * 0.55, half * 0.55, half * 0.45);
            const shackle_open = @max(shackle, -shackle_cut);
            const body = sdRoundedBoxCentered(px, py, cx, cy + half * 0.34, half * 1.05, half * 0.72, half * 0.16);
            const keyhole = sdCircle(px, py, cx, cy + half * 0.32, half_width * 0.9);
            break :blk @min(shackle_open, @max(body, -keyhole));
        },
        .logout => blk: {
            const frame_cx = cx - half * 0.32;
            const frame = @abs(sdRoundedBoxCentered(px, py, frame_cx, cy, half * 0.4, half * 0.6, half * 0.12)) - half_width;
            const gap = sdBox(px, py, frame_cx + half * 0.4, cy, half * 0.22, half * 0.34);
            const frame_open = @max(frame, -gap);
            const shaft = sdSegment(px, py, cx - half * 0.28, cy, cx + half * 0.5, cy, half_width);
            // A filled triangle reads as a crisp arrowhead at this stroke
            // weight; two thin segments (tried first) blurred into a blob.
            const arrow = sdf.sdQuad(
                px,
                py,
                cx + half * 0.95,
                cy,
                cx + half * 0.42,
                cy - half * 0.38,
                cx + half * 0.42,
                cy + half * 0.38,
                cx + half * 0.42,
                cy + half * 0.38,
            );
            break :blk @min(frame_open, @min(shaft, arrow));
        },
        // Restart glyph: an open ring read as a clockwise arrow — a small
        // notch (same proportions as `.power`'s gap; a bigger cutter reads
        // as "chunk missing" rather than "open ring") plugged by a filled
        // triangle tangent to the circle. Restarting the compositor itself
        // (see power_menu.zig) reuses the same ring with a small center dot
        // standing in for "the shell/window", rather than a second pictogram.
        .reboot, .restart_shell => blk: {
            const ring = @abs(sdCircle(px, py, cx, cy, half * 0.6)) - half_width;
            const diag: f32 = 0.7071;
            // Unit radial direction (center -> notch, at the upper-right)
            // and its perpendicular (tangent to the ring there).
            const radial_x = diag;
            const radial_y = -diag;
            const tangent_x = diag;
            const tangent_y = diag;
            const gap_cx = cx + half * 0.6 * radial_x;
            const gap_cy = cy + half * 0.6 * radial_y;
            const gap = sdBoxRot(px, py, gap_cx, gap_cy, half * 0.16, half * 0.16, diag, diag);
            const ring_open = @max(ring, -gap);
            // Triangle base spans the ring's radial thickness at the notch;
            // the tip points tangentially, so the open ring reads as one
            // continuous curved arrow rather than a ring plus a separate spike.
            const arrow_len = half * 0.5;
            const arrow_w = half * 0.3;
            const arrow = sdf.sdQuad(
                px,
                py,
                gap_cx + tangent_x * arrow_len,
                gap_cy + tangent_y * arrow_len,
                gap_cx + radial_x * arrow_w,
                gap_cy + radial_y * arrow_w,
                gap_cx - radial_x * arrow_w,
                gap_cy - radial_y * arrow_w,
                gap_cx - radial_x * arrow_w,
                gap_cy - radial_y * arrow_w,
            );
            const base = @min(ring_open, arrow);
            break :blk if (id == .restart_shell) @min(base, sdCircle(px, py, cx, cy, half * 0.24)) else base;
        },
        .git_branch, .home, .generic, .folder, .document, .terminal, .settings, .keyboard, .edit, .browser, .wifi, .ethernet, .globe, .mouse, .touchpad, .trackball, .display, .music, .headphones, .bluetooth, .battery, .notification, .eye, .eye_off, .refresh, .cut, .copy, .paste, .trash, .trash_can, .trash_can_full, .view_grid, .view_list, .sort, .filter, .zoom_in, .zoom_out, .rotate, .crop, .undo, .save, .fit, .print, .usb_stick, .drive, .eject, .users, .squares, .shield, .desktop_canvas, .desktop_tiles, .desktop_scroll, .pin, .pin_off, .sticky_note, .layers, .repeat, .repeat_one => sdCircle(px, py, cx, cy, half * 0.6),
    };
}

pub fn sdSegment(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32, half_thickness: f32) f32 {
    const pax = px - ax;
    const pay = py - ay;
    const bax = bx - ax;
    const bay = by - ay;
    const denom = bax * bax + bay * bay;
    const h = if (denom > 0) std.math.clamp((pax * bax + pay * bay) / denom, 0, 1) else 0;
    const dx = pax - bax * h;
    const dy = pay - bay * h;
    return @sqrt(dx * dx + dy * dy) - half_thickness;
}

pub fn sdCircle(px: f32, py: f32, cx: f32, cy: f32, radius: f32) f32 {
    const dx = px - cx;
    const dy = py - cy;
    return @sqrt(dx * dx + dy * dy) - radius;
}

pub fn sdBox(px: f32, py: f32, cx: f32, cy: f32, half_w: f32, half_h: f32) f32 {
    const qx = @abs(px - cx) - half_w;
    const qy = @abs(py - cy) - half_h;
    const ox = @max(qx, 0);
    const oy = @max(qy, 0);
    return @min(@max(qx, qy), 0) + @sqrt(ox * ox + oy * oy);
}

// `sdf.sdRoundedBox` takes a top-left corner; the icon glyphs above all
// work in center + half-extent terms like `sdBox`, so this just re-centers.
pub fn sdRoundedBoxCentered(px: f32, py: f32, cx: f32, cy: f32, half_w: f32, half_h: f32, radius: f32) f32 {
    return sdf.sdRoundedBox(px, py, cx - half_w, cy - half_h, half_w * 2, half_h * 2, radius);
}

// `sdBox` rotated about its own center — used to carve an angled notch out
// of a ring (the `.reboot`/`.restart_shell` glyphs' gap), which an
// axis-aligned cutter can't reach.
pub fn sdBoxRot(px: f32, py: f32, cx: f32, cy: f32, half_w: f32, half_h: f32, cos_a: f32, sin_a: f32) f32 {
    const dx = px - cx;
    const dy = py - cy;
    const rx = cos_a * dx + sin_a * dy;
    const ry = -sin_a * dx + cos_a * dy;
    const qx = @abs(rx) - half_w;
    const qy = @abs(ry) - half_h;
    const ox = @max(qx, 0);
    const oy = @max(qy, 0);
    return @min(@max(qx, qy), 0) + @sqrt(ox * ox + oy * oy);
}

test "open fallback is a northeast arrow leaving a hollow square, not a filled dot" {
    const t = std.testing;
    try t.expect(iconDistance(.open, -8.3, 8.3, 0, 0, 10, 1.4) < 0);
    try t.expect(iconDistance(.open, 8.3, -8.3, 0, 0, 10, 1.4) < 0);
    try t.expect(iconDistance(.open, -3, 3, 0, 0, 10, 1.4) > 0);
}
