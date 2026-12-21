//! Verify allocated capacities and exercise worker interleavings directly.
const std = @import("std");
const c = @import("c_gfx");
const tree = @import("sizetree.zig");
const reclaim = @import("sizetree_reclaim.zig");
const resolution = @import("sizetree_resolution.zig");
const worker = @import("sizetree_worker.zig");
const Service = tree.Service;
const Id = tree.Id;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const peak = 1200;

fn auto(_: u32, _: u32, _: ?u64) ?bool {
    return true;
}

fn key(ino: u64) tree.Key {
    return .{ .dev = 1, .ino = ino };
}

fn bind(svc: *Service, owner: *tree.Owner, path: []const u8, ino: u64) !Id {
    try expect(svc.requestOwned(owner, path, .visible, .{}));
    const job = resolution.take(svc) orelse return error.MissingResolution;
    defer job.deinit(svc.allocator);
    try std.testing.expectEqualStrings(path, job.path);
    try expect(!svc.resolved(job, key(ino), true));
    return svc.by_key.get(key(ino)).?;
}

fn child(ino: u64) Service.Child {
    return .{ .key = key(ino), .name = @constCast("member") };
}

fn finish(svc: *Service, id: Id, bytes: i64, found: []const Service.Child) !void {
    svc.unqueue(id);
    try svc.finishScan(id, bytes, found, false);
}

test "sizetree reclaim cursor prevents node compaction between slices" {
    const svc = try Service.create(std.testing.allocator, 0, auto);
    defer svc.destroy();

    const root = try svc.newNode(key(1), "/root", .background);
    var parent = root;
    for (2..peak) |ino| {
        const id = try svc.newNode(key(ino), "member", .background);
        try svc.attach(parent, id);
        parent = id;
    }
    const survivor = try svc.newNode(key(peak + 1), "/survivor", .background);
    var cursor = Service.ReclaimCursor.init(svc, root, .removed);

    const first_child = svc.nodes.items[root].children.items[0];
    const stale = svc.refOf(first_child);
    try equal(@as(?Id, null), svc.findNode(key(2)));
    try equal(@as(?Id, null), svc.liveId(stale));
    try expect(svc.isVisible(survivor));
    try expect(!cursor.advance(svc, 1));
    try equal(first_child, cursor.node);
    try equal(@as(usize, 1), svc.reclaim_cursors);
    const length_before = svc.nodes.items.len;
    // Reach the actual compaction threshold while the cursor still owns slots.
    while (!reclaim.oversized(svc.nodes.capacity, svc.liveNodeCount(), 256)) {
        try expect(!cursor.advance(svc, 1));
    }
    const suspended_node = cursor.node;
    for (0..3) |_| try reclaim.pass(svc);
    try equal(length_before, svc.nodes.items.len);
    try equal(suspended_node, cursor.node);
    try equal(survivor, svc.findNode(key(peak + 1)).?);

    while (!cursor.advance(svc, 17)) {}
    try expect(cursor.advance(svc, 17));
    try equal(@as(usize, 0), svc.reclaim_cursors);
    try equal(@as(usize, 0), svc.retired_roots);
    try equal(@as(usize, 1), svc.liveNodeCount());
    try reclaim.pass(svc);
    try equal(@as(usize, 1), svc.nodes.items.len);
    try equal(@as(?Id, null), svc.findNode(key(1)));
    try equal(@as(Id, 0), svc.findNode(key(peak + 1)).?);
}

