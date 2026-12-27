//! Radio kill switches: which radios exist and whether software blocks them,
//! blocking or restoring them (airplane mode), and clearing the block of one
//! Bluetooth controller so BlueZ will power it on. Linux reads and writes
//! `/dev/rfkill`; other systems report no radios.
//!
//! Reading `/dev/rfkill` yields one ADD event per radio already present. NetworkManager and BlueZ
//! follow a soft block by themselves, so nothing else needs to be told.

const std = @import("std");
const builtin = @import("builtin");

pub const max_radios = 32;
/// The kernel's `struct rfkill_event` (version 1, which every kernel returns
/// to an 8-byte read).
pub const Event = extern struct { idx: u32, kind: u8, op: u8, soft: u8, hard: u8 };
pub const op_add = 0;
pub const op_change = 2;
pub const op_change_all = 3;
const kind_all = 0;

pub const Radio = struct { idx: u32 = 0, soft: bool = false, hard: bool = false };
pub const State = struct {
    radios: [max_radios]Radio = @splat(.{}),
    count: usize = 0,

    /// Every radio is blocked by software (and there is at least one).
    pub fn allBlocked(self: *const State) bool {
        if (self.count == 0) return false;
        for (self.radios[0..self.count]) |radio| if (!radio.soft and !radio.hard) return false;
        return true;
    }
    /// Some radio is blocked by a switch software cannot move.
    pub fn hardBlocked(self: *const State) bool {
        for (self.radios[0..self.count]) |radio| if (radio.hard) return true;
        return false;
    }
    fn add(self: *State, event: Event) void {
        if (event.op != op_add or self.count == max_radios) return;
        self.radios[self.count] = .{ .idx = event.idx, .soft = event.soft != 0, .hard = event.hard != 0 };
        self.count += 1;
    }
};

/// Where the radios live: the kernel device, and the class directory where every
/// Bluetooth controller (`hci0`, …) holds the `rfkillN` of its own radio. Tests
/// point this at a temporary tree so they never touch the host's radios.
pub const Target = struct { device: []const u8, controllers: []const u8 };
pub const system: Target = .{ .device = "/dev/rfkill", .controllers = "/sys/class/bluetooth" };

/// `Unavailable` and `ReadFailed` mean the radios could not be measured, not
/// that there are none: clearing a block must never report success on either.
pub const Error = error{ Unsupported, Unavailable, ReadFailed, WriteFailed, Ambiguous };

pub fn blockAllEvent(block: bool) Event {
    return .{ .idx = 0, .kind = kind_all, .op = op_change_all, .soft = @intFromBool(block), .hard = 0 };
}

pub fn changeEvent(idx: u32, block: bool) Event {
    return .{ .idx = idx, .kind = kind_all, .op = op_change, .soft = @intFromBool(block), .hard = 0 };
}

const supported = builtin.os.tag == .linux;

fn openRead(target: Target) ?std.posix.fd_t {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.mem.printSentinel(&buf, "{s}", .{target.device}, 0) catch return null;
    const opened = std.posix.system.open(path.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, @as(c_uint, 0));
    // libc returns -1, the raw Linux call returns -errno in a usize.
    const fd = std.math.cast(std.posix.fd_t, opened) orelse return null;
    return if (fd < 0) null else fd;
}

fn openWrite(target: Target) ?std.posix.fd_t {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.mem.printSentinel(&buf, "{s}", .{target.device}, 0) catch return null;
    const opened = std.posix.system.open(path.ptr, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, @as(c_uint, 0));
    const fd = std.math.cast(std.posix.fd_t, opened) orelse return null;
    return if (fd < 0) null else fd;
}

/// The radios now present; an unreachable device is an error, not an empty list.
pub fn read(target: Target) Error!State {
    return readEvents(target, false);
}

/// A real non-blocking rfkill device ends its initial event sequence with
/// WouldBlock. Regular-file fixtures instead end with EOF.
fn readEvents(target: Target, comptime allow_eof: bool) Error!State {
    if (!supported) return error.Unsupported;
    var state: State = .{};
    const fd = openRead(target) orelse return error.Unavailable;
    defer _ = std.posix.system.close(fd);
    while (true) {
        var event: Event = undefined;
        const got = std.posix.read(fd, std.mem.asBytes(&event)) catch |err| switch (err) {
            // Non-blocking: every radio already present has been reported.
            error.WouldBlock => break,
            else => return error.ReadFailed,
        };
        if (got == 0 and allow_eof) break;
        if (got != @sizeOf(Event)) return error.ReadFailed;
        state.add(event);
    }
    return state;
}

fn sendFd(fd: std.posix.fd_t, event: Event) Error!void {
    if (std.posix.system.write(fd, @ptrCast(&event), @sizeOf(Event)) != @sizeOf(Event))
        return error.WriteFailed;
}

fn send(target: Target, event: Event) Error!void {
    if (!supported) return error.Unsupported;
    const fd = openWrite(target) orelse return error.Unavailable;
    defer _ = std.posix.system.close(fd);
    try sendFd(fd, event);
}

