//! The theme being edited: a `Theme` value with undo and redo, set one token
//! at a time by key (the catalogue's keys) or replaced whole (Material
//! switches, an applied TOML text). Strings an edit brings in live in the
//! draft's own arena until it is closed. Only depends on `ui`.
const std = @import("std");
const ui = @import("ui");
const theme = ui.theme;
const catalogue = ui.theme_catalogue;
const Theme = theme.Theme;
const Relief = theme.Relief;
const A = std.mem.Allocator;

/// Changes to one key this close together are one undo step (a slider drag,
/// typing a colour).
pub const coalesce_ms: i64 = 1200;
/// Steps kept in each direction.
pub const history_limit = 200;

pub const Draft = struct {
    gpa: A,
    /// Owns the strings edits bring in (fonts, shapes).
    strings: std.heap.ArenaAllocator,
    tokens: Theme = .{},
    /// The value the draft was opened with, for "changed" marks.
    opened: Theme = .{},
    undo_steps: std.ArrayList(Theme) = .empty,
    redo_steps: std.ArrayList(Theme) = .empty,
    /// The key of the last change and when, for coalescing.
    last_key: ?[]const u8 = null,
    last_ms: i64 = 0,
    /// Bumped by every change, undo and redo included.
    revision: u64 = 0,

    pub fn init(gpa: A) Draft {
        return .{ .gpa = gpa, .strings = .init(gpa) };
    }

    pub fn deinit(self: *Draft) void {
        self.undo_steps.deinit(self.gpa);
        self.redo_steps.deinit(self.gpa);
        self.strings.deinit();
    }

    /// Starts over with `tokens` (a newly opened pack): no history. The
    /// draft keeps its own copies of their strings.
    pub fn reset(self: *Draft, tokens: Theme) void {
        _ = self.strings.reset(.retain_capacity);
        const owned = ownStrings(self.strings.allocator(), tokens) catch tokens;
        self.tokens = owned;
        self.opened = owned;
        self.undo_steps.clearRetainingCapacity();
        self.redo_steps.clearRetainingCapacity();
        self.last_key = null;
        self.revision += 1;
    }

    /// Records the value before a change to `key` (null: a whole-theme
    /// change, never merged). `now` is a monotonic time in ms.
    fn begin(self: *Draft, key: ?[]const u8, now: i64) void {
        const merge = if (key) |k| (self.last_key != null and std.mem.eql(u8, self.last_key.?, k) and now - self.last_ms < coalesce_ms) else false;
        self.last_key = key;
        self.last_ms = now;
        self.redo_steps.clearRetainingCapacity();
        if (merge) return;
        if (self.undo_steps.items.len >= history_limit) _ = self.undo_steps.orderedRemove(0);
        self.undo_steps.append(self.gpa, self.tokens) catch {};
    }

    fn changed(self: *Draft) void {
        self.revision += 1;
    }

    /// Replaces the whole theme as one undo step.
    pub fn replace(self: *Draft, tokens: Theme, now: i64) void {
        if (std.meta.eql(tokens, self.tokens)) return;
        self.begin(null, now);
        self.tokens = tokens;
        self.changed();
    }

    /// Sets `key` from its TOML spelling (`"#ff8800"` with quotes, `2.5`,
    /// `true`), with the checks a theme file gets. Unchanged on error.
    pub fn setText(self: *Draft, key: []const u8, value: []const u8, now: i64) !void {
        var next = self.tokens;
        try theme.applyKey(self.strings.allocator(), &next, key, value);
        self.commit(key, next, now);
    }

    pub fn setColor(self: *Draft, key: []const u8, color: [4]f32, now: i64) void {
        var next = self.tokens;
        inline for (@typeInfo(Theme).@"struct".field_names) |name| {
            const T = @FieldType(Theme, name);
            if ((T == [4]f32 or T == ?[4]f32) and std.mem.eql(u8, name, key)) @field(next, name) = color;
        }
        self.commit(key, next, now);
    }

    /// Makes an optional colour follow the token it inherits from.
    pub fn inherit(self: *Draft, key: []const u8, now: i64) void {
        var next = self.tokens;
        inline for (@typeInfo(Theme).@"struct".field_names) |name| {
            if (@FieldType(Theme, name) == ?[4]f32 and std.mem.eql(u8, name, key)) @field(next, name) = null;
        }
        self.commit(key, next, now);
    }

    /// Sets a number, clamped to what a theme file accepts.
    pub fn setNumber(self: *Draft, key: []const u8, value: f32, now: i64) void {
        if (!std.math.isFinite(value)) return;
        var next = self.tokens;
        const entry = catalogue.find(key) orelse return;
        const clamped = std.math.clamp(value, entry.min, entry.max);
        inline for (@typeInfo(Theme).@"struct".field_names) |name| {
            if (@FieldType(Theme, name) == f32 and std.mem.eql(u8, name, key)) @field(next, name) = clamped;
        }
        self.commit(key, next, now);
    }

    pub fn setBool(self: *Draft, key: []const u8, value: bool, now: i64) void {
        var next = self.tokens;
        inline for (@typeInfo(Theme).@"struct".field_names) |name| {
            if (@FieldType(Theme, name) == bool and std.mem.eql(u8, name, key)) @field(next, name) = value;
        }
        self.commit(key, next, now);
    }

    pub fn setRelief(self: *Draft, key: []const u8, value: Relief, now: i64) void {
        var next = self.tokens;
        inline for (@typeInfo(Theme).@"struct".field_names) |name| {
            if (@FieldType(Theme, name) == Relief and std.mem.eql(u8, name, key)) @field(next, name) = value;
        }
        self.commit(key, next, now);
    }

    pub fn setFontRendering(self: *Draft, value: theme.FontRendering, now: i64) void {
        var next = self.tokens;
        next.font_rendering = value;
        self.commit("font_rendering", next, now);
    }

    fn commit(self: *Draft, key: []const u8, next: Theme, now: i64) void {
        if (std.meta.eql(next, self.tokens)) return;
        // Keys are compared later; keep one that outlives the caller's.
        const stable = if (catalogue.find(key)) |entry| entry.key else key;
        self.begin(stable, now);
        self.tokens = next;
        self.changed();
    }

    pub fn canUndo(self: *const Draft) bool {
        return self.undo_steps.items.len > 0;
    }
    pub fn canRedo(self: *const Draft) bool {
        return self.redo_steps.items.len > 0;
    }

    pub fn undo(self: *Draft) bool {
        const previous = self.undo_steps.pop() orelse return false;
        self.redo_steps.append(self.gpa, self.tokens) catch return false;
        self.tokens = previous;
        self.last_key = null;
        self.changed();
        return true;
    }

    pub fn redo(self: *Draft) bool {
        const next = self.redo_steps.pop() orelse return false;
        self.undo_steps.append(self.gpa, self.tokens) catch return false;
        self.tokens = next;
        self.last_key = null;
        self.changed();
        return true;
    }

    /// Whether `key` differs from the value the draft was opened with.
    pub fn modified(self: *const Draft, key: []const u8) bool {
        return !sameValue(self.tokens, self.opened, key);
    }

    /// Whether anything differs from what was opened.
    pub fn dirty(self: *const Draft) bool {
        if (std.meta.eql(self.tokens, self.opened)) return false;
        for (catalogue.entries) |entry| if (self.modified(entry.key)) return true;
        return false;
    }
};