test "sizetree reclaims scattered slots and shared containers while preserving work and LRU order" {
    const svc = try Service.createWithBudgets(std.testing.allocator, 0, auto, .{ .path_entries = 6 });
    defer svc.destroy();
    var old = svc.registerOwner();
    defer old.deinit();
    var burst = svc.registerOwner();
    defer burst.deinit();
    var active = svc.registerOwner();
    defer active.deinit();

    const first = try bind(svc, &old, "/first", 1);
    try finish(svc, first, 11, &.{});
    const bulk = try bind(svc, &burst, "/bulk", 2);
    var children: [peak]Service.Child = undefined;
    for (&children, 100..) |*item, ino| item.* = child(ino);
    try finish(svc, bulk, 1, &children);
    var path_buf: [4096]u8 = undefined;
    const stale = svc.take(&path_buf).?.work.scan.ref;
    for (0..peak) |i| {
        var name: [32]u8 = undefined;
        try expect(svc.requestOwned(&burst, try std.fmt.bufPrint(&name, "/bulk/{d}", .{i}), .visible, .{}));
    }
    // Retain the peak while creating a live island beyond the soon-dead slots.
    // The pending bulk paths must not get in the way of the test resolutions.
    for (0..peak) |i| {
        var name: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "/bulk/{d}", .{i});
        svc.stopPath(&burst, path);
    }
    const root = try bind(svc, &active, "/root", 3);
    var direct_children: [200]Service.Child = undefined;
    direct_children[0] = child(4);
    for (direct_children[1..], 2000..) |*item, ino| item.* = child(ino);
    try finish(svc, root, 21, &direct_children);
    try finish(svc, root, 21, direct_children[0..1]);
    const member = svc.by_key.get(key(4)).?;
    try finish(svc, member, 31, &.{ child(5), .{ .key = key(6), .name = @constCast("other") } });
    const nested = try bind(svc, &active, "/root/member/member", 5);
    const latest = try bind(svc, &old, "/latest", 7);
    try finish(svc, latest, 71, &.{});
    svc.forgetPath(&active, "/root"); // Only the independently demanded descendant protects this root.
    svc.forgetPath(&active, "/root/member/member");
    svc.lostScan(member, "/root/member");
    var recovery = svc.registerOwner();
    defer recovery.deinit();
    try equal(member, try bind(svc, &recovery, "/moved", 4));
    try finish(svc, member, 31, &.{ child(5), .{ .key = key(6), .name = @constCast("other") } });
    _ = try bind(svc, &active, "/moved/member", 5);
    _ = try bind(svc, &active, "/moved/other", 6);
    recovery.clear();
    try expect(svc.nodes.items[member].path_missing);

    svc.live_node_budget = 6;
    burst.deinit(); // Releases retained Stops as well as the large root.
    burst = svc.registerOwner();
    old.clear();
    try expect(!svc.by_key.contains(key(2)));
    try equal(@as(usize, 6), svc.liveNodeCount());
    const other_id = svc.by_key.get(key(6)).?;
    svc.unqueue(nested);
    svc.unqueue(other_id);
    svc.enqueue(nested, .visible);
    svc.enqueue(other_id, .visible);
    const in_flight = svc.take(&path_buf).?.work.scan.ref;
    try equal(nested, in_flight.id);
    try std.testing.expectEqualStrings("/moved/member", std.mem.sliceTo(&path_buf, 0));
    svc.request(&active, "/resolving", .background, .{});
    const resolving = resolution.take(svc).?;
    defer resolving.deinit(svc.allocator);
    svc.request(&active, "/queued", .background, .{});
    try expect(svc.nodes.items.len > peak);
    try expect(svc.nodes.capacity > 4 * 256);
    try expect(svc.by_key.capacity() > 4 * 256);
    try expect(svc.inactive_roots.capacity > 4 * 256);
    try expect(svc.paths.capacity() > 4 * 256);
    try expect(svc.inactive_paths.capacity > 4 * 256);
    try equal(first, svc.inactive_roots.items[0]);
    const oldest_path = svc.inactive_paths.items[0];
    const queued_count = svc.queued_count;

    while (reclaim.sharedOversized(svc)) try reclaim.pass(svc);
    try reclaim.pass(svc); // The queued child-array candidate moved with the root.

    try equal(@as(usize, 6), svc.nodes.items.len);
    try equal(@as(usize, 256), svc.nodes.capacity);
    try equal(@as(u32, 512), svc.by_key.capacity());
    try equal(@as(usize, 256), svc.inactive_roots.capacity);
    try equal(@as(u32, 512), svc.paths.capacity());
    try equal(@as(usize, 256), svc.inactive_paths.capacity);
    try equal(tree.no_id, svc.free_head);
    try equal(key(1), svc.nodes.items[svc.inactive_roots.items[0]].key);
    try equal(oldest_path, svc.inactive_paths.items[0]);
    try equal(queued_count, svc.queued_count);
    try equal(@as(?Id, null), svc.liveId(stale));
    const mapped_root = svc.by_key.get(key(3)).?;
    const mapped_member = svc.by_key.get(key(4)).?;
    const mapped_nested = svc.liveId(in_flight).?;
    try expect(root != mapped_root and member != mapped_member and nested != mapped_nested);
    try equal(mapped_member, svc.paths.get("/moved").?.node);
    try equal(mapped_nested, svc.paths.get("/moved/member").?.node);
    try equal(mapped_member, svc.nodes.items[mapped_nested].parent);
    try equal(@as(usize, 32), svc.nodes.items[mapped_root].children.capacity);
    try equal(@as(usize, 2), svc.nodes.items[mapped_root].subtree_demand);
    try equal(@as(i64, 52), svc.nodes.items[mapped_root].total);
    try equal(@as(u32, 2), svc.nodes.items[mapped_root].pending);
    try finish(svc, mapped_nested, 41, &.{});
    const queued = svc.take(&path_buf).?.work.resolve;
    defer queued.deinit(svc.allocator);
    try std.testing.expectEqualStrings("/queued", queued.path);
    const other = svc.take(&path_buf).?;
    try equal(key(6), other.work.scan.ref.key);
    try std.testing.expectEqualStrings("/moved/other", other.path.?);
    try finish(svc, svc.liveId(other.work.scan.ref).?, 51, &.{});
    try equal(@as(i64, 144), svc.nodes.items[mapped_root].total);
    try equal(@as(u32, 0), svc.nodes.items[mapped_root].pending);

    try expect(!svc.resolved(resolving, stale.key, true));
    try equal(@as(?Id, null), svc.liveId(stale));
    try expect(!svc.by_key.contains(key(1))); // Dispatch and eviction still honor the original LRU.
    try expect(!svc.resolved(queued, key(8), true));
    try equal(@as(Id, 0), svc.by_key.get(key(8)).?); // Reuse an ID freed after compaction.
}

