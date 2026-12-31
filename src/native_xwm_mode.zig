//! Native X11 EWMH states. Coordinates and dimensions in this model are
//! X root pixels. Keep floating geometry until both X configure and matching
//! Wayland content confirm an exit, including rapid enter/exit requests.
const std = @import("std");
const scale = @import("xwayland_scale.zig");

pub const Action = enum(u2) { remove, add, toggle, read };
pub const Flags = packed struct {
    fullscreen: bool = false,
    horizontal: bool = false,
    vertical: bool = false,

    pub fn any(self: Flags) bool {
        return self.fullscreen or self.horizontal or self.vertical;
    }
    pub fn maximized(self: Flags) bool {
        return self.horizontal and self.vertical;
    }
    pub fn eql(self: Flags, other: Flags) bool {
        return @as(u3, @bitCast(self)) == @as(u3, @bitCast(other));
    }
};

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,

    pub fn valid(self: Rect) bool {
        return self.width > 0 and self.width <= std.math.maxInt(u16) and
            self.height > 0 and self.height <= std.math.maxInt(u16) and
            self.x >= std.math.minInt(i16) and self.x <= std.math.maxInt(i16) and
            self.y >= std.math.minInt(i16) and self.y <= std.math.maxInt(i16);
    }

    pub fn eql(self: Rect, other: Rect) bool {
        return std.meta.eql(self, other);
    }

    /// Convert a logical rectangle relative to the combined output origin.
    /// Use the shared size rounding contract: a committed X buffer must
    /// recover the intended logical extent without growing each cycle.
    pub fn fromLogical(box: anytype, origin_x: i32, origin_y: i32, factor: f64) ?Rect {
        if (!std.math.isFinite(factor) or factor < 1 or box.width <= 0 or box.height <= 0) return null;
        const x = @as(f64, @floatFromInt(@as(i64, box.x) - origin_x)) * factor;
        const y = @as(f64, @floatFromInt(@as(i64, box.y) - origin_y)) * factor;
        const w = @as(f64, @floatFromInt(box.width)) * factor;
        const h = @as(f64, @floatFromInt(box.height)) * factor;
        if (x < std.math.minInt(i16) or x > std.math.maxInt(i16) or
            y < std.math.minInt(i16) or y > std.math.maxInt(i16) or
            w > std.math.maxInt(u16) or h > std.math.maxInt(u16)) return null;
        const result: Rect = .{
            .x = @intFromFloat(@ceil(x - 1e-9)),
            .y = @intFromFloat(@ceil(y - 1e-9)),
            .width = scale.surfaceLength(box.width, factor),
            .height = scale.surfaceLength(box.height, factor),
        };
        return if (result.valid()) result else null;
    }
};

pub const State = struct {
    requested: Flags = .{},
    committed: Flags = .{},
    placement: ?Rect = null,
    floating: ?Rect = null,
    target: ?Rect = null,
    observed: Rect = .{},
    awaiting: bool = false,
    sequence: u32 = 0,

    pub fn ownsGeometry(self: *const State) bool {
        return self.requested.any() or self.placement != null or self.target != null;
    }

    /// On first entry capture the last real X geometry, never an unconfirmed
    /// configure. Partial maximize restores the other axis from this base.
    pub fn plan(self: *State, full: Rect, work: Rect) ?Rect {
        if (self.floating == null and (self.requested.any() or self.placement != null)) {
            if (!self.observed.valid()) return null;
            self.floating = self.observed;
        }
        const restore = self.floating orelse return null;
        if (!self.requested.any() and !self.ownsGeometry() and !self.committed.any()) {
            self.floating = null;
            return null;
        }
        var wanted = self.placement orelse restore;
        if (self.requested.fullscreen) wanted = full else {
            if (self.requested.horizontal) {
                wanted.x = work.x;
                wanted.width = work.width;
            }
            if (self.requested.vertical) {
                wanted.y = work.y;
                wanted.height = work.height;
            }
        }
        if (!wanted.valid()) return null;
        if (self.target) |previous| if (previous.eql(wanted)) return null;
        self.target = wanted;
        // If there is no in-flight configure, identical geometry needs no
        // new X event (the server would not emit one for a no-op).
        if (!self.awaiting and wanted.eql(self.observed)) return null;
        self.awaiting = true;
        return wanted;
    }

    pub fn sent(self: *State, sequence: u32) void {
        self.sequence = sequence;
    }

    /// The actual X server event is authoritative, but old events cannot
    /// publish the latest requested mode or overwrite its scene position.
    pub fn observe(self: *State, rect: Rect, sequence: u32) bool {
        if (!rect.valid()) return !self.ownsGeometry();
        self.observed = rect;
        if (self.target) |target| {
            if (!target.eql(rect)) return false;
            if (self.awaiting and @as(i32, @bitCast(sequence -% self.sequence)) < 0) return false;
            self.awaiting = false;
            return true;
        }
        return !self.requested.any() and self.placement == null;
    }

    pub fn confirm(self: *State, width: i32, height: i32) bool {
        const target = self.target orelse return false;
        if (self.awaiting or !target.eql(self.observed) or width != target.width or height != target.height) return false;
        const changed = !self.committed.eql(self.requested);
        self.committed = self.requested;
        if (!self.requested.any() and self.placement == null) {
            self.floating = null;
            self.target = null;
        }
        return changed;
    }

    pub fn unmap(self: *State) void {
        self.committed = .{};
        self.placement = null;
        self.target = null;
        self.awaiting = false;
        if (!self.requested.any()) self.floating = null;
    }
};

