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

const glass = @import("glass.zig");
const Server = @import("Server.zig");
const layout = @import("ui").layout;

// Limit scene leaves even on a very tall output. Overflow uses the normal
// body renderer, as does ink whose source would overlap an atlas entry.
const capacity = 192;
const transparent: [4]f32 = @splat(0);

pub fn clearAir(server: *const Server) bool {
    const look = @import("effects/material_scene.zig").current(server) orelse return false;
    return look.preset == .clear;
}

fn noInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

fn floorInt(x: f32) i32 {
    return @intFromFloat(@floor(x));
}

fn snapEdge(x: f32) i32 {
    return @intFromFloat(@round(x));
}

fn ceilInt(x: f32) i32 {
    return @intFromFloat(@ceil(x));
}

pub const Frame = struct {
    atlas: *PanelBuffer,
    renderer: paint.Renderer,
    /// Panel logical pixels, not the normalized coordinates used by its layout.
    boxes: [capacity]wlr.Box = undefined,
    under: [capacity][4]f32 = undefined,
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
        self.under[self.count] = transparent;
        self.count += 1;
        self.renderer.clip = .{ .x = box.x - 1, .y = box.y, .w = right - box.x + 1, .h = box.h };
        self.renderer.drawText(box.x, box.y, box.w, box.h, style);
    }

    pub fn bind(self: *Frame, renderer: *paint.Renderer) void {
        renderer.ink_route = .{ .context = self, .text = routeText, .icon = routeIcon };
    }

    fn neutral(renderer: *const paint.Renderer, color: [4]f32) bool {
        const pal = renderer.palette orelse @import("ui").theme.global;
        if (std.meta.eql(color, pal.accent) or std.meta.eql(color, pal.danger)) return false;
        for ([_][4]f32{ pal.fg, pal.dim, pal.window_fg, pal.window_dim }) |candidate| {
            if (std.meta.eql(color, candidate)) return true;
        }
        return false;
    }

    fn routeText(context: *anyopaque, body: *paint.Renderer, box: paint.ClipRect, style: layout.TextStyle) bool {
        const pal = body.palette orelse @import("ui").theme.global;
        const secondary = style.contrast_faint and std.meta.eql(style.color, pal.faint);
        if (!neutral(body, style.color) and !secondary) return false;
        const self: *Frame = @ptrCast(@alignCast(context));
        // Tight horizontal extent also keeps adjacent text runs independent.
        const ink: paint.ClipRect = .{ .x = box.x - 1, .y = box.y, .w = @min(box.w, body.textWidth(style) + 2) + 1, .h = box.h };
        if (!self.reserve(body, ink)) return false;
        var adapted = style;
        // Keep a hierarchy between the primary app name and its caption.
        if (secondary) adapted.color[3] *= 0.88;
        self.renderer.drawText(box.x, box.y, box.w, box.h, adapted);
        return true;
    }

    fn routeIcon(context: *anyopaque, body: *paint.Renderer, box: paint.ClipRect, style: layout.IconStyle) bool {
        if (!neutral(body, style.color)) return false;
        const self: *Frame = @ptrCast(@alignCast(context));
        if (!self.reserve(body, box)) return false;
        self.renderer.drawIcon(box.x, box.y, box.w, box.h, style);
        return true;
    }

    fn reserve(self: *Frame, body: *paint.Renderer, ink: paint.ClipRect) bool {
        if (self.count == capacity) return false;
        const clip = if (body.effectiveClip()) |bounds| clipIntersection(ink, bounds) orelse return false else ink;
        const x = @max(0, floorInt(clip.x * self.factor));
        // Neighbouring text lines share the same snapped edge even when
        // layout puts their boundary between two logical pixels.
        const y = @max(0, snapEdge(clip.y * self.factor));
        const right = @min(self.width, ceilInt((clip.x + clip.w) * self.factor));
        const bottom = @min(self.height, snapEdge((clip.y + clip.h) * self.factor));
        if (right <= x or bottom <= y) return false;
        const box: wlr.Box = .{ .x = x, .y = y, .width = right - x, .height = bottom - y };
        for (self.boxes[0..self.count]) |existing| {
            if (intersectionLocal(box, existing) != null) return false;
        }
        const sx = @as(f32, @floatFromInt(body.width)) / @as(f32, @floatFromInt(self.width));
        const sy = @as(f32, @floatFromInt(body.height)) / @as(f32, @floatFromInt(self.height));
        const px = @min(body.width - 1, floorInt((@as(f32, @floatFromInt(x)) + @as(f32, @floatFromInt(box.width)) / 2) * sx));
        const py = @min(body.height - 1, floorInt((@as(f32, @floatFromInt(y)) + @as(f32, @floatFromInt(box.height)) / 2) * sy));
        const sample = body.pixels[@intCast(py * body.width + px)];
        // A field, button or card with an opaque local fill owns its own text
        // color. For a translucent fill, combine its premultiplied color with
        // the captured backdrop in the existing contrast shader.
        if (sample >> 24 >= 250) return false;
        self.boxes[self.count] = box;
        self.under[self.count] = pixelColor(sample);
        self.count += 1;
        self.renderer.clip = clip;
        self.renderer.palette = body.palette;
        return true;
    }

    /// The retirement path consumes a single buffer. Bake the ordinary colors
    /// into that buffer once, rather than leaving glyph nodes behind on close.
    pub fn composite(self: *const Frame, body: *const PanelBuffer, dest: *PanelBuffer) void {
        compositePixels(dest.pixels, body.pixels, self.atlas.pixels);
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
        for (self.nodes[0..frame.count], frame.boxes[0..frame.count], self.boxes[0..frame.count], frame.under[0..frame.count]) |slot, box, *stored, under| {
            const node = slot.?;
            node.setBuffer(&frame.atlas.base);
            node.setContrastUnder(&under);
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

/// Shared host lifetime. Once uploaded, a scene buffer may release its CPU
/// storage even while the texture remains visible. Hold separate locks on
/// the current body and atlas for hosts that flatten them on close.
pub const Surface = struct {
    layers: LayerSet = .{},
    sample: ?*glass.Effect = null,
    body: ?*PanelBuffer = null,
    atlas: ?*PanelBuffer = null,
    scale: f32 = 1,
    active: bool = false,

    pub fn wanted(server: *const Server) bool {
        return server.glass_engine != null and clearAir(server);
    }

    pub fn publish(self: *Surface, node: *sn.Buffer, body: *PanelBuffer, frame: ?*const Frame, scale: f32, active: bool) void {
        self.active = active;
        self.releasePixels();
        if (frame) |ink| if (ink.count != 0) {
            if (node.node.parent) |parent| {
                if (self.layers.publish(parent, ink)) |_| {
                    self.retainPixels(body, ink.atlas, scale);
                    return;
                } else |_| {}
            }
            ink.composite(body, body);
        };
        self.layers.deinit();
        glass.Effect.detach(self.sample);
        self.sample = null;
    }

    pub fn place(self: *Surface, server: *Server, node: *sn.Buffer, reveal: ?wlr.Box, visual: ?*glass.Effect) void {
        if (self.layers.count == 0) return;
        if (visual != null) {
            glass.Effect.detach(self.sample);
            self.sample = null;
        } else if (self.sample == null) {
            self.sample = glass.Engine.attach(server.glass_engine, node, &node.node, .contrast_sample);
        }
        const serial = if (wanted(server)) glass.Effect.serial(visual orelse self.sample) else 0;
        self.layers.place(node, reveal, serial);
    }

    fn retainPixels(self: *Surface, body: *PanelBuffer, atlas: *PanelBuffer, scale: f32) void {
        std.debug.assert(self.body == null and self.atlas == null);
        _ = body.base.lock();
        _ = atlas.base.lock();
        self.body = body;
        self.atlas = atlas;
        self.scale = scale;
    }

    fn releasePixels(self: *Surface) void {
        if (self.body) |body| body.base.unlock();
        if (self.atlas) |atlas| atlas.base.unlock();
        self.body = null;
        self.atlas = null;
    }

    pub fn deinit(self: *Surface) void {
        self.layers.deinit();
        glass.Effect.detach(self.sample);
        self.releasePixels();
        self.* = .{};
    }

    pub fn retire(self: *Surface, node: *sn.Buffer, projected: bool) void {
        if (projected) if (self.body) |body| if (self.atlas) |atlas| {
            const raster = PanelBuffer.createUnpooled(self.layers.width, self.layers.height, self.scale) catch null;
            if (raster) |dest| {
                compositePixels(dest.pixels, body.pixels, atlas.pixels);
                node.setBuffer(&dest.base);
                dest.base.drop();
            }
        };
        self.deinit();
    }
};

fn compositePixels(dest: []u32, body: []const u32, atlas: []const u32) void {
    for (dest, body, atlas) |*pixel, base, glyph| pixel.* = if (glyph == 0) base else over(glyph, base);
}

fn pixelColor(pixel: u32) [4]f32 {
    var color: [4]f32 = undefined;
    for ([_]u5{ 16, 8, 0, 24 }, 0..) |shift, i| color[i] = @as(f32, @floatFromInt((pixel >> shift) & 255)) / 255;
    return color;
}

fn clipIntersection(a: paint.ClipRect, b: paint.ClipRect) ?paint.ClipRect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    const right = @min(a.x + a.w, b.x + b.w);
    const bottom = @min(a.y + a.h, b.y + b.h);
    return if (right > x and bottom > y) .{ .x = x, .y = y, .w = right - x, .h = bottom - y } else null;
}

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

test "popup contrast retains the premultiplied local fill" {
    try std.testing.expectEqual([4]f32{ 32.0 / 255.0, 16.0 / 255.0, 8.0 / 255.0, 64.0 / 255.0 }, pixelColor(0x40201008));
}

test "popup lifecycle keeps retirement pixels after scene texture upload releases them" {
    defer PanelBuffer.drainPool();
    const dest = try PanelBuffer.create(8, 8, 1);
    defer dest.base.drop();
    const body = try PanelBuffer.create(8, 8, 1);
    const atlas = PanelBuffer.create(8, 8, 1) catch |err| {
        body.base.drop();
        return err;
    };
    body.pixels[0] = 0xff101010;
    atlas.pixels[0] = 0xffdddddd;

    var surface: Surface = .{};
    {
        // The producer drops, then upload releases the scene's own lock.
        _ = body.base.lock();
        _ = atlas.base.lock();
        surface.retainPixels(body, atlas, 1);
        body.base.drop();
        atlas.base.drop();
        body.base.unlock();
        atlas.base.unlock();
    }
    defer surface.releasePixels();
    try std.testing.expectEqual(@as(usize, 1), surface.body.?.base.n_locks);
    try std.testing.expectEqual(@as(usize, 1), surface.atlas.?.base.n_locks);
    const unrelated = try PanelBuffer.create(8, 8, 1);
    defer unrelated.base.drop();
    try std.testing.expect(unrelated != body and unrelated != atlas);
    compositePixels(dest.pixels, surface.body.?.pixels, surface.atlas.?.pixels);
    try std.testing.expectEqual(@as(u32, 0xffdddddd), dest.pixels[0]);
}
