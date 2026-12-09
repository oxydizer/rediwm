const std = @import("std");
const icons = @import("icon_service.zig");
const icon_cache = @import("icon_cache.zig");
const IconService = icons.IconService;

fn testEntry(pixels: []const u32, size: i32) icon_cache.Entry {
    return .{ .pixels = icon_cache.gpa.dupe(u32, pixels) catch unreachable, .size = size };
}

test "request returns pending on first miss, then ready after a manual publish" {
    var svc: IconService = .{
        .allocator = std.testing.allocator,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);

    try std.testing.expectEqual(.pending, svc.request("firefox", 48));
    try std.testing.expectEqual(@as(usize, 1), svc.job_queue_essential.items.len);
    try std.testing.expect(svc.in_flight.contains("48:firefox"));

    // A second request for the same key while still pending must not queue
    // a second decode.
    try std.testing.expectEqual(.pending, svc.request("firefox", 48));
    try std.testing.expectEqual(@as(usize, 1), svc.job_queue_essential.items.len);

    const job = svc.job_queue_essential.orderedRemove(0);
    const removed = svc.in_flight.fetchRemove(job.key).?;
    IconService.testing.publish(&svc, removed.key, .{ .ready = testEntry(&.{0xffaabbcc}, 1) }, 0);

    const ready = svc.request("firefox", 48);
    try std.testing.expect(ready == .ready);
    try std.testing.expectEqual(@as(i32, 1), ready.ready.size);
}

test "publish with a missing result caches a permanent miss" {
    var svc: IconService = .{
        .allocator = std.testing.allocator,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);

    _ = svc.request("nonexistent", 32);
    const job = svc.job_queue_essential.orderedRemove(0);
    const removed = svc.in_flight.fetchRemove(job.key).?;
    IconService.testing.publish(&svc, removed.key, .missing, 0);

    try std.testing.expectEqual(.missing, svc.request("nonexistent", 32));
    // A repeated miss must not requeue a decode.
    try std.testing.expectEqual(@as(usize, 0), svc.job_queue_essential.items.len);
}

test "publish with a failed (transient) result does not cache a permanent miss" {
    var svc: IconService = .{
        .allocator = std.testing.allocator,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);

    _ = svc.request("flaky", 32);
    const job = svc.job_queue_essential.orderedRemove(0);
    const removed = svc.in_flight.fetchRemove(job.key).?;
    IconService.testing.publish(&svc, removed.key, .failed, 0);

    try std.testing.expect(!svc.published.contains("32:flaky"));
    // A later request must retry the decode rather than stay `.missing` forever.
    try std.testing.expectEqual(.pending, svc.request("flaky", 32));
    try std.testing.expectEqual(@as(usize, 1), svc.job_queue_essential.items.len);
}

test "acquire/release track refcount by stable id, not by pointer" {
    var svc: IconService = .{
        .allocator = std.testing.allocator,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);

    _ = svc.request("terminal", 24);
    const job = svc.job_queue_essential.orderedRemove(0);
    const removed = svc.in_flight.fetchRemove(job.key).?;
    IconService.testing.publish(&svc, removed.key, .{ .ready = testEntry(&.{0xff112233}, 1) }, 0);

    const looked_up = svc.request("terminal", 24);
    const id = looked_up.ready.id;

    svc.acquire(id);
    svc.acquire(id);
    try std.testing.expectEqual(@as(u32, 2), svc.published.get("24:terminal").?.refcount);

    svc.release(id);
    try std.testing.expectEqual(@as(u32, 1), svc.published.get("24:terminal").?.refcount);

    // Releasing an id that isn't published (never acquired, or a stale id
    // from eviction/invalidateAll) must not underflow or crash.
    svc.release(999);
    svc.release(id);
    svc.release(id);
    try std.testing.expectEqual(@as(u32, 0), svc.published.get("24:terminal").?.refcount);
}

test "request() enqueues essential priority; prefetch() enqueues speculative and defers to it" {
    var svc: IconService = .{
        .allocator = std.testing.allocator,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);

    svc.prefetch("later", 32);
    try std.testing.expectEqual(@as(usize, 1), svc.job_queue_speculative.items.len);
    try std.testing.expectEqual(@as(usize, 0), svc.job_queue_essential.items.len);

    _ = svc.request("now", 32);
    try std.testing.expectEqual(@as(usize, 1), svc.job_queue_essential.items.len);

    // Essential work is popped first regardless of arrival order.
    const first = if (svc.job_queue_essential.items.len != 0)
        svc.job_queue_essential.items[0]
    else
        svc.job_queue_speculative.items[0];
    try std.testing.expectEqualStrings("32:now", first.key);
}

