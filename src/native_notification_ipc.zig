//! Notification history is available only to an explicitly opted-in private
//! KMS fixture observer. Ordinary logins, nested sessions, real notification
//! buses and sandboxes may not inspect this model through native IPC.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const options = @import("native_options");
const inspection = @import("notifications/private_inspection.zig");

fn appliedPreview(host: *Host, scene: *c.struct_server) !?u32 {
    const bar = &host.bar;
    const manager = &host.notifications;
    const popup = &bar.notices;
    const id = manager.preview.id orelse {
        // A dirty last preview may still be present until the pending
        // retirement applies; don't claim that it has already disappeared.
        if (bar.activeMenu() == .none and popup.visible() and bar.dirty) return error.Busy;
        return null;
    };
    if (bar.activeMenu() != .none or manager.locked or !bar.visible) return error.Busy;
    if (!bar.menuVisible() or popup.open or popup.manager != manager or
        bar.dirty or popup.paint_revision != manager.history_revision or !popup.visible()) return error.Busy;
    if (scene.head_count == 0) return error.Busy;
    const head = scene.heads[0].box;
    const box = popup.box;
    var link: *c.struct_wl_list = scene.stack.prev;
    while (link != &scene.stack) : (link = link.prev) {
        const view: *c.struct_scene_view = @fieldParentPtr("link", link);
        if (view.outputs == 0 or c.desktop_scene_hit_kind(scene, view) != c.DESKTOP_HIT_MENU) continue;
        if (view.box.x == @as(i64, head.x) + box.x and view.box.y == @as(i64, head.y) + box.y and
            view.box.width == box.width and view.box.height == box.height) return id;
    }
    return error.Busy;
}

pub fn query(host: *Host, scene: *c.struct_server, a: std.mem.Allocator) !p.Response {
    if (!options.kms or !options.test_waits or !options.test_input) return error.Unsupported;
    if (!@import("native_test_motion.zig").fixture(host)) return error.PermissionDenied;
    // The accepted-front observer is installed only after KMS verifies the
    // actual ipc-suite card FD is an AF_UNIX SEQPACKET, and cleared on loss.
    // Reuse that backend receipt, not environment hints alone.
    if (scene.test_sample_presented == null) return error.PermissionDenied;
    if (host.session_locked or scene.locker != null or scene.guard_view != null) return error.SessionLocked;
    if (!host.notifications.fixture_inspection_bus) return error.PermissionDenied;
    if (!host.notifications.owned_name_once) return error.NotificationsUnavailable;
    _ = try @import("native_ipc.zig").epoch(host);
    return .{ .ok = .{ .notifications = try inspection.snapshot(&host.notifications, a, try appliedPreview(host, scene)) } };
}
