const std = @import("std");
const kit = @import("app_kit");
const rules = @import("flow/rules.zig");
const actions = @import("flow/actions.zig");
const form = @import("utility.zig");
const eq = form.eq;

pub fn main(init: std.process.Init) !void {
    defer _ = kit.memory.deinit();
    defer kit.ui.text.deinit();
    defer kit.ui.shell_icons.deinit();
    const env = init.minimal.environ;
    kit.i18n.init(env, &kit.ui.text.canDraw);
    @import("platform").process.ignoreBrokenPipes();
    const args = init.minimal.args.vector;
    const arg = if (args.len > 1) std.mem.span(args[1]) else "";
    if (eq(arg, "--help") or eq(arg, "-h")) {
        std.debug.print("Usage: rediwm-flow [--list | --check | --status | --run NAME [FILE] | --watch]\n", .{});
        return;
    }
    if (args.len == 4 and eq(arg, "--offer-backup")) return @import("flow/backup.zig").Offer.run(init, std.mem.span(args[2]), std.mem.span(args[3]));
    const path = try rules.statePath(env);
    defer std.heap.c_allocator.free(path);
    if (args.len == 1) {
        var app = try @import("flow/app.zig").App.init(init, path);
        defer app.deinit();
        return form.run(init, &app);
    }
    if (args.len == 2 and eq(arg, "--watch")) {
        var store = try rules.Store.load(init.io, env, path);
        const active = store.data.value.automatic();
        store.deinit();
        if (!active) return;
        kit.settings.loadTheme(std.heap.c_allocator, init.io, env);
        defer kit.settings.deinitTheme();
        return @import("flow/watch.zig").run(init, path);
    }
    var store = try rules.Store.load(init.io, env, path);
    defer store.deinit();
    const workflows = store.data.value.workflows;
    if (args.len == 2 and eq(arg, "--check")) return store.data.value.checkLaunchers(init.io, env);
    if (args.len == 2 and eq(arg, "--status")) {
        const state = if (store.data.value.automatic()) @import("flow/watch.zig").status(env, store.original) else "inactive";
        try @import("platform").fs.writeAll(kit.c.STDOUT_FILENO, state);
        try @import("platform").fs.writeAll(kit.c.STDOUT_FILENO, "\n");
        return;
    }
    if (args.len == 2 and eq(arg, "--list")) {
        var buffer: [4096]u8 = undefined;
        var writer = std.Io.File.stdout().writer(init.io, &buffer);
        for (workflows) |rule| {
            try writer.interface.print("{s}\t{s}\t{s}\t{d}\n", .{ rule.name, @tagName(rule.trigger), if (rule.enabled) "enabled" else "disabled", rule.actions.len });
        }
        try writer.interface.flush();
        return;
    }
    // Calendar conditions share the desktop's configured time zone.
    kit.settings.loadTheme(std.heap.c_allocator, init.io, env);
    defer kit.settings.deinitTheme();
    if (args.len == 3 and eq(arg, "--shortcut")) {
        const id = try std.fmt.parseInt(u64, std.mem.span(args[2]), 16);
        for (workflows) |rule| {
            if (rule.enabled and rule.trigger == .shortcut and rule.identifier() == id) {
                _ = try actions.run(init.io, env, rule, .{}, null);
                return;
            }
        }
        return error.NoSuchShortcut;
    }
    if ((args.len == 3 or args.len == 4) and eq(arg, "--run")) {
        for (workflows) |rule| {
            if (eq(rule.name, std.mem.span(args[2]))) {
                const file = if (args.len == 4) std.mem.span(args[3]) else "";
                _ = try actions.run(init.io, env, rule, .{ .path = file }, null);
                return;
            }
        }
        return error.NoSuchWorkflow;
    }
    return error.InvalidArguments;
}
