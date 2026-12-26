//! Themed outline dot in its own buffer above a credential field.
const std = @import("std");
const sn = @import("node.zig");
const ui = @import("ui");
const Buffer = @import("panel_buffer.zig").PanelBuffer;
const Server = @import("Server.zig");
const shell = @import("keyboard/shell.zig");
const RimTrace = @import("effects/idle_clock.zig").RimTrace;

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
    shown: ?struct { box: Box, phase: f32, strength: f32, color: [4]f32 } = null,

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
    pub fn frame(self: *Trace, now: i64, rim: RimTrace, target: ?Box) bool {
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
        const sample = rim.sample(now);
        const active = rim.active(now);
        if (sample.strength <= 0) {
            self.hide();
            // The first frame after input is still transparent. Request the
            // next frame for the rise, but no frames once the dot settles.
            return active;
        }
        const phase = anim.outlinePhase(sample.reading_ms);
        const palette = ui.theme.shellPalette();
        const color = palette.fieldFocusColor();
        if (self.shown) |old| if (old.phase == phase and old.strength == sample.strength and std.meta.eql(old.box, box) and std.meta.eql(old.color, color)) return active;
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
        ui.widgets.field.paintTraceStrength(&renderer, .{ .x = box.x - x, .y = box.y - y, .w = box.w, .h = box.h }, box.radius, phase, sample.strength);
        buf.publish(self.node, box.scale, null);
        self.node.setDestSize(w, h);
        self.node.node.setPosition(@intFromFloat(x), @intFromFloat(y));
        self.node.node.setEnabled(true);
        self.shown = .{ .box = box, .phase = phase, .strength = sample.strength, .color = color };
        return active;
    }
};

test "greeter credential field trace fades, frees its buffer and resumes at the saved phase" {
    const anim = ui.anim;
    const enabled = anim.enabled();
    const reduced = anim.reducedMotion();
    const override = anim.override_ms;
    defer {
        anim.setEnabled(enabled);
        anim.setReducedMotion(reduced);
        anim.setNowMs(override);
    }
    anim.setEnabled(true);
    anim.setReducedMotion(false);
    anim.setNowMs(null);

    var fixture = try sn.TestScene.create();
    defer fixture.destroy();
    var trace = try Trace.create(&fixture.nodes.tree);
    defer trace.node.node.destroy();
    const target: Trace.Box = .{ .x = 10, .y = 10, .w = 180, .h = 40, .radius = 5, .scale = 1 };
    const idle = @import("effects/idle_clock.zig");
    var rim: RimTrace = .{};
    const start = 1000;
    try std.testing.expect(!trace.frame(start, rim, target));
    rim.noteInput(start);
    try std.testing.expect(trace.frame(start, rim, target));
    try std.testing.expect(!trace.node.node.enabled);
    try std.testing.expect(trace.frame(start + RimTrace.rise_ms, rim, target));
    try std.testing.expect(trace.node.node.enabled and trace.node.getBuffer() != null);
    const published = trace.node.getBuffer();
    try std.testing.expect(trace.frame(start + RimTrace.rise_ms, rim, target));
    try std.testing.expectEqual(published, trace.node.getBuffer());
    const hold = start + idle.hold_ms;
    try std.testing.expect(trace.frame(hold + RimTrace.pulse_ms, rim, target));
    try std.testing.expectEqual(RimTrace.peak, trace.shown.?.strength);
    const end = hold + idle.settle_ms;
    try std.testing.expect(!trace.frame(end, rim, target));
    try std.testing.expect(trace.shown == null and !trace.node.node.enabled and trace.node.getBuffer() == null);
    const resumed = end + 60_000;
    try std.testing.expect(!trace.frame(resumed, rim, target));
    const saved_phase = anim.outlinePhase(rim.sample(resumed).reading_ms);
    rim.noteInput(resumed);
    try std.testing.expect(trace.frame(resumed, rim, target));
    try std.testing.expect(!trace.node.node.enabled);
    try std.testing.expect(trace.frame(resumed + RimTrace.rise_ms / 2, rim, target));
    try std.testing.expectEqual(saved_phase, trace.shown.?.phase);
    try std.testing.expect(trace.shown.?.strength > 0 and trace.shown.?.strength < 1);
    try std.testing.expect(trace.frame(resumed + RimTrace.rise_ms, rim, target));
    try std.testing.expectEqual(saved_phase, trace.shown.?.phase);
    try std.testing.expect(!trace.frame(resumed + RimTrace.rise_ms, rim, null));
    try std.testing.expect(trace.node.getBuffer() == null);
    try std.testing.expect(trace.frame(resumed + RimTrace.rise_ms, rim, target));
    anim.setReducedMotion(true);
    try std.testing.expect(!trace.frame(resumed + RimTrace.rise_ms, rim, target));
    try std.testing.expect(!trace.node.node.enabled);
}
