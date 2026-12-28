//! Read-only fixture snapshots. Native preview presentation is not a second
//! notification store and never grants an action lifetime. IPC's Classic wire
//! shape contains no position or action key/token fields.
const std = @import("std");
const p = @import("../ipc/protocol.zig");
const model = @import("center_model.zig");
const Record = @import("history.zig").NotificationRecord;

pub const bus_name = "notify-test-bus";
const opt_in = "REDIWM_NATIVE_NOTIFICATION_TEST_PRIVATE";
const max_text_bytes = 48 * 1024; // worst-case JSON escaping remains < 512KiB

/// Exactly one private fixture bus, no fallback address, no ordinary login's
/// session bus. This check runs immediately before connecting, never on input.
/// The host separately establishes simulated-seat and private build authority.
pub fn fixtureBus(env: std.process.Environ) bool {
    if (!std.mem.eql(u8, env.getPosix(opt_in) orelse "", "1") or
        !std.mem.eql(u8, env.getPosix("REDIWM_FORCE_DBUS") orelse "", "1")) return false;
    const dir = env.getPosix("XDG_RUNTIME_DIR") orelse return false;
    const address = env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return false;
    if (!std.fs.path.isAbsolute(dir) or dir.len <= 1 or std.mem.indexOfAny(u8, dir, ",;% \t\n") != null) return false;
    var path_buffer: [108]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}", .{ dir, bus_name }, 0) catch return false;
    if (!std.mem.startsWith(u8, address, "unix:path=") or !std.mem.eql(u8, address["unix:path=".len..], path)) return false;
    const fs = @import("platform").fs;
    const own_uid = std.c.getuid();
    const runtime = fs.statAt(std.posix.AT.FDCWD, dir.ptr, false) orelse return false;
    const socket = fs.statAt(std.posix.AT.FDCWD, path.ptr, false) orelse return false;
    // Refuse symlinks and shared runtime directories. No pathname discovery.
    return runtime.uid == own_uid and runtime.mode & 0o170000 == 0o040000 and runtime.mode & 0o077 == 0 and
        socket.uid == own_uid and socket.mode & 0o170000 == 0o140000;
}

fn textBytes(record: Record) usize {
    return record.app_name.len +| record.summary.len +| record.body.len +| record.app_icon.len;
}

fn history(record: Record) p.NotificationRecordData {
    return .{
        .id = record.id,
        .app_name = record.app_name,
        .summary = record.summary,
        .body = record.body,
        .app_icon = record.app_icon,
        .urgency = record.urgency,
        .time_ms = record.time_ms,
        .closed = record.closed,
        .close_reason = record.close_reason,
    };
}

/// Call only while the event loop owns the history, and serialize within this
/// turn. `painted_id` is evidence from the actual applied native shell leaf,
/// not simply the manager's desire to show a preview.
pub fn snapshot(manager: anytype, a: std.mem.Allocator, painted_id: ?u32) !p.GetNotificationsResult {
    if (manager.history.items.len > model.capacity) return error.ResponseTooLarge;
    var bytes: usize = 0;
    for (manager.history.items) |record| bytes +|= textBytes(record);
    var previews: []const p.ToastData = &.{};
    if (painted_id) |id| {
        const delivery = manager.preview_delivery orelse return error.Busy;
        if (manager.preview.id != id or delivery.id != id or manager.preview.phase == .idle) return error.Busy;
        const rec = manager.history.items[manager.historyIndex(id) orelse return error.Busy];
        bytes +|= textBytes(rec);
        if (bytes > max_text_bytes) return error.ResponseTooLarge;
        const toast = try a.alloc(p.ToastData, 1);
        toast[0] = .{
            .id = rec.id,
            .app_name = rec.app_name,
            .summary = rec.summary,
            .body = rec.body,
            .app_icon = rec.app_icon,
            .urgency = rec.urgency,
            .resident = delivery.resident,
            .transient = delivery.transient,
            .expire_at_ms = delivery.expire_at_ms,
            // Hover holds the presentation, not the actual application
            // expiry above. A native action deadline is never paused.
            .paused = false,
            .closing = manager.preview.retiring or manager.preview.phase == .folding,
        };
        previews = toast;
    }
    if (bytes > max_text_bytes) return error.ResponseTooLarge;
    const records = try a.alloc(p.NotificationRecordData, manager.history.items.len);
    for (manager.history.items, records) |rec, *row| row.* = history(rec);
    return .{ .toasts = previews, .history = records, .dnd = manager.dnd };
}

test "notification fixture bus refuses missing opt-in and foreign or composite addresses" {
    const t = std.testing;
    try t.expect(!fixtureBus(.empty));
    try t.expect(!fixtureBus(.{ .block = .{ .slice = &.{
        opt_in ++ "=1", "REDIWM_FORCE_DBUS=1", "XDG_RUNTIME_DIR=/tmp/fixture",
        "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus",
    } } }));
    try t.expect(!fixtureBus(.{ .block = .{ .slice = &.{
        opt_in ++ "=1", "REDIWM_FORCE_DBUS=1", "XDG_RUNTIME_DIR=/tmp/fixture",
        "DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/fixture/notify-test-bus;unix:path=/run/user/1000/bus",
    } } }));
}
