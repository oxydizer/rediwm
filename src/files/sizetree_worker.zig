//! Folder-size workers and their single-directory reads.
const std = @import("std");
const dirwalk = @import("platform").dirwalk;
const c = @import("c_gfx");
const tree = @import("sizetree.zig");
const reclaim = @import("sizetree_reclaim.zig");
const reconcile = @import("sizetree_reconcile.zig");
const mutation_hub = @import("mutation_hub.zig");
const Service = tree.Service;
const Key = tree.Key;
const Allocator = std.mem.Allocator;

fn testPolicy(_: u32, _: u32, _: ?u64) ?bool {
    return true;
}

/// Called with the service mutex held. Keep the worker accounted as
/// active while parked, but let mutation delivery acquire the service lock.
fn waitAndRequeueScan(self: *Service, hub: *mutation_hub.Hub, ref: anytype, path: []const u8) void {
    const before_wait = self.liveId(ref) orelse return;
    self.nodes.items[before_wait].scanning = false;
    self.unlock();
    const open = hub.waitForPublicationReady(path, &self.park_stop);
    self.lockAt(@src());
    if (!open) return;
    const id = self.liveId(ref) orelse return;
    const node = &self.nodes.items[id];
    if (node.self_pending and !node.scanning and !node.waiting_for_parent and node.queued == null)
        self.enqueue(id, node.level);
}

pub const Scratch = struct {
    found: std.ArrayList(Service.Child) = .empty,
    names: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Scratch, a: Allocator) void {
        self.found.deinit(a);
        self.names.deinit(a);
    }

    // Keep the normal working set, and reuse large buffers across a run of
    // large reads. A smaller read or an idle worker gives them back.
    pub fn releaseExcess(self: *Scratch, a: Allocator, idle: bool) void {
        if (reclaim.oversized(self.found.capacity, if (idle) 0 else self.found.items.len, 1024))
            self.found.clearAndFree(a);
        if (reclaim.oversized(self.names.capacity, if (idle) 0 else self.names.items.len, 64 * 1024))
            self.names.clearAndFree(a);
    }
};