test "sizetree node compaction publishes nothing when any preparation allocation fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const svc = try Service.create(failing.allocator(), 0, auto);
    defer svc.destroy();
    for (1..peak) |ino| _ = try svc.newNode(key(ino), "/old", .background);
    const last = try svc.newNode(key(peak), "/keep", .visible);
    const ref = svc.refOf(last);
    for (0..last) |id| svc.freeSubtree(@intCast(id), .evicted);
    const nodes = svc.nodes.items.ptr;
    const roots = svc.inactive_roots.items.ptr;
    const free_head = svc.free_head;
    var capacity = svc.nodes.capacity;

    for (0..4) |allocation| {
        failing.fail_index = failing.alloc_index + allocation;
        try std.testing.expectError(error.OutOfMemory, reclaim.pass(svc));
        try equal(nodes, svc.nodes.items.ptr);
        try equal(roots, svc.inactive_roots.items.ptr);
        try equal(capacity, svc.nodes.capacity);
        try equal(free_head, svc.free_head);
        try equal(last, svc.liveId(ref).?);
        try equal(last, svc.by_key.get(key(peak)).?);
    }
    failing.fail_index = std.math.maxInt(usize);
    try reclaim.pass(svc);
    try equal(@as(Id, 0), svc.liveId(ref).?);
    capacity = svc.nodes.capacity;
    const allocations = failing.allocations;
    for (0..10) |_| try reclaim.pass(svc);
    try equal(allocations, failing.allocations);
    try equal(capacity, svc.nodes.capacity);
}

test "sizetree reclaims child and owner capacities with headroom across two growth cycles" {
    const svc = try Service.create(std.testing.allocator, 0, auto);
    defer svc.destroy();
    var owner = svc.registerOwner();
    defer owner.deinit();
    const root = try bind(svc, &owner, "/root", 1);
    for (0..2) |_| {
        var children: [200]Service.Child = undefined;
        for (&children, 2..) |*item, ino| item.* = child(ino);
        try finish(svc, root, 23, &children);
        owner.beginViewport();
        for (0..200) |i| {
            var name: [32]u8 = undefined;
            try expect(svc.requestOwned(&owner, try std.fmt.bufPrint(&name, "/view/{d}", .{i}), .visible, .{}));
        }
        owner.endViewport();
        svc.stopPath(&owner, "/view/0");
        const storage = owner.storage.?;
        try expect(storage.visible.capacity >= 200);
        try expect(storage.records.capacity() >= 200);
        try expect(svc.nodes.items[root].children.capacity >= 200);

        try finish(svc, root, 29, children[0..2]);
        owner.beginViewport();
        svc.request(&owner, "/root", .visible, .{});
        svc.request(&owner, "/view/1", .visible, .{});
        owner.endViewport();
        try expect(svc.rootHasDemand(root));
        try reclaim.pass(svc);
        try equal(@as(usize, 32), svc.nodes.items[root].children.capacity);
        try equal(@as(usize, 32), storage.visible.capacity);
        try equal(@as(u32, 64), storage.records.capacity());
        try equal(@as(i64, 29), svc.lookup("/root").bytes);
        try equal(tree.Status.idle, svc.lookupOwned(&owner, "/view/0").status);

        // Modest regrowth leaves the same allocations in place.
        const children_ptr = svc.nodes.items[root].children.items.ptr;
        const visible_ptr = storage.visible.items.ptr;
        try finish(svc, root, 29, children[0..16]);
        svc.request(&owner, "/view/2", .visible, .{});
        try reclaim.pass(svc);
        try equal(children_ptr, svc.nodes.items[root].children.items.ptr);
        try equal(visible_ptr, storage.visible.items.ptr);
        try equal(@as(usize, 3), storage.visible.items.len);
    }
}

