//! Desktop notifications for jobs that end with no window open (stage S3b,
//! architecture §6): the user closed the last window and chose to keep the
//! jobs running, so nothing else would say how they ended. Methods of
//! `Coordinator`, aliased there.
//!
//! `notify-send` is spawned and never waited for: the coordinator collects
//! the child on a later pass (WNOHANG), so a slow notification daemon holds
//! nothing up. Without `notify-send`, it says so once in the log.
const std = @import("std");
const platform = @import("platform");
const i18n = @import("i18n");
const tr = i18n.tr;
const io_service = @import("io_service.zig");
const Coordinator = @import("io_coordinator.zig").Coordinator;

pub const max_children = 8;

pub const Notifier = struct {
    io: std.Io,
    children: [max_children]platform.child.Pid = undefined,
    count: usize = 0,
    missing: bool = false,
    sink: ?*const fn (io_service.JobRecord, []const u8, []const u8) void = null,

    /// Collects the notifications that are done.
    pub fn reap(self: *Notifier) void {
        var kept: usize = 0;
        for (self.children[0..self.count]) |pid| {
            if (platform.child.reap(pid)) |status| {
                if (status != 0) std.log.warn("Files notification child failed: wait status {d}", .{status});
                continue;
            }
            self.children[kept] = pid;
            kept += 1;
        }
        self.count = kept;
    }

    /// At shutdown: whatever is left is collected, killed if need be.
    pub fn deinit(self: *Notifier) void {
        self.reap();
        if (self.count != 0) std.log.warn("Files notification shutdown: {d} pending children", .{self.count});
        for (self.children[0..self.count]) |pid| platform.child.killAndReap(pid);
        self.count = 0;
    }

    fn send(self: *Notifier, title: []const u8, body: []const u8) void {
        self.reap();
        if (self.missing) return;
        if (self.count == max_children) {
            std.log.warn("Files notification skipped: notifier capacity exhausted", .{});
            return;
        }
        var child = std.process.spawn(self.io, .{
            .argv = &.{ "notify-send", "--app-name=Files", "--icon=system-file-manager", title, body },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| {
            if (err == error.FileNotFound) {
                self.missing = true;
                std.log.info("Files cannot notify: notify-send is not installed", .{});
            } else std.log.warn("Files notification spawn failed: {s}", .{@errorName(err)});
            return;
        };
        self.children[self.count] = child.id.?;
        child.id = null;
        self.count += 1;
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
        .cancelled => tr("File operation cancelled"),
        else => tr("File operation failed"),
    };
    var buf: [160]u8 = undefined;
    const body = if (record.kind == .empty_trash)
        ""
    else if (record.source_count > 1)
        i18n.fmt(&buf, tr("{name} and {count} more"), .{ .name = record.label(), .count = record.source_count - 1 }) catch record.label()
    else
        record.label();
    if (self.sink) |sink| sink(record, title, body) else self.send(title, body);
}

test "notification policy is terminal and independent of unrelated windows" {
    for ([_]io_service.JobState{ .completed, .completed_with_errors, .cancelled, .failed }) |state| {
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
                .cancelled => tr("File operation cancelled"),
                else => tr("File operation failed"),
            };
            ids[count] = record.id;
            titles[count] = std.mem.eql(u8, title, expected) and std.mem.eql(u8, body, "sample");
            count += 1;
        }
    };
    Capture.count = 0;
    var notifier: Notifier = .{ .io = undefined, .sink = Capture.receive };
    for ([_]io_service.JobState{ .completed, .completed_with_errors, .cancelled, .failed }, 0..) |state, index| {
        var record: io_service.JobRecord = .{ .id = @intCast(index + 1), .kind = .copy, .state = state };
        record.setLabel("sample");
        decide(&notifier, record, true);
        record.desktop_notification = true;
        decide(&notifier, record, true);
    }
    try std.testing.expectEqual(@as(usize, 4), Capture.count);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4 }, &Capture.ids);
    for (Capture.titles) |matched| try std.testing.expect(matched);
    try std.testing.expectEqual(@as(usize, 0), notifier.count);
}
