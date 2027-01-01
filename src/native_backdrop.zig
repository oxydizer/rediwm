//! A blurred backdrop: what is drawn below a view, blurred, shows through its
//! rounded box. Policy and geometry for both renderers. Classic's numbers and
//! shaders (`scene_pass_backdrop.c`); pixman has none, as in Classic.
const std = @import("std");
const c = @import("native_scene");
const rect = @import("native_damage_rect.zig");
const Box = c.struct_rediwm_snap;
const Draw = c.struct_scene_draw;
const Server = c.struct_server;
pub const Backdrop = c.struct_native_backdrop;

/// The blur shader reads this many texels to each side.
const taps = 24;

/// Whether the running renderer can blur. A surface that relies on it paints
/// its solid background while this is false.
pub export fn backdrop_supported(server: *const Server) bool {
    if (@hasDecl(c, "gpu_backdrops")) return server.graphics != null and c.gpu_backdrops(server.graphics);
    return false;
}

/// `wanted` is in logical pixels, the result in the output's.
pub fn physical(server: *const Server, wanted: Backdrop, head: *const c.struct_output_head) Backdrop {
    if (wanted.sigma <= 0 or head.box.width <= 0 or !backdrop_supported(server)) return .{};
    const scale = @as(f32, @floatFromInt(head.pixels.width)) / @as(f32, @floatFromInt(head.box.width));
    return .{ .sigma = wanted.sigma * scale, .saturation = wanted.saturation, .radius = wanted.radius * scale };
}

/// The pixels a blur behind `target` is made of.
pub fn region(target: Box, backdrop: Backdrop) Box {
    const reach: i32 = @intFromFloat(@min(taps, @ceil(3 * backdrop.sigma)));
    return .{ .x = target.x - reach, .y = target.y - reach, .width = target.width + 2 * reach, .height = target.height + 2 * reach };
}

fn intersect(a: Box, b: Box) Box {
    var part = rect.local(a, b);
    if (part.width == 0) return .{};
    part.x += a.x;
    part.y += a.y;
    return part;
}

/// `area` with every blur it touches. A blur can only be taken from pixels
/// that hold nothing but what is below it, so all it reads is drawn again.
/// `head`: only its draws, with `area` in its pixels.
pub fn expand(server: *const Server, area: Box, head: ?*const c.struct_output_head) Box {
    var result = area;
    const count = server.draws.size / @sizeOf(Draw);
    if (count == 0 or area.width == 0) return result;
    const draws = @as([*]const Draw, @ptrCast(@alignCast(server.draws.data)))[0..count];
    var grown = true;
    while (grown) {
        grown = false;
        for (draws) |*draw| {
            if (draw.backdrop.sigma <= 0) continue;
            const output = &server.heads[draw.head];
            var reads = intersect(output.pixels, region(draw.target, draw.backdrop));
            if (head) |only| {
                if (only != output) continue;
                reads.x -= output.pixels.x;
                reads.y -= output.pixels.y;
            } else reads = intersect(.{ .width = c.pixman_image_get_width(server.output), .height = c.pixman_image_get_height(server.output) }, reads);
            const shared = rect.local(reads, result);
            if (shared.width == 0 or (shared.width == reads.width and shared.height == reads.height)) continue;
            rect.include(&result, reads);
            grown = true;
        }
    }
    return result;
}

/// One blur in a frame of `frame` pixels, whose own origin is `origin`.
pub const Plan = struct {
    /// The blurred picture's place and size.
    region: Box,
    /// The part of it that exists: its output's edge is repeated beyond.
    valid: Box,

    pub fn init(server: *const Server, draw: *const Draw, origin: Box, frame: Box) ?Plan {
        const output = server.heads[draw.head].pixels;
        const bounds = intersect(.{ .x = output.x - origin.x, .y = output.y - origin.y, .width = output.width, .height = output.height }, .{ .width = frame.width, .height = frame.height });
        const wanted = region(draw.target, draw.backdrop);
        const valid = intersect(bounds, wanted);
        return if (valid.width == 0) null else .{ .region = wanted, .valid = valid };
    }

    /// Texel centers that may be read, in a texture where the valid part
    /// starts at `x`, `y`.
    pub fn limits(self: Plan, x: i32, y: i32, width: i32, height: i32, whole_rows: bool) [4]f32 {
        const w = number(width);
        const h = number(height);
        const left: i32 = if (whole_rows) 0 else x;
        const right: i32 = if (whole_rows) self.region.width else x + self.valid.width;
        return .{ (number(left) + 0.5) / w, (number(y) + 0.5) / h, (number(right) - 0.5) / w, (number(y + self.valid.height) - 0.5) / h };
    }
};

pub fn number(value: i32) f32 {
    return @floatFromInt(value);
}

test "a change inside a blur's reach redraws all it reads, and one outside nothing more" {
    var draws = [_]Draw{ .{ .target = .{ .width = 400, .height = 300 } }, .{ .target = .{ .x = 100, .y = 100, .width = 60, .height = 40 }, .backdrop = .{ .sigma = 24 } } };
    var server: Server = .{ .head_count = 1 };
    server.heads[0].pixels = .{ .width = 400, .height = 300 };
    server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 400, 300, null, 0).?;
    defer _ = c.pixman_image_unref(server.output);
    server.draws = .{ .data = &draws, .size = @sizeOf(@TypeOf(draws)), .alloc = @sizeOf(@TypeOf(draws)) };
    const all: Box = .{ .x = 76, .y = 76, .width = 108, .height = 88 };
    const far: Box = .{ .x = 0, .y = 0, .width = 76, .height = 300 };
    try std.testing.expectEqualDeep(far, expand(&server, far, null));
    try std.testing.expectEqualDeep(all, expand(&server, .{ .x = 183, .y = 163, .width = 1, .height = 1 }, null));
    try std.testing.expectEqualDeep(Box{}, expand(&server, .{}, null));
    // Two that touch are taken together, and the output's edge cuts them off.
    draws[0] = .{ .target = .{ .x = 0, .y = 90, .width = 60, .height = 20 }, .backdrop = .{ .sigma = 1 } };
    draws[1].target.x = 80;
    try std.testing.expectEqualDeep(Box{ .x = 0, .y = 76, .width = 164, .height = 88 }, expand(&server, .{ .x = 10, .y = 95, .width = 1, .height = 1 }, null));
}

test "a second display's blur is planned in its own pixels and stops at its edge" {
    var server: Server = .{ .head_count = 2 };
    server.heads[1].pixels = .{ .x = 400, .width = 300, .height = 200 };
    // The frame of that display alone, with its draws already moved into it.
    const draw: Draw = .{ .head = 1, .target = .{ .x = 10, .y = 90, .width = 60, .height = 40 }, .backdrop = .{ .sigma = 24 } };
    const plan = Plan.init(&server, &draw, server.heads[1].pixels, server.heads[1].pixels).?;
    try std.testing.expectEqualDeep(Box{ .x = -14, .y = 66, .width = 108, .height = 88 }, plan.region);
    try std.testing.expectEqualDeep(Box{ .x = 0, .y = 66, .width = 94, .height = 88 }, plan.valid);
    // The same blur in one frame of all displays reads nothing of the first.
    var shared = draw;
    shared.target.x += 400;
    try std.testing.expectEqualDeep(Box{ .x = 400, .y = 66, .width = 94, .height = 88 }, Plan.init(&server, &shared, .{}, .{ .width = 700, .height = 300 }).?.valid);
}