/// `t` with every string copied into `arena`.
pub fn ownStrings(arena: A, t: Theme) !Theme {
    var out = t;
    inline for (@typeInfo(Theme).@"struct".field_names) |name| {
        if (@FieldType(Theme, name) == []const u8) @field(out, name) = try arena.dupe(u8, @field(t, name));
    }
    return out;
}

/// Whether `key` holds the same value in both themes, colours compared as a
/// theme file writes them.
pub fn sameValue(first: Theme, second: Theme, key: []const u8) bool {
    inline for (@typeInfo(Theme).@"struct".field_names) |name| if (std.mem.eql(u8, name, key)) {
        const x = @field(first, name);
        const y = @field(second, name);
        const T = @TypeOf(x);
        if (T == [4]f32) return std.meta.eql(theme.quantize(x), theme.quantize(y));
        if (T == ?[4]f32) {
            if (x == null or y == null) return x == null and y == null;
            return std.meta.eql(theme.quantize(x.?), theme.quantize(y.?));
        }
        if (T == []const u8) return std.mem.eql(u8, x, y);
        return std.meta.eql(x, y);
    };
    return true;
}

// ---- Reading values by key, for the controls.

pub fn colorOf(t: Theme, key: []const u8) ?[4]f32 {
    inline for (@typeInfo(Theme).@"struct".field_names) |name| if (std.mem.eql(u8, name, key)) {
        const T = @FieldType(Theme, name);
        if (T == [4]f32) return @field(t, name);
        if (T == ?[4]f32) return @field(t, name);
        return null;
    };
    return null;
}

pub fn numberOf(t: Theme, key: []const u8) f32 {
    inline for (@typeInfo(Theme).@"struct".field_names) |name| {
        if (@FieldType(Theme, name) == f32 and std.mem.eql(u8, name, key)) return @field(t, name);
    }
    return 0;
}

pub fn booleanOf(t: Theme, key: []const u8) bool {
    inline for (@typeInfo(Theme).@"struct".field_names) |name| {
        if (@FieldType(Theme, name) == bool and std.mem.eql(u8, name, key)) return @field(t, name);
    }
    return false;
}

