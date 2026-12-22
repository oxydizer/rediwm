//! Filesystem boundary for authenticated vault snapshots. Requires an already
//! opened, owner-private directory. No default path or session integration.
const std = @import("std");
const Io = std.Io;
const crypto = @import("vault_envelope.zig");
const secured = @import("../network/secure_allocator.zig").allocator;
const c = std.c;
const fs = @import("../platform/fs.zig");

const current_name: [:0]const u8 = "vault.bin";
const previous_name: [:0]const u8 = "vault.previous";
const lock_name: [:0]const u8 = "vault.lock";
const private_file: Io.File.Permissions = .fromMode(0o600);

pub const Store = struct {
    dir: Io.Dir,
    io: Io,
    allocator: std.mem.Allocator,

    /// Takes its own syncable directory handle; does not create or chmod
    /// the caller's directory. The caller still owns the original handle.
    pub fn init(dir: Io.Dir, io: Io, allocator: std.mem.Allocator) !Store {
        const owned = try dir.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
        errdefer owned.close(io);
        const stat = try info(owned.handle);
        if ((stat.mode & std.posix.S.IFMT) != std.posix.S.IFDIR or
            stat.uid != c.geteuid() or (stat.mode & 0o077) != 0)
            return error.UnsafeVaultDirectory;
        return .{ .dir = owned, .io = io, .allocator = allocator };
    }

    pub fn deinit(self: Store) void {
        self.dir.close(self.io);
    }

    /// Refuses to replace an existing primary or orphaned backup.
    pub fn create(self: Store, password: []const u8, plaintext: []const u8) !Session {
        var key = try crypto.Vault.create(password);
        errdefer key.deinit();
        const next = try key.seal(self.allocator, plaintext);
        errdefer self.allocator.free(next);
        const lock = try self.acquire();
        defer lock.close(self.io);
        if (try self.exists(current_name) or try self.exists(previous_name)) return error.VaultAlreadyExists;
        try self.publish(current_name, next, false);
        return .{ .allocator = self.allocator, .vault = key, .expected = next };
    }

    pub fn open(self: Store, password: []const u8) !Opened {
        const bytes = try self.read(current_name);
        errdefer self.allocator.free(bytes);
        const opened = try crypto.open(bytes, password);
        return .{
            .session = .{ .allocator = self.allocator, .vault = opened.vault, .expected = bytes },
            .plaintext = opened.plaintext,
        };
    }

    /// Explicit, authenticated recovery inspection. Never falls back
    /// automatically or replaces the primary.
    pub fn readPrevious(self: Store, password: []const u8) !crypto.Opened {
        const bytes = try self.read(previous_name);
        defer self.allocator.free(bytes);
        return crypto.open(bytes, password);
    }

    fn openFile(self: Store, name: [:0]const u8, create_lock: bool) !Io.File {
        const flags: std.posix.O = .{
            .ACCMODE = if (create_lock) .RDWR else .RDONLY,
            .CREAT = create_lock,
            .CLOEXEC = true,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        };
        const fd = c.openat(self.dir.handle, name, flags, @as(c_uint, 0o600));
        switch (std.posix.errno(fd)) {
            .SUCCESS => {},
            .NOENT => return error.FileNotFound,
            .LOOP => return error.UnsafeVaultFile,
            else => return error.VaultOpenFailed,
        }
        const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        errdefer file.close(self.io);
        const stat = try info(fd);
        if ((stat.mode & std.posix.S.IFMT) != std.posix.S.IFREG or
            stat.uid != c.geteuid() or stat.nlink != 1 or (stat.mode & 0o077) != 0)
            return error.UnsafeVaultFile;
        return file;
    }

    fn exists(self: Store, name: [:0]const u8) !bool {
        const file = self.openFile(name, false) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        file.close(self.io);
        return true;
    }

    fn acquire(self: Store) !Io.File {
        const file = try self.openFile(lock_name, true);
        errdefer file.close(self.io);
        if (!try file.tryLock(self.io, .exclusive)) return error.VaultBusy;
        return file;
    }

    fn read(self: Store, name: [:0]const u8) ![]u8 {
        const file = try self.openFile(name, false);
        defer file.close(self.io);
        const stat = try info(file.handle);
        if (stat.size > crypto.max_envelope_bytes) return error.InvalidEnvelope;
        const bytes = try self.allocator.alloc(u8, @intCast(stat.size));
        errdefer self.allocator.free(bytes);
        if (try file.readPositionalAll(self.io, bytes, 0) != bytes.len) return error.InconsistentSnapshot;
        var extra: [1]u8 = undefined;
        if (try file.readPositional(self.io, &.{&extra}, bytes.len) != 0) return error.InconsistentSnapshot;
        return bytes;
    }

    fn publish(self: Store, name: []const u8, bytes: []const u8, replace: bool) !void {
        var staged = try self.dir.createFileAtomic(self.io, name, .{ .replace = replace, .permissions = private_file });
        defer staged.deinit(self.io);
        try staged.file.writeStreamingAll(self.io, bytes);
        try staged.file.sync(self.io);
        if (replace) try staged.replace(self.io) else try staged.link(self.io);
        // The rename or link may be visible already. A caller must reopen
        // after this error, not retry from an assumed old snapshot.
        while (true) switch (std.posix.errno(c.fsync(self.dir.handle))) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.DurabilityUncertain,
        };
    }
};

