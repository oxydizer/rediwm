//! Worker lifetime and wakeups for desktop Properties.

const std = @import("std");
const wl = @import("wayland").server.wl;
const Worker = @import("watcher.zig").Worker;
const log = std.log.scoped(.desktop);
const a = std.heap.c_allocator;
const Desktop = @import("embedded.zig").Desktop;

/// Lazy initialization: no Properties threads until the first request.
pub fn ensurePropertiesExecutor(self: *Desktop) !*@import("properties_executor.zig").Executor {
    if (self.properties_executor) |executor| return executor;
    const reaper = self.server.desktop_properties_reaper orelse blk: {
        const owner = try a.create(@import("../files/reaper.zig").Reaper);
        errdefer a.destroy(owner);
        try owner.start();
        self.server.desktop_properties_reaper = owner;
        if (self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null) {
            log.info("properties lifecycle: reaper created", .{});
        }
        break :blk owner;
    };
    const executor = try @import("properties_executor.zig").Executor.start(self.server.io, reaper);
    errdefer executor.retire();
    self.properties_wake = try self.server.wl_server.getEventLoop().addFd(*Desktop, executor.wake, .{ .readable = true }, propertiesWake, self);
    self.properties_executor = executor;
    if (self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null) {
        log.info("properties lifecycle: event source registered", .{});
    }
    return executor;
}

pub fn retireProperties(self: *Desktop) void {
    const had_executor = self.properties_executor != null;
    if (self.properties_wake) |source| source.remove();
    self.properties_wake = null;
    self.app.properties_dialog.close();
    if (self.properties_sizes) |pool| {
        pool.requestStop();
        self.server.desktop_properties_reaper.?.handReserved(@import("../files/reaper.zig").Item.of(pool, @import("../files/dirsize.zig").Pool.deinit));
        self.properties_sizes = null;
    }
    if (self.properties_executor) |executor| executor.retire();
    self.properties_executor = null;
    if (had_executor and self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null) {
        log.info("properties lifecycle: event source removed and executor retired", .{});
    }
}

pub fn startPropertiesSizes(self: *Desktop) void {
    const state = if (self.app.properties_dialog.state) |*state| state else return;
    if (state.selection.len == 0 and !state.isDirectory()) return;
    const pool = self.properties_sizes orelse blk: {
        const reaper = self.server.desktop_properties_reaper orelse return;
        reaper.reserve() catch return;
        const pool = @import("../files/dirsize.zig").Pool.init(a) catch {
            reaper.releaseReservation();
            return;
        };
        if (self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null and self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_FIXTURE") != null) {
            pool.holdWorkerForLifecycleTest();
        }
        self.properties_sizes = pool;
        break :blk pool;
    };
    state.startSizes(pool);
}

pub fn propertiesWake(fd: c_int, _: wl.EventMask, self: *Desktop) c_int {
    Worker.drain(fd);
    const executor = self.properties_executor orelse return 0;
    while (executor.take()) |completion| {
        defer completion.deinit();
        const outcome = self.app.properties_dialog.accept(completion);
        if (outcome == .ready and self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null) {
            log.info("properties lifecycle: metadata ready", .{});
        }
        switch (outcome) {
            .stale => {},
            .permission_updated => self.app.invalidate(),
            .ready => {
                const test_scan = self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_FIXTURE") != null and self.server.environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") != null;
                if (self.app.edit == .properties or test_scan) self.startPropertiesSizes();
                if (test_scan and self.app.properties_dialog.state.?.sizes != null) {
                    log.info("properties lifecycle: scanner started", .{});
                }
                self.app.invalidate();
            },
            .failed => {
                self.app.properties_dialog.close();
                if (self.app.edit == .properties) self.app.edit = .none;
                self.app.notify("{s}", .{@import("i18n").tr("Could not read file properties")});
            },
        }
    }
    self.schedule();
    return 0;
}
