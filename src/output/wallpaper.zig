//! Output wallpaper.

const std = @import("std");
const wl = @import("wayland").server.wl;
const pixman = @import("pixman");
const anim = @import("ui").anim;
const scene = @import("../scene_outputs.zig");
const Output = @import("../Output.zig");
const wlr = @import("wlroots");
const Wallpaper = @import("../server/wallpaper.zig").Wallpaper;
const log = std.log.scoped(.output);

// Scales the wallpaper to cover the output, cropping the overhanging axis
// so the image keeps its aspect ratio on any screen shape.
pub fn replaceWallpaper(output: *Output, image: Wallpaper) void {
    stopFog(output);
    output.wallpaper_fog = .{};
    if (output.wallpaper) |node| node.node.destroy();
    output.wallpaper = output.server.background_tree.createSceneBuffer(null) catch |err| blk: {
        log.err("replaceWallpaper: could not create wallpaper node: {}", .{err});
        break :blk null;
    };
    if (output.wallpaper) |node| {
        node.setBuffer(image.buffer);
        node.setFilterMode(.bilinear);
    }
    output.syncWallpaper();
    output.wlr_output.scheduleFrame();
}

pub fn syncWallpaper(output: *Output) void {
    const node = output.wallpaper orelse return;
    const image = output.server.wallpaper orelse return;

    var box: wlr.Box = undefined;
    output.server.output_layout.getBox(output.wlr_output, &box);
    if (box.width <= 0 or box.height <= 0) return;

    image.attachCover(node, box);
    if (image.arctic_fog) if (output.server.scene_outputs.get(output.wlr_output)) |scene_output| {
        // Keep animation damage and frame requests on this output.
        if (!@import("../projection.zig").setTreeOutput(&node.node, output))
            log.warn("could not scope wallpaper damage to {s}", .{output.wlr_output.name});
        scene_output.setWallpaperFog(&node.node, &output.wallpaper_fog.draw);
    };
}

const frame_interval_ms = 67;
const drift_period_ms = 720_000;
const wake_response_ms = 340.0;
const wake_lookahead_ms = 300.0;
const wake_center_below_pointer = 85;
const wake_displacement_limit = 0.045;

pub const Fog = struct {
    waves: [scene.WallpaperFog.wave_count]?Wave = @splat(null),
    draw: scene.WallpaperFog = .{},
    phase_ms: i64 = 0,
    last_step_ms: ?i64 = null,
    drag_sample: ?[2]f32 = null,
    timer: ?*wl.EventSource = null,
};

pub fn stopFog(output: *Output) void {
    if (output.wallpaper_fog.timer) |timer| timer.remove();
    output.wallpaper_fog.timer = null;
    if (output.server.scene_outputs.get(output.wlr_output)) |scene_output| {
        scene_output.setWallpaperFog(null, null);
    }
}

fn fogMotion(output: *Output) bool {
    return output.isAvailable() and output.server.locker == null and
        output.server.world.panorama.output != output and anim.enabled() and !anim.reducedMotion();
}

pub fn tickFog(output: *Output, scene_output: *scene.SceneOutput, now_ms: i64) void {
    const image = output.server.wallpaper orelse return;
    const node = output.wallpaper orelse return;
    if (!image.arctic_fog) return;
    const fog = &output.wallpaper_fog;
    const previous = fog.draw;
    if (fogMotion(output) and scene_output.wallpaperFogVisible()) {
        const last_step = fog.last_step_ms orelse now_ms;
        const elapsed_ms = now_ms - last_step;
        if (elapsed_ms >= frame_interval_ms) {
            const delta_ms = @min(elapsed_ms, 250);
            fog.phase_ms = @mod(fog.phase_ms + delta_ms, drift_period_ms);
            fog.draw.phase = @as(f32, @floatFromInt(fog.phase_ms)) / drift_period_ms;
            updateWake(output, image, node.src_box, fog, @floatFromInt(delta_ms));
        } else if (fog.last_step_ms != null and elapsed_ms >= 0) return;
        fog.last_step_ms = now_ms;
    } else {
        fog.last_step_ms = null;
        fog.drag_sample = null;
        fog.draw.displacement = .{ 0, 0 };
    }
    if (std.meta.eql(previous, fog.draw)) return;

    scene_output.setWallpaperFog(&node.node, &fog.draw);
    // The shader changes only the lower half of the source image. The
    // projection maps it through the wallpaper crop and attributes it to
    // this leaf, including for glass that samples the wallpaper.
    const top = @divFloor(image.height(), 2);
    var damage: pixman.Region32 = undefined;
    damage.initRect(0, top, @intCast(image.width()), @intCast(image.height() - top));
    defer damage.deinit();
    output.server.world.projection.damageBuffer(node, &damage);
}

