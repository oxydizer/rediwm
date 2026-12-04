//! Per-launch Foot colours and terminal background opacity. No user terminal
//! configuration is overwritten.
const std = @import("std");
const Theme = @import("ui").theme.Theme;
const A = std.mem.Allocator;

const names = .{ "bg", "fg", "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white", "bright_black", "bright_red", "bright_green", "bright_yellow", "bright_blue", "bright_magenta", "bright_cyan", "bright_white" };
const options = .{ "background", "foreground", "regular0", "regular1", "regular2", "regular3", "regular4", "regular5", "regular6", "regular7", "bright0", "bright1", "bright2", "bright3", "bright4", "bright5", "bright6", "bright7" };

/// `opacity` is `[compositor] terminal_opacity`: null keeps Foot's own `alpha`.
pub fn enabled(theme: Theme, opacity: ?f32) bool {
    inline for (names) |name| if (@field(theme, "terminal_" ++ name) != null) return true;
    return theme.terminal_cursor != null or opacity != null;
}

/// Uses the caller's short-lived launch arena; original arguments are borrowed.
/// The helper probes Foot's config dialect outside the compositor, then execs
/// Foot in the same process/scope. Terminals with a launch flag for background
/// opacity get only that (`opacityArgv`); the rest keep their argv.
pub fn wrap(a: A, io: std.Io, args: []const []const u8, theme: Theme, opacity: ?f32) ![]const []const u8 {
    if (args.len == 0 or !enabled(theme, opacity)) return args;
    if (!std.mem.eql(u8, std.fs.path.basename(args[0]), "foot")) return opacityArgv(a, args, opacity);
    const directory = try std.process.executableDirPathAlloc(io, a);
    const result = try a.alloc([]const u8, args.len + 2);
    result[0] = try std.fs.path.join(a, &.{ directory, "rediwm-theme" });
    result[1] = "terminal";
    @memcpy(result[2..], args);
    return result;
}

/// Background-only opacity for terminals that take it on the command line,
/// inserted before any program arguments. Konsole, GNOME Terminal and the VTE
/// family only read it from a profile, so they keep their argv.
pub fn opacityArgv(a: A, args: []const []const u8, opacity: ?f32) ![]const []const u8 {
    const alpha = std.math.clamp(opacity orelse return args, 0, 1);
    const exe = std.fs.path.basename(args[0]);
    const flags: []const []const u8 = if (std.mem.eql(u8, exe, "kitty"))
        &.{ "-o", try std.fmt.allocPrint(a, "background_opacity={d:.2}", .{alpha}) }
    else if (std.mem.eql(u8, exe, "alacritty"))
        &.{ "-o", try std.fmt.allocPrint(a, "window.opacity={d:.2}", .{alpha}) }
    else if (std.mem.eql(u8, exe, "ghostty"))
        &.{try std.fmt.allocPrint(a, "--background-opacity={d:.2}", .{alpha})}
    else if (std.mem.eql(u8, exe, "wezterm"))
        // A global option: it must precede the `start` subcommand.
        &.{ "--config", try std.fmt.allocPrint(a, "window_background_opacity={d:.2}", .{alpha}) }
    else
        return args;
    const result = try a.alloc([]const u8, args.len + flags.len);
    result[0] = args[0];
    @memcpy(result[1 .. 1 + flags.len], flags);
    @memcpy(result[1 + flags.len ..], args[1..]);
    return result;
}

fn hex(a: A, color: [4]f32) ![]const u8 {
    var rgb: [3]u8 = undefined;
    for (&rgb, color[0..3]) |*byte, value| byte.* = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
    return std.fmt.allocPrint(a, "{x:0>2}{x:0>2}{x:0>2}", .{ rgb[0], rgb[1], rgb[2] });
}