pub const Atoms = struct {
    fullscreen: u32,
    horizontal: u32,
    vertical: u32,
    modal: u32,

    pub fn flags(self: Atoms, atoms: []const u32) Flags {
        const has = std.mem.containsAtLeastScalar;
        return .{
            .fullscreen = self.fullscreen != 0 and has(u32, atoms, self.fullscreen, 1),
            .horizontal = self.horizontal != 0 and has(u32, atoms, self.horizontal, 1),
            .vertical = self.vertical != 0 and has(u32, atoms, self.vertical, 1),
        };
    }

    pub fn recognized(self: Atoms, atom: u32) bool {
        return atom != 0 and (atom == self.fullscreen or atom == self.horizontal or atom == self.vertical or atom == self.modal);
    }

    pub fn geometry(self: Atoms, atom: u32) bool {
        return self.recognized(atom) and atom != self.modal;
    }

    /// Only mutate requested recognized atoms. Preserve foreign atoms and
    /// their order, deduplicate the two request words, and remove all copies
    /// when asked to unset a state. Caller provides capacity for two appends.
    pub fn change(self: Atoms, buffer: []u32, count: usize, action: Action, candidates: [2]u32) usize {
        var length = count;
        if (action == .read) return length;
        for (candidates, 0..) |atom, i| {
            if (!self.recognized(atom) or (i == 1 and atom == candidates[0])) continue;
            const existing = std.mem.indexOfScalar(u32, buffer[0..length], atom) != null;
            const wanted = action == .add or (action == .toggle and !existing);
            if (wanted and !existing) {
                buffer[length] = atom;
                length += 1;
            } else if (!wanted and existing) {
                var kept: usize = 0;
                for (buffer[0..length]) |value| if (value != atom) {
                    buffer[kept] = value;
                    kept += 1;
                };
                length = kept;
            }
        }
        return length;
    }
};

/// `_MOTIF_WM_HINTS`, read as Classic's wlroots does: whether the client wants
/// neither a border nor a title. Null: it does not say.
pub fn motifFrameless(words: []const u32) ?bool {
    if (words.len < 5 or words[0] & (1 << 1) == 0) return null;
    const all = 1 << 0;
    const border = 1 << 1;
    const title = 1 << 3;
    return words[2] & (all | border | title) == 0;
}

test "X11 Motif hints take the frame only from a client that wants none of it" {
    const t = std.testing;
    try t.expectEqual(@as(?bool, true), motifFrameless(&.{ 2, 0, 0, 0, 0 }));
    try t.expectEqual(@as(?bool, false), motifFrameless(&.{ 2, 0, 1, 0, 0 }));
    try t.expectEqual(@as(?bool, false), motifFrameless(&.{ 2, 0, 1 << 1, 0, 0 }));
    try t.expectEqual(@as(?bool, false), motifFrameless(&.{ 2, 0, 1 << 3, 0, 0 }));
    // Resize handles and buttons alone are not a frame.
    try t.expectEqual(@as(?bool, true), motifFrameless(&.{ 3, 0, 1 << 2 | 1 << 5, 0, 0 }));
    try t.expectEqual(@as(?bool, null), motifFrameless(&.{ 1, 0, 0, 0, 0 }));
    try t.expectEqual(@as(?bool, null), motifFrameless(&.{ 2, 0, 0 }));
}

