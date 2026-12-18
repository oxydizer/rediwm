//! Owned expectation snapshots for shortcut persistence. Do not send the live
//! Config, keymap, or Settings widget tree to the disk worker.
const std = @import("std");
const config = @import("config");
const keys = config.keybinds;
const saving = config.shortcut_save;
const slots = config.shortcut_slots;

pub const Expected = struct {
    canvas: []const keys.Keybind,
    workspace: []const keys.Keybind,
    canvas_slots: []const slots.Entry,
    workspace_slots: []const slots.Entry,
    command: ?saving.CommandSnapshot,

    pub fn capture(cfg: *const config.loader.Config, command: ?saving.CommandSnapshot) Expected {
        return .{
            .canvas = cfg.keybinds,
            .workspace = cfg.workspace_keybinds,
            .canvas_slots = cfg.shortcut_slots.entries.items,
            .workspace_slots = cfg.workspace_shortcut_slots.entries.items,
            .command = command,
        };
    }

    fn view(self: Expected, path: []const u8, a: std.mem.Allocator) !config.loader.Config {
        var cfg: config.loader.Config = .{
            .arena = .init(a),
            .path = path,
            .keybinds = @constCast(self.canvas),
            .workspace_keybinds = @constCast(self.workspace),
        };
        errdefer cfg.deinit();
        const scratch = cfg.arena.allocator();
        try cfg.shortcut_slots.entries.appendSlice(scratch, self.canvas_slots);
        try cfg.workspace_shortcut_slots.entries.appendSlice(scratch, self.workspace_slots);
        if (self.command) |current| {
            if (current.text) |text| try cfg.shortcut_commands.put(cfg.arena.allocator(), current.id, text);
        }
        return cfg;
    }
};

pub fn writeSlot(a: std.mem.Allocator, io: std.Io, path: []const u8, expected: Expected, mode: config.loader.DesktopMode, action: keys.Action, slot: slots.Slot, replacement: ?keys.Keybind) !void {
    var cfg = try expected.view(path, a);
    defer cfg.deinit();
    try saving.saveSlot(a, io, &cfg, mode, action, slot, replacement, expected.command);
}

pub fn writeReset(a: std.mem.Allocator, io: std.Io, path: []const u8, expected: Expected, mode: config.loader.DesktopMode, target: ?keys.Action) !void {
    var cfg = try expected.view(path, a);
    defer cfg.deinit();
    try saving.saveReset(a, io, &cfg, mode, target);
}

pub fn writeCommand(a: std.mem.Allocator, io: std.Io, path: []const u8, expected: Expected, id: []const u8, command: ?[]const u8) !void {
    var cfg = try expected.view(path, a);
    defer cfg.deinit();
    try saving.saveCustomCommand(a, io, &cfg, id, command);
}
