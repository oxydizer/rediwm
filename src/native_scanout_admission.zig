//! Isolated, default-off direct scanout admission diagnostics.
//! Reasons describe an attempted submission, not completed presentation.
const std = @import("std");

pub const Reason = enum(u32) {
    gpu_unavailable,
    overlay_handled,
    hdr,
    cursor_not_hardware,
    cursor_hide_failed,
    initial_modeset,
    primary_modifier_experiment,
    capture_requested,
    no_draw,
    multiple_draws,
    target_mismatch,
    not_fullscreen_surface,
    clip_or_mask,
    opacity_or_dim,
    content_transform,
    color_conversion,
    source_crop,
    buffer_size,
    pixel_format,
    not_dmabuf_or_inverted,
    invalid_modifier,
    gbm_import,
    fb_register,
    flip_refused,
    accepted,
    // Internal only: the compositor holds a frame not yet in DRM's queue.
    deferred,
};

pub const Detail = struct {
    draws: u32 = 0,
    pixel: u32 = 0,
    drm: u32 = 0,
    modifier: u64 = 0,
};

/// Keep the observed admission details while a busy controller holds a frame.
/// This is diagnostic state only; the KMS controller owns the retry and buffer.
pub const Deferred = struct {
    detail: ?Detail = null,

    pub fn hold(self: *Deferred, detail: Detail) void {
        std.debug.assert(self.detail == null);
        self.detail = detail;
    }

    pub fn resolve(self: *Deferred, queued: bool) ?struct { reason: Reason, detail: Detail } {
        const detail = self.detail orelse return null;
        self.detail = null;
        return .{ .reason = if (queued) .accepted else .flip_refused, .detail = detail };
    }
};

test "held direct admission only becomes accepted when the kernel queues it" {
    var pending: Deferred = .{};
    var history: History = .{};
    const detail: Detail = .{ .draws = 1, .pixel = 2, .drm = 3, .modifier = 4 };
    pending.hold(detail);
    try std.testing.expect(history.changed(.deferred));
    try std.testing.expectEqual(@as(?Reason, .deferred), history.last);
    const queued = pending.resolve(true).?;
    try std.testing.expectEqual(Reason.accepted, queued.reason);
    try std.testing.expectEqual(detail, queued.detail);
    try std.testing.expect(history.changed(queued.reason));
    try std.testing.expect(pending.resolve(true) == null);
    pending.hold(detail);
    try std.testing.expect(history.changed(.deferred));
    const failed = pending.resolve(false).?;
    try std.testing.expectEqual(Reason.flip_refused, failed.reason);
    try std.testing.expectEqual(detail, failed.detail);
    try std.testing.expect(history.changed(failed.reason));
    try std.testing.expect(pending.resolve(true) == null);
}

pub const History = struct {
    last: ?Reason = null,
    emitted: u16 = 0,
    const limit = 128;

    // Report the first observation or a changed reason, not every frame.
    pub fn changed(self: *History, reason: Reason) bool {
        if (self.last == reason) return false;
        self.last = reason;
        if (self.emitted == limit) return false;
        self.emitted += 1;
        return true;
    }
};

test "scanout admission emits only the first reason and changes, independent of presentation" {
    var history: History = .{};
    try std.testing.expect(history.changed(.no_draw));
    try std.testing.expect(!history.changed(.no_draw));
    try std.testing.expect(history.changed(.pixel_format));
    try std.testing.expect(!history.changed(.pixel_format));
    try std.testing.expect(history.changed(.accepted));
    try std.testing.expect(!history.changed(.accepted));
    try std.testing.expect(history.changed(.capture_requested));
    try std.testing.expect(history.changed(.accepted));
    history = .{};
    try std.testing.expect(history.changed(.accepted));
    for (1..History.limit) |i| try std.testing.expect(history.changed(if (i % 2 == 0) .accepted else .capture_requested));
    try std.testing.expect(!history.changed(.accepted));
    try std.testing.expect(!history.changed(.capture_requested));
}
