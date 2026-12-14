//! A popup's neutral glyphs in one raster, drawn as local sample boxes.
//! The popup owns layout, the body, and the glass (by serial). These leaves
//! follow its body without taking input or repainting when the backdrop moves.
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("node.zig");
const paint = @import("ui").paint;
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const projection = @import("projection.zig");
const over = @import("taskbar/glyph_layers.zig").over;

const capacity = 3 + 2 + 7 + 42;

fn noInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

fn floorInt(x: f32) i32 {
    return @intFromFloat(@floor(x));
}

fn ceilInt(x: f32) i32 {
    return @intFromFloat(@ceil(x));
}

pub const Frame = struct {
    atlas: *PanelBuffer,
    renderer: paint.Renderer,
    /// Panel logical pixels, not the normalized coordinates used by its layout.
    boxes: [capacity]wlr.Box = undefined,
    count: usize = 0,
    width: i32,
    height: i32,
    factor: f32,

    pub fn init(width: i32, height: i32, scale: f32, factor: f32) !Frame {
        const atlas = try PanelBuffer.create(width, height, scale);
        return .{
            .atlas = atlas,
            .renderer = paint.Renderer.init(atlas.pixels, atlas.width, atlas.height, scale * factor),
            .width = width,
            .height = height,
            .factor = factor,
        };
    }

    pub fn draw(self: *Frame, body: *paint.Renderer, box: paint.ClipRect, style: @import("ui").layout.TextStyle) void {
        if (style.content.len == 0) return;
        const right = box.x + @min(box.w, self.renderer.textWidth(style) + 2);
        const left = @max(0, floorInt((box.x - 1) * self.factor));
        const top = @max(0, floorInt(box.y * self.factor));
        const end_x = @min(self.width, ceilInt(right * self.factor));
        const end_y = @min(self.height, ceilInt((box.y + box.h) * self.factor));
        if (self.count == capacity or end_x <= left or end_y <= top) {
            body.drawText(box.x, box.y, box.w, box.h, style);
            return;
        }
        self.boxes[self.count] = .{ .x = left, .y = top, .width = end_x - left, .height = end_y - top };
        self.count += 1;
        self.renderer.clip = .{ .x = box.x - 1, .y = box.y, .w = right - box.x + 1, .h = box.h };
        self.renderer.drawText(box.x, box.y, box.w, box.h, style);
    }

    /// The retirement path consumes a single buffer. Bake the ordinary colors
    /// into that buffer once, rather than leaving glyph nodes behind on close.
    pub fn composite(self: *const Frame, body: *const PanelBuffer, dest: *PanelBuffer) void {
        for (dest.pixels, body.pixels, self.atlas.pixels) |*pixel, base, glyph| {
            pixel.* = if (glyph == 0) base else over(glyph, base);
        }
    }
};