pub fn blockAll(block: bool) Error!void {
    try send(system, blockAllEvent(block));
}

/// Puts each radio in `before` back as it was (those since removed are skipped).
pub fn restore(before: *const State) Error!void {
    for (before.radios[0..before.count]) |radio| try send(system, changeEvent(radio.idx, radio.soft));
}

/// Clears the software block on the radio of one Bluetooth controller (`hci0`,
/// …) and leaves every other radio alone: the write BlueZ needs before it
/// accepts "Powered". A controller without an rfkill device is a no-op. So is one
/// that is not blocked: writing needs a permission that only the active login
/// has, and nothing would change. A platform without rfkill reports
/// `error.Unsupported` so callers can carry on.
pub fn unblock(io: std.Io, target: Target, name: []const u8) Error!void {
    if (!supported) return error.Unsupported;
    const index = (controllerRadio(io, target, name) catch |err| switch (err) {
        error.Ambiguous => return error.Ambiguous,
        else => return error.Unavailable,
    }) orelse return;
    if (unblocked(io, target, name, index)) return;
    try send(target, changeEvent(index, false));
}

/// True only when the kernel says so; anyone may read it.
fn unblocked(io: std.Io, target: Target, name: []const u8, index: u32) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}/rfkill{d}/soft", .{ target.controllers, name, index }) catch return false;
    var bytes: [8]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, path, &bytes) catch return false;
    return std.mem.eql(u8, std.mem.trim(u8, text, " \n"), "0");
}

/// The `rfkillN` index under `<controllers>/<name>`, next to which the kernel
/// registers the controller's radio when that controller has one.
fn controllerRadio(io: std.Io, target: Target, name: []const u8) !?u32 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ target.controllers, name });
    var dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    var found: ?u32 = null;
    while (try entries.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "rfkill")) continue;
        const index = std.fmt.parseInt(u32, entry.name["rfkill".len..], 10) catch continue;
        // Never choose an arbitrary controller radio.
        if (found != null) return error.Ambiguous;
        found = index;
    }
    return found;
}

test "reads the radios already present" {
    if (!supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const events = [_]Event{
        .{ .idx = 0, .kind = 1, .op = op_add, .soft = 0, .hard = 0 },
        .{ .idx = 2, .kind = 2, .op = op_add, .soft = 1, .hard = 0 },
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "device", .data = std.mem.asBytes(&events) });
    const device = try tmp.dir.realPathFileAlloc(io, "device", a);
    defer a.free(device);
    const state = try readEvents(.{ .device = device, .controllers = "/nonexistent-rediwm" }, true);
    try std.testing.expectEqual(@as(usize, 2), state.count);
    try std.testing.expectEqual(@as(u32, 2), state.radios[1].idx);
    try std.testing.expect(state.radios[1].soft and !state.radios[0].soft);
    try std.testing.expect(!state.allBlocked());
}

test "an unavailable device is an error, not an empty list" {
    if (!supported) return error.SkipZigTest;
    try std.testing.expectError(error.Unavailable, read(.{ .device = "/nonexistent-rediwm/rfkill", .controllers = "/nonexistent-rediwm" }));
}

test "real rfkill EOF is a read failure" {
    if (!supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "device", .data = "" });
    const device = try tmp.dir.realPathFileAlloc(io, "device", a);
    defer a.free(device);
    const target: Target = .{ .device = device, .controllers = "/nonexistent-rediwm" };

    try std.testing.expectError(error.ReadFailed, read(target));
    const fixture = try readEvents(target, true);
    try std.testing.expectEqual(@as(usize, 0), fixture.count);
}

test "truncated rfkill events are rejected" {
    if (!supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const event: Event = .{
        .idx = 2,
        .kind = 2,
        .op = op_add,
        .soft = 1,
        .hard = 0,
    };
    var bytes: [@sizeOf(Event) + 1]u8 = undefined;
    @memcpy(bytes[0..@sizeOf(Event)], std.mem.asBytes(&event));
    bytes[@sizeOf(Event)] = 0xff;

    try tmp.dir.writeFile(io, .{ .sub_path = "device", .data = &bytes });
    const device = try tmp.dir.realPathFileAlloc(io, "device", a);
    defer a.free(device);
    const target: Target = .{ .device = device, .controllers = "/nonexistent-rediwm" };

    // A complete event followed by a partial event is not a valid snapshot.
    try std.testing.expectError(error.ReadFailed, readEvents(target, true));

    // A partial first event must fail too.
    try tmp.dir.writeFile(io, .{ .sub_path = "device", .data = bytes[0..3] });
    try std.testing.expectError(error.ReadFailed, readEvents(target, true));
}

test "failed rfkill writes are reported" {
    if (!supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "device", .data = "" });
    const device = try tmp.dir.realPathFileAlloc(io, "device", a);
    defer a.free(device);

    // A read-only descriptor must reject the write.
    // The test never opens the host's rfkill device.
    const fd = openRead(.{ .device = device, .controllers = "/nonexistent-rediwm" }) orelse return error.TestUnexpectedResult;
    defer _ = std.posix.system.close(fd);
    try std.testing.expectError(error.WriteFailed, sendFd(fd, changeEvent(2, false)));
}

