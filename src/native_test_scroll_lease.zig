//! Private test scroll ownership. A gesture belongs to the same IPC caller,
//! seat epoch, layout and hovered mapping until an ending frame or reset.
const std = @import("std");

pub const Scope = struct {
    epoch: u64,
    layout: u64,
    target: usize,
    mapping: u64,
    panel: bool,
};

/// Until the shell exposes a stable panel-owner generation, a finger lease
/// may bind only a mapped root with a stable map ID. Wheel events stay
/// stateless; no delayed finger stop may target a different panel/client.
pub fn supportsFinger(scope: Scope) bool {
    return !scope.panel and scope.target != 0 and scope.mapping != 0;
}

pub const Lease = struct {
    owner: u64,
    scope: Scope,

    pub fn matches(self: Lease, now: Scope) bool {
        return std.meta.eql(self.scope, now);
    }
};

/// wl_fixed_t is signed 24.8. Bound before libwayland's narrowing conversion;
/// the positive endpoint must fit even after fixed-point rounding.
pub fn validDelta(delta: f64) bool {
    return std.math.isFinite(delta) and delta >= -8388608 and delta <= 8388607.99609375;
}

test "private scroll delta fits signed Wayland fixed-point without wrapping" {
    const t = std.testing;
    for ([_]f64{ 0, -5.25, 7.375, -8388608, 8388607.99609375 }) |delta| try t.expect(validDelta(delta));
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -8388608.5, 8388608 }) |delta| try t.expect(!validDelta(delta));
}

test "private scroll lease retires on hover mapping, panel, epoch or layout changes" {
    const t = std.testing;
    const scope: Scope = .{ .epoch = 1, .layout = 2, .target = 3, .mapping = 4, .panel = false };
    const lease: Lease = .{ .owner = 5, .scope = scope };
    try t.expect(lease.matches(scope));
    inline for (.{ "epoch", "layout", "target", "mapping" }) |field| {
        var changed = scope;
        @field(changed, field) += 1;
        try t.expect(!lease.matches(changed));
    }
    var panel = scope;
    panel.panel = true;
    try t.expect(!lease.matches(panel));
    try t.expect(supportsFinger(scope));
    try t.expect(!supportsFinger(panel));
    var unmapped = scope;
    unmapped.mapping = 0;
    try t.expect(!supportsFinger(unmapped));
}