pub const LayerSet = struct {
    tree: ?*sn.Tree = null,
    nodes: [capacity]?*sn.Buffer = @splat(null),
    boxes: [capacity]wlr.Box = undefined,
    count: usize = 0,
    width: i32 = 1,
    height: i32 = 1,

    pub fn deinit(self: *LayerSet) void {
        if (self.tree) |tree| tree.node.destroy();
        self.* = .{};
    }

    pub fn publish(self: *LayerSet, parent: *sn.Tree, frame: *const Frame) !void {
        // Reserve the leaves before switching the body raster. Failure leaves
        // the caller free to bake the atlas into the ordinary body instead.
        const tree = self.tree orelse create: {
            const created = try parent.createSceneTree();
            self.tree = created;
            break :create created;
        };
        for (self.nodes[0..frame.count]) |*slot| {
            if (slot.* != null) continue;
            const node = try tree.createSceneBuffer(null);
            node.node.setEnabled(false);
            node.point_accepts_input = noInput;
            node.setFilterMode(.bilinear);
            slot.* = node;
        }
        const sx = @as(f64, @floatFromInt(frame.atlas.width)) / @as(f64, @floatFromInt(frame.width));
        const sy = @as(f64, @floatFromInt(frame.atlas.height)) / @as(f64, @floatFromInt(frame.height));
        for (self.nodes[0..frame.count], frame.boxes[0..frame.count], self.boxes[0..frame.count]) |slot, box, *stored| {
            const node = slot.?;
            node.setBuffer(&frame.atlas.base);
            node.setSourceBox(&.{
                .x = @as(f64, @floatFromInt(box.x)) * sx,
                .y = @as(f64, @floatFromInt(box.y)) * sy,
                .width = @as(f64, @floatFromInt(box.width)) * sx,
                .height = @as(f64, @floatFromInt(box.height)) * sy,
            });
            stored.* = box;
        }
        for (self.nodes[frame.count..]) |slot| if (slot) |node| {
            node.node.setEnabled(false);
            node.setBuffer(null);
        };
        self.count = frame.count;
        self.width = frame.width;
        self.height = frame.height;
    }

    pub fn place(self: *LayerSet, body: *sn.Buffer, reveal: ?wlr.Box, serial: u64) void {
        const tree = self.tree orelse return;
        tree.node.setPosition(body.node.x, body.node.y);
        tree.node.placeAbove(&body.node);
        for (self.nodes[0..self.count], self.boxes[0..self.count]) |slot, box| {
            const node = slot.?;
            const dst = mapped(box, self.width, self.height, body.dst_width, body.dst_height);
            const clip: ?wlr.Box = if (reveal) |value|
                intersectionLocal(dst, value) orelse {
                    node.node.setEnabled(false);
                    continue;
                }
            else
                null;
            if (!body.node.enabled or dst.width <= 0 or dst.height <= 0 or !projection.setRevealClip(&node.node, clip)) {
                node.node.setEnabled(false);
                continue;
            }
            node.node.setPosition(dst.x, dst.y);
            node.setDestSize(dst.width, dst.height);
            node.setOpacity(body.opacity);
            node.setContrastEffect(serial);
            node.node.setEnabled(true);
        }
    }
};

fn mapped(box: wlr.Box, width: i32, height: i32, dst_w: i32, dst_h: i32) wlr.Box {
    const x0 = edge(box.x, width, dst_w);
    const y0 = edge(box.y, height, dst_h);
    return .{
        .x = x0,
        .y = y0,
        .width = edge(box.x + box.width, width, dst_w) - x0,
        .height = edge(box.y + box.height, height, dst_h) - y0,
    };
}

fn edge(at: i32, from: i32, to: i32) i32 {
    return @intCast(@divTrunc(@as(i64, at) * to + @divTrunc(from, 2), from));
}

fn intersectionLocal(dst: wlr.Box, clip: wlr.Box) ?wlr.Box {
    const x0 = @max(dst.x, clip.x);
    const y0 = @max(dst.y, clip.y);
    const x1 = @min(dst.x + dst.width, clip.x + clip.width);
    const y1 = @min(dst.y + dst.height, clip.y + clip.height);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0 - dst.x, .y = y0 - dst.y, .width = x1 - x0, .height = y1 - y0 };
}

test "popup foreground follows grow geometry and uses its own reveal clip" {
    const original: wlr.Box = .{ .x = 40, .y = 40, .width = 20, .height = 16 };
    const half = mapped(original, 100, 100, 50, 50);
    try std.testing.expectEqual(wlr.Box{ .x = 20, .y = 20, .width = 10, .height = 8 }, half);
    const half_visible: wlr.Box = .{ .x = 0, .y = 24, .width = 50, .height = 26 };
    try std.testing.expectEqual(wlr.Box{ .x = 0, .y = 4, .width = 10, .height = 4 }, intersectionLocal(half, half_visible).?);
    try std.testing.expect(intersectionLocal(half, .{ .x = 0, .y = 30, .width = 50, .height = 20 }) == null);
}
