//! Files dragged onto the dock's Trash item go to the Trash, with no question
//! asked (the Trash is where a deleted file can still be got back from).
//!
//! This is the desktop Trash icon's drop (`desktop_drop.zig`) for the dock: the
//! compositor is the target of a wl_data_device drag. Only a source that offers
//! text/uri-list and allows *move* may drop here; a copy-only drag (a link, an
//! archive member) is refused rather than deleting what the user meant to copy.
//! The list is read on the event loop, because a client writes it at its own
//! pace (a stalled one is dropped after `read_timeout_ms`). A thread does the
//! moving (`files/trash_put.zig`), because a disk or network folder can be slow.
//! The drag is finished when it is done, so the source learns whether it worked.
const std = @import("std");
const platform = @import("platform");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const i18n = @import("i18n");
const Input = @import("Input.zig");
const Server = @import("Server.zig");
const Dock = @import("Dock.zig");
const DropTarget = @import("desktop_drop.zig").Target;
const dnd = @import("desktop/dnd.zig");
const trash_put = @import("files/trash_put.zig");
const gpa = @import("main.zig").gpa;
const Self = @This();

/// A URI list longer than this is not a selection of files: the drop is refused.
const max_list = 256 * 1024;
const read_timeout_ms = 5000;

target: DropTarget = .{},
/// The read end of the URI list and what has come through it, until the writer closes.
fd: i32 = -1,
data: std.ArrayList(u8) = .empty,
source: ?*wl.EventSource = null,
timer: ?*wl.EventSource = null,
/// The move that the drag waits for.
move: ?*Move = null,

pub fn deinit(self: *Self) void {
    self.stopReading();
    if (self.timer) |timer| timer.remove();
    self.timer = null;
    // The thread runs on; nothing may call back into us.
    if (self.move) |move| move.detach();
    self.move = null;
    self.data.deinit(gpa);
}

fn input(self: *Self) *Input {
    return @fieldParentPtr("trash_drop", self);
}

/// A file drag is over the dock: the Trash item takes it, the rest of the dock
/// does not. Tells the source, so it can show what a drop would do.
pub fn hover(self: *Self, over_trash: bool) void {
    const in = self.input();
    if (over_trash and in.server.locker == null) self.target.hover(in.seat, .move, false) else self.target.refuse(in.seat);
}

/// A drag was released over `dock` at (`x`, `y`) in the dock's own coordinates.
/// True when the Trash took it; false leaves it to wlroots, which cancels it.
/// Call before the release reaches the seat (`desktop_drop.Target.take`).
pub fn drop(self: *Self, dock: *Dock, x: f64, y: f64, button: u32) bool {
    const in = self.input();
    // One at a time: the last drag still waits for its move.
    if (in.server.locker != null or self.move != null or !dock.trashAt(x, y)) return false;
    const taken = self.target.take(in.seat, button, .move, false) orelse return false;
    self.receive(taken.fd);
    return true;
}

fn receive(self: *Self, fd: i32) void {
    const loop = self.input().server.wl_server.getEventLoop();
    const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true }))) < 0) {
        _ = std.c.close(fd);
        return self.failed();
    }
    self.fd = fd;
    self.data.clearRetainingCapacity();
    self.source = loop.addFd(*Self, fd, .{ .readable = true }, readable, self) catch return self.abandon();
    if (self.timer == null) self.timer = loop.addTimer(*Self, timedOut, self) catch return self.abandon();
    self.timer.?.timerUpdate(read_timeout_ms) catch self.abandon();
}

fn readable(fd: c_int, _: wl.EventMask, self: *Self) c_int {
    // Bounded per dispatch, so a fast writer cannot starve input.
    var budget: usize = 64 * 1024;
    while (budget > 0) {
        var buffer: [4096]u8 = undefined;
        const got = std.c.read(fd, &buffer, buffer.len);
        if (got > 0) {
            const len: usize = @intCast(got);
            budget -|= len;
            if (self.data.items.len + len > max_list) {
                self.abandon();
                return 0;
            }
            self.data.appendSlice(gpa, buffer[0..len]) catch {
                self.abandon();
                return 0;
            };
            continue;
        }
        if (got == 0) {
            self.received();
            return 0;
        }
        switch (std.posix.errno(got)) {
            .INTR => continue,
            .AGAIN => return 0,
            else => {
                self.abandon();
                return 0;
            },
        }
    }
    return 0;
}

fn timedOut(self: *Self) c_int {
    self.abandon();
    return 0;
}

