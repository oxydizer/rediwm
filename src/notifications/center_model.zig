//! Bounded notification-center projection and preview transition policy.
//! The notification manager owns notification records and their strings.
//! Build a projection from the current history when its revision changes.
const std = @import("std");

pub const capacity = 50;
pub const Grouping = enum { by_app, global };

pub const Entry = struct {
    id: u32,
    app_key: []const u8,
    unread: bool = true,
    critical: bool = false,
};

pub const Deck = struct {
    // Borrowed only for the lifetime of the source history snapshot.
    app_key: []const u8,
    ids: [capacity]u32 = undefined,
    len: usize = 0,
    unread: usize = 0,
    critical: bool = false,

    pub fn items(self: *const Deck) []const u32 {
        return self.ids[0..self.len];
    }

    fn append(self: *Deck, entry: Entry) void {
        self.ids[self.len] = entry.id;
        self.len += 1;
        self.unread += @intFromBool(entry.unread);
        self.critical = self.critical or entry.critical;
    }
};

pub const Projection = struct {
    decks: [capacity]Deck = undefined,
    len: usize = 0,
    unread: usize = 0,

    pub fn items(self: *const Projection) []const Deck {
        return self.decks[0..self.len];
    }

    /// The manager supplies history from oldest to newest. A replacement
    /// moves its existing record to the newest position. No second history
    /// store is required. Unknown applications remain separate cards.
    pub fn build(history: []const Entry, grouping: Grouping) Projection {
        var result: Projection = .{};
        var i = history.len;
        const start = i -| capacity;
        while (i > start) {
            i -= 1;
            const entry = history[i];
            result.unread += @intFromBool(entry.unread);
            const index = result.find(entry, grouping) orelse blk: {
                const new_index = result.len;
                result.decks[new_index] = .{ .app_key = entry.app_key };
                result.len += 1;
                break :blk new_index;
            };
            result.decks[index].append(entry);
        }
        return result;
    }

    fn find(self: *const Projection, entry: Entry, grouping: Grouping) ?usize {
        if (grouping == .global) return if (self.len == 0) null else 0;
        if (entry.app_key.len == 0) return null;
        for (self.items(), 0..) |deck, i| {
            if (std.mem.eql(u8, deck.app_key, entry.app_key)) return i;
        }
        return null;
    }
};

