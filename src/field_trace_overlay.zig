//! Themed outline dot in its own buffer above a credential field.
const std = @import("std");
const sn = @import("node.zig");
const ui = @import("ui");
const Buffer = @import("panel_buffer.zig").PanelBuffer;
const Server = @import("Server.zig");
const shell = @import("keyboard/shell.zig");

fn noInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

pub fn ownsKeys(server: *Server, kind: std.meta.Tag(shell.ShellTarget)) bool {
    const seat_keyboard = server.input.seat.getKeyboard() orelse return false;
    var keyboards = server.input.keyboards.iterator(.forward);
    while (keyboards.next()) |keyboard| {
        if (keyboard.device != &seat_keyboard.base) continue;
        const target = shell.currentShellTarget(keyboard) orelse return false;
        return std.meta.activeTag(target) == kind;
    }
    return false;
}

pub const Trace = struct {
    node: *sn.Buffer,
    shown: ?struct { box: Box, phase: f32, color: [4]f32 } = null,

    pub const Box = struct { x: f32, y: f32, w: f32, h: f32, radius: f32, scale: f32 };

    pub fn create(parent: *sn.Tree) !Trace {
        const node = try parent.createSceneBuffer(null);
        node.point_accepts_input = noInput;
        node.node.setEnabled(false);
        return .{ .node = node };
    }

    pub fn hide(self: *Trace) void {
        if (self.shown == null) return;
        self.shown = null;
        self.node.node.setEnabled(false);
        self.node.setBuffer(null);
    }

    /// Only the public decoration moves. Other shell motion remains
    /// suppressed during lock; this buffer never contains credentials.
    pub fn frame(self: *Trace, now: i64, target: ?Box) bool {
        const anim = ui.anim;
        if (!anim.enabled() or anim.reducedMotion() or anim.clockOverridden()) {
            self.hide();
            return false;
        }
        const box = target orelse {
            self.hide();
            return false;
        };
        if (box.w <= 0 or box.h <= 0 or box.scale <= 0) {
            self.hide();
            return false;
        }
        const phase = anim.outlinePhase(now);
        const palette = ui.theme.shellPalette();
        const color = palette.fieldFocusColor();
        if (self.shown) |old| if (old.phase == phase and std.meta.eql(old.box, box) and std.meta.eql(old.color, color)) return true;
        const x = @floor(box.x);
        const y = @floor(box.y);
        const w: i32 = @intFromFloat(@ceil(box.x + box.w - x));
        const h: i32 = @intFromFloat(@ceil(box.y + box.h - y));
        const buf = Buffer.createUnpooled(w, h, box.scale) catch {
            self.hide();
            return false;
        };
        defer buf.base.drop();
        var renderer = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, box.scale);
        renderer.palette = palette;
        ui.widgets.field.paintTrace(&renderer, .{ .x = box.x - x, .y = box.y - y, .w = box.w, .h = box.h }, box.radius, phase);
        buf.publish(self.node, box.scale, null);
        self.node.setDestSize(w, h);
        self.node.node.setPosition(@intFromFloat(x), @intFromFloat(y));
        self.node.node.setEnabled(true);
        self.shown = .{ .box = box, .phase = phase, .color = color };
        return true;
    }
};