pub fn workerLoop(self: *Service) void {
    var path_buf: [4096]u8 = undefined;
    const dir_buf = std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(dirwalk.buffer_align), 65536) catch return;
    defer std.heap.page_allocator.free(dir_buf);
    var scratch: Scratch = .{};
    defer scratch.deinit(self.allocator);

    self.lockAt(@src());
    while (!self.stop) {
        self.drainNotifications();
        if (self.hasPendingRemoval()) {
            const done = self.advanceRemoved(Service.removal_slice_budget);
            if (done) self.maintainBudget();
            self.unlock();
            self.lockAt(@src());
            if (self.stop) break;
        }
        reclaim.run(self);
        var exhausted = false;
        const job = self.takeBudgeted(&path_buf, 64, &exhausted) orelse {
            if (exhausted or self.hasPendingRemoval()) {
                self.unlock();
                self.lockAt(@src());
                continue;
            }
            scratch.releaseExcess(self.allocator, true);
            reclaim.wait(self);
            continue;
        };
        self.working += 1;
        var retry = false;
        switch (job.work) {
            .resolve => |resolution| {
                self.unlock();
                retry = self.resolvePath(resolution);
                resolution.deinit(self.allocator);
                self.lockAt(@src());
            },
            .scan => |scan| {
                // Install notification coverage before observing contents.
                const watch_installed = self.watchDirectory(scan.ref, job.path.?);
                // The path is in this worker's `path_buf`: read it unlocked.
                self.unlock();
                scratch.found.clearRetainingCapacity();
                scratch.names.clearRetainingCapacity();
                const result = readDirectory(self.allocator, job.path.?, scan.ref.key, dir_buf, &scratch.found, &scratch.names);
                self.lockAt(@src());
                self.drainNotifications();
                if (self.acceptScan(scan.ref, scan.revision)) |id| {
                    if (result) |read| {
                        // An absent or replaced path is expected during rename
                        // and removal. Only a successfully opened directory
                        // without a watch means notification coverage failed.
                        if (read.opened and !watch_installed) self.degradeNotifications();
                        if (!read.opened) {
                            if (self.mutation_hub) |hub| {
                                if (hub.beginPublication(scan.hub_epoch, job.path.?)) {
                                    defer hub.endPublication();
                                    if (read.missing) self.lostScan(id, job.path.?) else self.failScan(id);
                                    self.mutation_applied_epoch = scan.hub_epoch;
                                } else {
                                    waitAndRequeueScan(self, hub, scan.ref, job.path.?);
                                }
                            } else {
                                if (read.missing) self.lostScan(id, job.path.?) else self.failScan(id);
                            }
                        } else if (self.mutation_hub) |hub| {
                            // Prepare all allocating reconciliation work before
                            // reserving the publication interval. The service
                            // mutex keeps the tree and local revision stable.
                            var park_for_mutation = false;
                            {
                                var plan: reconcile.Plan = .{};
                                defer plan.deinit(self.allocator);
                                plan.prepare(self, id, scratch.found.items) catch {
                                    self.retryScan(id);
                                    retry = true;
                                };
                                if (!retry) {
                                    if (hub.beginPublication(scan.hub_epoch, job.path.?)) {
                                        plan.publish(self, id, read.own, read.unreadable);
                                        self.mutation_applied_epoch = scan.hub_epoch;
                                        hub.endPublication();
                                        plan.transferRemoved(self);
                                    } else {
                                        park_for_mutation = true;
                                    }
                                }
                            }
                            if (park_for_mutation)
                                waitAndRequeueScan(self, hub, scan.ref, job.path.?);
                        } else {
                            var plan: reconcile.Plan = .{};
                            defer plan.deinit(self.allocator);
                            plan.prepare(self, id, scratch.found.items) catch {
                                self.retryScan(id);
                                retry = true;
                            };
                            if (!retry) {
                                plan.publish(self, id, read.own, read.unreadable);
                                plan.transferRemoved(self);
                            }
                        }
                    } else |_| {
                        self.retryScan(id);
                        retry = true;
                    }
                }
                scratch.releaseExcess(self.allocator, false);
                self.maintainBudget();
            },
        }
        self.working -= 1;
        if (self.working == 0) self.bump();
        if (retry) {
            // Keep the work queued, but avoid spinning under sustained OOM.
            self.unlock();
            const delay: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 10_000_000 };
            _ = c.nanosleep(&delay, null);
            self.lockAt(@src());
        }
    }
    self.unlock();
}

const ReadResult = struct { own: i64 = 0, unreadable: bool = false, opened: bool = true, missing: bool = false };

/// Reads one directory: the apparent size of everything in it that is not a
/// directory, and the directories on the same filesystem (mount points are
/// not followed, nor are links).
fn readDirectory(
    a: Allocator,
    path: [:0]const u8,
    expected: Key,
    buf: []align(dirwalk.buffer_align) u8,
    found: *std.ArrayList(Service.Child),
    names: *std.ArrayList(u8),
) !ReadResult {
    var result: ReadResult = .{};
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
    if (fd < 0) {
        const err = std.c._errno().*;
        return .{ .unreadable = true, .opened = false, .missing = err == c.ENOENT or err == c.ENOTDIR or err == c.ELOOP };
    }
    defer _ = c.close(fd);
    const identity = dirwalk.statFd(fd) orelse return .{ .unreadable = true, .opened = false };
    if (identity.kind != .directory or identity.dev != expected.dev or identity.ino != expected.ino)
        return .{ .opened = false, .missing = true };
    var reader = dirwalk.Reader.init(fd, buf) catch return .{ .unreadable = true, .opened = false };
    defer reader.deinit();
    while (true) {
        const name_ptr = (reader.next() catch {
            result.unreadable = true;
            break;
        }) orelse break;
        const entry = dirwalk.statAt(fd, name_ptr) orelse {
            result.unreadable = true;
            continue;
        };
        if (entry.kind == .directory) {
            if (entry.mount_root or entry.dev != expected.dev) continue;
            const name = std.mem.span(name_ptr);
            // Store lengths until the buffer has finished growing.
            try names.appendSlice(a, name);
            try found.append(a, .{ .key = .{ .dev = entry.dev, .ino = entry.ino }, .name = names.items[names.items.len - name.len ..] });
        } else if (entry.kind == .regular) {
            result.own += @intCast(entry.size);
        }
    }
    // Earlier slices may point at the old allocation. Rebuild them from
    // their lengths after the final append.
    var offset: usize = 0;
    for (found.items) |*child| {
        const end = offset + child.name.len;
        child.name = names.items[offset..end];
        offset = end;
    }
    return result;
}

