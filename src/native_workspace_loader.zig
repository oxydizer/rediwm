//! Explicit, one-shot workspace import I/O request for a desktop worker.
//! No installed caller or startup path. The event-loop owner duplicates an
//! already authorized directory descriptor, copies its basename and current
//! topology lease, and queues the move-only Request. The worker owns it until
//! run() returns a move-only Completion. No compositor reference crosses.
const std = @import("std");
const fs = @import("platform").fs;
const model = @import("config").native_workspace_import;
const c = std.c;
const Io = std.Io;
const Plan = model.Plan;
const OutputLease = model.OutputLease;

/// Main-thread admission only. One outstanding selection; a new request,
/// cancellation or shutdown retires the previous completion. Never wrap.
pub const Admission = struct {
    serial: u64 = 0,
    pending: ?u64 = null,

    pub fn select(self: *Admission) !u64 {
        self.cancel();
        self.serial = std.math.add(u64, self.serial, 1) catch return error.ImportGenerationExhausted;
        self.pending = self.serial;
        return self.serial;
    }

    pub fn cancel(self: *Admission) void {
        self.pending = null;
    }

    fn consume(self: *Admission, token: u64) bool {
        if (self.pending == null or self.pending.? != token) return false;
        self.pending = null;
        return true;
    }
};

fn basenameValid(name: []const u8) bool {
    return name.len != 0 and name.len <= 255 and
        std.mem.indexOfScalar(u8, name, '/') == null and
        std.mem.indexOfScalar(u8, name, 0) == null and
        !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

fn leaseValid(output: OutputLease) bool {
    return output.head_count == 1 and output.generation != 0 and
        output.name.len != 0 and output.name.len <= 255 and
        std.mem.indexOfScalar(u8, output.name, 0) == null;
}

fn directorySafe(fd: c_int) bool {
    const info = fs.statFd(fd) orelse return false;
    return (info.mode & std.posix.S.IFMT) == std.posix.S.IFDIR and
        info.uid == c.geteuid() and (info.mode & 0o022) == 0;
}

/// Match the selected name on the opened descriptor, never a second
/// unchecked path read. Linux uses statx like platform.fs; FreeBSD fstat.
fn descriptorMatches(fd: c_int, named: fs.Stat) bool {
    return switch (@import("builtin").os.tag) {
        .linux => blk: {
            const linux = std.os.linux;
            var info: linux.Statx = undefined;
            if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &info)) != .SUCCESS or !info.mask.INO)
                break :blk false;
            break :blk named.ino == info.ino and named.dev == (@as(u64, info.dev_major) << 32 | info.dev_minor);
        },
        .freebsd => blk: {
            var info: c.Stat = undefined;
            if (c.fstat(fd, &info) != 0) break :blk false;
            break :blk named.ino == info.ino and named.dev == @as(u64, @intCast(info.dev));
        },
        else => unreachable,
    };
}

fn regularSafe(info: fs.DescriptorStat) bool {
    return (info.mode & std.posix.S.IFMT) == std.posix.S.IFREG and
        info.uid == c.geteuid() and (info.mode & 0o022) == 0 and info.nlink == 1;
}

