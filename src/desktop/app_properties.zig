//! UI-owned state for the shared Files Properties widget.
const std = @import("std");
const properties = @import("../files/properties.zig");
const executor_mod = @import("properties_executor.zig");
const icons = @import("../icon_cache.zig");

pub const Dialog = struct {
    generation: u64 = 0,
    loading: bool = false,
    protected_home: bool = false,
    state: ?properties.State = null,
    preview: ?icons.Entry = null,

    pub fn close(self: *Dialog) void {
        self.generation +%= 1;
        self.loading = false;
        self.protected_home = false;
        if (self.state) |*state| state.deinit();
        self.state = null;
        if (self.preview) |im| std.heap.c_allocator.free(im.pixels);
        self.preview = null;
    }

    pub fn open(self: *Dialog, executor: *executor_mod.Executor, paths: []const []const u8, preview: ?icons.Entry) !void {
        self.close();
        errdefer self.close();
        if (preview) |im| self.preview = .{
            .pixels = try std.heap.c_allocator.dupe(u32, im.pixels),
            .size = im.size,
        };
        try executor.submit(self.generation, .{ .properties = .{ .paths = paths } });
        self.loading = true;
    }

    pub fn requestPermission(self: *Dialog, executor: *executor_mod.Executor, bit: usize) void {
        const state = if (self.state) |*state| state else return;
        const targets = (state.preparePermission(bit) catch {
            state.permissionFailed();
            return;
        }) orelse return;
        defer state.allocator.free(targets);
        const grouped = state.selection.len != 0;
        executor.submit(self.generation, .{ .change_permissions = .{
            .targets = targets,
            .bit = bit,
            .enabled = if (grouped) state.permissionState(bit) != .on else null,
            .fd = if (grouped) null else state.fd,
        } }) catch state.permissionFailed();
    }

    pub const Outcome = enum { stale, ready, failed, permission_updated };

    /// The caller retains the completion and must destroy it after this call.
    pub fn accept(self: *Dialog, completion: executor_mod.Completion) Outcome {
        if (completion.tag != self.generation) return .stale;
        if (self.state) |*state| {
            if (!state.permission_pending) return .stale;
            if (completion.reply) |reply| {
                if (reply.data == .permissions) {
                    if (reply.data.permissions) |results| {
                        state.applyPermissionResults(results);
                        return .permission_updated;
                    } else |_| {}
                }
            }
            state.permissionFailed();
            return .permission_updated;
        }
        if (!self.loading) return .stale;
        self.loading = false;
        const reply = completion.reply orelse return .failed;
        if (reply.data != .properties) return .failed;
        var state = reply.data.properties catch return .failed;
        reply.data.properties = error.Taken;
        if (self.preview) |im| {
            state.preview = if (state.allocator.dupe(u32, im.pixels)) |pixels|
                .{ .pixels = pixels, .size = im.size }
            else |_|
                null;
            std.heap.c_allocator.free(im.pixels);
            self.preview = null;
        }
        if (self.protected_home) {
            state.permissions_allowed = false;
            state.protected_home = true;
        }
        self.state = state;
        return .ready;
    }
};

test "closed dialog rejects a late completion" {
    var dialog: Dialog = .{ .generation = 7, .loading = true };
    dialog.close();
    try std.testing.expectEqual(Dialog.Outcome.stale, dialog.accept(.{ .tag = 7, .reply = null }));
    try std.testing.expect(dialog.state == null);
}

test "failed metadata completes only the matching generation" {
    var dialog: Dialog = .{ .generation = 9, .loading = true };
    defer dialog.close();
    try std.testing.expectEqual(Dialog.Outcome.stale, dialog.accept(.{ .tag = 8, .reply = null }));
    try std.testing.expect(dialog.loading);
    try std.testing.expectEqual(Dialog.Outcome.failed, dialog.accept(.{ .tag = 9, .reply = null }));
    try std.testing.expect(!dialog.loading);
}

const c = @import("c_gfx");
const reaping = @import("../files/reaper.zig");

fn waitForCompletion(executor: *executor_mod.Executor) !executor_mod.Completion {
    var pollfd: c.struct_pollfd = .{ .fd = executor.wake, .events = c.POLLIN, .revents = 0 };
    if (c.poll(&pollfd, 1, 5000) != 1) return error.CompletionTimeout;
    var count: u64 = 0;
    if (c.read(executor.wake, &count, @sizeOf(u64)) != @sizeOf(u64)) return error.WakeReadFailed;
    return executor.take() orelse error.MissingCompletion;
}