pub fn reliefOf(t: Theme, key: []const u8) Relief {
    inline for (@typeInfo(Theme).@"struct".field_names) |name| {
        if (@FieldType(Theme, name) == Relief and std.mem.eql(u8, name, key)) return @field(t, name);
    }
    return .flat;
}

pub fn textOf(t: Theme, key: []const u8) []const u8 {
    inline for (@typeInfo(Theme).@"struct".field_names) |name| {
        if (@FieldType(Theme, name) == []const u8 and std.mem.eql(u8, name, key)) return @field(t, name);
    }
    return "";
}

/// `#rrggbb`, or `#rrggbbaa` when not opaque, into `buf`.
pub fn hex(value: [4]f32, buf: *[9]u8) []const u8 {
    var channels: [4]u8 = undefined;
    for (&channels, value) |*channel, part| channel.* = @intFromFloat(@round(std.math.clamp(part, 0, 1) * 255));
    const digits = "0123456789abcdef";
    buf[0] = '#';
    for (channels, 0..) |channel, i| {
        buf[1 + 2 * i] = digits[channel >> 4];
        buf[2 + 2 * i] = digits[channel & 15];
    }
    return if (channels[3] == 255) buf[0..7] else buf[0..9];
}

/// A colour typed as `#rgb`, `#rrggbb`, `#rrggbbaa` or `rgba(…)`, with or
/// without the quotes a theme file has.
pub fn parseColor(input: []const u8) ?[4]f32 {
    const trimmed = std.mem.trim(u8, input, " \t\"");
    if (trimmed.len == 0) return null;
    return theme.parseColor(trimmed) catch null;
}

test "changes to one key in a row are one undo step, others are not" {
    var draft = Draft.init(std.testing.allocator);
    defer draft.deinit();
    draft.reset(.{});
    draft.setNumber("relief_depth", 1, 1000);
    draft.setNumber("relief_depth", 2, 1100);
    draft.setNumber("relief_depth", 3, 1200);
    try std.testing.expectEqual(@as(usize, 1), draft.undo_steps.items.len);
    draft.setBool("toggle_shaded", true, 1300);
    try std.testing.expectEqual(@as(usize, 2), draft.undo_steps.items.len);
    // After a pause, the same key starts a new step.
    draft.setBool("toggle_shaded", false, 1300 + coalesce_ms);
    try std.testing.expectEqual(@as(usize, 3), draft.undo_steps.items.len);
    try std.testing.expect(draft.undo());
    try std.testing.expect(draft.tokens.toggle_shaded);
    try std.testing.expect(draft.undo());
    try std.testing.expect(!draft.tokens.toggle_shaded);
    try std.testing.expectEqual(@as(f32, 3), draft.tokens.relief_depth);
    try std.testing.expect(draft.undo());
    try std.testing.expectEqual(@as(f32, 0), draft.tokens.relief_depth);
    try std.testing.expect(!draft.undo());
    try std.testing.expect(draft.redo());
    try std.testing.expectEqual(@as(f32, 3), draft.tokens.relief_depth);
    // A new change drops what could be redone.
    draft.setColor("accent", .{ 1, 0, 0, 1 }, 9000);
    try std.testing.expect(!draft.canRedo());
}

test "values are checked and clamped like a theme file's" {
    var draft = Draft.init(std.testing.allocator);
    defer draft.deinit();
    draft.reset(.{});
    try std.testing.expectError(error.InvalidRelief, draft.setText("button_relief", "\"sideways\"", 0));
    try std.testing.expect(!draft.canUndo());
    try draft.setText("font", "\"Noto Sans\"", 0);
    try std.testing.expectEqualStrings("Noto Sans", draft.tokens.font);
    draft.setNumber("relief_light_angle", 9999, 10_000);
    try std.testing.expectEqual(catalogue.find("relief_light_angle").?.max, draft.tokens.relief_light_angle);
    try std.testing.expect(draft.modified("font") and !draft.modified("accent"));
    draft.inherit("shell_accent", 20_000);
    try std.testing.expectEqual(@as(?[4]f32, null), draft.tokens.shell_accent);
}

test "hex colours round-trip" {
    var buf: [9]u8 = undefined;
    try std.testing.expectEqualStrings("#ff8000", hex(.{ 1, 128.0 / 255.0, 0, 1 }, &buf));
    try std.testing.expectEqualStrings("#ff800080", hex(.{ 1, 128.0 / 255.0, 0, 128.0 / 255.0 }, &buf));
    const back = parseColor("#ff800080").?;
    try std.testing.expectApproxEqAbs(@as(f32, 128.0 / 255.0), back[3], 0.002);
    try std.testing.expect(parseColor("nonsense") == null);
}
