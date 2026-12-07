//! Hovering at an exposed output edge pans the canvas. Motion arms the frame
//! loop, which stops at the canvas boundary even if the pointer stays put.
const std = @import("std");
const ui = @import("ui");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const Output = @import("../Output.zig");
const Input = @import("../Input.zig");
const camera = @import("../camera.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const Boundary = @import("canvas_boundary.zig");
const Self = @This();

output: ?*Output = null,
last_ms: i64 = 0,
start_ms: i64 = 0,
left_held: bool = false,
contact: Direction = .{},
moving: bool = false,
arrow: Arrow = .{},
boundary_x: Boundary = .{},
boundary_y: Boundary = .{},

const Direction = struct {
    x: i32 = 0,
    y: i32 = 0,

    fn any(self: Direction) bool {
        return self.x != 0 or self.y != 0;
    }
};

const Arrow = struct {
    node: ?*sn.Buffer = null,
    key: ?Key = null,

    const Key = struct { direction: Direction, scale: f32, accent: [4]f32 };
    const size = 46;

    fn hide(self: *Arrow) void {
        if (self.node) |node| node.node.setEnabled(false);
    }

    fn place(self: *Arrow, output: *Output, toward: Direction, box: wlr.Box, phase: f32) !void {
        if (!toward.any()) return self.hide();
        const dx = toward.x;
        const dy = toward.y;
        const key = Key{
            .direction = toward,
            .scale = output.wlr_output.scale,
            .accent = ui.theme.shellPalette().accent,
        };
        if (self.node == null) {
            const node = try output.server.overlay_tree.createSceneBuffer(null);
            node.point_accepts_input = ignoreInput;
            node.setFilterMode(.bilinear);
            self.node = node;
        }
        const node = self.node.?;
        if (self.key == null or !std.meta.eql(self.key.?, key)) {
            const image = try PanelBuffer.createUnpooled(size, size, key.scale);
            defer image.base.drop();
            var renderer = ui.paint.Renderer.init(image.pixels, image.width, image.height, key.scale);
            const icon: ui.layout.IconId = if (dx < 0) .chevron_left else if (dx > 0) .chevron_right else if (dy < 0) .chevron_up else .chevron_down;
            const rotation = @as(f32, @floatFromInt(dx * dy)) * (std.math.pi / 4.0);
            const spacing: f32 = if (dx != 0 and dy != 0) 9 * std.math.sqrt1_2 else 9;
            for (0..3) |i| {
                const offset = (@as(f32, @floatFromInt(i)) - 1) * spacing;
                const x: f32 = 10 + @as(f32, @floatFromInt(dx)) * offset;
                const y: f32 = 10 + @as(f32, @floatFromInt(dy)) * offset;
                var accent = key.accent;
                accent[3] *= 0.6 + 0.2 * @as(f32, @floatFromInt(i));
                var halo = accent;
                halo[3] *= 0.16;
                renderer.drawIcon(x, y, 26, 26, .{ .id = icon, .rotation = rotation, .color = halo, .stroke_width = 8 });
                renderer.drawIcon(x, y, 26, 26, .{ .id = icon, .rotation = rotation, .color = accent, .stroke_width = 3 });
            }
            node.setBuffer(&image.base);
            node.setDestSize(size, size);
            self.key = key;
        }
        const cursor = output.server.input.cursor;
        const inset: i32 = @intFromFloat(@round(5 - 3 * phase));
        const x = if (dx < 0) box.x + inset else if (dx > 0) box.x + box.width - size - inset else @as(i32, @intFromFloat(cursor.x)) - size / 2;
        const y = if (dy < 0) box.y + inset else if (dy > 0) box.y + box.height - size - inset else @as(i32, @intFromFloat(cursor.y)) - size / 2;
        node.node.setPosition(std.math.clamp(x, box.x, box.x + @max(0, box.width - size)), std.math.clamp(y, box.y, box.y + @max(0, box.height - size)));
        node.setOpacity(0.85 + 0.15 * phase);
        node.node.setEnabled(true);
    }
};

fn ignoreInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

pub fn stop(self: *Self) void {
    if (self.output) |output| output.server.input.setCursorHeld(.edge_chevrons, false);
    self.output = null;
    self.contact = .{};
    self.moving = false;
    self.boundary_x.reset();
    self.boundary_y.reset();
    self.arrow.hide();
}

pub fn deinit(self: *Self) void {
    self.boundary_x.deinit();
    self.boundary_y.deinit();
    if (self.arrow.node) |node| node.node.destroy();
}

fn direction(self: *const Self, output: *Output, box: wlr.Box) Direction {
    const server = output.server;
    const world = &server.world;
    const input = &server.input;
    if (world.workspaces.mode != .canvas or self.left_held or !output.isAvailable()) return .{};
    const x = input.cursor.x;
    const y = input.cursor.y;
    const left: f64 = @floatFromInt(box.x);
    const top: f64 = @floatFromInt(box.y);
    const right: f64 = @floatFromInt(box.x + box.width);
    const bottom: f64 = @floatFromInt(box.y + box.height);
    if (x < left or x >= right or y < top or y >= bottom) return .{};
    if (x >= left + 1 and x < right - 1 and y >= top + 1 and y < bottom - 1) return .{};

    if (server.greeter_mode or !input.directInputReachesClients() or !input.canZoom() or
        input.pointer_constraints.active != null or input.gesture != .none or world.panning or
        world.zoom_anim.active() or world.pan_x.active() or world.pan_y.active()) return .{};
    const layout = server.output_layout;
    var result: Direction = .{};
    if (x < left + 1 and layout.outputAt(left - 1, y) == null) result.x = -1;
    if (x >= right - 1 and layout.outputAt(right, y) == null) result.x = 1;
    if (y < top + 1 and layout.outputAt(x, top - 1) == null) result.y = -1;
    if (y >= bottom - 1 and layout.outputAt(x, bottom) == null) result.y = 1;
    if (result.any() and output.hasFullscreenWindow()) return .{};
    return result;
}

fn available(output: *Output, toward: Direction) Direction {
    const world = &output.server.world;
    const limits = camera.offsetLimits(world.bounds, world.camera.zoom());
    const epsilon = 1e-6;
    var result = toward;
    if ((toward.x < 0 and world.camera.offset_x <= limits.lo_x + epsilon) or
        (toward.x > 0 and world.camera.offset_x >= limits.hi_x - epsilon)) result.x = 0;
    if ((toward.y < 0 and world.camera.offset_y <= limits.lo_y + epsilon) or
        (toward.y > 0 and world.camera.offset_y >= limits.hi_y - epsilon)) result.y = 0;
    return result;
}

pub fn motion(self: *Self, input: *Input) void {
    const server = input.server;
    if (server.world.workspaces.mode != .canvas) return self.stop();
    const output = Output.atLayout(server, input.cursor.x, input.cursor.y) orelse return self.stop();
    const toward = self.direction(output, output.cached_box);
    if (!toward.any()) return self.stop();
    if (self.output == output and std.meta.eql(toward, self.contact)) return;
    if (self.output != output) {
        self.stop();
        self.output = output;
        self.start_ms = ui.anim.nowMs();
        self.last_ms = self.start_ms;
    }
    if (toward.x != self.contact.x) self.boundary_x.reset();
    if (toward.y != self.contact.y) self.boundary_y.reset();
    self.contact = toward;
    output.wlr_output.scheduleFrame();
}

pub fn tick(self: *Self, output: *Output, now_ms: i64) bool {
    if (self.output != output) return false;
    const box = output.cached_box;
    const contact = self.direction(output, box);
    if (!contact.any()) {
        self.stop();
        return false;
    }
    const world = &output.server.world;
    self.contact = contact;
    var toward = available(output, contact);
    const elapsed: f64 = @floatFromInt(std.math.clamp(now_ms - self.last_ms, 0, 50));
    self.last_ms = now_ms;
    const diagonal: f64 = if (toward.x != 0 and toward.y != 0) std.math.sqrt1_2 else 1;
    const pixels_per_second: f64 = switch (output.server.config.compositor.canvas_edge_scroll_speed) {
        .slow => 1040,
        .normal => 2080,
        .fast => 4160,
    };
    const distance = elapsed * pixels_per_second / 1000 * diagonal / world.camera.zoom();
    if (toward.any() and distance > 0) {
        _ = camera.applyMotion(&world.camera, @as(f64, @floatFromInt(toward.x)) * distance, @as(f64, @floatFromInt(toward.y)) * distance, world.bounds);
        world.applyCamera();
        const input = &output.server.input;
        input.refreshPointer();
        input.seat.pointerNotifyFrame();
        input.pointer_constraints.sync();
        toward = available(output, contact);
    }
    const phase: f32 = if (ui.anim.enabled() and !ui.anim.reducedMotion())
        @sin(@as(f32, @floatFromInt(@mod(now_ms - self.start_ms, 600))) * (2 * std.math.pi / 600.0))
    else
        1;
    self.arrow.place(output, toward, box, phase) catch self.arrow.hide();
    output.server.input.setCursorHeld(.edge_chevrons, if (self.arrow.node) |node| node.node.enabled else false);
    self.moving = toward.any();
    const fading_x = self.boundary_x.update(output, .vertical, contact.x - toward.x, now_ms);
    const fading_y = self.boundary_y.update(output, .horizontal, contact.y - toward.y, now_ms);
    return self.moving or fading_x or fading_y;
}