pub const Request = struct {
    allocator: std.mem.Allocator,
    dir_fd: c_int,
    basename: [:0]u8,
    output_name: []u8,
    generation: u64,
    token: u64,

    /// Caller supplies explicit authorized directory custody, a basename
    /// selected by the user, and a currently issued admission token. This
    /// method performs no file lookup/read: the descriptor duplicate and
    /// copies are safe to queue without waiting for storage on the UI thread.
    pub fn init(a: std.mem.Allocator, dir: Io.Dir, basename: []const u8, output: OutputLease, token: u64) !Request {
        if (!basenameValid(basename) or !leaseValid(output) or token == 0) return error.InvalidImportSelection;
        const name = try a.dupeSentinel(u8, basename, 0);
        errdefer a.free(name);
        const output_name = try a.dupe(u8, output.name);
        errdefer a.free(output_name);
        const fd = c.fcntl(dir.handle, std.posix.F.DUPFD_CLOEXEC, @as(c_int, 0));
        if (fd < 0) return error.ImportDirectoryFailed;
        return .{ .allocator = a, .dir_fd = fd, .basename = name, .output_name = output_name, .generation = output.generation, .token = token };
    }

    pub fn deinit(self: *Request) void {
        _ = c.close(self.dir_fd);
        self.allocator.free(self.basename);
        self.allocator.free(self.output_name);
        self.* = undefined;
    }

    /// Run on the desktop worker (or its isolated thread fixture), not
    /// a map, frame or input callback. Same bounded plan parser as #835.
    /// Consumes the request on every outcome. An already cancelled request
    /// can still finish its bounded I/O; admission rejects the result.
    pub fn run(self: *Request, io: Io) Completion {
        defer self.deinit();
        const plan = self.readPlan(io) catch |err| return .{ .token = self.token, .failure = err };
        return .{ .token = self.token, .plan = plan };
    }

    fn readPlan(self: *const Request, io: Io) !Plan {
        if (!directorySafe(self.dir_fd)) return error.UnsafeImportDirectory;
        // Avoid known special files before opening; O_NOFOLLOW/NONBLOCK
        // and descriptor checks close path substitution to symlinks/FIFOs.
        // This directory is explicitly selected, current-user owned and
        // not writable by others. No device path or traversal is accepted.
        const named = fs.statAt(self.dir_fd, self.basename, false) orelse return error.ImportFileMissing;
        if ((named.mode & std.posix.S.IFMT) != std.posix.S.IFREG or
            named.uid != c.geteuid() or (named.mode & 0o022) != 0) return error.UnsafeImportFile;
        const flags: std.posix.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true };
        const fd = c.openat(self.dir_fd, self.basename, flags, @as(c_uint, 0));
        if (fd < 0) return error.ImportOpenFailed;
        const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(io);
        const before = fs.statFd(fd) orelse return error.ImportStatFailed;
        if (!regularSafe(before) or !descriptorMatches(fd, named)) return error.UnsafeImportFile;
        if (before.size > model.max_bytes) return error.SnapshotTooLarge;
        const bytes = try self.allocator.alloc(u8, @intCast(before.size));
        defer self.allocator.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.ImportChanged;
        var extra: [1]u8 = undefined;
        if (try file.readPositional(io, &.{&extra}, bytes.len) != 0) return error.ImportChanged;
        const after = fs.statFd(fd) orelse return error.ImportStatFailed;
        const current = fs.statAt(self.dir_fd, self.basename, false) orelse return error.ImportChanged;
        if (!std.meta.eql(before, after) or !std.meta.eql(named, current) or
            !descriptorMatches(fd, current) or !directorySafe(self.dir_fd)) return error.ImportChanged;
        return Plan.fromBytes(self.allocator, bytes, .{ .head_count = 1, .name = self.output_name, .generation = self.generation });
    }
};

pub const Completion = struct {
    token: u64,
    plan: ?Plan = null,
    failure: ?anyerror = null,

    /// Releases all data if the owning queue discards it or stops.
    pub fn deinit(self: *Completion) void {
        if (self.plan) |*plan| plan.deinit();
        self.plan = null;
    }

    /// Main-thread transfer of immutable parsed data, not a scene action.
    /// Always consume current admission once, even on a failed read.
    /// Stale topology, cancelled/new selection or stale completion cannot
    /// claim any window; caller must then apply real map/lifecycle policy.
    pub fn take(self: *Completion, admission: *Admission, output: OutputLease) !Plan {
        if (!admission.consume(self.token)) return error.ImportCancelled;
        if (self.failure) |err| return err;
        if (!leaseValid(output)) return error.ImportCancelled;
        if (self.plan) |*plan| {
            if (!plan.revalidate(output)) return error.ImportCancelled;
            const owned = plan.*;
            self.plan = null;
            return owned;
        }
        return error.ImportCancelled;
    }
};