/// A preview never owns the record or controls its notification lifetime.
/// Expiring this presentation only folds it into the center.
pub const Preview = struct {
    pub const Phase = enum { idle, showing, folding };
    pub const fold_ms: i64 = 180;

    phase: Phase = .idle,
    id: ?u32 = null,
    deadline_ms: i64 = 0,
    hold_ms: u32 = 0,
    hovered: bool = false,
    retiring: bool = false,
    fold_started_ms: i64 = 0,

    pub fn show(self: *Preview, id: u32, now_ms: i64, hold_ms: u32, allowed: bool) void {
        if (!allowed) return;
        self.* = .{
            .phase = .showing,
            .id = id,
            .deadline_ms = now_ms +| @as(i64, hold_ms),
            .hold_ms = hold_ms,
        };
    }

    pub fn clear(self: *Preview) void {
        self.* = .{};
    }

    /// Hover holds only the exact visible record; a stationary pointer
    /// does not require a timer wake. Leaving grants one fresh hold.
    pub fn setHovered(self: *Preview, id: u32, hovered: bool, now_ms: i64) bool {
        if (self.phase != .showing or self.retiring or self.id != id or self.hovered == hovered) return false;
        self.hovered = hovered;
        self.deadline_ms = now_ms +| @as(i64, self.hold_ms);
        return true;
    }

    /// Application expiry still folds the preview and rejects old hover.
    pub fn retire(self: *Preview) void {
        if (self.phase != .showing) return;
        self.retiring = true;
        self.hovered = false;
        self.deadline_ms = 0;
    }

    pub fn deadlineWake(self: *const Preview, now_ms: i64) ?i64 {
        if (self.phase != .showing or self.hovered) return null;
        return if (self.retiring) 1 else @max(1, self.deadline_ms -| now_ms);
    }

    pub fn nextWake(self: *const Preview, now_ms: i64) ?i64 {
        return if (self.phase == .folding) 16 else self.deadlineWake(now_ms);
    }

    /// When the full center opens or the session locks, clear immediately.
    /// A replacement or new allowed notification starts a fresh preview.
    pub fn beginFold(self: *Preview, now_ms: i64, reduced_motion: bool) void {
        if (self.phase != .showing) return;
        if (reduced_motion) {
            self.clear();
            return;
        }
        self.phase = .folding;
        self.hovered = false;
        self.fold_started_ms = now_ms;
    }

    /// Hosts with a live hover or scene node need the old ID until they
    /// finish detaching it. Plan the change without clearing that ID.
    pub const Transition = enum { keep, fold, clear };

    pub fn due(self: Preview, now_ms: i64, reduced_motion: bool) Transition {
        return switch (self.phase) {
            .idle => .keep,
            .showing => if (self.hovered or (!self.retiring and now_ms < self.deadline_ms)) .keep else if (reduced_motion) .clear else .fold,
            .folding => if (reduced_motion or now_ms -| self.fold_started_ms >= fold_ms) .clear else .keep,
        };
    }

    /// Record expiry can precede the presentation deadline.
    pub fn onExpiry(self: Preview, record_id: u32, reduced_motion: bool) Transition {
        if (self.id != record_id or self.phase != .showing) return .keep;
        return if (reduced_motion) .clear else .fold;
    }

    pub const Retirement = enum { remove, wait_for_fold, check_close };

    pub fn retirement(self: Preview, record_id: u32) Retirement {
        if (self.id != record_id) return .remove;
        return if (self.phase == .folding) .wait_for_fold else .check_close;
    }

    /// True only when presentation state changes. Showing cards do not
    /// need a continuous frame loop; arm a timer for deadline_ms instead.
    pub fn advance(self: *Preview, now_ms: i64, reduced_motion: bool) bool {
        switch (self.due(now_ms, reduced_motion)) {
            .keep => return false,
            .fold => self.beginFold(now_ms, false),
            .clear => self.clear(),
        }
        return true;
    }

    pub fn needsAnimation(self: *const Preview) bool {
        return self.phase == .folding;
    }

    /// Cubic ease-in-out over the short fold. Geometry is owned by the UI.
    pub fn foldProgress(self: *const Preview, now_ms: i64) f32 {
        if (self.phase != .folding) return 0;
        const elapsed = std.math.clamp(now_ms -| self.fold_started_ms, 0, fold_ms);
        const t = @as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(fold_ms));
        return t * t * (3 - 2 * t);
    }
};

test "application decks are ordered by newest member and expose unread and critical state" {
    const history = [_]Entry{
        .{ .id = 1, .app_key = "signal", .unread = false },
        .{ .id = 2, .app_key = "files" },
        .{ .id = 3, .app_key = "signal", .critical = true },
        .{ .id = 4, .app_key = "browser" },
    };
    const p = Projection.build(&history, .by_app);
    try std.testing.expectEqual(@as(usize, 3), p.len);
    try std.testing.expectEqualSlices(u32, &.{4}, p.decks[0].items());
    try std.testing.expectEqualSlices(u32, &.{ 3, 1 }, p.decks[1].items());
    try std.testing.expectEqualSlices(u32, &.{2}, p.decks[2].items());
    try std.testing.expectEqual(@as(usize, 1), p.decks[1].unread);
    try std.testing.expect(p.decks[1].critical);
    try std.testing.expectEqual(@as(usize, 3), p.unread);
}

test "global mode is chronological and unknown sources do not share an app deck" {
    const history = [_]Entry{
        .{ .id = 1, .app_key = "" },
        .{ .id = 2, .app_key = "files" },
        .{ .id = 3, .app_key = "" },
    };
    const grouped = Projection.build(&history, .by_app);
    try std.testing.expectEqual(@as(usize, 3), grouped.len);
    const global = Projection.build(&history, .global);
    try std.testing.expectEqual(@as(usize, 1), global.len);
    try std.testing.expectEqualSlices(u32, &.{ 3, 2, 1 }, global.decks[0].items());
}

test "projection is bounded to the most recent records and accepts empty history" {
    var history: [capacity + 2]Entry = undefined;
    for (&history, 1..) |*entry, i| entry.* = .{ .id = @intCast(i), .app_key = "files" };
    const p = Projection.build(&history, .global);
    try std.testing.expectEqual(@as(usize, capacity), p.decks[0].len);
    try std.testing.expectEqual(@as(u32, capacity + 2), p.decks[0].ids[0]);
    try std.testing.expectEqual(@as(u32, 3), p.decks[0].ids[capacity - 1]);
    try std.testing.expectEqual(@as(usize, 0), Projection.build(&.{}, .by_app).len);
}