fn updateWake(output: *Output, image: Wallpaper, crop: wlr.FBox, fog: *Fog, delta_ms: f32) void {
    const input = &output.server.input;
    const box = output.cached_box;
    const x = input.cursor.x - @as(f64, @floatFromInt(box.x));
    const y = input.cursor.y - @as(f64, @floatFromInt(box.y));
    const running = input.cursor_mode == .move and input.grabbed_toplevel != null and
        box.width > 0 and box.height > 0 and x >= 0 and y >= 0 and
        x < @as(f64, @floatFromInt(box.width)) and y < @as(f64, @floatFromInt(box.height));

    const response = 1 - @exp(-delta_ms / wake_response_ms);
    var target: [2]f32 = .{ 0, 0 };
    if (running) {
        const output_width: f64 = @floatFromInt(box.width);
        const output_height: f64 = @floatFromInt(box.height);
        const image_width: f64 = @floatFromInt(image.width());
        const image_height: f64 = @floatFromInt(image.height());
        const point: [2]f32 = .{
            @floatCast((crop.x + crop.width * x / output_width) / image_width),
            @floatCast((crop.y + crop.height * (y + wake_center_below_pointer) / output_height) / image_height),
        };
        if (fog.drag_sample) |last| {
            for (0..2) |axis| {
                const shift = (point[axis] - last[axis]) * wake_lookahead_ms / delta_ms;
                target[axis] = std.math.clamp(shift, -wake_displacement_limit, wake_displacement_limit);
            }
        } else if (@abs(fog.draw.displacement[0]) + @abs(fog.draw.displacement[1]) < 0.001) {
            fog.draw.center = point;
        }
        for (0..2) |axis| fog.draw.center[axis] += (point[axis] - fog.draw.center[axis]) * response;
        fog.drag_sample = point;
    } else fog.drag_sample = null;
    for (0..2) |axis| fog.draw.displacement[axis] += (target[axis] - fog.draw.displacement[axis]) * response;
}

pub fn armFog(output: *Output, scene_output: *scene.SceneOutput, now_ms: i64) void {
    if (output.server.wallpaper == null or !output.server.wallpaper.?.arctic_fog) return;
    const fog = &output.wallpaper_fog;
    if (!scene_output.wallpaperFogVisible() or !fogMotion(output) or anim.clockOverridden()) {
        if (fog.timer) |timer| timer.remove();
        fog.timer = null;
        return;
    }
    const timer = fog.timer orelse blk: {
        const source = output.server.wl_server.getEventLoop().addTimer(*Output, wakeFog, output) catch return;
        fog.timer = source;
        break :blk source;
    };
    if (fog.last_step_ms == null) fog.last_step_ms = now_ms;
    const delay = frame_interval_ms - std.math.clamp(now_ms - fog.last_step_ms.?, 0, frame_interval_ms - 1);
    timer.timerUpdate(@intCast(delay)) catch {};
}

fn wakeFog(output: *Output) c_int {
    if (fogMotion(output)) output.wlr_output.scheduleFrame();
    return 0;
}

const wave_duration_ms = 1300;
const wave_travel = 152;
const wave_band = 66;

pub const Wave = struct {
    start: i64,
    x: f64,
    y: f64,
    half_width: f64,
    half_height: f64,
    radius: f64,
    strength: f32,
};