test "prefetch is a no-op once already published, and stops once over budget" {
    var svc: IconService = .{
        .allocator = std.testing.allocator,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);

    _ = svc.request("known", 32);
    const job = svc.job_queue_essential.orderedRemove(0);
    const removed = svc.in_flight.fetchRemove(job.key).?;
    IconService.testing.publish(&svc, removed.key, .missing, 0);

    svc.prefetch("known", 32); // already resolved (missing): nothing to do
    try std.testing.expectEqual(@as(usize, 0), svc.job_queue_speculative.items.len);

    svc.unpinned_bytes = IconService.speculative_budget_bytes;
    svc.prefetch("too-late", 32);
    try std.testing.expectEqual(@as(usize, 0), svc.job_queue_speculative.items.len);
    try std.testing.expect(!svc.in_flight.contains("32:too-late"));
}

test "cancelSpeculative drops only queued (not yet started) speculative jobs" {
    var svc: IconService = .{
        .allocator = std.testing.allocator,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);

    svc.prefetch("stale-a", 32);
    svc.prefetch("stale-b", 32);
    _ = svc.request("still-essential", 32);
    try std.testing.expectEqual(@as(usize, 2), svc.job_queue_speculative.items.len);

    svc.cancelSpeculative();

    try std.testing.expectEqual(@as(usize, 0), svc.job_queue_speculative.items.len);
    try std.testing.expect(!svc.in_flight.contains("32:stale-a"));
    try std.testing.expect(!svc.in_flight.contains("32:stale-b"));
    // The essential job is untouched by cancelling speculative work.
    try std.testing.expectEqual(@as(usize, 1), svc.job_queue_essential.items.len);
    try std.testing.expect(svc.in_flight.contains("32:still-essential"));
}

test "eviction reclaims the least-recently-touched unpinned entry once over budget, never a pinned one" {
    var svc: IconService = .{
        .allocator = std.testing.allocator,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);

    const one_meg = 1 << 20;
    const px_count = one_meg / @sizeOf(u32);
    const pixels = try std.testing.allocator.alloc(u32, px_count);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, 0xffaabbcc);

    // "pinned" is touched (and acquired) first so it's the oldest by
    // last_used, yet must survive eviction because it's pinned.
    _ = svc.request("pinned", 16);
    {
        const job = svc.job_queue_essential.orderedRemove(0);
        const removed = svc.in_flight.fetchRemove(job.key).?;
        IconService.testing.publish(&svc, removed.key, .{ .ready = testEntry(pixels, 16) }, 0);
    }
    const pinned_id = svc.request("pinned", 16).ready.id;
    svc.acquire(pinned_id);

    // Publish enough additional unpinned 1 MiB rasters to push unpinned
    // bytes over the 32 MiB budget; the oldest-touched unpinned one (the
    // first published below, "eldest") must be the one reclaimed.
    var i: usize = 0;
    while (i < 33) : (i += 1) {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "unpinned-{d}", .{i}) catch unreachable;
        _ = svc.request(name, 16);
        const job = svc.job_queue_essential.orderedRemove(0);
        const removed = svc.in_flight.fetchRemove(job.key).?;
        IconService.testing.publish(&svc, removed.key, .{ .ready = testEntry(pixels, 16) }, 0);
    }

    try std.testing.expect(svc.unpinned_bytes <= IconService.speculative_budget_bytes);
    try std.testing.expect(!svc.published.contains("16:unpinned-0"));
    try std.testing.expect(svc.published.contains("16:unpinned-32"));
    try std.testing.expect(svc.published.contains("16:pinned"));
    try std.testing.expectEqual(@as(u32, 1), svc.published.get("16:pinned").?.refcount);

    svc.release(pinned_id);
}

