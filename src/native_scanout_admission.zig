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
};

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
