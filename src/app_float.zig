//! Per-app floating choices the user saved from the window menu or a
//! shortcut ("Always float this app", "Always tile this app").
//!
//! `$XDG_STATE_HOME/rediwm/app_float` (0600) holds one line per choice: the
//! app ID's keyed hash (`app_key.zig`) in 64 hex digits, a tab, then `1`
//! (float) or `0` (tile). Nothing else: no names, times or counts. Only an
//! explicit choice adds a line; opening a window or Super+V never does.
const std = @import("std");
const Io = std.Io;
const app_key = @import("app_key.zig");

pub const Context = app_key.Context;
pub const max_entries = 1024;
const file_name = "app_float";
const line_length = 2 * @sizeOf(app_key.Digest) + 3;

pub const Entry = struct { digest: app_key.Digest, floating: bool };

pub const Set = struct {
    entries: [max_entries]Entry = undefined,
    count: usize = 0,

    pub fn find(self: *const Set, digest: *const app_key.Digest) ?usize {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (std.mem.eql(u8, &entry.digest, digest)) return i;
        }
        return null;
    }

    pub fn get(self: *const Set, digest: *const app_key.Digest) ?bool {
        const i = self.find(digest) orelse return null;
        return self.entries[i].floating;
    }

    /// False when the set is full: a new choice is refused, never evicts one.
    pub fn put(self: *Set, digest: app_key.Digest, floating: bool) bool {
        if (self.find(&digest)) |i| {
            self.entries[i].floating = floating;
            return true;
        }
        if (self.count == max_entries) return false;
        self.entries[self.count] = .{ .digest = digest, .floating = floating };
        self.count += 1;
        return true;
    }

    pub fn remove(self: *Set, digest: *const app_key.Digest) bool {
        const i = self.find(digest) orelse return false;
        self.count -= 1;
        self.entries[i] = self.entries[self.count];
        return true;
    }

    /// Reads the file's lines; a malformed line is skipped.
    pub fn parse(self: *Set, content: []const u8) void {
        self.count = 0;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            const entry = parseLine(line) orelse continue;
            _ = self.put(entry.digest, entry.floating);
        }
    }

    pub fn format(self: *const Set, buffer: []u8) []const u8 {
        var length: usize = 0;
        for (self.entries[0..self.count]) |entry| {
            const hex = std.fmt.bytesToHex(entry.digest, .lower);
            @memcpy(buffer[length..][0..hex.len], &hex);
            buffer[length + hex.len] = '\t';
            buffer[length + hex.len + 1] = if (entry.floating) '1' else '0';
            buffer[length + hex.len + 2] = '\n';
            length += line_length;
        }
        return buffer[0..length];
    }
};

fn parseLine(raw: []const u8) ?Entry {
    const line = std.mem.trimEnd(u8, raw, "\r");
    if (line.len != line_length - 1 or line[line.len - 2] != '\t') return null;
    var digest: app_key.Digest = undefined;
    const decoded = std.fmt.hexToBytes(&digest, line[0 .. line.len - 2]) catch return null;
    if (decoded.len != digest.len) return null;
    return switch (line[line.len - 1]) {
        '1' => .{ .digest = digest, .floating = true },
        '0' => .{ .digest = digest, .floating = false },
        else => null,
    };
}

/// The session's state directory, from a `Server` (or anything with its
/// `io`, `environ` and `greeter_mode`).
pub fn contextOf(server: anytype) Context {
    return .{ .io = server.io, .environ = server.environ, .greeter = server.greeter_mode };
}

var saved: Set = .{};
var loaded = false;
var file_buffer: [max_entries * line_length]u8 = undefined;
/// Bumped whenever the saved choices change; windows cache their answer
/// against it (`Toplevel.app_float`).
pub var generation: u32 = 1;

/// The saved choice for `app_id`: true float, false tile, null none.
pub fn lookup(context: Context, app_id: []const u8) ?bool {
    if (app_id.len == 0) return null;
    load(context);
    if (saved.count == 0) return null;
    const digest = app_key.hash(context, app_id) orelse return null;
    return saved.get(&digest);
}

pub const SaveError = error{ NoKey, Full, WriteFailed };

/// Saves the user's choice for `app_id`.
pub fn set(context: Context, app_id: []const u8, floating: bool) SaveError!void {
    if (app_id.len == 0) return error.NoKey;
    load(context);
    const digest = app_key.hashCreating(context, app_id) orelse return error.NoKey;
    const before = saved.get(&digest);
    if (!saved.put(digest, floating)) return error.Full;
    if (!store(context)) {
        if (before) |value| _ = saved.put(digest, value) else _ = saved.remove(&digest);
        return error.WriteFailed;
    }
    bump();
}

