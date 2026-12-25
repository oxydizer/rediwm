//! Desktop notifications for jobs that end with no window open (stage S3b,
//! architecture §6): the user closed the last window and chose to keep the
//! jobs running, so nothing else would say how they ended. Methods of
//! `Coordinator`, aliased there.
//!
//! The coordinator queues notices only. The D-Bus client owns the text
//! and performs transport on its worker.
const std = @import("std");
const NotifyClient = @import("dbus").NotifyClient;
const i18n = @import("i18n");
const tr = i18n.tr;
const io_service = @import("io_service.zig");
const Coordinator = @import("io_coordinator.zig").Coordinator;

pub const Notifier = struct {
    client: NotifyClient = .{},
    sink: ?*const fn (io_service.JobRecord, []const u8, []const u8) void = null,

    pub fn deinit(self: *Notifier) void {
        self.client.deinit();
    }

    pub fn finish(self: *Notifier) void {
        self.client.finish();
    }

    fn send(self: *Notifier, title: []const u8, body: []const u8, completed: bool) void {
        self.client.enqueueWithHints("Files", "system-file-manager", title, body, .{ .transfer_complete = completed }) catch |err| {
            std.log.warn("Files notification could not be queued: {s}", .{@errorName(err)});
        };
    }
};

/// A job ended: with no window open, tell the desktop.
pub fn jobEnded(self: *Coordinator, record: io_service.JobRecord) void {
    // Tests end jobs headless all the time: never on a developer's desktop.
    decide(&self.notifier, record, self.service.anyWindowOpen());
}

pub fn shouldNotify(record: io_service.JobRecord, window_open: bool) bool {
    return record.state.isTerminal() and (record.desktop_notification or !window_open);
}

fn decide(self: *Notifier, record: io_service.JobRecord, window_open: bool) void {
    if (!shouldNotify(record, window_open)) return;
    if (@import("builtin").is_test and self.sink == null) return;
    const title = switch (record.state) {
        .completed => switch (record.kind) {
            .copy => tr("Copy finished"),
            .move => tr("Move finished"),
            .extract => tr("Extraction finished"),
            .delete => tr("Items deleted"),
            .trash => tr("Items moved to Trash"),
            .empty_trash => tr("Trash emptied"),
            .other => tr("File operation finished"),
            .download => tr("Download finished"),
        },
        .completed_with_errors => tr("File operation finished with errors"),
        .canceled => tr("File operation canceled"),
        else => tr("File operation failed"),
    };
    var buf: [160]u8 = undefined;
    const body = if (record.kind == .empty_trash)
        ""
    else if (record.source_count > 1)
        i18n.fmt(&buf, tr("{name} and {count} more"), .{ .name = record.label(), .count = record.source_count - 1 }) catch record.label()
    else
        record.label();
    if (self.sink) |sink| sink(record, title, body) else self.send(title, body, record.state == .completed);
}

test "notification policy is terminal and independent of unrelated windows" {
    for ([_]io_service.JobState{ .completed, .completed_with_errors, .canceled, .failed }) |state| {
        try std.testing.expect(shouldNotify(.{ .state = state, .desktop_notification = true }, true));
        try std.testing.expect(shouldNotify(.{ .state = state, .desktop_notification = true }, false));
        try std.testing.expect(!shouldNotify(.{ .state = state }, true));
        try std.testing.expect(shouldNotify(.{ .state = state }, false));
    }
    try std.testing.expect(!shouldNotify(.{ .state = .planning, .desktop_notification = true }, false));
}

test "notification sink receives distinct terminal outcomes and job identities" {
    const Capture = struct {
        threadlocal var count: usize = 0;
        threadlocal var ids: [4]u64 = undefined;
        threadlocal var titles: [4]bool = undefined;
        fn receive(record: io_service.JobRecord, title: []const u8, body: []const u8) void {
            const expected = switch (record.state) {
                .completed => tr("Copy finished"),
                .completed_with_errors => tr("File operation finished with errors"),
                .canceled => tr("File operation canceled"),
                else => tr("File operation failed"),
            };
            ids[count] = record.id;
            titles[count] = std.mem.eql(u8, title, expected) and std.mem.eql(u8, body, "sample");
            count += 1;
        }
    };
    Capture.count = 0;
    var notifier: Notifier = .{ .sink = Capture.receive };
    for ([_]io_service.JobState{ .completed, .completed_with_errors, .canceled, .failed }, 0..) |state, index| {
        var record: io_service.JobRecord = .{ .id = @intCast(index + 1), .kind = .copy, .state = state };
        record.setLabel("sample");
        decide(&notifier, record, true);
        record.desktop_notification = true;
        decide(&notifier, record, true);
    }
    try std.testing.expectEqual(@as(usize, 4), Capture.count);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4 }, &Capture.ids);
    for (Capture.titles) |matched| try std.testing.expect(matched);
}