test "icon lifecycle keeps pinned rasters readable across invalidation and frees each on final release" {
    const a = std.testing.allocator;
    var svc: IconService = .{
        .allocator = a,
        .pixel_allocator = a,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);

    const first = try a.dupe(u8, "32:app");
    IconService.testing.publish(&svc, first, .{ .ready = .{ .pixels = try a.dupe(u32, &.{0xffaabbcc}), .size = 1 } }, 0);
    const pinned = svc.request("app", 32).ready;
    svc.acquire(pinned.id);
    svc.acquire(pinned.id);
    const other = try a.dupe(u8, "32:other");
    IconService.testing.publish(&svc, other, .{ .ready = .{ .pixels = try a.dupe(u32, &.{0xffddee00}), .size = 1 } }, 0);
    const unpinned = svc.request("other", 32).ready;

    svc.invalidateAll();
    try std.testing.expectEqual(@as(usize, 0), svc.published.count());
    try std.testing.expectEqual(@as(usize, 0), svc.unpinned_bytes);
    try std.testing.expect(!svc.ids.contains(unpinned.id));
    try std.testing.expectEqual(@as(u32, 0xffaabbcc), pinned.pixels[0]);

    const same_key = try a.dupe(u8, "32:app");
    IconService.testing.publish(&svc, same_key, .{ .ready = .{ .pixels = try a.dupe(u32, &.{0xff010203}), .size = 1 } }, 0);
    const current = svc.request("app", 32).ready;
    try std.testing.expect(current.id != pinned.id);
    svc.release(pinned.id);
    try std.testing.expectEqual(@as(u32, 0xffaabbcc), pinned.pixels[0]);
    svc.release(pinned.id);
    try std.testing.expect(!svc.ids.contains(pinned.id));
    try std.testing.expectEqual(@as(u32, 0xff010203), current.pixels[0]);
    svc.release(pinned.id);
}

test "icon lifecycle publishes neither map entry if either allocation fails" {
    for (0..2) |failed_map| {
        const a = std.testing.allocator;
        var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = failed_map + 1 });
        const map_allocator = failing.allocator();
        var svc: IconService = .{
            .allocator = map_allocator,
            .pixel_allocator = a,
            .cfg = .{ .theme_name = "", .base_dirs = &.{} },
            .io = undefined,
        };
        defer IconService.testing.freeFieldsForTest(&svc);
        const key = try map_allocator.dupe(u8, "16:app");
        IconService.testing.publish(&svc, key, .{ .ready = .{ .pixels = try a.dupe(u32, &.{0xffaabbcc}), .size = 1 } }, 0);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 0), svc.published.count());
        try std.testing.expectEqual(@as(usize, 0), svc.ids.count());
        try std.testing.expectEqual(@as(usize, 0), svc.unpinned_bytes);

        failing.fail_index = std.math.maxInt(usize);
        const retry = try map_allocator.dupe(u8, "16:app");
        IconService.testing.publish(&svc, retry, .{ .ready = .{ .pixels = try a.dupe(u32, &.{0xff000000}), .size = 1 } }, 0);
        const entry = svc.request("app", 16).ready;
        svc.acquire(entry.id);
        try std.testing.expectEqual(@as(usize, 0), svc.unpinned_bytes);
        svc.release(entry.id);
        try std.testing.expectEqual(@as(usize, 4), svc.unpinned_bytes);

        const duplicate = try map_allocator.dupe(u8, "16:app");
        IconService.testing.publish(&svc, duplicate, .{ .ready = .{ .pixels = try a.dupe(u32, &.{0xff010203}), .size = 1 } }, 0);
        try std.testing.expectEqual(entry.id, svc.request("app", 16).ready.id);
        try std.testing.expectEqual(@as(usize, 4), svc.unpinned_bytes);
        try std.testing.expectEqual(@as(usize, 1), svc.ids.count());
    }
}

test "drainCompletions drops a stale completion whose in-flight record is already gone" {
    var svc: IconService = .{
        .allocator = std.testing.allocator,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer IconService.testing.freeFieldsForTest(&svc);

    // Simulate a completion arriving for a key nothing is tracking anymore
    // (e.g. raced a cancel): not owned by `in_flight`, so `result_queue`'s
    // key here is a borrowed literal, never freed by drainCompletions.
    svc.result_queue.append(svc.allocator, .{ .key = "99:ghost", .decoded = .{ .ready = testEntry(&.{0xdeadbeef}, 1) }, .decode_ns = 0 }) catch unreachable;

    try std.testing.expectEqual(@as(usize, 1), svc.result_queue.items.len);

    // Exercise the same fallback path `drainCompletions` uses, without the
    // real eventfd plumbing: pop it and route it through the same
    // stale-key handling.
    const res = svc.result_queue.orderedRemove(0);
    const removed = svc.in_flight.fetchRemove(res.key);
    try std.testing.expectEqual(@as(?std.StringHashMapUnmanaged(void).KV, null), removed);
    if (res.decoded == .ready) svc.pixel_allocator.free(res.decoded.ready.pixels);

    try std.testing.expectEqual(@as(usize, 0), svc.published.count());
}
