//! Native host for the shared Desktop Properties dialog. Worker threads and
//! queued requests belong to the existing Files executor, not the renderer.
const std = @import("std");
const c = @import("c_gfx");
const wl = @import("wayland").server.wl;
const App = @import("desktop/app.zig").App;
const Worker = @import("desktop/watcher.zig").Worker;
const Executor = @import("desktop/properties_executor.zig").Executor;
const reaping = @import("files/reaper.zig");
const sizes = @import("files/dirsize.zig");
const a = std.heap.c_allocator;
const Self = @This();

pub const Port = struct {
    app: *App,
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
};

reaper: ?*reaping.Reaper = null,
executor: ?*Executor = null,
source: ?*wl.EventSource = null,
size_pool: ?*sizes.Pool = null,
port: ?Port = null,
next_size_poll: ?i64 = null,

/// Start nothing on ordinary desktop startup. The first Properties request
/// gets a private executor and an event-loop source for its completions.
pub fn ensure(self: *Self, io: std.Io, loop: *wl.EventLoop, port: Port) !*Executor {
    if (self.executor) |executor| {
        std.debug.assert(self.port.?.app == port.app);
        return executor;
    }
    const reaper = self.reaper orelse blk: {
        const owner = try a.create(reaping.Reaper);
        errdefer a.destroy(owner);
        try owner.start();
        self.reaper = owner;
        break :blk owner;
    };
    const executor = try Executor.start(io, reaper);
    errdefer executor.retire();
    self.source = try loop.addFd(*Self, executor.wake, .{ .readable = true }, complete, self);
    self.executor = executor;
    self.port = port;
    return executor;
}

fn startSizes(self: *Self, app: *App) void {
    const state = if (app.properties_dialog.state) |*value| value else return;
    if (state.selection.len == 0 and !state.isDirectory()) return;
    const pool = self.size_pool orelse blk: {
        const reaper = self.reaper orelse return;
        reaper.reserve() catch return;
        const pool = sizes.Pool.init(a) catch {
            reaper.releaseReservation();
            return;
        };
        self.size_pool = pool;
        break :blk pool;
    };
    state.startSizes(pool);
}

fn complete(fd: c_int, _: wl.EventMask, self: *Self) c_int {
    Worker.drain(fd);
    const executor = self.executor orelse return 0;
    const port = self.port orelse return 0;
    const app = port.app;
    var changed = false;
    while (executor.take()) |completion| {
        defer completion.deinit();
        switch (app.properties_dialog.accept(completion)) {
            .stale => {},
            .permission_updated => changed = true,
            .ready => {
                if (app.edit == .properties) self.startSizes(app);
                self.next_size_poll = null;
                changed = true;
            },
            .failed => {
                app.properties_dialog.close();
                if (app.edit == .properties) app.edit = .none;
                self.next_size_poll = null;
                app.notify("{s}", .{@import("i18n").tr("Could not read file properties")});
                changed = true;
            },
        }
    }
    if (changed) {
        app.invalidate();
        port.changed(port.context);
    }
    return 0;
}

/// The regular shell deadline drives size progress while a live Properties
/// dialog has a pending total. No polling while closed or after final paint.
pub fn step(self: *Self, now: i64) ?c_int {
    const port = self.port orelse return null;
    const app = port.app;
    const state = if (app.edit == .properties)
        if (app.properties_dialog.state) |*value| value else null
    else
        null;
    if (state == null or state.?.sizes == null or state.?.sizes_shown) {
        self.next_size_poll = null;
        return null;
    }
    const at = self.next_size_poll orelse now;
    if (now < at) return @intCast(@max(1, at - now));
    if (state.?.pollSizes()) app.invalidate();
    if (state.?.sizes_shown) {
        self.next_size_poll = null;
        return null;
    }
    self.next_size_poll = now + 100;
    return 100;
}

/// Remove event sources before releasing the UI, hand off workers without
/// joining them on the event loop, and preserve accepted permission edits.
pub fn retire(self: *Self) void {
    if (self.source) |source| source.remove();
    self.source = null;
    if (self.port) |port| {
        port.app.properties_dialog.close();
        if (port.app.edit == .properties) port.app.edit = .none;
    }
    self.port = null;
    self.next_size_poll = null;
    if (self.size_pool) |pool| {
        pool.requestStop();
        self.reaper.?.handReserved(reaping.Item.of(pool, sizes.Pool.deinit));
    }
    self.size_pool = null;
    if (self.executor) |executor| executor.retire();
    self.executor = null;
}

/// Only called after the native display/event loop has been shut down, when
/// no new dialog can open. A hanging filesystem can delay process exit but
/// not Desktop interaction.
pub fn finish(self: *Self) void {
    std.debug.assert(self.source == null and self.executor == null and self.size_pool == null and self.port == null);
    if (self.reaper) |owner| {
        owner.deinit();
        a.destroy(owner);
    }
    self.reaper = null;
}

const Fixture = struct {
    app: App = .{ .worker = undefined },
    owner: Self = .{},
    loop: *wl.EventLoop,
    wakes: usize = 0,

    const vtable = blk: {
        var table = @import("desktop/host.zig").Host.none.vtable.*;
        table.propertiesExecutor = ensureWorker;
        break :blk table;
    };

    fn attach(self: *Fixture) void {
        self.app.host = .{ .ctx = self, .vtable = &vtable };
    }

    fn ensureWorker(raw: ?*anyopaque) anyerror!*Executor {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        return self.owner.ensure(std.testing.io, self.loop, .{ .app = &self.app, .context = self, .changed = changed });
    }

    fn changed(raw: *anyopaque) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.wakes += 1;
    }

    fn waitReady(self: *Fixture) !void {
        for (0..50) |_| {
            if (!self.app.properties_dialog.loading) break;
            try self.loop.dispatch(100);
        }
        try std.testing.expect(!self.app.properties_dialog.loading);
        try std.testing.expect(self.app.properties_dialog.state != null);
    }
};

