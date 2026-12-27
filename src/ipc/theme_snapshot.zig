//! Backend-neutral IPC view of the effective theme, not a reread of the
//! persisted configuration. Both compositors provide their current tokens.
const std = @import("std");
const protocol = @import("protocol.zig");
const Theme = @import("ui").theme.Theme;

pub fn capture(a: std.mem.Allocator, value: *const Theme, path: ?[]const u8, dark_mode: bool) !protocol.Response {
    const names = @typeInfo(Theme).@"struct".field_names;
    const entries = try a.alloc(protocol.ThemeToken, names.len);
    inline for (names, 0..) |name, i| {
        entries[i] = .{ .name = name };
        const field = @field(value.*, name);
        const T = @FieldType(Theme, name);
        if (T == [4]f32 or T == ?[4]f32) entries[i].color = field else if (T == []const u8) entries[i].text = field else if (T == bool) entries[i].boolean = field else if (@typeInfo(T) == .float) entries[i].number = field else if (@typeInfo(T) == .@"enum") entries[i].text = @tagName(field) else @compileError("unhandled theme token " ++ name);
    }
    return .{ .ok = .{ .theme = .{ .tokens = .{ .entries = entries }, .path = path, .dark_mode = dark_mode } } };
}

test "theme IPC snapshot serializes live token types and metadata" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var value: Theme = .{};
    value.radius_lg = 13.5;
    value.accent = .{ 0.125, 0.25, 0.5, 0.75 };
    value.font = "in-memory-font";
    value.chrome_round_buttons = true;
    value.app_fg = null;
    const result = (try capture(arena.allocator(), &value, "/fixture/theme.toml", true)).ok.theme;
    try t.expectEqualStrings("/fixture/theme.toml", result.path.?);
    try t.expect(result.dark_mode);
    try t.expectEqual(@typeInfo(Theme).@"struct".field_names.len, result.tokens.entries.len);
    for (result.tokens.entries) |entry| {
        if (std.mem.eql(u8, entry.name, "radius_lg")) try t.expectEqual(@as(?f32, 13.5), entry.number);
        if (std.mem.eql(u8, entry.name, "accent")) try t.expectEqual(value.accent, entry.color.?);
        if (std.mem.eql(u8, entry.name, "font")) try t.expectEqualStrings(value.font, entry.text.?);
        if (std.mem.eql(u8, entry.name, "chrome_round_buttons")) try t.expectEqual(@as(?bool, true), entry.boolean);
        if (std.mem.eql(u8, entry.name, "app_fg")) try t.expect(entry.color == null and entry.text == null);
    }
}