test "sizetree workers reuse large scratch on large reads and release it after small reads or idle" {
    const a = std.testing.allocator;
    var scratch: worker.Scratch = .{};
    defer scratch.deinit(a);
    try scratch.found.resize(a, 8192);
    try scratch.names.resize(a, 512 * 1024);
    const found_capacity = scratch.found.capacity;
    const names_capacity = scratch.names.capacity;
    scratch.releaseExcess(a, false);
    try equal(found_capacity, scratch.found.capacity);
    try equal(names_capacity, scratch.names.capacity);
    scratch.found.shrinkRetainingCapacity(20);
    scratch.names.shrinkRetainingCapacity(200);
    scratch.releaseExcess(a, false);
    try equal(@as(usize, 0), scratch.found.capacity);
    try equal(@as(usize, 0), scratch.names.capacity);
    try scratch.found.resize(a, 8192);
    try scratch.names.resize(a, 512 * 1024);
    scratch.releaseExcess(a, true);
    try equal(@as(usize, 0), scratch.found.capacity);
    try equal(@as(usize, 0), scratch.names.capacity);
}

test "sizetree device policy memoization bounds storage and checks identity on collisions" {
    var cache: resolution.DevicePolicyCache = .{};
    for (1..4097) |id| {
        const mount: resolution.DevicePolicyCache.Identity = .{ .dev = 61, .mount_id = id };
        cache.put(mount, id % 2 == 0);
        try equal(@as(?bool, id % 2 == 0), cache.get(mount));
    }
    try equal(@as(usize, 256), cache.slots.len);
    var retained: usize = 0;
    for (1..4097) |id| {
        if (cache.get(.{ .dev = 61, .mount_id = id })) |allowed| {
            try equal(id % 2 == 0, allowed);
            retained += 1;
        }
    }
    try expect(retained > 0 and retained <= cache.slots.len);
}

test "sizetree idle worker retries reclamation without further requests" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const svc = try Service.createWithBudget(failing.allocator(), 1, auto, 1);
    defer svc.destroy();
    {
        svc.lock();
        defer svc.unlock();
        for (0..peak) |ino| _ = try svc.newNode(key(ino), "/old", .background);
        failing.fail_index = failing.alloc_index;
        svc.maintainBudget();
        try equal(@as(usize, 1), svc.liveNodeCount());
        try expect(!failing.has_induced_failure);
        try expect(svc.nodes.capacity > 4 * 256);
    }
    try waitForMaintenance(svc, true);
    svc.lock();
    failing.fail_index = std.math.maxInt(usize);
    svc.unlock();
    try waitForMaintenance(svc, false);
}

fn waitForMaintenance(svc: *Service, failed: bool) !void {
    const start = tree.nowMs();
    while (tree.nowMs() - start < 5000) {
        svc.lock();
        const ready = if (failed) svc.reclamation.retry_after_ms != 0 else svc.nodes.capacity == 256;
        svc.unlock();
        if (ready) return;
        const delay: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 10 * std.time.ns_per_ms };
        _ = c.nanosleep(&delay, null);
    }
    return error.MaintenanceTimedOut;
}