/// Newer Foot has dark/light palettes; older Foot has a single [colors].
/// Strings are owned by the caller's arena. Pack overrides precede explicit
/// command-line overrides, so a custom launcher can still choose its colours.
pub fn argv(a: A, args: []const []const u8, theme: Theme, opacity: ?f32, modern: bool) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    try result.append(a, args[0]);
    const sections: []const []const u8 = if (modern) &.{ "colors-dark", "colors-light" } else &.{"colors"};
    for (sections) |section| {
        if (opacity) |alpha| {
            try result.append(a, try std.fmt.allocPrint(a, "--override={s}.alpha={d:.2}", .{ section, std.math.clamp(alpha, 0, 1) }));
        }
        inline for (names, options) |name, option| {
            if (@field(theme, "terminal_" ++ name)) |color| {
                try result.append(a, try std.fmt.allocPrint(a, "--override={s}.{s}={s}", .{ section, option, try hex(a, color) }));
            }
        }
        if (theme.terminal_cursor) |color| {
            const background = try hex(a, theme.terminal_bg orelse theme.window_bg);
            const foreground = try hex(a, color);
            if (modern) try result.append(a, try std.fmt.allocPrint(a, "--override={s}.cursor={s} {s}", .{ section, background, foreground }));
        }
    }
    if (!modern) if (theme.terminal_cursor) |color| {
        try result.append(a, try std.fmt.allocPrint(a, "--override=cursor.color={s} {s}", .{ try hex(a, theme.terminal_bg orelse theme.window_bg), try hex(a, color) }));
    };
    try result.appendSlice(a, args[1..]);
    return result.toOwnedSlice(a);
}

test "Foot palettes preserve arguments and support both config dialects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t: Theme = .{ .terminal_fg = .{ 1, 0.5, 0, 1 }, .terminal_bg = .{ 0, 0, 0, 1 }, .terminal_cursor = .{ 1, 1, 1, 1 } };
    const args: []const []const u8 = &.{ "foot", "-D", "/tmp/a b", "-e", "printf", "%s", "literal; text" };
    for ([_]bool{ false, true }) |modern| {
        const result = try argv(a, args, t, null, modern);
        try std.testing.expectEqualStrings("foot", result[0]);
        for (args[1..], result[result.len - (args.len - 1) ..]) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
        const expected = if (modern) "--override=colors-dark.foreground=ff8000" else "--override=colors.foreground=ff8000";
        var found = false;
        for (result) |arg| if (std.mem.eql(u8, arg, expected)) {
            found = true;
        };
        try std.testing.expect(found);
    }
    try std.testing.expect(!enabled(.{}, null));
    try std.testing.expectEqualSlices([]const u8, args, try wrap(a, std.testing.io, args, .{}, null));
}

test "terminal opacity alone enables the wrapper and names each section's alpha" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args: []const []const u8 = &.{ "foot", "-e", "top" };
    try std.testing.expect(enabled(.{}, 0.5));
    for ([_]bool{ false, true }) |modern| {
        const result = try argv(a, args, .{}, 0.857, modern);
        var count: usize = 0;
        for (result) |arg| {
            if (std.mem.endsWith(u8, arg, ".alpha=0.86")) count += 1;
            // Opacity alone never invents a palette.
            try std.testing.expect(std.mem.indexOf(u8, arg, "foreground") == null);
        }
        try std.testing.expectEqual(@as(usize, if (modern) 2 else 1), count);
        try std.testing.expectEqualStrings(if (modern) "--override=colors-dark.alpha=0.86" else "--override=colors.alpha=0.86", result[1]);
        for (args[1..], result[result.len - 2 ..]) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    }
    // Fully opaque is still an explicit choice, so a Foot config's own alpha loses.
    const opaque_args = try argv(a, args, .{}, 1.0, true);
    try std.testing.expectEqualStrings("--override=colors-dark.alpha=1.00", opaque_args[1]);
}

test "other terminals get only a background opacity flag ahead of their program" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = .{
        .{ "kitty", &[_][]const u8{ "/usr/bin/kitty", "-o", "background_opacity=0.80", "-e", "top" } },
        .{ "alacritty", &[_][]const u8{ "/usr/bin/alacritty", "-o", "window.opacity=0.80", "-e", "top" } },
        .{ "ghostty", &[_][]const u8{ "/usr/bin/ghostty", "--background-opacity=0.80", "-e", "top" } },
        .{ "wezterm", &[_][]const u8{ "/usr/bin/wezterm", "--config", "window_background_opacity=0.80", "-e", "top" } },
    };
    inline for (cases) |case| {
        const args: []const []const u8 = &.{ "/usr/bin/" ++ case[0], "-e", "top" };
        const result = try wrap(a, std.testing.io, args, .{}, 0.8);
        try std.testing.expectEqual(case[1].len, result.len);
        for (case[1], result) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
        // A theme palette alone is Foot-only; without opacity nothing changes.
        try std.testing.expectEqualSlices([]const u8, args, try wrap(a, std.testing.io, args, .{ .terminal_fg = .{ 1, 1, 1, 1 } }, null));
    }
    const konsole: []const []const u8 = &.{ "konsole", "-e", "top" };
    try std.testing.expectEqualSlices([]const u8, konsole, try wrap(a, std.testing.io, konsole, .{}, 0.8));
}
