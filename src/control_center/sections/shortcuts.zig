const i18n = @import("i18n");
const std = @import("std");
const config_mod = @import("config");
const keys = config_mod.keybinds;
const Config = config_mod.loader.Config;
const DesktopMode = config_mod.loader.DesktopMode;
const saving = @import("config").shortcut_save;
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const shortcut_disk = @import("shortcut_disk.zig");
const slots = config_mod.shortcut_slots;
const panel = @import("../panel.zig");
const ui = @import("ui");
const W = ui.layout.Widget;
const gpa = @import("../../main.zig").gpa;
const xkb = @import("xkbcommon");
const wlr = @import("wlroots");

pub const names = [_]i18n.Message{ i18n.msg("Window Management"), i18n.msg("Canvas & Focus"), i18n.msg("Launcher"), i18n.msg("Screenshots"), i18n.msg("Media"), i18n.msg("System"), i18n.msg("Workspaces"), i18n.msg("Custom Commands"), i18n.msg("Disabled Shortcuts") };
pub const icons = [_]ui.layout.IconId{ .display, .grid, .grid, .document, .volume, .power, .grid, .document, .keyboard };
pub const Target = struct {
    action: keys.Action,
    chord: ?u64 = null,
    slot: ?slots.Slot = null,
    assigned: ?slots.Slots = null,
    mode: DesktopMode,
    command: ?[]const u8 = null,

    pub fn copy(target: Target, a: std.mem.Allocator) !Target {
        var owned = target;
        owned.action = switch (target.action) {
            inline .spawn, .toggle_app, .save_layout, .restore_layout, .custom_command => |str, tag|
                @unionInit(keys.Action, @tagName(tag), try a.dupe(u8, str)),
            else => target.action,
        };
        if (target.command) |str| owned.command = try a.dupe(u8, str);
        return owned;
    }

    fn commandSnapshot(target: Target) ?saving.CommandSnapshot {
        return if (target.action == .custom_command)
            .{ .id = target.action.custom_command, .text = target.command }
        else
            null;
    }

    pub fn resolve(target: Target, cfg: *const Config) error{ConfigChanged}!?usize {
        if (target.mode != cfg.compositor.desktop_mode) return error.ConfigChanged;
        if (target.commandSnapshot()) |command| {
            if (!command.matches(cfg)) return error.ConfigChanged;
        }
        if (target.slot) |slot| {
            var factory = saving.factoryConfig(gpa, target.mode) catch
                return error.ConfigChanged;
            defer factory.deinit();
            const current = slots.resolve(
                cfg.activeKeybinds(),
                factory.activeKeybinds(),
                target.action,
                cfg.storedShortcutSlots(target.action),
            );
            const expected = target.assigned orelse
                return error.ConfigChanged;
            if (!current.eql(expected) or
                current.get(slot) != target.chord)
                return error.ConfigChanged;
        }
        const chord = target.chord orelse return null;
        const binds = cfg.activeKeybinds();
        var i = binds.len;
        while (i > 0) {
            i -= 1;
            const bind = binds[i];
            if (keys.pack(bind.modifiers, bind.sym) != chord) continue;
            if (keys.actionEql(bind.action, target.action)) return i;
            break;
        }
        return error.ConfigChanged;
    }

    pub fn eql(x: Target, y: Target) bool {
        if (x.mode != y.mode or x.chord != y.chord or !keys.actionEql(x.action, y.action)) return false;
        if (x.slot != y.slot) return false;
        if ((x.assigned == null) != (y.assigned == null)) return false;
        if (x.assigned) |assigned| {
            if (!assigned.eql(y.assigned.?)) return false;
        }
        return if (x.command) |body| y.command != null and std.mem.eql(u8, body, y.command.?) else y.command == null;
    }
};
const Pending = union(enum) { record, reset: ?Target };