test "sizetree retired binding rejects stale resolution and preserves replacement identity" {
    const svc = try Service.create(std.testing.allocator, 0, auto);
    defer svc.destroy();
    var owner = svc.registerOwner();
    defer owner.deinit();

    const root = try bind(svc, &owner, "/old", 1);
    try finish(svc, root, 42, &.{child(2)});
    const member = try bind(svc, &owner, "/old/member", 2);
    const stale_ref = svc.refOf(member);
    const entry = svc.paths.get("/old/member").?;
    svc.queueResolution(entry);
    const stale_job = resolution.take(svc).?;
    defer stale_job.deinit(svc.allocator);

    var cursor = Service.ReclaimCursor.init(svc, root, .removed);
    try expect(!cursor.advance(svc, 1));
    try equal(@as(?Id, null), svc.liveId(stale_ref));
    try equal(tree.Status.unknown, svc.lookup("/old/member").status);
    try expect(svc.resolved(stale_job, key(2), true));
    try equal(tree.no_id, entry.node);

    const replacement_job = resolution.take(svc).?;
    defer replacement_job.deinit(svc.allocator);
    try expect(replacement_job.id != stale_job.id);
    try expect(!svc.resolved(replacement_job, key(2), true));
    const replacement = entry.node;
    try expect(replacement != member);
    try equal(@as(?Id, replacement), svc.findNode(key(2)));
    try equal(@as(?Id, null), svc.liveId(stale_ref));

    while (!cursor.advance(svc, 1)) {}
    try equal(@as(?Id, replacement), svc.findNode(key(2)));
    try equal(replacement, entry.node);
    try equal(@as(usize, 1), svc.nodes.items[replacement].subtree_demand);
    try equal(@as(usize, 0), svc.retired_roots);
}

test "sizetree request detaches retired binding before changing demand" {
    const svc = try Service.create(std.testing.allocator, 0, auto);
    defer svc.destroy();
    var owner = svc.registerOwner();
    defer owner.deinit();
    const root = try bind(svc, &owner, "/old", 1);
    var cursor = Service.ReclaimCursor.init(svc, root, .removed);
    try expect(svc.requestOwned(&owner, "/old", .background, .{}));
    const entry = svc.paths.get("/old").?;
    try equal(tree.no_id, entry.node);
    const job = resolution.take(svc).?;
    defer job.deinit(svc.allocator);
    try expect(!svc.resolved(job, key(1), true));
    const replacement = entry.node;
    try expect(replacement != root);
    try expect(cursor.advance(svc, 1));
    try equal(@as(?Id, replacement), svc.findNode(key(1)));
    try equal(@as(usize, 1), svc.nodes.items[replacement].subtree_demand);
}

test "sizetree reclaim charges each path binding against slice budget" {
    const svc = try Service.create(std.testing.allocator, 0, auto);
    defer svc.destroy();
    var owner = svc.registerOwner();
    defer owner.deinit();
    const root = try bind(svc, &owner, "/alias0", 1);
    for (1..8) |i| {
        var buf: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "/alias{d}", .{i});
        try equal(root, try bind(svc, &owner, path, 1));
    }
    var cursor = Service.ReclaimCursor.init(svc, root, .removed);
    for (0..8) |_| {
        const entry = svc.nodes.items[root].paths.?;
        try expect(!cursor.advance(svc, 1));
        try equal(tree.no_id, entry.node);
        try equal(@as(usize, 1), svc.liveNodeCount());
    }
    try expect(svc.nodes.items[root].paths == null);
    try expect(cursor.advance(svc, 1));
    try equal(@as(usize, 0), svc.liveNodeCount());
}

test "sizetree scheduler budget distinguishes stale queue from idle" {
    const svc = try Service.create(std.testing.allocator, 0, auto);
    defer svc.destroy();
    var owner = svc.registerOwner();
    defer owner.deinit();
    const root = try bind(svc, &owner, "/old", 1);
    var children: [8]Service.Child = undefined;
    for (&children, 2..) |*item, ino| item.* = child(ino);
    try finish(svc, root, 0, &children);
    const survivor = try bind(svc, &owner, "/survivor", 100);
    var cursor = Service.ReclaimCursor.init(svc, root, .removed);
    var path_buf: [4096]u8 = undefined;
    var exhausted = false;
    try expect(svc.takeBudgeted(&path_buf, 2, &exhausted) == null);
    try expect(exhausted);
    var selected: ?Service.TakenWork = null;
    for (0..8) |_| {
        selected = svc.takeBudgeted(&path_buf, 2, &exhausted);
        if (selected != null) break;
        try expect(exhausted);
    }
    try equal(survivor, selected.?.work.scan.ref.id);
    while (!cursor.advance(svc, 2)) {}
}

