//! UI-owned state for the shared Files Properties widget.
const std = @import("std");
const properties = @import("../files/properties.zig");
const executor_mod = @import("properties_executor.zig");
const icons = @import("../icon_cache.zig");

pub const Dialog = struct {
    generation: u64 = 0,
    loading: bool = false,
    state: ?properties.State = null,
    preview: ?icons.Entry = null,

    pub fn close(self: *Dialog) void {
        self.generation +%= 1;
        self.loading = false;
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

    pub const Outcome = enum { stale, ready, failed };

    /// The caller retains the completion and must destroy it after this call.
    pub fn accept(self: *Dialog, completion: executor_mod.Completion) Outcome {
        if (!self.loading or completion.tag != self.generation) return .stale;
        self.loading = false;
        const reply = completion.reply orelse return .failed;
        if (reply.data != .properties) return .failed;
        var state = reply.data.properties catch return .failed;
        reply.data.properties = error.Taken;
        if (self.preview) |im| {
            state.preview = if (state.allocator.dupe(u32, im.pixels)) |pixels|
                .{ .pixels = pixels, .size = im.size }
            else |_| null;
            std.heap.c_allocator.free(im.pixels);
            self.preview = null;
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