test "X11 mode holds restore across rapid requests and both event orders" {
    const t = std.testing;
    const floating: Rect = .{ .x = 50, .y = 100, .width = 480, .height = 300 };
    const full: Rect = .{ .width = 1920, .height = 1080 };
    const work: Rect = .{ .width = 1920, .height = 1040 };
    var s: State = .{ .observed = floating, .requested = .{ .fullscreen = true } };
    try t.expectEqual(full, s.plan(full, work).?);
    try t.expect(!s.confirm(1920, 1080));
    try t.expect(!s.observe(floating, 0));
    try t.expect(s.observe(full, 0));
    try t.expect(!s.confirm(480, 300));
    try t.expect(s.confirm(1920, 1080));
    try t.expect(s.committed.fullscreen);
    s.requested = .{ .horizontal = true, .vertical = true };
    try t.expectEqual(work, s.plan(full, work).?);
    try t.expect(s.observe(work, 0));
    try t.expect(s.confirm(1920, 1040));
    try t.expect(s.committed.maximized());
    s.requested = .{};
    try t.expectEqual(floating, s.plan(full, work).?);
    try t.expect(!s.observe(full, 0));
    try t.expect(!s.confirm(480, 300));
    try t.expect(s.observe(floating, 0));
    try t.expect(s.confirm(480, 300));
    try t.expect(!s.ownsGeometry() and s.floating == null and !s.committed.any());
}

test "X11 mode partial maximize and superseded exit retain floating base" {
    const t = std.testing;
    const floating: Rect = .{ .x = 100, .y = 120, .width = 400, .height = 300 };
    const full: Rect = .{ .width = 1200, .height = 800 };
    const work: Rect = .{ .x = 20, .width = 1180, .height = 760 };
    var s: State = .{ .observed = floating, .requested = .{ .horizontal = true } };
    const horizontal = s.plan(full, work).?;
    try t.expectEqual(Rect{ .x = 20, .y = 120, .width = 1180, .height = 300 }, horizontal);
    s.requested = .{};
    try t.expectEqual(floating, s.plan(full, work).?);
    s.requested = .{ .vertical = true };
    const vertical = s.plan(full, work).?;
    try t.expectEqual(Rect{ .x = 100, .width = 400, .height = 760 }, vertical);
    try t.expect(!s.observe(horizontal, 0));
    try t.expect(!s.confirm(1180, 300));
    try t.expect(s.observe(vertical, 0));
    try t.expect(s.confirm(400, 760));
    try t.expectEqual(floating, s.floating.?);
}

test "X11 mode atom updates preserve unrelated values and reject duplicates" {
    const t = std.testing;
    const atoms: Atoms = .{ .fullscreen = 1, .horizontal = 2, .vertical = 3, .modal = 4 };
    var buffer: [10]u32 = .{ 9, 1, 8, 1, 7, 0, 0, 0, 0, 0 };
    var count = atoms.change(&buffer, 5, .toggle, .{ 1, 1 });
    try t.expectEqualSlices(u32, &.{ 9, 8, 7 }, buffer[0..count]);
    count = atoms.change(&buffer, count, .add, .{ 2, 3 });
    try t.expectEqualSlices(u32, &.{ 9, 8, 7, 2, 3 }, buffer[0..count]);
    try t.expect(atoms.flags(buffer[0..count]).maximized());
    count = atoms.change(&buffer, count, .remove, .{ 9, 0 });
    try t.expectEqualSlices(u32, &.{ 9, 8, 7, 2, 3 }, buffer[0..count]);
}

test "X11 mode logical geometry rounds dimensions without growth and bounds X protocol" {
    const t = std.testing;
    const box: Rect = .{ .x = -400, .y = 30, .width = 1279, .height = 719 };
    const result = Rect.fromLogical(box, -500, 0, 1.25).?;
    try t.expectEqual(@as(i32, 125), result.x);
    try t.expectEqual(box.width, scale.worldLength(result.width, 1.25));
    const odd = Rect.fromLogical(Rect{ .x = 3, .y = -3, .width = 11, .height = 9 }, 0, 0, 1.1).?;
    try t.expectEqual(@as(i32, 3), scale.worldFloor(odd.x, 1.1));
    try t.expectEqual(@as(i32, -3), scale.worldFloor(odd.y, 1.1));
    try t.expectEqual(box.height, scale.worldLength(result.height, 1.25));
    try t.expect(Rect.fromLogical(box, -40000, 0, 2) == null);
    try t.expect(Rect.fromLogical(box, 0, 0, std.math.nan(f64)) == null);
}

