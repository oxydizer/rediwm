//! Filesystem boundary for authenticated vault snapshots. Requires an already
//! opened, owner-private directory. No default path or session integration.
const std = @import("std");
const Io = std.Io;
const crypto = @import("vault_envelope.zig");
const secured = @import("../network/secure_allocator.zig").allocator;
const c = std.c;
const fs = @import("platform").fs;

const current_name: [:0]const u8 = "vault.bin";
const previous_name: [:0]const u8 = "vault.previous";
const lock_name: [:0]const u8 = "vault.lock";
const private_file: Io.File.Permissions = .fromMode(0o600);

pub const Presence = enum { absent, existing, recovery_required };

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

    /// Read-only classification, never opens plaintext or repairs a vault.
    /// Create still checks both paths under its publication lock.
    pub fn presence(self: Store) !Presence {
        if (try self.exists(current_name)) return .existing;
        if (try self.exists(previous_name)) return .recovery_required;
        return .absent;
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

    /// Publish the same authenticated records under a fresh key and salt.
    /// Both recovery and primary ciphertext use the new password; no old
    /// password envelope remains after success. Before the primary rename
    /// the old primary is still valid, even if backup publication succeeded.
    fn rotate(self: *Session, store: Store, password: []const u8, plaintext: []const u8) !void {
        var replacement = try crypto.Vault.create(password);
        errdefer replacement.deinit();
        const backup = try replacement.seal(self.allocator, plaintext);
        defer self.allocator.free(backup);
        const next = try replacement.seal(self.allocator, plaintext);
        errdefer self.allocator.free(next);
        const lock = try store.acquire();
        defer lock.close(store.io);
        const current = store.read(current_name) catch |err| switch (err) {
            error.FileNotFound => return error.VaultChanged,
            else => return err,
        };
        defer store.allocator.free(current);
        if (!std.mem.eql(u8, self.expected, current)) return error.VaultChanged;
        try store.publish(previous_name, backup, try store.exists(previous_name));
        try store.publish(current_name, next, true);
        self.allocator.free(self.expected);
        self.vault.deinit();
        self.vault = replacement;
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

/// Manual lock/unlock boundary for a single serialized worker. Owns its Store
/// and never retains the passphrase. No system bus, prompt, or login wiring.
pub const LockedVault = struct {
    store: Store,
    opened: ?Opened = null,

    pub fn init(dir: Io.Dir, io: Io, allocator: std.mem.Allocator) !LockedVault {
        return .{ .store = try Store.init(dir, io, allocator) };
    }

    pub fn deinit(self: *LockedVault) void {
        self.lock();
        self.store.deinit();
        self.* = undefined;
    }

    pub fn isLocked(self: *const LockedVault) bool {
        return self.opened == null;
    }

    /// First-use setup is explicit. Unlock never creates a missing vault.
    pub fn initialize(self: *LockedVault, password: []const u8) !void {
        try self.initializePayload(password, &.{});
    }

    /// Publish the initial authenticated payload in the creation transaction.
    pub fn initializePayload(self: *LockedVault, password: []const u8, plaintext: []const u8) !void {
        if (!self.isLocked()) return error.AlreadyUnlocked;
        const initial = try secured.dupe(u8, plaintext);
        errdefer secured.free(initial);
        const session = try self.store.create(password, initial);
        self.opened = .{ .session = session, .plaintext = initial };
    }

    pub fn unlock(self: *LockedVault, password: []const u8) !void {
        if (!self.isLocked()) return error.AlreadyUnlocked;
        const opened = try self.store.open(password);
        self.opened = opened;
    }

    /// Only called after a fresh authenticated unlock by the rotation
    /// workflow. On any ambiguous storage failure wipe the live key.
    pub fn rotateUnlocked(self: *LockedVault, new_password: []const u8) !void {
        const opened = if (self.opened) |*value| value else return error.VaultLocked;
        opened.session.rotate(self.store, new_password, opened.plaintext) catch |err| {
            self.lock();
            return err;
        };
    }

    pub fn lock(self: *LockedVault) void {
        if (self.opened) |value| {
            self.opened = null;
            var opened = value;
            opened.deinit();
        }
    }

    /// Borrow only on the owning worker. Invalid after save, lock or deinit.
    pub fn snapshot(self: *const LockedVault) ![]const u8 {
        return if (self.opened) |opened| opened.plaintext else error.VaultLocked;
    }

    pub fn save(self: *LockedVault, plaintext: []const u8) !void {
        const opened = if (self.opened) |*value| value else return error.VaultLocked;
        if (plaintext.len > crypto.max_payload_bytes) return error.PayloadTooLarge;
        const replacement = try secured.dupe(u8, plaintext);
        errdefer secured.free(replacement);
        opened.session.save(self.store, replacement) catch |err| {
            // A competing lock is retryable. Every other storage failure
            // requires a fresh authenticated open before more reads or writes.
            if (err != error.VaultBusy) self.lock();
            return err;
        };
        secured.free(opened.plaintext);
        opened.plaintext = replacement;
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

test "manual vault lifecycle never creates on unlock and scrubs access on lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(tmp.dir);
    defer store.deinit();
    var vault = try LockedVault.init(store.dir, store.io, store.allocator);
    defer vault.deinit();
    const password = "synthetic manual-unlock password";

    try std.testing.expect(vault.isLocked());
    try std.testing.expectError(error.VaultLocked, vault.snapshot());
    try std.testing.expectError(error.VaultLocked, vault.save("blocked"));
    try std.testing.expectError(error.FileNotFound, vault.unlock(password));
    try std.testing.expect(!try store.exists(current_name));
    try vault.initialize(password);
    try std.testing.expectEqualStrings("", try vault.snapshot());
    try std.testing.expectError(error.AlreadyUnlocked, vault.unlock(password));
    try vault.save("synthetic saved snapshot");
    vault.lock();
    vault.lock();
    try std.testing.expectError(error.VaultLocked, vault.snapshot());
    try std.testing.expectError(error.AuthenticationFailed, vault.unlock("wrong"));
    try std.testing.expect(vault.isLocked());
    try std.testing.expectError(error.VaultAlreadyExists, vault.initialize(password));
    try std.testing.expect(vault.isLocked());
    try vault.unlock(password);
    try std.testing.expectEqualStrings("synthetic saved snapshot", try vault.snapshot());
}

test "busy saves preserve the snapshot, but stale saves lock the vault" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(tmp.dir);
    defer store.deinit();
    var vault = try LockedVault.init(store.dir, store.io, store.allocator);
    defer vault.deinit();
    const password = "synthetic contested-writer password";
    try vault.initialize(password);
    try vault.save("old");
    {
        const held = try store.acquire();
        defer held.close(store.io);
        try std.testing.expectError(error.VaultBusy, vault.save("blocked"));
        try std.testing.expectEqualStrings("old", try vault.snapshot());
    }
    var other = try store.open(password);
    defer other.deinit();
    try other.session.save(store, "new");
    try std.testing.expectError(error.VaultChanged, vault.save("stale"));
    try std.testing.expect(vault.isLocked());
    try std.testing.expectError(error.VaultLocked, vault.snapshot());
    try vault.unlock(password);
    try std.testing.expectEqualStrings("new", try vault.snapshot());
}

test "orphaned backup is never treated as an empty vault" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(tmp.dir);
    defer store.deinit();
    const password = "synthetic orphan recovery password";
    var writer = try store.create(password, "first");
    defer writer.deinit();
    try writer.save(store, "second");
    const backup = try store.read(previous_name);
    defer store.allocator.free(backup);

    // Model an incomplete on-disk state using only the disposable directory.
    try store.dir.deleteFile(store.io, current_name);
    try std.testing.expectEqual(Presence.recovery_required, try store.presence());
    var vault = try LockedVault.init(store.dir, store.io, store.allocator);
    defer vault.deinit();
    try std.testing.expectError(error.FileNotFound, vault.unlock(password));
    try std.testing.expectError(error.VaultAlreadyExists, vault.initialize(password));
    try std.testing.expect(vault.isLocked());
    try std.testing.expectError(error.VaultLocked, vault.snapshot());
    try std.testing.expect(!try store.exists(current_name));
    try std.testing.expectError(error.AuthenticationFailed, store.readPrevious("wrong synthetic password"));
    var recovered = try store.readPrevious(password);
    defer recovered.deinit();
    try std.testing.expectEqualStrings("first", recovered.plaintext);
    const after = try store.read(previous_name);
    defer store.allocator.free(after);
    try std.testing.expectEqualSlices(u8, backup, after);
    try std.testing.expect(!try store.exists(current_name));
}

test "restart after publishing predecessor but before new primary preserves current snapshot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(tmp.dir);
    defer store.deinit();
    const password = "synthetic interrupted publication password";
    {
        var writer = try store.create(password, "first");
        defer writer.deinit();
        try writer.save(store, "second");
        // Model the durable intermediate publication state, not a power-cut test.
        try store.publish(previous_name, writer.expected, true);
    }
    const before = try store.read(current_name);
    defer store.allocator.free(before);
    const backup = try store.read(previous_name);
    defer store.allocator.free(backup);
    try std.testing.expectEqualSlices(u8, before, backup);

    var reopened = try LockedVault.init(store.dir, store.io, store.allocator);
    defer reopened.deinit();
    try reopened.unlock(password);
    try std.testing.expectEqualStrings("second", try reopened.snapshot());
    try reopened.save("third");
    reopened.lock();
    try reopened.unlock(password);
    try std.testing.expectEqualStrings("third", try reopened.snapshot());
    var previous = try store.readPrevious(password);
    defer previous.deinit();
    try std.testing.expectEqualStrings("second", previous.plaintext);
    const after = try store.read(previous_name);
    defer store.allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}


