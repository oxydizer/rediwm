//! Native-only admission for the decorative connection shimmer. An actual
//! battery snapshot still owns its normal dirty update. The static policy
//! never starts, samples, or arms a decoration. Legacy is a private A/B
//! control, not a user setting or an entitlement in the native desktop.
const std = @import("std");

pub const Mode = enum { static, legacy };
pub const Step = struct { dirty: bool = false, armed: bool = false };

pub fn diagnosticMode(selector: ?[]const u8, managed: bool, drag: bool, origin: bool) ?Mode {
    if (!managed or !drag or !origin) return null;
    const name = selector orelse return null;
    if (std.mem.eql(u8, name, "legacy")) return .legacy;
    if (std.mem.eql(u8, name, "static")) return .static;
    return null;
}

pub fn update(mode: Mode, highlight: anytype, previous: anytype, next: anytype, now: i64) void {
    if (mode == .legacy) highlight.update(previous, next, now);
}

pub fn step(mode: Mode, highlight: anytype, now: i64, quantum: f32, delay: *c_int) Step {
    if (mode != .legacy) return .{};
    const changed = highlight.sweep.sampleChanged(now, quantum);
    const active = !highlight.sweep.settled(now);
    if (active) delay.* = if (delay.* <= 0) 16 else @min(delay.*, 16);
    return .{ .dirty = changed, .armed = active };
}

pub fn value(mode: Mode, highlight: anytype, now: i64) f32 {
    // The shared badge treats progress=1 as a completely absent shimmer.
    return if (mode == .legacy) highlight.sweep.value(now) else 1;
}

test "native static battery decoration never starts samples arms or paints a sweep" {
    const Fixture = struct {
        const Sweep = struct {
            samples: usize = 0,
            active: bool = true,
            fn sampleChanged(self: *@This(), _: i64, _: f32) bool {
                self.samples += 1;
                return true;
            }
            fn settled(self: *const @This(), _: i64) bool {
                return !self.active;
            }
            fn value(_: *const @This(), _: i64) f32 {
                return 0.5;
            }
        };
        sweep: Sweep = .{},
        updates: usize = 0,
        fn update(self: *@This(), _: bool, _: bool, _: i64) void {
            self.updates += 1;
        }
    };
    var fixture: Fixture = .{};
    update(.static, &fixture, false, true, 100);
    var delay: c_int = 0;
    for (0..100) |index| {
        try std.testing.expectEqualDeep(Step{}, step(.static, &fixture, 100 + @as(i64, @intCast(index)) * 16, 0.01, &delay));
    }
    try std.testing.expectEqual(@as(c_int, 0), delay);
    delay = 60_000;
    try std.testing.expectEqualDeep(Step{}, step(.static, &fixture, 500, 0.01, &delay));
    try std.testing.expectEqual(@as(c_int, 60_000), delay);
    try std.testing.expectEqual(@as(f32, 1), value(.static, &fixture, 500));
    try std.testing.expectEqual(@as(usize, 0), fixture.updates);
    try std.testing.expectEqual(@as(usize, 0), fixture.sweep.samples);
    update(.legacy, &fixture, false, true, 100);
    try std.testing.expectEqualDeep(Step{ .dirty = true, .armed = true }, step(.legacy, &fixture, 500, 0.01, &delay));
    try std.testing.expectEqual(@as(c_int, 16), delay);
    try std.testing.expectEqual(@as(f32, 0.5), value(.legacy, &fixture, 500));
    try std.testing.expectEqual(@as(usize, 1), fixture.updates);
    try std.testing.expectEqual(@as(usize, 1), fixture.sweep.samples);
}

test "legacy control requires exact private diagnostic admission" {
    try std.testing.expect(diagnosticMode("legacy", true, true, true) == .legacy);
    try std.testing.expect(diagnosticMode("static", true, true, true) == .static);
    try std.testing.expect(diagnosticMode("legacy", false, true, true) == null);
    try std.testing.expect(diagnosticMode("legacy", true, false, true) == null);
    try std.testing.expect(diagnosticMode("legacy", true, true, false) == null);
    try std.testing.expect(diagnosticMode(null, true, true, true) == null);
    try std.testing.expect(diagnosticMode("1", true, true, true) == null);
}