test "sizetree rejects a directory path replaced with another inode" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const original_path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        "{s}/root",
        .{base},
        0,
    );
    defer std.testing.allocator.free(original_path);
    const old_path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        "{s}/root_old",
        .{base},
        0,
    );
    defer std.testing.allocator.free(old_path);
    const setup = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        "mkdir {s} && printf old > {s}/file",
        .{ original_path, original_path },
        0,
    );
    defer std.testing.allocator.free(setup);
    try std.testing.expectEqual(@as(c_int, 0), c.system(setup));

    const fd = c.open(original_path, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
    if (fd < 0) return error.TestSetupFailed;
    const original = dirwalk.statFd(fd) orelse {
        _ = c.close(fd);
        return error.TestSetupFailed;
    };
    _ = c.close(fd);

    try std.testing.expectEqual(@as(c_int, 0), c.rename(original_path, old_path));
    const replacement = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        "mkdir {s} && printf replacement > {s}/file",
        .{ original_path, original_path },
        0,
    );
    defer std.testing.allocator.free(replacement);
    try std.testing.expectEqual(@as(c_int, 0), c.system(replacement));

    var found: std.ArrayList(Service.Child) = .empty;
    defer found.deinit(std.testing.allocator);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(std.testing.allocator);
    const buf = try std.heap.page_allocator.alignedAlloc(
        u8,
        .fromByteUnits(dirwalk.buffer_align),
        65536,
    );
    defer std.heap.page_allocator.free(buf);

    const result = try readDirectory(
        std.testing.allocator,
        original_path,
        .{ .dev = original.dev, .ino = original.ino },
        buf,
        &found,
        &names,
    );
    try std.testing.expect(!result.opened);
    try std.testing.expect(result.missing);
    try std.testing.expectEqual(@as(usize, 0), found.items.len);
}

test "sizetree discards a directory read when child collection runs out of memory" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(base);
    const path = try a.dupeSentinel(u8, base, 0);
    defer a.free(path);
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
    if (fd < 0) return error.TestSetupFailed;
    defer _ = c.close(fd);
    try std.testing.expectEqual(@as(c_int, 0), c.mkdirat(fd, "child", 0o700));
    const identity = dirwalk.statFd(fd) orelse return error.TestSetupFailed;
    const expected: Key = .{ .dev = identity.dev, .ino = identity.ino };
    var buf: [4096]u8 align(dirwalk.buffer_align) = undefined;

    for (0..3) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        var found: std.ArrayList(Service.Child) = .empty;
        defer found.deinit(allocator);
        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(allocator);
        const read = readDirectory(allocator, path, expected, &buf, &found, &names);
        if (fail_index < 2) {
            try std.testing.expectError(error.OutOfMemory, read);
        } else {
            const result = try read;
            try std.testing.expect(result.opened and !result.unreadable);
            try std.testing.expectEqual(@as(usize, 1), found.items.len);
            try std.testing.expectEqualStrings("child", found.items[0].name);
        }
    }
}