/// Removes the choice for `app_id`; false when there was none.
pub fn forget(context: Context, app_id: []const u8) SaveError!bool {
    load(context);
    const digest = app_key.hash(context, app_id) orelse return false;
    const before = saved.get(&digest) orelse return false;
    _ = saved.remove(&digest);
    if (!store(context)) {
        _ = saved.put(digest, before);
        return error.WriteFailed;
    }
    bump();
    return true;
}

/// Drops the loaded choices; the next lookup reads the file again.
pub fn deinit() void {
    saved = .{};
    loaded = false;
    bump();
}

fn bump() void {
    generation +%= 1;
    // 0 marks a window that never looked its choice up.
    if (generation == 0) generation = 1;
}

fn load(context: Context) void {
    if (loaded) return;
    loaded = true;
    saved.count = 0;
    if (context.greeter) return;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = app_key.statePath(context.environ, &path_buffer, file_name) orelse return;
    const file = Io.Dir.cwd().openFile(context.io, path, .{}) catch return;
    defer file.close(context.io);
    var reader = file.reader(context.io, &.{});
    const length = reader.interface.readSliceShort(&file_buffer) catch return;
    saved.parse(file_buffer[0..length]);
}

fn store(context: Context) bool {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = app_key.statePath(context.environ, &path_buffer, file_name) orelse return false;
    return app_key.writePrivate(context.io, path, saved.format(&file_buffer));
}

const testing = std.testing;

test "choices round-trip through the file format" {
    var set_a: Set = .{};
    try testing.expect(set_a.put(@splat(0xab), true));
    try testing.expect(set_a.put(@splat(0x01), false));
    var buffer: [4 * line_length]u8 = undefined;
    const text = set_a.format(&buffer);
    var set_b: Set = .{};
    set_b.parse(text);
    try testing.expectEqual(@as(usize, 2), set_b.count);
    try testing.expectEqual(true, set_b.get(&@as(app_key.Digest, @splat(0xab))).?);
    try testing.expectEqual(false, set_b.get(&@as(app_key.Digest, @splat(0x01))).?);
}

test "lines with bad hex or a bad flag are skipped" {
    const hex = std.fmt.bytesToHex(@as(app_key.Digest, @splat(0xab)), .lower);
    const bad_hex = "zz" ++ hex[2..];
    var choices: Set = .{};
    choices.parse(bad_hex ++ "\t1\n" ++ hex ++ "\t2\n" ++ hex[2..] ++ "\t1\n\n" ++ hex ++ "\t1\r\n");
    try testing.expectEqual(@as(usize, 1), choices.count);
    try testing.expectEqual(true, choices.get(&@as(app_key.Digest, @splat(0xab))).?);
}

test "a full set refuses a new choice but still updates one" {
    var choices: Set = .{};
    for (0..max_entries) |i| {
        var digest: app_key.Digest = @splat(0);
        std.mem.writeInt(u32, digest[0..4], @intCast(i), .little);
        try testing.expect(choices.put(digest, true));
    }
    try testing.expect(!choices.put(@splat(0xff), true));
    try testing.expect(choices.put(@splat(0), false));
    try testing.expectEqual(false, choices.get(&@as(app_key.Digest, @splat(0))).?);
}

test "saved choices persist, carry no app ID and can be forgotten" {
    var state: app_key.TestState = undefined;
    try state.init();
    defer state.deinit();
    app_key.deinit();
    deinit();
    defer app_key.deinit();
    defer deinit();
    const app_id = "org.example.Floaty";
    try testing.expect(lookup(state.context(), app_id) == null);
    try set(state.context(), app_id, true);
    try set(state.context(), "org.example.Tiled", false);
    deinit();
    app_key.deinit();
    try testing.expectEqual(true, lookup(state.context(), app_id).?);
    try testing.expectEqual(false, lookup(state.context(), "org.example.Tiled").?);

    var contents_buffer: [1024]u8 = undefined;
    const contents = try state.tmp.dir.readFile(testing.io, "rediwm/app_float", &contents_buffer);
    try testing.expectEqual(@as(usize, 2 * line_length), contents.len);
    for ([_][]const u8{ app_id, "org.example", "Floaty", "Tiled" }) |part| {
        try testing.expect(std.mem.indexOf(u8, contents, part) == null);
    }
    const stat = try state.tmp.dir.statFile(testing.io, "rediwm/app_float", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    try testing.expect(try forget(state.context(), app_id));
    try testing.expect(!try forget(state.context(), app_id));
    deinit();
    try testing.expect(lookup(state.context(), app_id) == null);
}
