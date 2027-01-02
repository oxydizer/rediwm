const std = @import("std");
const c = @import("c_gfx");
const clipboard = @import("window_clipboard.zig");
const now = @import("ui").key_repeat.nowMs;
const expect = std.testing.expect;

const Client = struct {
    pub const has_images = true;
    app: *App,
};

const App = struct {
    paste_requested: bool = false,
    primary_paste_requested: bool = false,
    failures: usize = 0,
    primary_failures: usize = 0,
    text_calls: usize = 0,
    image_calls: usize = 0,
    image_mime: []const u8 = "",
    image_size: usize = 0,

    pub fn pasteFailed(self: *App, primary: bool) void {
        if (primary) self.primary_failures += 1 else self.failures += 1;
    }

    pub fn pasteText(self: *App, _: []const u8) void {
        self.text_calls += 1;
    }

    pub const pastePrimary = pasteText;

    pub fn pasteImage(self: *App, mime: []const u8, bytes: []const u8) void {
        self.image_calls += 1;
        self.image_mime = mime;
        self.image_size = bytes.len;
    }
};

/// Leave a partial read in flight, with EOF ready on the next dispatch.
fn start(channel: anytype, target: *?*Client, client: *Client, mime: ?[:0]const u8) !void {
    var pipe: [2]c_int = undefined;
    try expect(c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) == 0);
    defer _ = c.close(pipe[1]);
    channel.receive = .{ .fd = pipe[0], .started = now(), .mime = mime };
    target.* = client;
    const prefix = "partial";
    try expect(c.write(pipe[1], prefix, prefix.len) == prefix.len);
    channel.dispatchPaste(Client, target);
    try expect(target.* == client);
    try expect(channel.receive.?.bytes.items.len == prefix.len);
}

test "timed out clipboard and primary text retire only their own request without partial data" {
    var app: App = .{};
    var client: Client = .{ .app = &app };
    var regular: clipboard.Clipboard = .{};
    defer regular.cancelPaste();
    var primary: clipboard.PrimarySelection = .{};
    defer primary.cancelPaste();
    var paste_target: ?*Client = null;
    var primary_target: ?*Client = null;
    try start(&regular, &paste_target, &client, null);
    try start(&primary, &primary_target, &client, null);
    regular.receive.?.started -= clipboard.timeout_ms;
    regular.dispatchPaste(Client, &paste_target);
    try expect(regular.receive == null and paste_target == null);
    try expect(primary_target == &client and app.primary_failures == 0);
    primary.receive.?.started -= clipboard.timeout_ms;
    primary.dispatchPaste(Client, &primary_target);
    try expect(primary.receive == null and primary_target == null);
    try expect(app.failures == 1 and app.primary_failures == 1 and app.text_calls == 0);
}

test "failed image completes once with the original MIME and no partial bytes" {
    var app: App = .{};
    var client: Client = .{ .app = &app };
    var channel: clipboard.Clipboard = .{};
    defer channel.cancelPaste();
    var target: ?*Client = null;
    try start(&channel, &target, &client, "image/png");
    channel.receive.?.started -= clipboard.timeout_ms;
    channel.dispatchPaste(Client, &target);
    channel.dispatchPaste(Client, &target);
    try expect(channel.receive == null and target == null);
    try expect(app.image_calls == 1 and app.image_size == 0);
    try std.testing.expectEqualStrings("image/png", app.image_mime);
    try expect(app.text_calls == 0 and app.failures == 0);
}

test "a pending replacement suppresses both stale data and stale errors" {
    var app: App = .{};
    var client: Client = .{ .app = &app };
    var channel: clipboard.Clipboard = .{};
    defer channel.cancelPaste();
    var target: ?*Client = null;
    for ([_]bool{ false, true }) |expire| {
        app.paste_requested = false;
        try start(&channel, &target, &client, null);
        if (expire) channel.receive.?.started -= clipboard.timeout_ms;
        app.paste_requested = true;
        channel.dispatchPaste(Client, &target);
        try expect(target == null and app.paste_requested);
        try expect(app.text_calls == 0 and app.failures == 0);
    }
}
