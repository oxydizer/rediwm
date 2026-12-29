//! Notification data and the existing caller-arena ownership rules.
const std = @import("std");
const image_mod = @import("image.zig");

pub const ActionPair = struct {
    key: []const u8,
    label: []const u8,
};

pub const Content = struct {
    app_name: []const u8,
    app_icon: []const u8,
    summary: []const u8,
    body: []const u8,
    actions: []const ActionPair,
    image: ?image_mod.DecodedImage = null,

    pub fn copy(self: Content, allocator: std.mem.Allocator) !Content {
        const actions = try allocator.alloc(ActionPair, self.actions.len);
        for (self.actions, actions) |act, *owned| {
            owned.* = .{
                .key = try allocator.dupe(u8, act.key),
                .label = try allocator.dupe(u8, act.label),
            };
        }
        return .{
            .app_name = try allocator.dupe(u8, self.app_name),
            .app_icon = try allocator.dupe(u8, self.app_icon),
            .summary = try allocator.dupe(u8, self.summary),
            .body = try allocator.dupe(u8, self.body),
            .actions = actions,
            .image = self.image,
        };
    }
    pub fn findAction(self: Content, key: []const u8) ?[]const u8 {
        for (self.actions) |act| {
            if (std.mem.eql(u8, act.key, key)) return act.key;
        }
        return null;
    }
};

test "notification copy owns action keys and strings but retains borrowed artwork" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var title = [_]u8{ 'H', 'i' };
    var key = [_]u8{ 'g', 'o' };
    var pixels = [_]u32{0xff112233};
    const original: Content = .{ .app_name = "App", .app_icon = "icon", .summary = &title, .body = "Body", .actions = &.{.{ .key = &key, .label = "Go" }}, .image = .{ .pixels = &pixels, .width = 1, .height = 1 } };
    const copied = try original.copy(arena.allocator());
    title[0] = 'X';
    key[0] = 'n';
    try std.testing.expectEqualStrings("Hi", copied.summary);
    try std.testing.expectEqualStrings("go", copied.findAction("go").?);
    try std.testing.expect(copied.findAction("no") == null);
    try std.testing.expectEqual(pixels[0..].ptr, copied.image.?.pixels.ptr);
}