fn stopReading(self: *Self) void {
    if (self.source) |source| source.remove();
    self.source = null;
    if (self.timer) |timer| timer.timerUpdate(0) catch {};
    if (self.fd >= 0) _ = std.c.close(self.fd);
    self.fd = -1;
}

/// The writer closed its end: the list is complete.
fn received(self: *Self) void {
    self.stopReading();
    defer self.data.clearRetainingCapacity();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const paths = parse(arena.allocator(), self.data.items) catch &.{};
    if (paths.len == 0) return self.target.finish(false);
    self.trash(paths);
}

/// The local files in a text/uri-list; other URIs and comments are skipped.
fn parse(a: std.mem.Allocator, list: []const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |raw| {
        const uri = std.mem.trim(u8, raw, " \t\r");
        if (uri.len == 0 or uri[0] == '#') continue;
        try paths.append(a, dnd.localPath(a, uri) catch continue);
    }
    return paths.items;
}

fn trash(self: *Self, paths: []const []const u8) void {
    const server = self.input().server;
    self.move = Move.start(self, server.wl_server.getEventLoop(), server.environ, paths) catch |err| {
        std.log.warn("could not move to Trash: {s}", .{@errorName(err)});
        return self.failed();
    };
}

/// Items on their way to the Trash. The thread and the drop each hold it, and
/// the last to let go frees it: a hung disk must not hold up a logout.
const Move = struct {
    /// Not `gpa`: the thread can outlive the compositor's allocator.
    const a = std.heap.c_allocator;

    arena: std.heap.ArenaAllocator,
    drop: *Self,
    paths: []const []const u8 = &.{},
    home_files: []const u8 = "",
    wake: std.posix.fd_t = -1,
    source: ?*wl.EventSource = null,
    /// Written by the thread before it wakes the loop.
    ok: std.atomic.Value(bool) = .init(false),
    holders: std.atomic.Value(u8) = .init(1),

    fn start(owner: *Self, loop: *wl.EventLoop, environ: std.process.Environ, paths: []const []const u8) !*Move {
        const self = try a.create(Move);
        self.* = .{ .arena = .init(a), .drop = owner };
        errdefer self.detach();
        const arena = self.arena.allocator();
        const home = environ.getPosix("HOME") orelse return error.NoHome;
        self.home_files = try trash_put.filesPath(arena, environ, home);
        const copies = try arena.alloc([]const u8, paths.len);
        for (copies, paths) |*copy, path| copy.* = try arena.dupe(u8, path);
        self.paths = copies;
        self.wake = platform.wake.create() orelse return error.NoWake;
        self.source = try loop.addFd(*Move, self.wake, .{ .readable = true }, finished, self);
        _ = self.holders.fetchAdd(1, .monotonic);
        const thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            _ = self.holders.fetchSub(1, .monotonic);
            return err;
        };
        thread.detach();
        return self;
    }

    fn run(self: *Move) void {
        defer self.release();
        // Not with the compositor's real-time priority.
        platform.scheduling.setNormal() catch {};
        var ok = true;
        for (self.paths) |path| trash_put.put(a, self.home_files, path) catch |err| {
            std.log.warn("could not move an item to Trash: {s}", .{@errorName(err)});
            ok = false;
        };
        self.ok.store(ok, .release);
        platform.wake.signal(self.wake);
    }

    fn finished(_: c_int, _: wl.EventMask, self: *Move) c_int {
        const owner = self.drop;
        const ok = self.ok.load(.acquire);
        owner.move = null;
        self.detach();
        if (ok) owner.target.finish(true) else owner.failed();
        return 0;
    }

    /// The drop lets go. Only on the event loop's thread.
    fn detach(self: *Move) void {
        if (self.source) |source| source.remove();
        self.source = null;
        self.release();
    }

    fn release(self: *Move) void {
        if (self.holders.fetchSub(1, .acq_rel) != 1) return;
        if (self.wake >= 0) _ = std.c.close(self.wake);
        self.arena.deinit();
        a.destroy(self);
    }
};

/// The list never arrived whole.
fn abandon(self: *Self) void {
    self.stopReading();
    self.failed();
}

/// Nothing (or not everything) was moved: say so, and cancel the drag.
fn failed(self: *Self) void {
    self.target.finish(false);
    const manager = self.input().server.notifications orelse return;
    _ = manager.postNotification(i18n.tr("Trash"), 0, "user-trash", i18n.tr("Could not move all items to Trash"), "", &.{}, 1, false, false, 0, "", null) catch {};
}