const InlineCommand = struct {
    id: []const u8,
    original: []const u8,
    is_new: bool = false,
    deleted: bool = false,
    save_pending: bool = false,
    data: ui.layout.TextInputData,
    widget: ?*W = null,
    control_center: ?*panel.ControlCenter = null,
    validation_error: ?[]const u8 = null,

    pub fn capture(entry: *InlineCommand) void {
        if (entry.widget) |widget| {
            entry.data = widget.kind.text_input;
        }
        entry.widget = null;
    }

    pub fn current(entry: *const InlineCommand) ui.layout.TextInputData {
        if (entry.widget) |widget| return widget.kind.text_input;
        return entry.data;
    }

    pub fn isDirty(entry: *const InlineCommand) bool {
        if (entry.deleted) return false;
        return (entry.is_new and entry.current().value.len > 0) or !std.mem.eql(
            u8,
            entry.original,
            entry.current().value,
        );
    }

    fn sync(entry: *InlineCommand, command: []const u8) !void {
        if (entry.isDirty()) return;
        if (std.mem.eql(u8, entry.original, command)) return;

        const original = try gpa.dupe(u8, command);
        errdefer gpa.free(original);
        const value = try gpa.dupe(u8, command);

        gpa.free(entry.original);
        gpa.free(entry.current().value);

        entry.original = original;
        entry.data.value = value;
        entry.data.cursor_pos = value.len;
        entry.data.selection_anchor = null;
        entry.validation_error = null;
        if (entry.widget) |widget| {
            widget.kind.text_input = entry.data;
            widget.markDirty();
        }
    }

    fn changed(ctx: ?*anyopaque, _: usize, _: []const u8) void {
        const entry: *InlineCommand = @ptrCast(@alignCast(ctx orelse return));
        const had_error = entry.validation_error != null;
        entry.validation_error = null;
        const cc = entry.control_center orelse return;
        if (had_error) cc.refresh();
        if (cc.shortcut_autosave_timer) |timer| {
            timer.timerUpdate(2000) catch {};
        }
    }

    fn init(id: []const u8, command: []const u8) !InlineCommand {
        const owned_id = try gpa.dupe(u8, id);
        errdefer gpa.free(owned_id);
        const original = try gpa.dupe(u8, command);
        errdefer gpa.free(original);
        const value = try gpa.dupe(u8, command);

        return .{
            .id = owned_id,
            .original = original,
            .data = .{
                .value = value,
                .cursor_pos = value.len,
                .placeholder = i18n.tr("Executable and arguments"),
                .on_change = changed,
            },
        };
    }

    pub fn deinit(entry: *InlineCommand) void {
        gpa.free(entry.id);
        gpa.free(entry.original);
        gpa.free(entry.current().value);
    }
};

pub fn inlineErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidCommand => i18n.tr("Invalid command"),
        error.CommandChanged, error.ConfigChanged => i18n.tr("Command changed externally"),
        error.CommandReloadFailed => i18n.tr("Command saved, but configuration reload failed"),
        else => i18n.tr("Could not save command"),
    };
}

