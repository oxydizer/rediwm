//! Keyed hashes of app IDs: `HMAC-SHA256(key, app_id)` under a random key of
//! this user's, so a choice made for an app ("Always float this app") can be
//! saved without the app's name. A plain hash would not do: app IDs are few,
//! and hashing a list of known ones reverses it.
//!
//! The key is 32 bytes in `$XDG_STATE_HOME/rediwm/app_key` (0600), read once
//! and kept in memory. It is made only when the user saves a choice
//! (`hashCreating`); looking a window up never writes. Deleting the file
//! forgets every saved choice, since no stored hash matches a new key.
const std = @import("std");
const Io = std.Io;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

pub const key_length = 32;
pub const Key = [key_length]u8;
pub const Digest = [Hmac.mac_length]u8;
const file_name = "app_key";

/// Where the key lives and whether this session may write it.
pub const Context = struct {
    io: Io,
    environ: std.process.Environ,
    /// The greeter writes nothing under `$HOME`.
    greeter: bool = false,
};

var key: ?Key = null;
/// The file was read once, whatever it held.
var loaded = false;

pub fn digest(secret: *const Key, app_id: []const u8) Digest {
    var out: Digest = undefined;
    Hmac.create(&out, app_id, secret);
    return out;
}

/// `app_id` under the saved key; null when there is no key yet. Never makes one.
pub fn hash(context: Context, app_id: []const u8) ?Digest {
    if (context.greeter) return null;
    load(context);
    const secret = &(key orelse return null);
    return digest(secret, app_id);
}

/// As `hash`, but makes and saves a key when there is none. Only for a
/// choice the user has just made.
pub fn hashCreating(context: Context, app_id: []const u8) ?Digest {
    if (context.greeter) return null;
    load(context);
    if (key == null) key = create(context);
    const secret = &(key orelse return null);
    return digest(secret, app_id);
}

/// Wipes the key from memory. The next lookup reads the file again.
pub fn deinit() void {
    if (key) |*secret| std.crypto.secureZero(u8, secret);
    key = null;
    loaded = false;
}

fn load(context: Context) void {
    if (loaded) return;
    loaded = true;
    key = read(context);
}

/// The key on disk; a file that is not exactly 32 bytes counts as none.
fn read(context: Context) ?Key {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = keyPath(context.environ, &path_buffer) orelse return null;
    var bytes: [key_length + 1]u8 = undefined;
    const file = Io.Dir.cwd().openFile(context.io, path, .{}) catch return null;
    defer file.close(context.io);
    var reader = file.reader(context.io, &.{});
    const length = reader.interface.readSliceShort(&bytes) catch {
        std.crypto.secureZero(u8, &bytes);
        return null;
    };
    defer std.crypto.secureZero(u8, &bytes);
    if (length != key_length) return null;
    return bytes[0..key_length].*;
}

/// A new key, saved through a temporary file and a rename. Null when the
/// system has no entropy or the file cannot be written: a key that is not
/// on disk would make choices that do not survive a restart.
fn create(context: Context) ?Key {
    var secret: Key = undefined;
    context.io.randomSecure(&secret) catch return null;
    if (!write(context, &secret)) {
        std.crypto.secureZero(u8, &secret);
        return null;
    }
    return secret;
}

fn write(context: Context, secret: *const Key) bool {
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&dir_buffer);
    const dir = (@import("window_sizes.zig").resolveStateDir(fba.allocator(), context.environ) catch return false) orelse return false;
    Io.Dir.cwd().createDirPath(context.io, dir) catch return false;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = keyPath(context.environ, &path_buffer) orelse return false;
    return writePrivate(context.io, path, secret);
}