test "retired desktop properties completion cannot update a recreated dialog" {
    var reaper: reaping.Reaper = undefined;
    try reaper.start();
    defer reaper.deinit();

    var dialog: Dialog = .{};
    defer dialog.close();
    const retired_executor = try executor_mod.Executor.start(std.testing.io, &reaper);
    var retired_executor_handed_off = false;
    defer if (!retired_executor_handed_off) retired_executor.retire();
    try dialog.open(retired_executor, &.{"/"}, null);

    // The old request has finished, but its event-loop callback has not yet
    // consumed the completion. This is the race during desktop destruction.
    const retired_completion = try waitForCompletion(retired_executor);
    defer retired_completion.deinit();

    // Desktop.destroy removes the Wayland event source, closes the dialog,
    // then retires the executor. The server-owned reaper outlives this Desktop.
    dialog.close();
    retired_executor.retire();
    retired_executor_handed_off = true;

    // A newly enabled Desktop gets a distinct executor but shares the reaper.
    const current_executor = try executor_mod.Executor.start(std.testing.io, &reaper);
    defer current_executor.retire();
    try dialog.open(current_executor, &.{"/"}, null);

    try std.testing.expectEqual(Dialog.Outcome.stale, dialog.accept(retired_completion));
    try std.testing.expect(dialog.loading);
    try std.testing.expect(dialog.state == null);

    const current_completion = try waitForCompletion(current_executor);
    defer current_completion.deinit();
    try std.testing.expectEqual(Dialog.Outcome.ready, dialog.accept(current_completion));
    try std.testing.expect(!dialog.loading);
    try std.testing.expect(dialog.state != null);

    dialog.close();
}

test "stale permission completion cannot clear a newer pending edit" {
    var dialog: Dialog = .{
        .generation = 12,
        .state = .{ .allocator = std.testing.allocator, .permission_pending = true },
    };
    try std.testing.expectEqual(Dialog.Outcome.stale, dialog.accept(.{ .tag = 11, .reply = null }));
    try std.testing.expect(dialog.state.?.permission_pending);
    try std.testing.expectEqual(Dialog.Outcome.permission_updated, dialog.accept(.{ .tag = 12, .reply = null }));
    try std.testing.expect(!dialog.state.?.permission_pending);
    try std.testing.expectEqual(Dialog.Outcome.stale, dialog.accept(.{ .tag = 12, .reply = null }));
}

test "protected Home metadata disables permission preparation" {
    var reaper: reaping.Reaper = undefined;
    try reaper.start();
    defer reaper.deinit();
    const executor = try executor_mod.Executor.start(std.testing.io, &reaper);
    defer executor.retire();
    var dialog: Dialog = .{};
    defer dialog.close();
    try dialog.open(executor, &.{"/"}, null);
    dialog.protected_home = true;
    const completion = try waitForCompletion(executor);
    defer completion.deinit();
    try std.testing.expectEqual(Dialog.Outcome.ready, dialog.accept(completion));
    try std.testing.expect(!dialog.state.?.permissions_allowed);
    dialog.requestPermission(executor, 0);
    try std.testing.expect(!dialog.state.?.permission_pending);
}


test "retired Properties executor hands off while a running request is stalled" {
    var reaper: reaping.Reaper = undefined;
    try reaper.start();
    var reaper_stopped = false;
    defer if (!reaper_stopped) reaper.deinit();

    const executor = try executor_mod.Executor.start(std.testing.io, &reaper);
    var retired = false;
    var released = false;
    defer {
        if (!released) executor.releaseRunningForTest();
        if (!retired) executor.retire();
    }

    executor.holdRunningUntilTestRelease();
    try executor.submit(1, .{ .properties = .{ .paths = &.{"/"} } });

    var waited: usize = 0;
    while (!executor.testWorkerIsHeld() and waited < 5000) : (waited += 1) {
        _ = c.usleep(1000);
    }
    try std.testing.expect(executor.testWorkerIsHeld());

    // The request is already executing. Retirement must hand it to the
    // reaper and return even though the worker cannot yet finish.
    executor.retire();
    retired = true;
    try std.testing.expectEqual(@as(usize, 0), reaper.finishedCount());

    executor.releaseRunningForTest();
    released = true;
    waited = 0;
    while (reaper.finishedCount() == 0 and waited < 5000) : (waited += 1) {
        _ = c.usleep(1000);
    }
    try std.testing.expectEqual(@as(usize, 1), reaper.finishedCount());

    reaper.deinit();
    reaper_stopped = true;
}