test "X11 mode does not confirm an old matching notify after a rapid replacement" {
    const t = std.testing;
    const floating: Rect = .{ .x = 90, .y = 30, .width = 480, .height = 300 };
    const full: Rect = .{ .width = 1920, .height = 1080 };
    var state: State = .{ .observed = floating, .requested = .{ .fullscreen = true } };
    _ = state.plan(full, full).?;
    state.sent(0xffff_fffe);
    state.requested = .{};
    _ = state.plan(full, full).?;
    state.sent(1);
    try t.expect(!state.observe(floating, 0xffff_ffff));
    try t.expect(!state.confirm(480, 300));
    try t.expect(state.observe(floating, 1));
    _ = state.confirm(480, 300);
    try t.expect(!state.ownsGeometry());
}

test "X11 placement shares cover priority and restores floating only on layout exit" {
    const t = std.testing;
    const floating: Rect = .{ .x = 80, .y = 90, .width = 400, .height = 300 };
    const tiled: Rect = .{ .x = 20, .y = 20, .width = 590, .height = 740 };
    const next_tile: Rect = .{ .x = 620, .y = 20, .width = 560, .height = 740 };
    const full: Rect = .{ .width = 1200, .height = 800 };
    const work: Rect = .{ .width = 1200, .height = 760 };
    var state: State = .{ .observed = floating, .placement = tiled };
    try t.expectEqual(tiled, state.plan(full, work).?);
    try t.expect(state.observe(tiled, 0));
    _ = state.confirm(tiled.width, tiled.height);
    try t.expectEqual(floating, state.floating.?);
    state.requested.fullscreen = true;
    try t.expectEqual(full, state.plan(full, work).?);
    try t.expect(state.observe(full, 0));
    _ = state.confirm(full.width, full.height);
    state.placement = next_tile;
    try t.expect(state.plan(full, work) == null);
    state.requested.fullscreen = false;
    try t.expectEqual(next_tile, state.plan(full, work).?);
    try t.expect(state.observe(next_tile, 0));
    _ = state.confirm(next_tile.width, next_tile.height);
    try t.expect(state.ownsGeometry());
    state.placement = null;
    try t.expectEqual(floating, state.plan(full, work).?);
    try t.expect(state.observe(floating, 0));
    _ = state.confirm(floating.width, floating.height);
    try t.expect(!state.ownsGeometry() and state.floating == null);
}

/// The ICCCM WM_NORMAL_HINTS size constraints, in X root pixels.
/// Ignore unrelated legacy fields. A malformed range must not replace a
/// previously valid constraint.
pub const Limits = struct {
    min_width: i32 = 0,
    min_height: i32 = 0,
    max_width: i32 = 0,
    max_height: i32 = 0,

    /// A size is `base` and whole steps of `step`, in X pixels; 0 for none.
    base_width: i32 = 0,
    base_height: i32 = 0,
    step_width: i32 = 0,
    step_height: i32 = 0,

    pub fn parse(words: []const u32) ?Limits {
        if (words.len == 0) return null;
        const min_flag = (words[0] & (1 << 4)) != 0;
        const max_flag = (words[0] & (1 << 5)) != 0;
        const step_flag = (words[0] & (1 << 6)) != 0;
        const base_flag = (words[0] & (1 << 8)) != 0;
        if ((min_flag and words.len < 7) or (max_flag and words.len < 9) or
            (step_flag and words.len < 11) or (base_flag and words.len < 17)) return null;
        var result: Limits = .{};
        if (min_flag) {
            result.min_width = @bitCast(words[5]);
            result.min_height = @bitCast(words[6]);
        }
        if (max_flag) {
            result.max_width = @bitCast(words[7]);
            result.max_height = @bitCast(words[8]);
        }
        const length = struct {
            fn of(word: u32) i32 {
                const value: i32 = @bitCast(word);
                return if (value > 0 and value <= std.math.maxInt(u16)) value else 0;
            }
        }.of;
        if (step_flag) {
            result.step_width = length(words[9]);
            result.step_height = length(words[10]);
        }
        if (base_flag) {
            result.base_width = length(words[15]);
            result.base_height = length(words[16]);
        }
        if (result.min_width < 0 or result.min_height < 0 or result.max_width < 0 or result.max_height < 0 or
            result.min_width > std.math.maxInt(u16) or result.min_height > std.math.maxInt(u16) or
            result.max_width > std.math.maxInt(u16) or result.max_height > std.math.maxInt(u16) or
            (result.max_width != 0 and result.max_width < result.min_width) or
            (result.max_height != 0 and result.max_height < result.min_height)) return null;
        return result;
    }

    pub fn logical(self: Limits, factor: f64) Limits {
        if (!std.math.isFinite(factor) or factor < 1) return .{};
        const w = scale.worldLength(self.min_width, factor);
        const h = scale.worldLength(self.min_height, factor);
        return .{
            .min_width = w,
            .min_height = h,
            .max_width = if (self.max_width > 0) @max(@max(w, 1), @as(i32, @intFromFloat(@floor(@as(f64, @floatFromInt(self.max_width)) / factor)))) else 0,
            .max_height = if (self.max_height > 0) @max(@max(h, 1), @as(i32, @intFromFloat(@floor(@as(f64, @floatFromInt(self.max_height)) / factor)))) else 0,
        };
    }

    /// The largest size of whole steps that fits, as Classic has it.
    pub fn stepped(self: Limits, rect: Rect) Rect {
        var result = rect;
        result.width = scale.wholeSteps(rect.width, self.base_width, self.step_width);
        result.height = scale.wholeSteps(rect.height, self.base_height, self.step_height);
        return result;
    }

    pub fn constrain(self: Limits, rect: Rect) Rect {
        var result = rect;
        result.width = @max(rect.width, self.min_width);
        result.height = @max(rect.height, self.min_height);
        if (self.max_width != 0) result.width = @min(result.width, self.max_width);
        if (self.max_height != 0) result.height = @min(result.height, self.max_height);
        return self.stepped(result);
    }
};