test "rotation retains the exact payload while retiring the old password for both snapshots" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(tmp.dir);
    defer store.deinit();
    const old = "synthetic old vault password";
    const new = "synthetic new vault password";
    var writer = try store.create(old, "initial contents");
    defer writer.deinit();
    try writer.save(store, "persisted contents");
    var stale = try store.open(old);
    defer stale.deinit();
    const original = try store.read(current_name);
    defer store.allocator.free(original);
    try std.testing.expectError(error.AuthenticationFailed, store.open("wrong old password"));
    try writer.rotate(store, new, "persisted contents");
    try std.testing.expectError(error.AuthenticationFailed, store.open(old));
    try std.testing.expectError(error.AuthenticationFailed, store.readPrevious(old));
    var current = try store.open(new);
    defer current.deinit();
    var previous = try store.readPrevious(new);
    defer previous.deinit();
    try std.testing.expectEqualStrings("persisted contents", current.plaintext);
    try std.testing.expectEqualStrings("persisted contents", previous.plaintext);
    try std.testing.expect(!std.mem.eql(u8, original, current.session.expected));
    try std.testing.expectError(error.VaultChanged, stale.session.save(store, "stale write"));
    try writer.save(store, "after rotation");
    var updated = try store.open(new);
    defer updated.deinit();
    try std.testing.expectEqualStrings("after rotation", updated.plaintext);
}

test "rotation contention and stale snapshot never replace the primary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(tmp.dir);
    defer store.deinit();
    var writer = try store.create("old test password", "original");
    defer writer.deinit();
    var stale = try store.open("old test password");
    defer stale.deinit();
    {
        const lock = try store.acquire();
        defer lock.close(store.io);
        try std.testing.expectError(error.VaultBusy, writer.rotate(store, "new test password", "original"));
    }
    try writer.save(store, "newer");
    try std.testing.expectError(error.VaultChanged, stale.session.rotate(store, "new test password", "stale"));
    var current = try store.open("old test password");
    defer current.deinit();
    try std.testing.expectEqualStrings("newer", current.plaintext);
    try std.testing.expectError(error.AuthenticationFailed, store.open("new test password"));
}
