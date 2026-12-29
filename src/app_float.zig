//! Per-app floating choices the user saved from the window menu or a
//! shortcut ("Always float this app", "Always tile this app").
//!
//! `$XDG_STATE_HOME/rediwm/app_float` (0600) holds one line per choice: the
//! app ID's keyed hash (`app_key.zig`) in 64 hex digits, a tab, then `1`
//! (float) or `0` (tile). Nothing else: no names, times or counts. Only an
//! explicit choice adds a line; opening a window or Super+Ctrl+V never does.
const std = @import("std");
const Io = std.Io;
const app_key = @import("app_key.zig");

pub const Context = app_key.Context;
pub const max_entries = 1024;
const file_name = "app_float";
const line_length = 2 * @sizeOf(app_key.Digest) + 3;

/// What the user can choose for an app.
pub const Action = enum { always_float, always_tile, forget };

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

/// Called during startup, before the event loop dispatches any windows.
pub fn preload(context: Context) void {
    if (context.greeter) return;
    load(context);
    app_key.load(context);
}

/// The saved choice for `app_id`: true float, false tile, null none.
/// Layout passes only consult memory; even the first lookup performs no I/O.
pub fn lookup(context: Context, app_id: []const u8) ?bool {
    if (context.greeter or app_id.len == 0 or saved.count == 0) return null;
    const digest = app_key.hashCached(app_id) orelse return null;
    return saved.get(&digest);
}

pub const SaveError = error{ NoKey, Full, WriteFailed };

/// One operation at a time takes a snapshot of the last published policy.
pub const Work = struct {
    choices: Set,
    key: ?app_key.Key = null,

    pub fn capture(self: *Work) void {
        self.choices = saved;
        app_key.copyKey(&self.key);
    }

    pub fn deinit(self: *Work) void {
        if (self.key) |*secret| std.crypto.secureZero(u8, secret);
        self.key = null;
    }

    /// Only the worker invokes this. Roll back the snapshot on write
    /// failure. A newly created key may outlive a failed placement write;
    /// this is intentional because the key already exists on disk.
    pub fn run(self: *Work, context: Context, app_id: []const u8, choice: ?bool) SaveError!bool {
        if (context.greeter or app_id.len == 0) return error.NoKey;
        if (choice != null and self.key == null) self.key = app_key.create(context);
        const secret = if (self.key) |*value| value else return if (choice == null) false else error.NoKey;
        const digest = app_key.digest(secret, app_id);
        const before = self.choices.get(&digest);
        if (choice) |floating| {
            if (before != null and before.? == floating) return true;
            if (!self.choices.put(digest, floating)) return error.Full;
        } else if (!self.choices.remove(&digest)) return false;
        if (!store(context, &self.choices)) {
            if (before) |value| _ = self.choices.put(digest, value) else _ = self.choices.remove(&digest);
            return error.WriteFailed;
        }
        return true;
    }

    /// Publish only on the compositor thread, once the job has finished.
    pub fn publish(self: *const Work, changed: bool) void {
        if (self.key) |*secret| app_key.publishKey(secret);
        if (!changed) return;
        saved = self.choices;
        bump();
    }
};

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

fn store(context: Context, choices: *const Set) bool {
    var scratch: [max_entries * line_length]u8 = undefined;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = app_key.statePath(context.environ, &path_buffer, file_name) orelse return false;
    return app_key.writePrivate(context.io, path, choices.format(&scratch));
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
    preload(state.context());
    try testing.expect(lookup(state.context(), app_id) == null);
    var work: Work = undefined;
    work.capture();
    defer work.deinit();
    const generation_before = generation;
    try testing.expect(try work.run(state.context(), app_id, true));
    // Disk completion alone must not change the live tiling policy.
    try testing.expect(lookup(state.context(), app_id) == null);
    try testing.expectEqual(generation_before, generation);
    work.publish(true);
    try testing.expectEqual(true, lookup(state.context(), app_id).?);
    try testing.expect(try work.run(state.context(), "org.example.Tiled", false));
    work.publish(true);
    deinit();
    app_key.deinit();
    preload(state.context());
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

    try testing.expect(try work.run(state.context(), app_id, null));
    work.publish(true);
    try testing.expect(!try work.run(state.context(), app_id, null));
    deinit();
    preload(state.context());
    try testing.expect(lookup(state.context(), app_id) == null);
}

test "a placement write failure keeps the previous policy" {
    var state: app_key.TestState = undefined;
    try state.init();
    defer state.deinit();
    app_key.deinit();
    deinit();
    defer app_key.deinit();
    defer deinit();
    preload(state.context());
    const app = "org.example.FloatChoice";
    var work: Work = undefined;
    work.capture();
    defer work.deinit();
    work.publish(try work.run(state.context(), app, true));
    const before = generation;
    // Turn the destination into a directory to force commit to fail,
    // independent of running the test as root or an ordinary user.
    try state.tmp.dir.deleteFile(testing.io, "rediwm/app_float");
    try state.tmp.dir.createDirPath(testing.io, "rediwm/app_float");
    try testing.expectError(error.WriteFailed, work.run(state.context(), app, false));
    work.publish(false);
    try testing.expectEqual(before, generation);
    try testing.expectEqual(true, lookup(state.context(), app).?);
    // A subsequent accepted operation still starts with the old choice,
    // even though the first failure had changed the scratch copy.
    try state.tmp.dir.deleteDir(testing.io, "rediwm/app_float");
    try testing.expect(try work.run(state.context(), app, null));
    work.publish(true);
    try testing.expect(lookup(state.context(), app) == null);
}
