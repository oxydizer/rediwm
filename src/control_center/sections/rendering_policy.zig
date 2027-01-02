//! Rendering Settings policy. Classic saves a renderer preference; Clint's
//! installed session launcher selects a renderer executable.
const std = @import("std");

pub const Choice = enum { auto, vulkan, gles2 };
pub const Evidence = enum { available, unavailable, untested };
pub const View = struct {
    selected: Choice,
    editable: bool,
    vulkan: Evidence,
};

pub fn launcherControlled(backend: []const u8) bool {
    return std.mem.eql(u8, backend, "native");
}

pub fn resolve(launcher_controlled: bool, active_vulkan: bool, reported_available: bool, saved: Choice) View {
    if (launcher_controlled) {
        return .{
            .selected = if (active_vulkan) .vulkan else .gles2,
            .editable = false,
            .vulkan = if (active_vulkan or reported_available) .available else .untested,
        };
    }
    return .{
        .selected = saved,
        .editable = true,
        .vulkan = if (reported_available) .available else .unavailable,
    };
}

test "only the native diagnostics backend uses launcher control" {
    try std.testing.expect(launcherControlled("native"));
    try std.testing.expect(!launcherControlled("drm"));
    try std.testing.expect(!launcherControlled("wayland"));
    try std.testing.expect(!launcherControlled(""));
}

test "native renderer is current and read-only, not the saved Classic preference" {
    const expect = std.testing.expectEqual;
    try expect(View{ .selected = .vulkan, .editable = false, .vulkan = .available }, resolve(true, true, false, .gles2));
    try expect(View{ .selected = .gles2, .editable = false, .vulkan = .untested }, resolve(true, false, false, .vulkan));
    try expect(View{ .selected = .gles2, .editable = false, .vulkan = .available }, resolve(true, false, true, .auto));
}

test "Classic setting and capability policy remain unchanged" {
    const expect = std.testing.expectEqual;
    try expect(View{ .selected = .auto, .editable = true, .vulkan = .available }, resolve(false, false, true, .auto));
    try expect(View{ .selected = .vulkan, .editable = true, .vulkan = .unavailable }, resolve(false, false, false, .vulkan));
}