test "unblock clears the radio of one controller" {
    if (!supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "class/hci0/rfkill2");
    try tmp.dir.createDirPath(io, "class/hci1");
    try tmp.dir.writeFile(io, .{ .sub_path = "device", .data = "" });
    const device = try tmp.dir.realPathFileAlloc(io, "device", a);
    defer a.free(device);
    const controllers = try tmp.dir.realPathFileAlloc(io, "class", a);
    defer a.free(controllers);
    const target: Target = .{ .device = device, .controllers = controllers };

    try unblock(io, target, "hci0");
    const written = try tmp.dir.readFileAlloc(io, "device", a, .limited(64));
    defer a.free(written);
    try std.testing.expectEqual(@as(usize, @sizeOf(Event)), written.len);
    const event: Event = std.mem.bytesToValue(Event, written[0..@sizeOf(Event)]);
    try std.testing.expectEqual(@as(u32, 2), event.idx);
    try std.testing.expectEqual(op_change, event.op);
    try std.testing.expectEqual(@as(u8, 0), event.soft);

    // A controller with no rfkill device leaves the radios untouched.
    try unblock(io, target, "hci1");
    const after = try tmp.dir.readFileAlloc(io, "device", a, .limited(64));
    defer a.free(after);
    try std.testing.expectEqual(written.len, after.len);
}

test "unblock needs no write for a radio that is not blocked" {
    if (!supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "class/hci0/rfkill2");
    const controllers = try tmp.dir.realPathFileAlloc(io, "class", a);
    defer a.free(controllers);
    // Nobody may write: opening the device fails.
    const target: Target = .{ .device = "/nonexistent-rediwm/rfkill", .controllers = controllers };

    try tmp.dir.writeFile(io, .{ .sub_path = "class/hci0/rfkill2/soft", .data = "0\n" });
    try unblock(io, target, "hci0");
    // Blocked, or no clear answer: the write is needed, and its failure counts.
    for ([_][]const u8{ "1\n", "", "0\n1\n" }) |state| {
        try tmp.dir.writeFile(io, .{ .sub_path = "class/hci0/rfkill2/soft", .data = state });
        try std.testing.expectError(error.Unavailable, unblock(io, target, "hci0"));
    }
}

test "unblock reports a controller directory it cannot read" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    try std.testing.expectError(error.Unavailable, unblock(io, .{ .device = "/nonexistent-rediwm/rfkill", .controllers = "/nonexistent-rediwm" }, "hci0"));
}

test "ambiguous controller radios are rejected without a write" {
    if (!supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "class/hci0/rfkill2");
    try tmp.dir.createDirPath(io, "class/hci0/rfkill3");
    try tmp.dir.writeFile(io, .{ .sub_path = "device", .data = "" });

    const device = try tmp.dir.realPathFileAlloc(io, "device", a);
    defer a.free(device);
    const controllers = try tmp.dir.realPathFileAlloc(io, "class", a);
    defer a.free(controllers);
    const target: Target = .{ .device = device, .controllers = controllers };

    try std.testing.expectError(error.Ambiguous, unblock(io, target, "hci0"));

    const contents = try tmp.dir.readFileAlloc(io, "device", a, .limited(64));
    defer a.free(contents);
    try std.testing.expectEqual(@as(usize, 0), contents.len);
}

test "unblock reports an unavailable rfkill write device" {
    if (!supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "class/hci0/rfkill2");
    const controllers = try tmp.dir.realPathFileAlloc(io, "class", a);
    defer a.free(controllers);

    const target: Target = .{
        .device = "/nonexistent-rediwm/rfkill",
        .controllers = controllers,
    };
    try std.testing.expectError(error.Unavailable, unblock(io, target, "hci0"));
}

test "radio states" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Event));
    var state: State = .{};
    try std.testing.expect(!state.allBlocked());
    state.add(.{ .idx = 0, .kind = 1, .op = op_add, .soft = 1, .hard = 0 });
    state.add(.{ .idx = 1, .kind = 2, .op = op_add, .soft = 0, .hard = 0 });
    state.add(.{ .idx = 9, .kind = 2, .op = op_change, .soft = 1, .hard = 0 });
    try std.testing.expectEqual(@as(usize, 2), state.count);
    try std.testing.expect(!state.allBlocked() and !state.hardBlocked());
    state.radios[1].soft = true;
    try std.testing.expect(state.allBlocked());
    state.radios[0] = .{ .idx = 0, .soft = false, .hard = true };
    try std.testing.expect(state.allBlocked() and state.hardBlocked());
    try std.testing.expectEqual(@as(u8, 1), blockAllEvent(true).soft);
    try std.testing.expectEqual(@as(u8, op_change_all), blockAllEvent(false).op);
    try std.testing.expectEqual(@as(u32, 3), changeEvent(3, false).idx);
}