test "sizetree service owns pending removal and charges physical slots until freed" {
    const svc = try Service.create(std.testing.allocator, 0, auto);
    defer svc.destroy();
    const first = try svc.newNode(key(1), "/first", .background);
    const member = try svc.newNode(key(2), "member", .background);
    try svc.attach(first, member);
    const second = try svc.newNode(key(3), "/second", .background);
    svc.queueRemoved(first);
    svc.queueRemoved(second);
    try expect(svc.hasPendingRemoval());
    try equal(@as(usize, 3), svc.liveNodeCount());
    try equal(@as(?Id, null), svc.findNode(key(2)));
    try expect(!svc.advanceRemoved(1));
    try equal(@as(usize, 2), svc.liveNodeCount());
    try expect(!svc.advanceRemoved(1));
    try equal(@as(usize, 2), svc.liveNodeCount());
    // Leave an active cursor for destroy; the testing allocator checks leaks.
    try expect(svc.pending_cursor != null);
}

test "sizetree service shutdown drains queued and active retirement" {
    const svc = try Service.create(std.testing.allocator, 0, auto);
    defer svc.destroy();
    const first = try svc.newNode(key(1), "/first", .background);
    const second = try svc.newNode(key(2), "/second", .background);
    const member = try svc.newNode(key(3), "member", .background);
    try svc.attach(second, member);
    svc.queueRemoved(first);
    svc.queueRemoved(second);
    try expect(!svc.advanceRemoved(1));
    try expect(svc.pending_cursor != null);
    try equal(first, svc.pending_removed);
}


// Seed retirement while workers are excluded by the mutex. Once released,
// the real worker loop must drain it without a scan or resolution request.
test "sizetree workers drain pending retirement and preserve replacement identity" {
    const svc = try Service.create(std.testing.allocator, 2, auto);
    defer svc.destroy();
    const replacement_ref = blk: {
        svc.lock();
        defer svc.unlock();
        const root = try svc.newNode(key(1), "/old", .background);
        for (2..8192) |ino| {
            const member = try svc.newNode(key(ino), "member", .background);
            try svc.attach(root, member);
        }
        const stale = svc.refOf(root);
        svc.queueRemoved(root);
        try expect(!svc.advanceRemoved(Service.removal_slice_budget));
        const replacement = try svc.newNode(key(1), "/replacement", .background);
        try equal(@as(?Id, null), svc.liveId(stale));
        _ = c.pthread_cond_broadcast(&svc.cond);
        break :blk svc.refOf(replacement);
    };
    const start = tree.nowMs();
    while (tree.nowMs() - start < 5000) {
        {
            svc.lock();
            defer svc.unlock();
            const replacement = svc.liveId(replacement_ref) orelse return error.ReplacementLost;
            try equal(@as(?Id, replacement), svc.findNode(key(1)));
            if (!svc.hasPendingRemoval()) {
                try equal(@as(usize, 1), svc.liveNodeCount());
                try equal(@as(usize, 0), svc.retired_roots);
                try equal(@as(usize, 0), svc.reclaim_cursors);
                return;
            }
        }
        const delay: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = std.time.ns_per_ms };
        _ = c.nanosleep(&delay, null);
    }
    return error.RetirementTimedOut;
}

test "sizetree shutdown joins workers with pending retirement" {
    const svc = try Service.create(std.testing.allocator, 2, auto);
    defer svc.destroy();
    {
        svc.lock();
        defer svc.unlock();
        const root = try svc.newNode(key(1), "/old", .background);
        for (2..8192) |ino| {
            const member = try svc.newNode(key(ino), "member", .background);
            try svc.attach(root, member);
        }
        svc.queueRemoved(root);
        try expect(!svc.advanceRemoved(Service.removal_slice_budget));
        _ = c.pthread_cond_broadcast(&svc.cond);
    }
    svc.requestStop();
}