/// The direction of a `_NET_WM_MOVERESIZE` message, as the edges of xdg-shell.
/// Null for the two that the keyboard would go on with, and for no direction.
pub fn grip(direction: u32) ?union(enum) { edges: u32, cancel } {
    const top = 1;
    const bottom = 2;
    const left = 4;
    const right = 8;
    return switch (direction) {
        0 => .{ .edges = top | left },
        1 => .{ .edges = top },
        2 => .{ .edges = top | right },
        3 => .{ .edges = right },
        4 => .{ .edges = bottom | right },
        5 => .{ .edges = bottom },
        6 => .{ .edges = bottom | left },
        7 => .{ .edges = left },
        8 => .{ .edges = 0 },
        11 => .cancel,
        else => null,
    };
}

test "X11 resize increments count from the base, and bad ones do not" {
    const t = std.testing;
    var words: [18]u32 = @splat(0);
    words[0] = (1 << 6) | (1 << 8);
    words[9] = 10;
    words[10] = 20;
    words[15] = 4;
    words[16] = 6;
    const limits = Limits.parse(&words).?;
    try t.expectEqual(Rect{ .width = 404, .height = 306 }, limits.constrain(.{ .width = 413, .height = 325 }));
    try t.expectEqual(Rect{ .width = 404, .height = 306 }, limits.constrain(.{ .width = 404, .height = 306 }));
    try t.expectEqual(Rect{ .width = 3, .height = 6 }, limits.stepped(.{ .width = 3, .height = 6 }));
    try t.expect(Limits.parse(words[0..10]) == null);
    words[9] = 0x8000_0000;
    words[10] = 0;
    try t.expectEqual(Rect{ .width = 413, .height = 325 }, Limits.parse(&words).?.constrain(.{ .width = 413, .height = 325 }));
    try t.expect(grip(9) == null and grip(10) == null and grip(12) == null);
    try t.expectEqual(@as(u32, 10), grip(4).?.edges);
}

test "X11 normal hints validate signed min and max and convert for shared placement" {
    const t = std.testing;
    var words: [18]u32 = @splat(0);
    words[0] = (1 << 4) | (1 << 5);
    words[5] = 301;
    words[6] = 200;
    words[7] = 900;
    words[8] = 600;
    const limits = Limits.parse(&words).?;
    try t.expectEqual(Limits{ .min_width = 201, .min_height = 134, .max_width = 600, .max_height = 400 }, limits.logical(1.5));
    try t.expectEqual(Rect{ .width = 900, .height = 200 }, limits.constrain(.{ .width = 1200, .height = 100 }));
    try t.expect(Limits.parse(words[0..7]) == null);
    words[7] = 200;
    try t.expect(Limits.parse(&words) == null);
    words[7] = 900;
    words[5] = 0xffff_ffff;
    try t.expect(Limits.parse(&words) == null);
}
