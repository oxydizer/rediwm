//! Edit the command and both shortcut tables in memory first. A conflict in
//! either desktop mode must leave the original config completely intact.
const std = @import("std");
const config = @import("config");
const save = config.shortcut_save;
const loader = config.loader;
const Rule = @import("rules.zig").Rule;
const eq = @import("../utility.zig").eq;

fn enabled(rule: ?Rule) ?Rule {
    const value = rule orelse return null;
    return if (value.trigger == .shortcut and value.enabled) value else null;
}

fn patch(a: std.mem.Allocator, original: []const u8, rule: Rule, add: bool) ![]const u8 {
    const id = try std.fmt.allocPrint(a, "rediflow-{x}", .{rule.identifier()});
    const command = try std.fmt.allocPrint(a, "rediwm-flow --shortcut {x}", .{rule.identifier()});
    var cfg = try loader.parse(a, original, "rediflow");
    defer cfg.deinit();
    if (cfg.shortcut_commands.get(id)) |existing| {
        if (!eq(existing, command)) return error.ShortcutCommandChanged;
    } else if (!add) return original;
    var contents: []const u8 = try save.patchCustomCommand(a, original, &cfg, id, if (add) command else null);
    if (!add) return contents;
    const key = try config.keybinds.parseKeybind(rule.match);
    const binding = config.keybinds.Keybind{ .modifiers = key.modifiers, .sym = key.sym, .action = .{ .custom_command = id } };
    for ([_]loader.DesktopMode{ .canvas, .tiling }) |mode| {
        var parsed = try loader.parse(a, contents, "rediflow");
        defer parsed.deinit();
        parsed.compositor.desktop_mode = mode;
        contents = try save.patchSlot(a, contents, &parsed, binding.action, .primary, binding);
    }
    return contents;
}

pub fn update(io: std.Io, env: std.process.Environ, old: ?Rule, new: ?Rule) !void {
    const before = enabled(old);
    const after = enabled(new);
    if (before == null and after == null) return;
    if (before != null and after != null and eq(before.?.name, after.?.name) and eq(before.?.match, after.?.match)) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try config.path.resolvePath(env, a);
    const dir = std.Io.Dir.cwd();
    const original = try dir.readFileAlloc(io, path, a, .limited(1 << 20));
    var contents: []const u8 = original;
    if (before) |rule| contents = try patch(a, contents, rule, false);
    if (after) |rule| contents = try patch(a, contents, rule, true);
    if (!eq(original, try dir.readFileAlloc(io, path, a, .limited(1 << 20)))) return error.ConfigChanged;
    try save.writeConfig(a, io, path, contents, original);
}