const t = std.testing;
const sample =
    "{\"version\":3,\"mode\":\"tiling\",\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\",\"visible\":true},{\"id\":2,\"output\":\"eDP-1\",\"layout\":\"floating\"}],\"windows\":[{\"app_id\":\"editor\",\"workspace\":2,\"order\":1,\"geometry\":{\"x\":1,\"y\":2,\"width\":200,\"height\":100}}]}";
const lease: OutputLease = .{ .head_count = 1, .name = "eDP-1", .generation = 7 };
const changed: OutputLease = .{ .head_count = 1, .name = "eDP-1", .generation = 8 };

const WorkFixture = struct {
    request: *Request,
    io: Io,
    completion: ?Completion = null,

    fn worker(self: *WorkFixture) void {
        self.completion = self.request.run(self.io);
    }
};

fn loadFixture(dir: Io.Dir, name: []const u8, admission: *Admission) !Completion {
    const token = try admission.select();
    var request = try Request.init(t.allocator, dir, name, lease, token);
    var fixture: WorkFixture = .{ .request = &request, .io = t.io };
    const thread = std.Thread.spawn(.{}, WorkFixture.worker, .{&fixture}) catch |err| {
        request.deinit();
        return err;
    };
    thread.join(); // only test host; compositor worker uses normal wake/queue
    return fixture.completion orelse error.MissingWorkerResult;
}

test "workspace worker reads an explicit regular file off-thread and yields one claim" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "snapshot.json", .data = sample });
    var admission: Admission = .{};
    var completion = try loadFixture(tmp.dir, "snapshot.json", &admission);
    defer completion.deinit();
    var plan = try completion.take(&admission, lease);
    defer plan.deinit();
    try t.expectError(error.ImportCancelled, completion.take(&admission, lease));
    const ring = @import("workspace_cycle.zig");
    try t.expectEqual(@as(u32, 2), ring.next(1, plan.existing, true).?);
    try t.expectEqual(@as(u32, 1), ring.next(2, plan.existing, true).?);
    const identity: @import("config").workspace_layout.WindowIdentity = .{ .app_id = "editor", .backend = "xdg", .title = "", .instance = "" };
    try t.expectEqual(model.Claim{ .claimed = .{ .workspace = 2, .order = 1 } }, plan.claim(lease, 99, identity));
    try t.expectEqual(model.Claim.already_claimed, plan.claim(lease, 99, identity));
    try t.expectEqual(model.Claim.unmatched, plan.claim(lease, 100, identity));
    const bytes = try tmp.dir.readFileAlloc(t.io, "snapshot.json", t.allocator, .limited(model.max_bytes));
    defer t.allocator.free(bytes);
    try t.expectEqualStrings(sample, bytes);
}

test "workspace worker refuses symlink FIFO directory unsafe mode and oversized input" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "snapshot.json", .data = sample });
    try tmp.dir.symLink(t.io, "snapshot.json", "link.json", .{});
    const libc = struct {
        extern "c" fn mkfifoat(c_int, [*:0]const u8, std.posix.mode_t) c_int;
        extern "c" fn fchmod(c_int, std.posix.mode_t) c_int;
        extern "c" fn linkat(c_int, [*:0]const u8, c_int, [*:0]const u8, c_int) c_int;
    };
    try t.expectEqual(@as(c_int, 0), libc.mkfifoat(tmp.dir.handle, "fifo", 0o600));
    try tmp.dir.createDir(t.io, "directory", .fromMode(0o700));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "hard-source", .data = sample });
    try t.expectEqual(@as(c_int, 0), libc.linkat(tmp.dir.handle, "hard-source", tmp.dir.handle, "hard-link", 0));
    var admission: Admission = .{};
    for ([_][]const u8{ "link.json", "fifo", "directory", "hard-link" }) |name| {
        var completion = try loadFixture(tmp.dir, name, &admission);
        defer completion.deinit();
        try t.expectError(error.UnsafeImportFile, completion.take(&admission, lease));
    }
    const bad = try tmp.dir.openFile(t.io, "snapshot.json", .{});
    defer bad.close(t.io);
    try t.expectEqual(@as(c_int, 0), libc.fchmod(bad.handle, 0o666));
    var completion = try loadFixture(tmp.dir, "snapshot.json", &admission);
    defer completion.deinit();
    try t.expectError(error.UnsafeImportFile, completion.take(&admission, lease));
    const big = try t.allocator.alloc(u8, model.max_bytes + 1);
    defer t.allocator.free(big);
    @memset(big, ' ');
    try tmp.dir.writeFile(t.io, .{ .sub_path = "big.json", .data = big });
    var oversized = try loadFixture(tmp.dir, "big.json", &admission);
    defer oversized.deinit();
    try t.expectError(error.SnapshotTooLarge, oversized.take(&admission, lease));
}

