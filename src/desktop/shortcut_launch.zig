//! Worker-side shortcut policy. Legacy spawn accepts a shell command;
//! managed custom commands are parsed as argv. Preferred applications are
//! resolved at execution time, not from stale launcher UI strings.
const std = @import("std");

pub const Kind = enum { file_manager, terminal, shell, custom, monitor, files_path, restore_alarms, settings, argv };

pub fn classify(command: []const u8) Kind {
    if (std.mem.eql(u8, command, "rediwm-files") or std.mem.eql(u8, command, "default-file-manager")) return .file_manager;
    if (std.mem.eql(u8, command, "foot") or std.mem.eql(u8, command, "default-terminal")) return .terminal;
    return .shell;
}

pub fn builtin(kind: Kind) ?[]const u8 {
    return switch (kind) {
        .file_manager, .files_path => "rediwm-files",
        .terminal => "rediwm-terminal",
        .monitor => "rediwm-monitor",
        .restore_alarms => "rediwm-clock",
        .settings => "rediwm-settings",
        else => null,
    };
}

pub fn commandArgs(a: std.mem.Allocator, kind: Kind, command: []const u8, env: *const std.process.Environ.Map) ![]const []const u8 {
    return switch (kind) {
        .shell => blk: {
            if (command.len == 0 or std.mem.indexOfScalar(u8, command, 0) != null) return error.InvalidCommand;
            const args = try a.alloc([]const u8, 3);
            args[0..3].* = .{ "/bin/sh", "-c", command };
            break :blk args;
        },
        .custom => @import("config").shortcut_command.parse(a, command, env),
        // Ready-made arguments, joined with NUL for the queue.
        .argv => blk: {
            var args: std.ArrayList([]const u8) = .empty;
            var parts = std.mem.splitScalar(u8, command, 0);
            while (parts.next()) |part| try args.append(a, part);
            if (args.items[0].len == 0) return error.InvalidCommand;
            break :blk args.items;
        },
        else => error.InvalidCommand,
    };
}

test "native shortcut launch distinguishes preferences, managed argv and legacy shell" {
    const t = std.testing;
    try t.expectEqual(Kind.file_manager, classify("default-file-manager"));
    try t.expectEqual(Kind.file_manager, classify("rediwm-files"));
    try t.expectEqual(Kind.terminal, classify("default-terminal"));
    try t.expectEqual(Kind.terminal, classify("foot"));
    try t.expectEqual(Kind.shell, classify("foot -e something"));
    try t.expectEqualStrings("rediwm-monitor", builtin(.monitor).?);
    try t.expectEqualStrings("rediwm-clock", builtin(.restore_alarms).?);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var env = std.process.Environ.Map.init(mem);
    defer env.deinit();
    try env.put("HOME", "/home/Test User");
    const command = "echo \"$HOME\" ; true";
    const legacy = try commandArgs(mem, .shell, command, &env);
    try t.expectEqualStrings("/bin/sh", legacy[0]);
    try t.expectEqualStrings(command, legacy[2]);
    const direct = try commandArgs(mem, .custom, command, &env);
    try t.expectEqual(@as(usize, 4), direct.len);
    try t.expectEqualStrings("/home/Test User", direct[1]);
    try t.expectEqualStrings(";", direct[2]);
    const ready = try commandArgs(mem, .argv, "tool\x00a b\x00", &env);
    try t.expectEqual(@as(usize, 3), ready.len);
    try t.expectEqualStrings("a b", ready[1]);
    try t.expectEqualStrings("", ready[2]);
    try t.expectError(error.InvalidCommand, commandArgs(mem, .argv, "", &env));
    try t.expectError(error.InvalidCommand, commandArgs(mem, .custom, "broken 'quote", &env));
}
