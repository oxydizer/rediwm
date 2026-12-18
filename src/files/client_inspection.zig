//! Files' side of rediwm_client_inspection_v1: answers the compositor's
//! snapshot requests with `app_snapshot.zig`'s description of the window.
//! Read-only by construction — the builder only reads App state.
const std = @import("std");
const Client = @import("Client.zig");
const app_snapshot = @import("app_snapshot.zig");

pub fn attach(self: *Client) void {
    self.inspection.attach(self.surface, self, onRequest);
}

/// The compositor wants a snapshot: build one from the current layout and
/// answer. Building changes no state, so this is safe at any point in the
/// poll loop.
fn onRequest(ctx: *anyopaque, serial: u32, entry_offset: u32, entry_count: u32) void {
    const self: *Client = @ptrCast(@alignCast(ctx));
    const app = &self.app;
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const snapshot = app_snapshot.build(app, arena.allocator(), entry_offset, entry_count) orelse return;
    _ = self.inspection.answer(serial, &snapshot, arena.allocator());
}