test "preview waits without animation and folds once at its deadline" {
    var p: Preview = .{};
    p.show(7, 100, 5000, true);
    try std.testing.expect(!p.needsAnimation());
    try std.testing.expect(!p.advance(5099, false));
    try std.testing.expect(p.advance(5100, false));
    try std.testing.expect(p.needsAnimation());
    try std.testing.expectEqual(@as(?u32, 7), p.id);
    try std.testing.expectEqual(@as(f32, 0), p.foldProgress(5100));
    try std.testing.expectEqual(@as(f32, 0.5), p.foldProgress(5190));
    try std.testing.expectEqual(@as(f32, 1), p.foldProgress(5280));
    try std.testing.expect(p.advance(5280, false));
    try std.testing.expectEqual(Preview.Phase.idle, p.phase);
    try std.testing.expect(!p.needsAnimation());
    try std.testing.expect(!p.advance(6000, false));
}

test "new preview interrupts fold, suppressed notification stays silent, reduced motion clears" {
    var p: Preview = .{};
    p.show(1, 0, 10, false);
    try std.testing.expectEqual(Preview.Phase.idle, p.phase);
    p.show(2, 0, 10, true);
    _ = p.advance(10, false);
    p.show(3, 11, 10, true);
    try std.testing.expectEqual(Preview.Phase.showing, p.phase);
    try std.testing.expectEqual(@as(?u32, 3), p.id);
    try std.testing.expect(!p.advance(20, true));
    try std.testing.expect(p.advance(21, true));
    try std.testing.expectEqual(Preview.Phase.idle, p.phase);
    p.show(4, 30, 10, true);
    p.clear();
    try std.testing.expectEqual(@as(?u32, null), p.id);
}

test "hover extends only showing previews and expiry keeps the ID until host cleanup" {
    var preview: Preview = .{};
    preview.show(7, 0, 5000, true);
    try std.testing.expect(preview.setHovered(7, true, 4999));
    try std.testing.expect(preview.deadlineWake(60000) == null);
    try std.testing.expect(preview.due(5000, false) == .keep);
    try std.testing.expect(preview.onExpiry(8, true) == .keep);
    try std.testing.expect(preview.onExpiry(7, true) == .clear);
    try std.testing.expect(preview.id == 7);
    try std.testing.expect(preview.retirement(7) == .check_close);
    try std.testing.expect(preview.onExpiry(7, false) == .fold);
    preview.beginFold(5000, false);
    try std.testing.expect(!preview.setHovered(7, false, 5110));
    try std.testing.expectEqual(@as(i64, 9999), preview.deadline_ms);
    try std.testing.expect(preview.retirement(7) == .wait_for_fold);
    try std.testing.expect(preview.retirement(8) == .remove);
    try std.testing.expect(preview.due(5179, false) == .keep);
    try std.testing.expect(preview.due(5180, false) == .clear);
    try std.testing.expect(preview.id == 7);
}

test "hover leaves once, ignores replacement identity, and cannot prevent retirement" {
    const t = std.testing;
    var p: Preview = .{};
    p.show(7, 100, 5000, true);
    try t.expect(p.setHovered(7, true, 1000));
    try t.expect(!p.advance(60000, false));
    try t.expect(p.deadlineWake(60000) == null and p.nextWake(60000) == null);
    try t.expect(!p.setHovered(7, true, 60000));
    try t.expect(!p.setHovered(8, false, 60000));
    try t.expect(p.setHovered(7, false, 60001));
    try t.expectEqual(@as(?i64, 5000), p.deadlineWake(60001));
    try t.expect(!p.advance(65000, false));
    try t.expect(p.advance(65001, false));
    try t.expectEqual(@as(?i64, 16), p.nextWake(65001));
    try t.expect(!p.setHovered(7, true, 65002));
    p.show(8, 65002, 5000, true);
    try t.expect(!p.setHovered(7, true, 65003));
    try t.expect(p.setHovered(8, true, 65003));
    p.retire();
    try t.expect(!p.setHovered(8, true, 65004));
    try t.expect(p.due(65004, false) == .fold);
    try t.expectEqual(@as(?u32, 8), p.id); // host can still detach it
    try t.expect(p.advance(65004, false));
    p.show(9, 65005, 5000, true);
    try t.expect(!p.hovered and !p.retiring);
}
