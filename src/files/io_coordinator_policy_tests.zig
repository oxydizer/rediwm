//! Jobs an endpoint client submits with a conflict policy
//! (`io_coordinator_policy.zig`): answered by the coordinator, with no
//! window open (so the no-window cancellation is active) and never shown
//! to a window that is open.
const std = @import("std");
const io_coordinator = @import("io_coordinator.zig");
const io_service = @import("io_service.zig");
const support = @import("io_coordinator_test_support.zig");
const io_job_results = @import("io_job_results.zig");

const Fixture = struct {
    allocator: std.mem.Allocator = std.testing.allocator,
    temp_buffer: [256]u8 = undefined,
    temp: []const u8 = "",
    source: []u8 = "",
    destination_dir: []u8 = "",
    destination: []u8 = "",

    /// `payload.txt` to copy, and a folder that already holds one.
    fn init(self: *Fixture) !void {
        self.temp = try support.makeTempDir(&self.temp_buffer);
        self.source = try support.join(self.allocator, self.temp, "payload.txt");
        self.destination_dir = try support.join(self.allocator, self.temp, "destination");
        self.destination = try support.join(self.allocator, self.destination_dir, "payload.txt");
        try support.makeDirectory(self.destination_dir);
        try support.writeFile(self.source, "source contents");
        try support.writeFile(self.destination, "existing contents");
    }

    fn deinit(self: *Fixture) void {
        self.allocator.free(self.source);
        self.allocator.free(self.destination_dir);
        self.allocator.free(self.destination);
        removeTree(self.temp);
    }

    /// The names in the destination folder, sorted, joined by '|'.
    fn listing(self: *Fixture, buf: []u8) ![]const u8 {
        var names: [8][]const u8 = undefined;
        var storage: [8][64]u8 = undefined;
        var count: usize = 0;
        const dir_z = try support.allocZ(self.allocator, self.destination_dir);
        defer self.allocator.free(dir_z);
        const c = @import("c.zig").api;
        const dir = c.opendir(dir_z) orelse return error.OpenFailed;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |entry| {
            const name = std.mem.sliceTo(&entry.*.d_name, 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (count == names.len or name.len > storage[0].len) return error.TooManyEntries;
            @memcpy(storage[count][0..name.len], name);
            names[count] = storage[count][0..name.len];
            count += 1;
        }
        std.mem.sort([]const u8, names[0..count], {}, lessThan);
        var writer: std.Io.Writer = .fixed(buf);
        for (names[0..count], 0..) |name, i| {
            if (i > 0) try writer.writeByte('|');
            try writer.writeAll(name);
        }
        return writer.buffered();
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn removeTree(path: []const u8) void {
    var buf: [512]u8 = undefined;
    const names = [_][]const u8{ "destination/payload.txt", "destination/payload (1).txt", "payload.txt" };
    for (names) |name| {
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ path, name }) catch continue;
        support.cleanup(full, false);
    }
    const dest = std.fmt.bufPrint(&buf, "{s}/destination", .{path}) catch return;
    support.cleanup(dest, true);
    support.cleanup(path, true);
}

/// Submits a copy as an endpoint client would.
fn submitExternal(
    allocator: std.mem.Allocator,
    handle: io_service.ExternalHandle,
    policy: io_service.ConflictPolicy,
    destination: []const u8,
    source: []const u8,
    tag: []const u8,
) !io_service.JobId {
    const sources = [_][]const u8{source};
    const payload = try io_service.OwnedPayload.createTransfer(allocator, .copy, destination, &sources);
    payload.data.transfer.conflict_policy = policy;
    try payload.setClientTag(tag);
    payload.report_results = true;
    var command: io_service.Command = .{ .kind = .submit_job, .payload = payload };
    defer command.deinitPayload();
    return handle.submit(&command);
}

/// Follows one job through an external consumer until its final record.
/// Fails if any record of it ever offered a conflict to a window.
fn waitFinal(service: *io_service.Service, handle: io_service.ExternalHandle, job_id: io_service.JobId, hidden: bool) !io_service.JobRecord {
    var out: [16]io_service.JobRecord = undefined;
    for (0..2000) |_| {
        const result = handle.fetchChanges(&out);
        for (out[0..result.count]) |record| {
            if (record.id != job_id) continue;
            if (hidden) try std.testing.expectEqual(@as(u64, 0), record.pending_conflict);
            if (record.state.isTerminal()) return record;
        }
        if (result.more) continue;
        if (support.waitReadable(service.externalWakeFd(), 10)) _ = service.drainExternalWake();
    }
    return error.Timeout;
}

fn runPolicy(policy: io_service.ConflictPolicy, with_window: bool, expected_state: io_service.JobState, expected_listing: []const u8, expected_result: io_job_results.Status, landed_as: ?[]const u8) !void {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(f.allocator, std.testing.io, &service);

    var handle = try service.registerExternal();
    var window: ?io_service.Handle = if (with_window) try service.registerWindow() else null;
    var window_view: ?support.View = if (window) |w| support.View.init(w, &service) else null;
    defer {
        if (window) |*w| w.close();
        coordinator.deinit();
        handle.close();
    }

    const job_id = try submitExternal(f.allocator, handle, policy, f.destination_dir, f.source, "drop-7");
    const final = try waitFinal(&service, handle, job_id, policy != .ask);

    // Reported under the id the submitter was given, as its own job.
    try std.testing.expectEqual(job_id, final.id);
    try std.testing.expectEqual(handle.id, final.origin_window_id);
    try std.testing.expectEqualStrings("drop-7", final.clientTag());
    try std.testing.expectEqual(expected_state, final.state);

    // What became of the one source, for the submitter only, once.
    const results = handle.takeResults(job_id).?;
    defer results.destroy();
    try std.testing.expect(handle.takeResults(job_id) == null);
    try std.testing.expectEqual(@as(usize, 1), results.items.len);
    try std.testing.expectEqualStrings(f.source, results.items[0].source);
    try std.testing.expectEqual(expected_result, results.items[0].status);
    if (landed_as) |name| {
        var path_buf: [512]u8 = undefined;
        const expected_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ f.destination_dir, name });
        try std.testing.expectEqualStrings(expected_path, results.items[0].path.?);
    } else try std.testing.expect(results.items[0].path == null);

    if (window_view) |*view| {
        try view.sync();
        if (view.find(job_id)) |record| try std.testing.expectEqual(@as(u64, 0), record.pending_conflict);
    }

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(expected_listing, try f.listing(&buf));
    // Never overwritten.
    const kept = try support.readFile(f.allocator, f.destination);
    defer f.allocator.free(kept);
    try std.testing.expectEqualStrings("existing contents", kept);
}