pub fn ripple(output: *Output, frame: Wave) void {
    const box = output.cached_box;
    const fog = &output.wallpaper_fog;
    if (output.wallpaper == null or !fogMotion(output) or box.width <= 0 or box.height <= 0) return;
    var wave = frame;
    wave.x -= @floatFromInt(box.x);
    wave.y -= @floatFromInt(box.y);
    const reach_x = wave.half_width + wave_travel + wave_band;
    const reach_y = wave.half_height + wave_travel + wave_band;
    if (wave.x < -reach_x or wave.y < -reach_y or wave.x > @as(f64, @floatFromInt(box.width)) + reach_x or
        wave.y > @as(f64, @floatFromInt(box.height)) + reach_y) return;
    if (fog.waves[0]) |last| {
        const elapsed = @as(f32, @floatFromInt(wave.start - last.start)) * anim.speed();
        if (elapsed >= 0 and elapsed < wave_duration_ms / fog.waves.len) return;
    }
    std.mem.copyBackwards(?Wave, fog.waves[1..], fog.waves[0 .. fog.waves.len - 1]);
    fog.waves[0] = wave;
    output.wlr_output.scheduleFrame();
}

pub fn tickWater(output: *Output, scene_output: *scene.SceneOutput, now: i64) bool {
    const fog = &output.wallpaper_fog;
    if (fog.waves[0] == null and fog.draw.extent[0] == 0) return false;
    const image = output.server.wallpaper orelse return false;
    const node = output.wallpaper orelse return false;
    const crop = node.src_box;
    const box = output.cached_box;
    const previous = fog.draw;
    fog.draw.ripples = @splat(@splat(0));
    fog.draw.wave_frames = @splat(@splat(0));
    fog.draw.extent = .{ 0, 0 };
    const width: f64 = @floatFromInt(image.width());
    const height: f64 = @floatFromInt(image.height());
    if (output.server.config.compositor.underwater and fogMotion(output) and anim.speed() > 0 and crop.width > 0 and crop.height > 0 and box.width > 0 and box.height > 0) {
        const sx = crop.width / @as(f64, @floatFromInt(box.width));
        const sy = crop.height / @as(f64, @floatFromInt(box.height));
        for (&fog.waves, &fog.draw.ripples, &fog.draw.wave_frames) |*slot, *packet, *frame| {
            const wave = slot.* orelse continue;
            const age = @as(f32, @floatFromInt(now - wave.start)) * anim.speed() / wave_duration_ms;
            if (age >= 1 or age < 0) {
                slot.* = null;
                continue;
            }
            const amplitude = wave.strength * @min(1, age * 14) * (1 - age);
            packet.* = .{ @floatCast((crop.x + wave.x * sx) / width), @floatCast((crop.y + wave.y * sy) / height), age * wave_travel, amplitude };
            frame.* = .{ @floatCast(wave.half_width), @floatCast(wave.half_height), @floatCast(wave.radius), wave_band };
            fog.draw.wave_light = @import("ui").theme.global.relief_light;
            fog.draw.extent = .{ @floatCast(width / sx), @floatCast(height / sy) };
        }
    } else fog.waves = @splat(null);
    const active = fog.draw.extent[0] > 0;
    if (!image.arctic_fog) fog.draw.phase = -1;
    if (!std.meta.eql(previous, fog.draw)) {
        if (active or image.arctic_fog) scene_output.setWallpaperFog(&node.node, &fog.draw) else scene_output.setWallpaperFog(null, null);
        var damage: pixman.Region32 = undefined;
        damage.init();
        defer damage.deinit();
        for ([2]scene.WallpaperFog{ previous, fog.draw }) |state| {
            for (state.ripples, state.wave_frames) |wave, frame| {
                if (wave[3] == 0) continue;
                const reach = wave[2] + frame[3];
                const dx = (frame[0] + reach) * width / state.extent[0];
                const dy = (frame[1] + reach) * height / state.extent[1];
                _ = damage.unionRect(&damage, @intFromFloat(@floor(wave[0] * width - dx)), @intFromFloat(@floor(wave[1] * height - dy)), @intFromFloat(@ceil(2 * dx) + 2), @intFromFloat(@ceil(2 * dy) + 2));
            }
        }
        output.server.world.projection.damageBuffer(node, &damage);
    }
    return active;
}