test "workspace worker completion is fenced on cancel replacement and current topology" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "snapshot.json", .data = sample });
    var admission: Admission = .{};
    var cancelled = try loadFixture(tmp.dir, "snapshot.json", &admission);
    defer cancelled.deinit();
    admission.cancel();
    try t.expectError(error.ImportCancelled, cancelled.take(&admission, lease));
    var earlier = try loadFixture(tmp.dir, "snapshot.json", &admission);
    defer earlier.deinit();
    var latest = try loadFixture(tmp.dir, "snapshot.json", &admission);
    defer latest.deinit();
    try t.expectError(error.ImportCancelled, earlier.take(&admission, lease));
    try t.expectError(error.ImportCancelled, latest.take(&admission, changed));
    try t.expectError(error.ImportCancelled, latest.take(&admission, lease));
}

test "workspace worker owns directory and selection copies before dispatch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "snapshot.json", .data = sample });
    var admission: Admission = .{};
    const token = try admission.select();
    var name = "snapshot.json".*;
    var output = "eDP-1".*;
    const caller_dir = try tmp.dir.openDir(t.io, ".", .{});
    var request = Request.init(t.allocator, caller_dir, &name, .{ .head_count = 1, .name = &output, .generation = 7 }, token) catch |err| {
        caller_dir.close(t.io);
        return err;
    };
    caller_dir.close(t.io);
    @memset(&name, 'x');
    @memset(&output, 'y');
    var fixture: WorkFixture = .{ .request = &request, .io = t.io };
    const thread = std.Thread.spawn(.{}, WorkFixture.worker, .{&fixture}) catch |err| {
        request.deinit();
        return err;
    };
    admission.cancel(); // completion may arrive before or after revocation
    thread.join();
    var completion = fixture.completion orelse return error.MissingWorkerResult;
    defer completion.deinit();
    try t.expect(completion.plan != null);
    try t.expectError(error.ImportCancelled, completion.take(&admission, lease));
}

test "workspace worker selection refuses path traversal and unsafe parent" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var admission: Admission = .{};
    const token = try admission.select();
    for ([_][]const u8{ "", ".", "..", "/snapshot.json", "a/b", "a\x00b" }) |name| {
        try t.expectError(error.InvalidImportSelection, Request.init(t.allocator, tmp.dir, name, lease, token));
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "snapshot.json", .data = sample });
    // tmpDir may carry an O_PATH descriptor on Linux. Open a real
    // directory descriptor before fchmod/setPermissions, as required
    // for the actual unsafe-directory fixture.
    const writable = try tmp.dir.openDir(t.io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer writable.close(t.io);
    try writable.setPermissions(t.io, .fromMode(0o777));
    defer writable.setPermissions(t.io, .fromMode(0o700)) catch {};
    var completion = try loadFixture(writable, "snapshot.json", &admission);
    defer completion.deinit();
    try t.expectError(error.UnsafeImportDirectory, completion.take(&admission, lease));
}