test "sizetree scan publication rejects a read dispatched before mutation" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(base);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/root", .{base}, 0);
    defer a.free(path);
    const setup = try std.fmt.allocPrintSentinel(
        a,
        "mkdir -p {s}/child && printf abc > {s}/file",
        .{ path, path },
        0,
    );
    defer a.free(setup);
    try std.testing.expectEqual(@as(c_int, 0), c.system(setup));

    const fd = c.open(path, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
    if (fd < 0) return error.TestSetupFailed;
    defer _ = c.close(fd);
    const identity = dirwalk.statFd(fd) orelse return error.TestSetupFailed;
    const root_key: Key = .{ .dev = identity.dev, .ino = identity.ino };

    var hub: mutation_hub.Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();

    const svc = try Service.create(a, 0, testPolicy);
    defer svc.destroy();
    try svc.attachMutationHub(&hub);
    var path_buf: [4096]u8 = undefined;
    var root_id: tree.Id = undefined;
    const first = blk: {
        svc.lock();
        defer svc.unlock();
        root_id = try svc.newNode(root_key, path, .visible);
        // This test drives the worker queue directly, without a demand owner.
        // Real requests unpause nodes before scheduling them.
        svc.nodes.items[root_id].paused = false;
        svc.enqueue(root_id, .visible);
        break :blk svc.take(&path_buf) orelse return error.TestSetupFailed;
    };
    const first_scan = switch (first.work) {
        .scan => |scan| scan,
        .resolve => return error.TestSetupFailed,
    };
    var dir_buf: [65536]u8 align(dirwalk.buffer_align) = undefined;
    var scratch: Scratch = .{};
    defer scratch.deinit(a);
    const first_read = try readDirectory(a, first.path.?, first_scan.ref.key, &dir_buf, &scratch.found, &scratch.names);
    try std.testing.expect(first_read.opened);

    const mutation = try hub.begin(path);
    try std.testing.expect(hub.synchronizedEpoch() == null);
    try std.testing.expectEqual(first_scan.hub_epoch, svc.mutation_applied_epoch);
    try hub.end(mutation);
    try svc.mutationDeliveryComplete(mutation);
    try std.testing.expectEqual(hub.currentEpoch(), svc.mutation_applied_epoch);

    svc.lock();
    {
        defer svc.unlock();
        const first_id = svc.acceptScan(first_scan.ref, first_scan.revision) orelse return error.TestSetupFailed;
        var rejected: reconcile.Plan = .{};
        defer rejected.deinit(a);
        try rejected.prepare(svc, first_id, scratch.found.items);
        try std.testing.expect(!hub.beginPublication(first_scan.hub_epoch, path));
        svc.retryScan(first_id);
    }

    const second = blk: {
        svc.lock();
        defer svc.unlock();
        break :blk svc.take(&path_buf) orelse return error.TestSetupFailed;
    };
    const second_scan = switch (second.work) {
        .scan => |scan| scan,
        .resolve => return error.TestSetupFailed,
    };
    try std.testing.expect(second_scan.hub_epoch != first_scan.hub_epoch);
    scratch.found.clearRetainingCapacity();
    scratch.names.clearRetainingCapacity();
    const second_read = try readDirectory(a, second.path.?, second_scan.ref.key, &dir_buf, &scratch.found, &scratch.names);
    try std.testing.expect(second_read.opened);

    svc.lock();
    {
        defer svc.unlock();
        const second_id = svc.acceptScan(second_scan.ref, second_scan.revision) orelse return error.TestSetupFailed;
        var accepted: reconcile.Plan = .{};
        defer accepted.deinit(a);
        try accepted.prepare(svc, second_id, scratch.found.items);
        try std.testing.expect(hub.beginPublication(second_scan.hub_epoch, path));
        accepted.commit(svc, second_id, second_read.own, second_read.unreadable);
        svc.mutation_applied_epoch = second_scan.hub_epoch;
        hub.endPublication();
    }

    try std.testing.expectEqual(@as(i64, 3), svc.nodes.items[root_id].own);
    try std.testing.expectEqual(@as(u32, 2), svc.by_key.count());
    try std.testing.expectEqual(hub.currentEpoch(), svc.mutation_applied_epoch);
}

test "sizetree parked scan preserves parent recovery dependency" {
    var hub: mutation_hub.Hub = undefined;
    try hub.init();
    defer hub.deinit();
    defer hub.close();
    const svc = try Service.create(std.testing.allocator, 0, testPolicy);
    defer svc.destroy();
    try svc.attachMutationHub(&hub);
    svc.lock();
    defer svc.unlock();
    const id = try svc.newNode(.{ .dev = 1, .ino = 2 }, "/root", .visible);
    svc.nodes.items[id].paused = false;
    svc.nodes.items[id].scanning = true;
    svc.nodes.items[id].waiting_for_parent = true;
    waitAndRequeueScan(svc, &hub, svc.refOf(id), "/root");
    try std.testing.expect(!svc.nodes.items[id].scanning);
    try std.testing.expect(svc.nodes.items[id].self_pending);
    try std.testing.expect(svc.nodes.items[id].waiting_for_parent);
    try std.testing.expect(svc.nodes.items[id].queued == null);
    svc.nodes.items[id].waiting_for_parent = false;
    waitAndRequeueScan(svc, &hub, svc.refOf(id), "/root");
    try std.testing.expectEqual(@as(?tree.Level, .visible), svc.nodes.items[id].queued);
}
