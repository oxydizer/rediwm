//! One retained desktop scene buffer per note. Keep all compositor types
//! here, out of the desktop model and its filesystem worker.
const std = @import("std");
const c = @import("c_gfx");
const host = @import("host.zig");
const Desktop = @import("embedded.zig").Desktop;
const Output = @import("../Output.zig");
const sn = @import("../node.zig");
const clipboard = @import("../clipboard.zig");
const board_input = @import("note_input.zig");
const card = @import("note_card.zig");
const Note = @import("notes.zig").Note;
const wlr = @import("wlroots");
const shadow = card.shadow;
const a = std.heap.c_allocator;

pub const View = struct {
    id: u64,
    node: *sn.Buffer,
    trace_phase: ?f32 = null,
};

fn accepts(node: *sn.Buffer, x: *f64, y: *f64) callconv(.c) bool {
    const padding: f64 = @floatFromInt(shadow);
    return x.* >= padding and y.* >= padding and
        x.* < @as(f64, @floatFromInt(node.dst_width - shadow)) and
        y.* < @as(f64, @floatFromInt(node.dst_height - shadow));
}

/// Only reconcile scene nodes when the collection changes. The common path
/// (typing or dragging) walks the already ordered views once.
fn reconcile(self: *Desktop) !void {
    const items = self.app.notes.items.items;
    const views = &self.note_views;
    for (items, 0..) |*note, i| {
        const node = for (views.items[i..], i..) |view, j| {
            if (view.id != note.id) continue;
            std.mem.swap(View, &views.items[i], &views.items[j]);
            break view.node;
        } else blk: {
            const node = try self.note_tree.createSceneBuffer(null);
            self.scene_data.attach(&node.node);
            node.point_accepts_input = accepts;
            node.setFilterMode(.bilinear);
            errdefer node.node.destroy();
            try views.insert(a, i, .{ .id = note.id, .node = node });
            note.dirty = true;
            break :blk node;
        };
        node.node.raiseToTop();
    }
    while (views.items.len > items.len) {
        const old = views.pop().?;
        old.node.node.destroy();
    }
    self.app.notes.reordered = false;
}

pub fn fieldTraceActive(self: *const Desktop) bool {
    return self.ownsFieldTrace() and self.app.edit == .none and
        self.app.notes.items.items.len > 0 and self.app.notes.focus != null;
}

fn fieldTracePhase(self: *const Desktop, now: i64) ?f32 {
    return if (fieldTraceActive(self)) @import("ui").anim.outlinePhase(now) else null;
}

pub fn fieldTraceNeedsFrame(self: *const Desktop, now: i64) bool {
    const views = self.note_views.items;
    return views.len != 0 and views[views.len - 1].trace_phase != fieldTracePhase(self, now);
}

pub fn paint(self: *Desktop, now: i64) !void {
    const board = &self.app.notes;
    if (!board.pending and !fieldTraceNeedsFrame(self, now)) return;
    if (board.reordered) try reconcile(self);
    const phase = fieldTracePhase(self, now);
    for (board.items.items, self.note_views.items, 1..) |*note, *view, index| {
        const bounds = @import("damage.zig").expand(note.rect, shadow);
        view.node.node.setPosition(bounds.x, bounds.y);
        const next_phase = if (index == board.items.items.len) phase else null;
        if (!note.dirty and view.trace_phase == next_phase) continue;
        const buffer = try self.rasterize(bounds, note.scale, note, next_phase);
        view.trace_phase = next_phase;
        defer buffer.base.drop();
        view.node.setDestSize(bounds.w, bounds.h);
        _ = self.server.world.projection.presentOwned(view.node, self.server.renderer, &buffer.base, null);
        note.dirty = false;
    }
    board.pending = false;
    if (board.focus != null and board.front().card.glide.active) {
        board.damageFront();
        self.animating = true;
    }
}

pub fn draw(self: *Desktop, cr: *c.cairo_t, note: *Note, trace_phase: ?f32) void {
    const board = &self.app.notes;
    const front = note == board.front();
    const pressed: card.Hit = if (front and board.grab != null) switch (board.grab.?.kind) {
        .pin => .pin,
        .close => .close,
        else => .none,
    } else .none;
    c.cairo_translate(cr, @floatFromInt(note.rect.x), @floatFromInt(note.rect.y));
    note.card.paint(cr, note.rect.w, note.rect.h, note.scale, if (front) board.focus else null, note.hover, pressed, board.save_failed, trace_phase, if (front) &self.app.preedit else null);
}

pub fn screen(ctx: ?*anyopaque, target: host.ScreenTarget) ?host.Screen {
    const self = Desktop.from(ctx);
    const server = self.server;
    const wanted = switch (target) {
        .name => |name| server.findOutputByName(name),
        .point => |point| Output.atLayout(server, point.x + @as(f64, @floatFromInt(self.box.x)), point.y + @as(f64, @floatFromInt(self.box.y))),
    };
    const output = if (wanted != null and wanted.?.isAvailable()) wanted.? else self.output orelse return null;
    var box: wlr.Box = undefined;
    server.output_layout.getBox(output.wlr_output, &box);
    const area = output.usableBox();
    return .{
        .name = std.mem.span(output.wlr_output.name),
        .x = box.x - self.box.x,
        .y = box.y - self.box.y,
        .scale = output.wlr_output.scale,
        .usable = .{ .x = area.x - self.box.x, .y = area.y - self.box.y, .w = @max(1, area.width), .h = @max(1, area.height) },
    };
}

pub fn copy(ctx: ?*anyopaque, text: []const u8) bool {
    clipboard.publishText(Desktop.from(ctx).server, text) catch return false;
    return true;
}

pub fn request(ctx: ?*anyopaque) void {
    const self = Desktop.from(ctx);
    clipboard.requestText(self.server, *Desktop, pasted, self);
}

fn pasted(self: *Desktop, text: []const u8) void {
    if (!self.keyboard_focused or self.server.locker != null) return;
    board_input.pasted(&self.app, text);
    self.schedule();
}

pub fn cancel(ctx: ?*anyopaque) void {
    clipboard.cancelFor(Desktop.from(ctx));
}