test "native Desktop Properties opens actual shared App file and directory dialogs" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "folder");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "folder/file", .data = "hello" });
    const path = try tmp.dir.realPathFileAlloc(t.io, "folder/file", t.allocator);
    defer t.allocator.free(path);
    const folder = try tmp.dir.realPathFileAlloc(t.io, "folder", t.allocator);
    defer t.allocator.free(folder);
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var fixture: Fixture = .{ .loop = loop };
    fixture.attach();
    defer fixture.owner.finish();
    defer fixture.owner.retire();

    var icons = [_]@import("desktop/app.zig").Icon{
        .{ .item = .{ .path = path, .name = "file", .icon = null }, .cell = .{}, .born = 0, .selected = true },
        .{ .item = .{ .path = folder, .name = "folder", .icon = null, .folder = true }, .cell = .{}, .born = 0 },
    };
    fixture.app.icons.items = &icons;
    fixture.app.icons.capacity = icons.len;
    try t.expect(fixture.owner.executor == null and fixture.owner.reaper == null and fixture.owner.step(0) == null);

    fixture.app.beginEdit(.properties);
    try t.expect(fixture.app.edit == .properties and fixture.app.properties_dialog.loading);
    fixture.app.presented();
    try fixture.waitReady();
    try t.expectEqual(@as(usize, 1), fixture.wakes);
    try t.expect(fixture.app.dirty);
    try t.expectEqualStrings(path, fixture.app.properties_dialog.state.?.path);
    try t.expectEqual(@as(i64, 5), fixture.app.properties_dialog.state.?.totals().bytes);
    try t.expect(fixture.owner.size_pool == null and fixture.owner.step(0) == null);

    // The same shared permission path mutates only a disposable fixture.
    const old = fixture.app.properties_dialog.state.?.stat.st_mode;
    fixture.app.propertiesAction(.{ .permission = 0 });
    for (0..50) |_| {
        if (!fixture.app.properties_dialog.state.?.permission_pending) break;
        try fixture.loop.dispatch(100);
    }
    try t.expect(!fixture.app.properties_dialog.state.?.permission_pending);
    try t.expectEqual(old ^ @import("files/properties.zig").permissionBit(0), fixture.app.properties_dialog.state.?.stat.st_mode);
    try t.expectEqual(@as(usize, 2), fixture.wakes);

    fixture.app.propertiesAction(.close);
    try t.expect(fixture.owner.step(0) == null);
    icons[0].selected = false;
    icons[1].selected = true;
    fixture.app.beginEdit(.properties);
    try fixture.waitReady();
    try t.expectEqualStrings(folder, fixture.app.properties_dialog.state.?.path);
    try t.expect(fixture.app.properties_dialog.state.?.sizes != null);
    for (0..50) |attempt| {
        if (fixture.owner.step(@as(i64, @intCast(attempt)) * 100) == null) break;
        _ = c.usleep(100_000);
    }
    try t.expect(fixture.app.properties_dialog.state.?.sizes_shown);
    try t.expectEqual(@as(usize, 1), fixture.app.properties_dialog.state.?.totals().files);
    try t.expect(fixture.owner.step(10_000) == null);
    fixture.app.propertiesAction(.close);
    try t.expect(fixture.owner.step(10_000) == null);
}

test "native Desktop Properties ignores stale completion and retires held worker without joining" {
    const t = std.testing;
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var fixture: Fixture = .{ .loop = loop };
    fixture.attach();
    defer fixture.owner.finish();
    defer fixture.owner.retire();
    const executor = try Fixture.ensureWorker(&fixture);
    executor.holdRunningUntilTestRelease();
    var released = false;
    defer if (!released) executor.releaseRunningForTest();

    fixture.app.edit = .properties;
    try fixture.app.properties_dialog.open(executor, &.{"/"}, null);
    for (0..5000) |_| {
        if (executor.testWorkerIsHeld()) break;
        _ = c.usleep(1000);
    }
    try t.expect(executor.testWorkerIsHeld());
    fixture.app.propertiesAction(.close);
    fixture.app.presented();
    executor.releaseRunningForTest();
    released = true;
    var pollfd: c.struct_pollfd = .{ .fd = executor.wake, .events = c.POLLIN, .revents = 0 };
    try t.expectEqual(@as(c_int, 1), c.poll(&pollfd, 1, 5000));
    try loop.dispatch(0);
    try t.expectEqual(@as(usize, 0), fixture.wakes);
    try t.expect(fixture.app.properties_dialog.state == null and !fixture.app.dirty);

    // Retire a second held request. The event source is gone before the worker
    // finishes, so a late completion cannot touch a later App or repaint it.
    // Use a fresh executor for the independent barrier (the old test release
    // is intentionally one-shot).
    fixture.owner.retire();
    const held = try Fixture.ensureWorker(&fixture);
    held.holdRunningUntilTestRelease();
    var held_released = false;
    defer if (!held_released) held.releaseRunningForTest();
    fixture.app.edit = .properties;
    try fixture.app.properties_dialog.open(held, &.{"/"}, null);
    for (0..5000) |_| {
        if (held.testWorkerIsHeld()) break;
        _ = c.usleep(1000);
    }
    try t.expect(held.testWorkerIsHeld());
    fixture.owner.retire();
    try t.expect(fixture.owner.source == null and fixture.owner.port == null);
    held.releaseRunningForTest();
    held_released = true;
}