test "sizetree pending retirement does not evict unrelated roots to pay for retired slots" {
    const svc = try Service.createWithBudget(std.testing.allocator, 0, auto, 2);
    defer svc.destroy();
    const root = try svc.newNode(key(1), "/old", .background);
    for (2..1024) |ino| {
        const member = try svc.newNode(key(ino), "member", .background);
        try svc.attach(root, member);
    }
    const survivor = try svc.newNode(key(1024), "/survivor", .background);
    const survivor_ref = svc.refOf(survivor);
    svc.queueRemoved(root);
    while (svc.hasPendingRemoval()) {
        svc.maintainBudget();
        try equal(@as(?Id, survivor), svc.liveId(survivor_ref));
        _ = svc.advanceRemoved(Service.removal_slice_budget);
    }
    svc.maintainBudget();
    try equal(@as(usize, 1), svc.liveNodeCount());
    try equal(@as(?Id, survivor), svc.liveId(survivor_ref));
}

test "sizetree live workers reclaim while viewport demand changes" {
    const svc = try Service.createWithBudget(std.testing.allocator, 2, auto, 32);
    defer svc.destroy();
    var owner = svc.registerOwner();
    defer owner.deinit();
    {
        svc.lock();
        defer svc.unlock();
        const root = try svc.newNode(key(1), "/old", .background);
        for (2..8192) |ino| {
            const member = try svc.newNode(key(ino), "member", .background);
            try svc.attach(root, member);
        }
        svc.queueRemoved(root);
        try expect(!svc.advanceRemoved(Service.removal_slice_budget));
        _ = c.pthread_cond_broadcast(&svc.cond);
    }
    // Use a temporary empty directory so requests exercise real resolution
    // without scanning arbitrary host directories.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer std.testing.allocator.free(path);
    for (0..256) |_| {
        owner.beginViewport();
        try expect(svc.requestOwned(&owner, path, .visible, .{}));
        _ = svc.lookupOwned(&owner, path);
        owner.endViewport();
        svc.stopPath(&owner, path);
        try expect(svc.requestOwned(&owner, path, .visible, .{ .force = true }));
    }
    const start = tree.nowMs();
    while (tree.nowMs() - start < 5000) {
        {
            svc.lock();
            defer svc.unlock();
            if (!svc.hasPendingRemoval()) {
                try equal(@as(usize, 0), svc.retired_roots);
                try equal(@as(usize, 0), svc.reclaim_cursors);
                try expect(svc.liveNodeCount() <= 32);
                return;
            }
        }
        const delay: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = std.time.ns_per_ms };
        _ = c.nanosleep(&delay, null);
    }
    return error.RetirementTimedOut;
}

fn waitForLiveSize(svc: *Service, owner: *tree.Owner, path: []const u8, bytes: i64) !void {
    const start = tree.nowMs();
    while (tree.nowMs() - start < 5000) {
        const info = svc.lookupOwned(owner, path);
        if (info.status == .exact and info.bytes == bytes) return;
        const delay: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 10 * std.time.ns_per_ms };
        _ = c.nanosleep(&delay, null);
    }
    const info = svc.lookupOwned(owner, path);
    std.debug.print("live size timeout: {s}: expected {d}, got {d} ({s})\n", .{ path, bytes, info.bytes, @tagName(info.status) });
    return error.LiveSizeTimedOut;
}

fn waitForSizeIdle(svc: *Service) !void {
    const start = tree.nowMs();
    while (tree.nowMs() - start < 5000) {
        if (!svc.busy()) return;
        const delay: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 10 * std.time.ns_per_ms };
        _ = c.nanosleep(&delay, null);
    }
    return error.SizeServiceStillBusy;
}

test "sizetree idle notifications wake the UI only after a change" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "nested", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "nested/file", .data = "abc" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const svc = try Service.create(allocator, 6, auto);
    defer svc.destroy();
    svc.enableNotifications();
    if (svc.watcher == null) return error.SkipZigTest;
    try expect(svc.notification_thread != null);
    var owner = svc.registerOwner();
    defer owner.deinit();
    try expect(svc.requestOwned(&owner, root, .visible, .{}));
    try waitForLiveSize(svc, &owner, root, 3);
    try waitForSizeIdle(svc);
    svc.drainWake();

    var update = c.struct_pollfd{ .fd = svc.wakeFd(), .events = c.POLLIN, .revents = 0 };
    // An interval longer than the old 250 ms timeout produces no publication.
    try equal(@as(c_int, 0), c.poll(&update, 1, 600));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "nested/file", .data = "abcdef" });
    try equal(@as(c_int, 1), c.poll(&update, 1, 3000));
    try expect(update.revents & c.POLLIN != 0);
    svc.drainWake();
    try waitForLiveSize(svc, &owner, root, 6);
    try waitForSizeIdle(svc);
    svc.drainWake();
    try equal(@as(c_int, 0), c.poll(&update, 1, 600));
    // The deferred destroy must also interrupt a blocked listener and join it.
}