test "a skip policy answers an external job's conflict with no window open" {
    try runPolicy(.skip, false, .completed, "payload.txt", .skipped, null);
}

test "a cancel policy ends an external job at its first conflict" {
    try runPolicy(.cancel, false, .cancelled, "payload.txt", .cancelled, null);
}

test "a rename policy keeps both, and the free-name lookup survives the no-window cancellation" {
    try runPolicy(.rename, false, .completed, "payload (1).txt|payload.txt", .done, "payload (1).txt");
}

test "a window never sees the conflict of a job its policy answers" {
    try runPolicy(.rename, true, .completed, "payload (1).txt|payload.txt", .done, "payload (1).txt");
}

test "an endpoint client's ask waits with no window open, wants a host window, and a window answers it" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    var service: io_service.Service = .{};
    try service.init();
    defer service.deinit();
    var coordinator: io_coordinator.Coordinator = undefined;
    try coordinator.init(f.allocator, std.testing.io, &service);
    var handle = try service.registerExternal();
    defer {
        coordinator.deinit();
        handle.close();
    }

    const job_id = try submitExternal(f.allocator, handle, .ask, f.destination_dir, f.source, "ask-1");
    // Held, not cancelled for want of a window: the process is asked for one.
    var conflict: u64 = 0;
    var out: [16]io_service.JobRecord = undefined;
    for (0..2000) |_| {
        const result = handle.fetchChanges(&out);
        for (out[0..result.count]) |record| if (record.id == job_id) {
            try std.testing.expect(!record.state.isTerminal());
            if (record.pending_conflict != 0) conflict = record.pending_conflict;
        };
        if (conflict != 0 and service.conflictHostWanted()) break;
        if (support.waitReadable(service.externalWakeFd(), 10)) _ = service.drainExternalWake();
    } else return error.Timeout;
    // Still held a while later.
    _ = @import("c.zig").api.usleep(100 * 1000);
    try std.testing.expect(service.conflictHostWanted());

    // The host window opens and answers like any window.
    var window = try service.registerWindow();
    defer window.close();
    try support.resolveConflict(f.allocator, window, conflict, .skip);
    const final = try waitFinal(&service, handle, job_id, false);
    try std.testing.expectEqual(io_service.JobState.completed, final.state);
    try std.testing.expect(!service.conflictHostWanted());
    const kept = try support.readFile(f.allocator, f.destination);
    defer f.allocator.free(kept);
    try std.testing.expectEqualStrings("existing contents", kept);
}