pub const Section = struct {
    // Callback targets live with their widget tree. Recording spans rebuilds
    // and owns a separate copy until it is saved or canceled.
    arena: std.heap.ArenaAllocator = .init(gpa),
    editing_arena: std.heap.ArenaAllocator = .init(gpa),
    groups: [names.len + 2]W = undefined,
    group_count: usize = 0,
    search_field: W = .{ .kind = .container },
    search_clear: W = .{ .kind = .container },
    search_focus: bool = false,
    inline_commands: std.ArrayList(*InlineCommand) = .empty,
    inline_focus: ?[]const u8 = null,
    reveal_inline_focus: bool = false,
    collapsed: [names.len]bool = @splat(false),
    targets: std.ArrayList(Target) = .empty,
    application_ids: []const []const u8 = &.{},
    editing: ?Target = null,
    candidate: ?keys.Keybind = null,
    message: []const u8 = "",
    pending: ?Pending = null,
    binding_save_pending: bool = false,
    close_after_saves: bool = false,
    page_after_saves: ?@import("../search_index.zig").Page = null,
    confirm_reset: bool = false,
    rendered_mode: DesktopMode = .canvas,
    held_keycode: ?u32 = null,
    held_sym: xkb.Keysym = .NoSymbol,
    held_mods: wlr.Keyboard.ModifierMask = .{},

    pub fn deinit(section: *Section) void {
        for (section.inline_commands.items) |entry| {
            entry.deinit();
            gpa.destroy(entry);
        }
        section.inline_commands.deinit(gpa);
        if (section.search_field.kind == .text_input) gpa.free(section.search_field.kind.text_input.value);
        section.arena.deinit();
        section.editing_arena.deinit();
    }

    pub fn inlineCommand(
        section: *Section,
        id: []const u8,
        command: []const u8,
    ) !*InlineCommand {
        for (section.inline_commands.items) |entry| {
            if (std.mem.eql(u8, entry.id, id)) {
                try entry.sync(command);
                return entry;
            }
        }

        const entry = try gpa.create(InlineCommand);
        errdefer gpa.destroy(entry);

        entry.* = try InlineCommand.init(id, command);
        errdefer entry.deinit();

        try section.inline_commands.append(gpa, entry);
        return entry;
    }

    pub fn createInlineCommand(
        section: *Section,
        config: *const Config,
    ) !*InlineCommand {
        const id = try nextCommandId(gpa, config, section);
        defer gpa.free(id);

        const entry = try section.inlineCommand(id, "");
        entry.is_new = true;
        return entry;
    }

    fn saveInlineCommand(
        cc: *panel.ControlCenter,
        entry: *InlineCommand,
    ) !void {
        if (!entry.isDirty() or entry.save_pending) return;

        const config = &cc.server.config;
        const value = entry.current().value;

        // The file may already say this (an external reload published it):
        // later edits then build on it, even if it turns out to be invalid.
        // Refusing to take note would leave the field in conflict for good.
        const current = config.shortcut_commands.get(entry.id);
        const published_already = if (current) |published| std.mem.eql(u8, published, value) else false;
        if (published_already) {
            const original = try gpa.dupe(u8, value);
            gpa.free(entry.original);
            entry.original = original;
            entry.is_new = false;
        }

        // Equality does not make an invalid command safe to accept.
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        _ = @import("../../config_runtime/actions.zig").customCommandArgs(cc.server, arena.allocator(), value) catch
            return error.InvalidCommand;
        if (published_already) return;

        if (entry.is_new) {
            if (current != null) return error.CommandChanged;
        } else {
            if (!std.mem.eql(u8, current orelse return error.CommandChanged, entry.original))
                return error.CommandChanged;
        }

        const expected = shortcut_disk.Expected.capture(config, .{ .id = entry.id, .text = current });
        const context: InlineSave = .{ .window_id = cc.toplevel.id, .id = entry.id, .value = value };
        try save_jobs.queueWith(cc.server, shortcut_disk.writeCommand, .{ expected, entry.id, @as(?[]const u8, value) }, .{ .reload = true }, context, commandSaved);
        entry.save_pending = true;
    }

    pub fn commitInline(
        section: *Section,
        cc: *panel.ControlCenter,
        focused: ?*W,
    ) bool {
        const widget = focused orelse return false;
        for (section.inline_commands.items) |entry| {
            if (widget != entry.widget) continue;
            if (!entry.isDirty()) return true;

            saveInlineCommand(cc, entry) catch |err| {
                entry.validation_error = inlineErrorMessage(err);
                cc.refresh();
                return true;
            };

            entry.validation_error = null;
            cc.refresh();
            return true;
        }
        return false;
    }

    pub fn autosaveInline(section: *Section, cc: *panel.ControlCenter) bool {
        var queued = false;
        var failure = false;
        for (section.inline_commands.items) |entry| {
            if (entry.save_pending or !entry.isDirty()) continue;
            saveInlineCommand(cc, entry) catch |err| {
                entry.validation_error = inlineErrorMessage(err);
                failure = true;
                continue;
            };
            entry.validation_error = null;
            queued = true;
        }
        if (queued or failure) cc.refresh();
        return !failure and !section.savingInline();
    }

    pub fn savingInline(section: *const Section) bool {
        for (section.inline_commands.items) |entry| if (entry.save_pending) return true;
        return false;
    }

    pub fn focusedInlineId(section: *Section, focused: ?*W) ?[]const u8 {
        if (section.inline_focus) |id| {
            section.inline_focus = null;
            return id;
        }
        const widget = focused orelse return null;
        for (section.inline_commands.items) |entry| {
            if (entry.deleted) continue;
            if (widget == entry.widget) return entry.id;
        }
        return null;
    }

    pub fn visibleInlineField(section: *Section, id: []const u8) ?*W {
        for (section.inline_commands.items) |entry| {
            if (entry.deleted) continue;
            if (std.mem.eql(u8, entry.id, id))
                return entry.widget;
        }
        return null;
    }

    pub fn cancel(section: *Section) void {
        section.cancelRecording();
    }

    pub fn cancelRecording(section: *Section) void {
        section.pending = null;
        section.confirm_reset = false;
        section.held_keycode = null;
        section.editing = null;
        section.candidate = null;
        _ = section.editing_arena.reset(.free_all);
        section.message = "";
    }

    pub fn release(section: *Section, keycode: u32) void {
        if (section.held_keycode == keycode) section.held_keycode = null;
    }

    pub fn modifiers(section: *Section, cc: *panel.ControlCenter, mods: wlr.Keyboard.ModifierMask) void {
        if (section.held_keycode == null) return;
        // Include modifiers pressed after the main key, retaining the chord
        // as keys are released in either order.
        const combined = keys.relevantMods(@as(wlr.Keyboard.ModifierMask, @bitCast(@as(u32, @bitCast(section.held_mods)) | @as(u32, @bitCast(mods)))));
        if (keys.pack(combined, section.held_sym) == keys.pack(section.held_mods, section.held_sym)) return;
        section.capture(cc, section.held_keycode.?, section.held_sym, @bitCast(combined));
    }

    pub fn capture(section: *Section, cc: *panel.ControlCenter, keycode: u32, sym: xkb.Keysym, mods: wlr.Keyboard.ModifierMask) void {
        switch (sym) {
            xkb.Keysym.Escape => {
                section.cancel();
                cc.refresh();
                return;
            },
            xkb.Keysym.Super_L, xkb.Keysym.Super_R, xkb.Keysym.Control_L, xkb.Keysym.Control_R, xkb.Keysym.Shift_L, xkb.Keysym.Shift_R, xkb.Keysym.Alt_L, xkb.Keysym.Alt_R, xkb.Keysym.Caps_Lock, xkb.Keysym.Num_Lock => return,
            else => {},
        }
        const target = section.editing orelse return;
        const index = target.resolve(&cc.server.config) catch {
            section.cancelRecording();
            cc.refresh();
            return;
        };
        section.held_keycode = keycode;
        section.held_sym = sym;
        section.held_mods = @bitCast(keys.relevantMods(mods));
        const candidate: keys.Keybind = .{ .sym = keys.normalizeSym(sym), .modifiers = keys.relevantMods(mods), .action = target.action };
        section.message = "";
        section.candidate = candidate;
        const binds = cc.server.config.activeKeybinds();
        var i = binds.len;
        while (i > 0) {
            i -= 1;
            const bind = binds[i];
            if (keys.pack(bind.modifiers, bind.sym) != keys.pack(candidate.modifiers, candidate.sym)) continue;
            if (i != index and bind.action != .noop) {
                section.candidate = null;
                section.message = i18n.tr("Shortcut already in use. Try another.");
            }
            break;
        }
        cc.refresh();
    }

    pub fn apply(section: *Section, cc: *panel.ControlCenter) void {
        const pending = section.pending orelse return;
        section.pending = null;
        if (section.binding_save_pending) return;
        const config = &cc.server.config;
        const context = cc.toplevel.id;
        const options: save_jobs.Options = .{ .reload = true };
        const result = switch (pending) {
            .record => record: {
                const target = section.editing orelse return;
                const index = target.resolve(config) catch |err| break :record err;
                const candidate = section.candidate orelse return;
                if (target.slot) |slot| {
                    const expected = shortcut_disk.Expected.capture(config, target.commandSnapshot());
                    break :record save_jobs.queueWith(cc.server, shortcut_disk.writeSlot,
                        .{ expected, target.mode, target.action, slot, if (candidate.action == .noop) @as(?keys.Keybind, null) else candidate },
                        options, context, bindingSaved);
                }
                break :record save_jobs.queueWith(cc.server, saving.saveMode,
                    .{ config.activeKeybinds(), index, candidate, target.mode, target.commandSnapshot() },
                    options, context, bindingSaved);
            },
            .reset => |target| reset: {
                if (target) |row| _ = row.resolve(config) catch |err| break :reset err;
                if (section.rendered_mode != config.compositor.desktop_mode) break :reset error.ConfigChanged;
                const expected = shortcut_disk.Expected.capture(config, null);
                break :reset save_jobs.queueWith(cc.server, shortcut_disk.writeReset,
                    .{ expected, config.compositor.desktop_mode, if (target) |row| row.action else null }, options,
                    context, bindingSaved);
            },
        };
        result catch |err| {
            bindingSaved(cc.server, context, err);
            return;
        };
        section.binding_save_pending = true;
    }
};

fn nextCommandId(a: std.mem.Allocator, config: *const Config, section: *const Section) ![]const u8 {
    var number: usize = 1;
    while (true) : (number += 1) {
        var buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "command-{d}", .{number});
        const action: keys.Action = .{ .custom_command = id };
        if (config.shortcut_commands.contains(id)) continue;
        const reserved = for (section.inline_commands.items) |entry| {
            if (std.mem.eql(u8, entry.id, id)) break true;
        } else false;
        if (reserved) continue;
        for ([_][]const keys.Keybind{ config.keybinds, config.workspace_keybinds }) |binds| {
            for (binds) |bind| {
                if (keys.actionEql(bind.action, action)) break;
            } else continue;
            break;
        } else return a.dupe(u8, id);
    }
}

const shortcut_rows = @import("shortcut_rows.zig");
pub const build = shortcut_rows.build;
const InlineSave = shortcut_rows.InlineSave;
const commandSaved = shortcut_rows.commandSaved;
const bindingSaved = shortcut_rows.bindingSaved;