test "sizetree notifications update nested sizes without another request" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "nested", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "nested/file", .data = "abc" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    const svc = try Service.create(a, 2, auto);
    defer svc.destroy();
    svc.enableNotifications();
    if (svc.watcher == null) return error.SkipZigTest;
    var owner = svc.registerOwner();
    defer owner.deinit();
    try expect(svc.requestOwned(&owner, root, .visible, .{}));
    try waitForLiveSize(svc, &owner, root, 3);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "nested/file", .data = "abcdef" });
    try waitForLiveSize(svc, &owner, root, 6);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "nested/added", .data = "1234" });
    try waitForLiveSize(svc, &owner, root, 10);
    try tmp.dir.deleteFile(std.testing.io, "nested/file");
    try waitForLiveSize(svc, &owner, root, 4);
    try tmp.dir.rename("nested", tmp.dir, "renamed", std.testing.io);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "renamed/added", .data = "12345678" });
    try waitForLiveSize(svc, &owner, root, 8);
    try tmp.dir.deleteFile(std.testing.io, "renamed/added");
    try tmp.dir.deleteDir(std.testing.io, "renamed");
    try waitForLiveSize(svc, &owner, root, 0);
}

test "sizetree notifications update both measured folders after file move" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "left", .default_dir);
    try tmp.dir.createDir(std.testing.io, "right", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "left/file", .data = "12345" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    const left = try std.fs.path.join(a, &.{ root, "left" });
    defer a.free(left);
    const right = try std.fs.path.join(a, &.{ root, "right" });
    defer a.free(right);
    const svc = try Service.create(a, 2, auto);
    defer svc.destroy();
    svc.enableNotifications();
    if (svc.watcher == null) return error.SkipZigTest;
    var owner = svc.registerOwner();
    defer owner.deinit();
    try expect(svc.requestOwned(&owner, left, .visible, .{}));
    try expect(svc.requestOwned(&owner, right, .visible, .{}));
    try waitForLiveSize(svc, &owner, left, 5);
    try waitForLiveSize(svc, &owner, right, 0);
    try tmp.dir.rename("left/file", tmp.dir, "right/file", std.testing.io);
    try waitForLiveSize(svc, &owner, left, 0);
    try waitForLiveSize(svc, &owner, right, 5);
}

test "sizetree missing path watch is not a notification outage" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    const missing = try std.fs.path.join(a, &.{ root, "renamed-away" });
    defer a.free(missing);
    const svc = try Service.create(a, 0, auto);
    defer svc.destroy();
    svc.enableNotifications();
    if (svc.watcher == null) return error.SkipZigTest;
    const id = try svc.newNode(key(99111), missing, .background);
    try expect(!svc.watchDirectory(svc.refOf(id), missing));
    try expect(!svc.notification_degraded);
    try equal(@as(i32, -1), svc.nodes.items[id].watch);
}

test "sizetree recovers notification coverage after overflow reset and broken stream" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = "a" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    const svc = try Service.create(a, 2, auto);
    defer svc.destroy();
    svc.enableNotifications();
    if (svc.watcher == null) return error.SkipZigTest;
    var owner = svc.registerOwner();
    defer owner.deinit();
    try expect(svc.requestOwned(&owner, root, .visible, .{}));
    try waitForLiveSize(svc, &owner, root, 1);

    // Inject the reset requested by an overflow notification.
    {
        svc.lock();
        defer svc.unlock();
        svc.notification_reset = true;
        svc.drainNotifications();
        try expect(svc.watcher == null);
        try expect(svc.notification_degraded);
        svc.notification_retry_ms = tree.nowMs() - 1;
    }
    try waitForLiveSize(svc, &owner, root, 1);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = "ab" });
    try waitForLiveSize(svc, &owner, root, 2);

    // Closing the underlying stream simulates a permanently broken fd.
    {
        svc.lock();
        defer svc.unlock();
        svc.watcher.?.deinit();
        svc.drainNotifications();
        try expect(svc.watcher == null);
        try expect(svc.notification_degraded);
        svc.notification_retry_ms = tree.nowMs() - 1;
    }
    try waitForLiveSize(svc, &owner, root, 2);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = "abcd" });
    try waitForLiveSize(svc, &owner, root, 4);
}
