//! Native pointer defaults: scalar-only UI state and checked asynchronous
//! config patches. Per-device records and unrelated config stay untouched.
const std = @import("std");
const config = @import("config");
const Input = config.loader.InputConfig;
const a = std.heap.c_allocator;

pub const Change = union(enum) {
    pointer_speed: f32,
    pointer_speed_touchpad: f32,
    natural_scroll: bool,
    left_handed: bool,
    tap_to_click: bool,
    tap_drag: bool,
    click_lock: bool,
    disable_while_typing_touchpad: bool,
    strict_disable_while_typing: bool,
    tap_button_map: Input.TapButtonMap,
    tap_drag_fingers: Input.TapDragFingers,

    pub fn valid(self: Change) bool {
        return switch (self) {
            .pointer_speed, .pointer_speed_touchpad => |speed| std.math.isFinite(speed) and speed >= -1 and speed <= 1,
            else => true,
        };
    }

    pub fn apply(self: Change, input: *Input) void {
        switch (self) {
            inline else => |value, tag| @field(input, @tagName(tag)) = value,
        }
    }

    pub fn matches(self: Change, input: *const Input) bool {
        return switch (self) {
            inline else => |value, tag| std.meta.eql(value, @field(input, @tagName(tag))),
        };
    }

    fn save(self: Change, io: std.Io, path: []const u8) !void {
        if (!self.valid()) return error.InvalidPreference;
        switch (self) {
            inline else => |value, tag| try config.setting_save.saveInputOrCreate(a, io, path, @tagName(tag), value),
        }
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
        defer a.free(text);
        var parsed = try config.loader.parse(a, text, path);
        defer parsed.deinit();
        if (!self.matches(&parsed.input)) return error.PreferenceChanged;
    }
};

pub const Snapshot = struct {
    pointer_speed: f32,
    pointer_speed_touchpad: f32,
    natural_scroll: bool,
    left_handed: bool,
    tap_to_click: bool,
    tap_drag: bool,
    click_lock: bool,
    disable_while_typing_touchpad: bool,
    strict_disable_while_typing: bool,
    tap_button_map: Input.TapButtonMap,
    tap_drag_fingers: Input.TapDragFingers,

    pub fn fromInput(input: Input) Snapshot {
        var result: Snapshot = undefined;
        inline for (@typeInfo(Snapshot).@"struct".field_names) |name| {
            @field(result, name) = @field(input, name);
        }
        return result;
    }

    pub fn apply(self: Snapshot, input: *Input) void {
        inline for (@typeInfo(Snapshot).@"struct".field_names) |name| {
            @field(input, name) = @field(self, name);
        }
    }

    pub fn changed(self: Snapshot, change: Change) Snapshot {
        var normalized: Input = .{};
        self.apply(&normalized);
        if (change.valid()) change.apply(&normalized);
        return fromInput(normalized);
    }
};

pub fn Task(comptime Owner: type) type {
    return struct {
        const Self = @This();
        pub const finish_on_shutdown = true;
        pub const lock_config = true;
        path: []const u8,
        change: Change,
        failure: ?anyerror = null,

        pub fn run(self: *Self, io: std.Io) void {
            self.change.save(io, self.path) catch |err| {
                self.failure = err;
            };
        }

        pub fn complete(self: *Self, owner: *Owner) void {
            owner.pointerPreferenceSaved(self.change, self.failure);
        }

        pub fn deinit(self: *Self) void {
            a.free(self.path);
        }
    };
}

test "native pointer preference snapshot modifies only validated scalar defaults" {
    const t = std.testing;
    var input: Input = .{ .xkb_layout = "de,us", .pointer_speed = 0.4, .pointer_speed_touchpad = -0.2 };
    const before = Snapshot.fromInput(input);
    try t.expect(!before.strict_disable_while_typing);
    const next = before.changed(.{ .pointer_speed_touchpad = 0.7 }).changed(.{ .tap_button_map = .lrn }).changed(.{ .strict_disable_while_typing = true });
    next.apply(&input);
    try t.expectEqual(@as(f32, 0.4), input.pointer_speed);
    try t.expectEqual(@as(f32, 0.7), input.pointer_speed_touchpad);
    try t.expectEqual(Input.TapButtonMap.lrn, input.tap_button_map);
    try t.expectEqualStrings("de,us", input.xkb_layout);
    try t.expect(input.strict_disable_while_typing);
    try t.expect(input.disable_while_typing_touchpad);
    try t.expect(std.meta.eql(next, next.changed(.{ .pointer_speed = std.math.nan(f32) })));
    try t.expect(!(@as(Change, .{ .pointer_speed = 2 })).valid());
}

test "native pointer preference tasks create and patch checked config with readback" {
    const t = std.testing;
    const io = t.io;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "sub/config.toml" });
    defer a.free(path);
    const Owner = struct {
        accepted: ?Change = null,
        failed: ?anyerror = null,
        pub fn pointerPreferenceSaved(self: *@This(), change: Change, failure: ?anyerror) void {
            self.failed = failure;
            if (failure == null) self.accepted = change;
        }
    };
    var owner: Owner = .{};
    var first = Task(Owner){ .path = try a.dupe(u8, path), .change = .{ .pointer_speed = 0.6 } };
    defer first.deinit();
    first.run(io);
    first.complete(&owner);
    try t.expect(owner.failed == null and owner.accepted != null);
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    const length = (try file.stat(io)).size;
    try file.writePositionalAll(io, "\n[compositor]\nwindow_gap = 12 # leave this alone\n", length);
    file.close(io);
    var second = Task(Owner){ .path = try a.dupe(u8, path), .change = .{ .tap_drag_fingers = .single } };
    defer second.deinit();
    second.run(io);
    second.complete(&owner);
    try t.expect(owner.failed == null);
    const saved = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    defer a.free(saved);
    try t.expect(std.mem.indexOf(u8, saved, "window_gap = 12 # leave this alone") != null);
    var loaded = try config.loader.parse(a, saved, path);
    defer loaded.deinit();
    try t.expectEqual(@as(f32, 0.6), loaded.input.pointer_speed);
    try t.expectEqual(Input.TapDragFingers.single, loaded.input.tap_drag_fingers);
    try t.expect(!loaded.input.strict_disable_while_typing);
    var strict = Task(Owner){ .path = try a.dupe(u8, path), .change = .{ .strict_disable_while_typing = true } };
    defer strict.deinit();
    strict.run(io);
    strict.complete(&owner);
    try t.expect(owner.failed == null and owner.accepted.?.strict_disable_while_typing);
    var rejected = Task(Owner){ .path = try a.dupe(u8, path), .change = .{ .pointer_speed = 9 } };
    defer rejected.deinit();
    rejected.run(io);
    rejected.complete(&owner);
    try t.expect(owner.failed != null and owner.failed.? == error.InvalidPreference);
    try t.expect(owner.accepted.?.strict_disable_while_typing);
}