fn info(fd: Io.File.Handle) !fs.DescriptorStat {
    return fs.statFd(fd) orelse error.VaultStatFailed;
}

/// Move-only unlocked writer. The last authenticated ciphertext provides
/// optimistic concurrency control across independently opened snapshots.
pub const Session = struct {
    allocator: std.mem.Allocator,
    vault: crypto.Vault,
    expected: []u8,

    pub fn deinit(self: *Session) void {
        self.allocator.free(self.expected);
        self.vault.deinit();
        self.* = undefined;
    }

    pub fn save(self: *Session, store: Store, plaintext: []const u8) !void {
        const next = try self.vault.seal(self.allocator, plaintext);
        errdefer self.allocator.free(next);
        const lock = try store.acquire();
        defer lock.close(store.io);

        const current = store.read(current_name) catch |err| switch (err) {
            error.FileNotFound => return error.VaultChanged,
            else => return err,
        };
        defer store.allocator.free(current);
        if (!std.mem.eql(u8, self.expected, current)) return error.VaultChanged;

        // The exact verified predecessor is published and synced first.
        // Before the primary rename, a failure cannot change the primary.
        const previous_exists = try store.exists(previous_name);
        try store.publish(previous_name, current, previous_exists);
        try store.publish(current_name, next, true);
        self.allocator.free(self.expected);
        self.expected = next;
    }
};

pub const Opened = struct {
    session: Session,
    plaintext: []u8,

    pub fn deinit(self: *Opened) void {
        secured.free(self.plaintext);
        self.session.deinit();
        self.* = undefined;
    }
};

fn testStore(parent: Io.Dir) !Store {
    const io = std.testing.io;
    try parent.createDir(io, "vault", .fromMode(0o700));
    const dir = try parent.openDir(io, "vault", .{ .follow_symlinks = false });
    defer dir.close(io);
    return Store.init(dir, io, std.testing.allocator);
}

test "save and reopen retain one exact, authenticated predecessor" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(tmp.dir);
    defer store.deinit();
    const password = "synthetic disk-test password";
    var writer = try store.create(password, "synthetic first snapshot");
    defer writer.deinit();
    try writer.save(store, "synthetic second snapshot");
    var current = try store.open(password);
    defer current.deinit();
    try std.testing.expectEqualStrings("synthetic second snapshot", current.plaintext);
    var previous = try store.readPrevious(password);
    defer previous.deinit();
    try std.testing.expectEqualStrings("synthetic first snapshot", previous.plaintext);
    const disk = try store.read(current_name);
    defer store.allocator.free(disk);
    try std.testing.expect(std.mem.indexOf(u8, disk, "synthetic second snapshot") == null);
}

test "stale and contending writers cannot overwrite a newer snapshot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(tmp.dir);
    defer store.deinit();
    const password = "synthetic stale-writer password";
    var first = try store.create(password, "initial");
    defer first.deinit();
    var stale = try store.open(password);
    defer stale.deinit();
    {
        const lock = try store.acquire();
        defer lock.close(store.io);
        try std.testing.expectError(error.VaultBusy, first.save(store, "while busy"));
    }
    try first.save(store, "published");
    try std.testing.expectError(error.VaultChanged, stale.session.save(store, "do not publish"));
    var current = try store.open(password);
    defer current.deinit();
    try std.testing.expectEqualStrings("published", current.plaintext);
    var previous = try store.readPrevious(password);
    defer previous.deinit();
    try std.testing.expectEqualStrings("initial", previous.plaintext);
}

test "symlinks and shared-permission directories are refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const io = std.testing.io;
    const store = try testStore(tmp.dir);
    defer store.deinit();
    try store.dir.writeFile(io, .{ .sub_path = "other", .data = "untouched" });
    try store.dir.symLink(io, "other", current_name, .{});
    try std.testing.expectError(error.UnsafeVaultFile, store.open("synthetic symlink test"));
    try std.testing.expectError(error.UnsafeVaultFile, store.create("synthetic symlink test", "do not write"));
    const target = try store.dir.readFileAlloc(io, "other", a, .limited(32));
    defer a.free(target);
    try std.testing.expectEqualStrings("untouched", target);
    try store.dir.setPermissions(io, .fromMode(0o755));
    try std.testing.expectError(error.UnsafeVaultDirectory, Store.init(store.dir, io, a));
}

test "damaged primary never falls back or replaces the previous snapshot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(tmp.dir);
    defer store.deinit();
    const password = "synthetic recovery test";
    var writer = try store.create(password, "first valid snapshot");
    defer writer.deinit();
    try writer.save(store, "second valid snapshot");
    try store.publish(current_name, "truncated", true);
    try std.testing.expectError(error.InvalidEnvelope, store.open(password));
    try std.testing.expectError(error.VaultChanged, writer.save(store, "must not overwrite"));
    var previous = try store.readPrevious(password);
    defer previous.deinit();
    try std.testing.expectEqualStrings("first valid snapshot", previous.plaintext);
    const damaged = try store.read(current_name);
    defer store.allocator.free(damaged);
    try std.testing.expectEqualStrings("truncated", damaged);
}