/// Writes `bytes` to `path` with mode 0600 through `path.tmp` and a rename.
pub fn writePrivate(io: Io, path: []const u8, bytes: []const u8) bool {
    var tmp_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buffer, "{s}.tmp", .{path}) catch return false;
    // A stale temporary file keeps its old mode through createFile.
    Io.Dir.cwd().deleteFile(io, tmp) catch {};
    const file = Io.Dir.cwd().createFile(io, tmp, .{ .permissions = .fromMode(0o600) }) catch return false;
    file.writeStreamingAll(io, bytes) catch {
        file.close(io);
        Io.Dir.cwd().deleteFile(io, tmp) catch {};
        return false;
    };
    file.close(io);
    Io.Dir.rename(.cwd(), tmp, .cwd(), path, io) catch {
        Io.Dir.cwd().deleteFile(io, tmp) catch {};
        return false;
    };
    return true;
}

fn keyPath(environ: std.process.Environ, buffer: []u8) ?[]const u8 {
    return statePath(environ, buffer, file_name);
}

/// `name` in rediwm's state directory, formatted into `buffer`.
pub fn statePath(environ: std.process.Environ, buffer: []u8, name: []const u8) ?[]const u8 {
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&dir_buffer);
    const dir = (@import("window_sizes.zig").resolveStateDir(fba.allocator(), environ) catch return null) orelse return null;
    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ dir, name }) catch null;
}

const testing = std.testing;

/// A state directory of its own under a test's temporary directory.
pub const TestState = struct {
    tmp: testing.TmpDir,
    entry: [:0]u8,
    block: [2]?[*:0]const u8,
    environ: std.process.Environ,

    pub fn init(self: *TestState) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        self.entry = try std.fmt.allocPrintSentinel(testing.allocator, "XDG_STATE_HOME={s}", .{root}, 0);
        self.block = .{ self.entry.ptr, null };
        self.environ = .{ .block = .{ .slice = self.block[0..1 :null] } };
    }

    pub fn deinit(self: *TestState) void {
        testing.allocator.free(self.entry);
        self.tmp.cleanup();
    }

    pub fn context(self: *const TestState) Context {
        return .{ .io = testing.io, .environ = self.environ };
    }
};

test "the same app and key give the same hash, another key another" {
    const first: Key = @splat(1);
    const second: Key = @splat(2);
    try testing.expectEqual(digest(&first, "org.mozilla.firefox"), digest(&first, "org.mozilla.firefox"));
    try testing.expect(!std.mem.eql(u8, &digest(&first, "org.mozilla.firefox"), &digest(&second, "org.mozilla.firefox")));
    try testing.expect(!std.mem.eql(u8, &digest(&first, "org.mozilla.firefox"), &digest(&first, "foot")));
}

test "a key is made only on request, then reused" {
    var state: TestState = undefined;
    try state.init();
    defer state.deinit();
    deinit();
    defer deinit();
    try testing.expect(hash(state.context(), "foot") == null);
    const made = hashCreating(state.context(), "foot") orelse return error.TestExpectedKey;
    deinit();
    try testing.expectEqual(made, hash(state.context(), "foot").?);
    const stat = try state.tmp.dir.statFile(testing.io, "rediwm/app_key", .{});
    try testing.expectEqual(@as(u64, key_length), stat.size);
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "a key file of the wrong length is replaced" {
    for ([_][]const u8{ "short", "0123456789abcdef0123456789abcdef!" }) |contents| {
        var state: TestState = undefined;
        try state.init();
        defer state.deinit();
        deinit();
        defer deinit();
        try state.tmp.dir.createDirPath(testing.io, "rediwm");
        try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "rediwm/app_key", .data = contents });
        try testing.expect(hash(state.context(), "foot") == null);
        _ = hashCreating(state.context(), "foot") orelse return error.TestExpectedKey;
        const stat = try state.tmp.dir.statFile(testing.io, "rediwm/app_key", .{});
        try testing.expectEqual(@as(u64, key_length), stat.size);
    }
}

test "the greeter neither reads nor makes a key" {
    var state: TestState = undefined;
    try state.init();
    defer state.deinit();
    deinit();
    defer deinit();
    var context = state.context();
    context.greeter = true;
    try testing.expect(hashCreating(context, "foot") == null);
    try testing.expectError(error.FileNotFound, state.tmp.dir.statFile(testing.io, "rediwm/app_key", .{}));
}
