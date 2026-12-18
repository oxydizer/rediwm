const i18n = @import("i18n");
const std = @import("std");
const config_mod = @import("config");
const keys = config_mod.keybinds;
const Config = config_mod.loader.Config;
const DesktopMode = config_mod.loader.DesktopMode;
const catalog = @import("shortcut_catalog.zig");
const Filter = @import("shortcut_filter.zig").Filter;
const saving = @import("config").shortcut_save;
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const shortcut_disk = @import("shortcut_disk.zig");
const Server = @import("../../Server.zig");
const slots = config_mod.shortcut_slots;
const panel = @import("../panel.zig");
const ui = @import("ui");
const W = ui.layout.Widget;
const gpa = @import("../../main.zig").gpa;
const xkb = @import("xkbcommon");
const wlr = @import("wlroots");

const names = [_]i18n.Message{ i18n.msg("Window Management"), i18n.msg("Canvas & Focus"), i18n.msg("Launcher"), i18n.msg("Screenshots"), i18n.msg("Media"), i18n.msg("System"), i18n.msg("Workspaces"), i18n.msg("Custom Commands"), i18n.msg("Disabled Shortcuts") };
const icons = [_]ui.layout.IconId{ .display, .grid, .grid, .document, .volume, .power, .grid, .document, .keyboard };
const Target = struct {
    action: keys.Action,
    chord: ?u64 = null,
    slot: ?slots.Slot = null,
    assigned: ?slots.Slots = null,
    mode: DesktopMode,
    command: ?[]const u8 = null,

    fn copy(target: Target, a: std.mem.Allocator) !Target {
        var owned = target;
        owned.action = switch (target.action) {
            .spawn => |str| .{ .spawn = try a.dupe(u8, str) },
            .save_layout => |str| .{ .save_layout = try a.dupe(u8, str) },
            .restore_layout => |str| .{ .restore_layout = try a.dupe(u8, str) },
            .custom_command => |str| .{ .custom_command = try a.dupe(u8, str) },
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

    fn resolve(target: Target, cfg: *const Config) error{ConfigChanged}!?usize {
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

    fn eql(x: Target, y: Target) bool {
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

    fn capture(entry: *InlineCommand) void {
        if (entry.widget) |widget| {
            entry.data = widget.kind.text_input;
        }
        entry.widget = null;
    }

    fn current(entry: *const InlineCommand) ui.layout.TextInputData {
        if (entry.widget) |widget| return widget.kind.text_input;
        return entry.data;
    }

    fn isDirty(entry: *const InlineCommand) bool {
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

    fn deinit(entry: *InlineCommand) void {
        gpa.free(entry.id);
        gpa.free(entry.original);
        gpa.free(entry.current().value);
    }
};

fn inlineErrorMessage(err: anyerror) []const u8 {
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

    fn inlineCommand(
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

    fn createInlineCommand(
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

fn text(value: []const u8, dim: bool) W {
    const palette = panel.palette();
    return .{ .kind = .{ .text = .{ .content = value, .font_size = if (dim) 12 else 13, .weight = if (dim) 400 else 600, .color = if (dim) palette.dim else palette.fg } } };
}
fn button(cc: *panel.ControlCenter, id: usize, value: []const u8, icon: ?ui.layout.IconId, callback: *const fn (?*anyopaque, usize) void) W {
    return .{ .kind = .{ .button = .{ .label = value, .icon = icon, .owner = cc, .id = id, .on_click = callback } }, .height = .{ .fixed = 32 }, .width = if (icon != null) .{ .fixed = 32 } else .auto };
}
fn children(a: std.mem.Allocator, values: []const W) ![]W {
    return a.dupe(W, values);
}

pub fn build(section: *Section, cc: *panel.ControlCenter) void {
    for (section.inline_commands.items) |entry| {
        entry.capture();
    }
    var index: usize = 0;
    while (index < section.inline_commands.items.len) {
        const entry = section.inline_commands.items[index];
        const obsolete = !entry.is_new and
            !entry.isDirty() and
            !cc.server.config.shortcut_commands.contains(entry.id);
        if (entry.deleted or obsolete) {
            _ = section.inline_commands.orderedRemove(index);
            entry.deinit();
            gpa.destroy(entry);
        } else {
            index += 1;
        }
    }
    _ = section.arena.reset(.retain_capacity);
    section.targets = .empty;
    section.group_count = 0;
    buildGroups(section, cc, section.arena.allocator()) catch {
        section.groups[0] = panel.outOfMemory();
        section.group_count = 1;
        return;
    };
}

fn buildGroups(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator) !void {
    const palette = panel.palette();
    const binds = cc.server.config.activeKeybinds();
    const mode = cc.server.config.compositor.desktop_mode;
    section.rendered_mode = mode;
    var factory = try saving.factoryConfig(a, mode);
    defer factory.deinit();
    const defaults = factory.activeKeybinds();
    const indices = try catalog.effectiveIndices(a, binds);
    const effective = try a.alloc(keys.Keybind, indices.len);
    for (effective, indices) |*bind, i| bind.* = binds[i];
    const commands = &cc.server.config.shortcut_commands;
    var command_ids: std.ArrayList([]const u8) = .empty;
    try command_ids.appendSlice(a, commands.keys());
    for (section.inline_commands.items) |entry| {
        if ((entry.is_new or entry.isDirty()) and !commands.contains(entry.id)) {
            try command_ids.append(a, entry.id);
        }
    }
    const actions = try catalog.actions(a, mode, effective, command_ids.items);
    const labels = try a.alloc([]const u8, effective.len);
    for (labels, effective) |*label, bind| label.* = saving.format(a, bind) catch i18n.tr("Unknown key");
    const search = try searchField(section, cc);
    const filter = try Filter.init(a, section.search_field.kind.text_input.value, .{ .turkish = i18n.isTurkish() });
    const searching = filter.query.len > 0;
    section.groups[0] = .{ .kind = .container, .direction = .column, .gap = 8, .children = try children(a, &.{
        search,
        try resetBar(section, cc, a, saving.canReset(effective, defaults, null) or saving.canResetSlots(&cc.server.config, null)),
    }) };
    section.group_count = 1;
    for (names, 0..) |name, group| {
        var rows: std.ArrayList(W) = .empty;
        const expanded = searching or !section.collapsed[group];
        try rows.append(a, .{ .kind = .{ .row = .{ .owner = cc, .id = group, .on_click = if (searching) null else collapse } }, .height = .{ .fixed = 40 }, .width = .{ .percent = 1 }, .padding = ui.layout.Edges.xy(12, 0), .gap = 12, .@"align" = .center, .children = try children(a, &.{
            .{ .kind = .{ .icon = .{ .id = icons[group], .color = palette.window_fg } }, .width = .{ .fixed = 20 }, .height = .{ .fixed = 20 } },
            blk: {
                var title = text(name.get(), false);
                title.width = .{ .flex = 1 };
                break :blk title;
            },
            .{ .kind = .{ .icon = .{ .id = if (expanded) .chevron_down else .chevron_up, .color = palette.window_dim } }, .width = .{ .fixed = 16 }, .height = .{ .fixed = 16 } },
        }) });
        if (expanded and group == catalog.group(.noop)) for (effective, labels) |bind, label| {
            const title = i18n.tr("Disabled shortcut.");
            if (bind.action == .noop and (filter.text(title, "") or filter.binding(label))) try appendRow(section, cc, a, &rows, title, "", .{ .action = .noop, .mode = mode }, bind, label, false, false);
        };
        if (expanded) for (actions) |action| {
            if (catalog.group(action) != group) continue;
            var title_buf: [1024]u8 = undefined;
            var desc_buf: [8192]u8 = undefined;
            const command = if (action == .custom_command)
                commands.get(action.custom_command) orelse blk: {
                    for (section.inline_commands.items) |entry| {
                        if ((entry.is_new or entry.isDirty()) and
                            std.mem.eql(u8, entry.id, action.custom_command))
                            break :blk entry.current().value;
                    }
                    break :blk null;
                }
            else
                null;
            if (command) |value| {
                _ = try section.inlineCommand(action.custom_command, value);
            }
            const title = try a.dupe(u8, if (command != null and command.?.len != 0)
                command.?
            else
                catalog.title(action, &title_buf));
            const description = if (command != null) "" else try a.dupe(u8, catalog.description(action, &desc_buf));
            // A command that exists only as a draft stays listed: searching what
            // is being typed would take the field away in the middle of a word.
            const unsaved = command != null and action == .custom_command and !commands.contains(action.custom_command);
            const matches = unsaved or filter.text(title, description) or for (effective, labels) |bind, label| {
                if (keys.actionEql(bind.action, action) and filter.binding(label)) break true;
            } else false;
            if (!matches) continue;
            const persisted_command = if (action == .custom_command)
                commands.get(action.custom_command)
            else
                null;
            const target = try (Target{ .action = action, .mode = mode, .command = persisted_command }).copy(a);
            if (keys.isBuiltIn(action) or command != null) {
                const assigned = slots.resolve(
                    binds,
                    defaults,
                    action,
                    cc.server.config.storedShortcutSlots(action),
                );
                try appendSlotRow(
                    section,
                    cc,
                    a,
                    &rows,
                    title,
                    description,
                    target,
                    command,
                    assigned,
                    saving.canReset(effective, defaults, action) or
                        saving.canResetSlots(&cc.server.config, action),
                );
                for (effective, labels) |bind, label| {
                    if (action == .custom_command and persisted_command == null) continue;
                    if (!slots.isOverflow(binds, action, assigned, slots.chord(bind))) continue;
                    try appendRow(
                        section,
                        cc,
                        a,
                        &rows,
                        "",
                        i18n.tr("Additional shortcut"),
                        target,
                        bind,
                        label,
                        false,
                        false,
                    );
                }
                continue;
            }
            var first = true;
            for (effective, labels) |bind, label| {
                if (!keys.actionEql(bind.action, action)) continue;
                const caption = if (first) description else "";
                try appendRow(section, cc, a, &rows, if (first) title else "", caption, target, bind, label, first, first and saving.canReset(effective, defaults, action));
                first = false;
            }
            const adding = if (section.editing) |active| active.eql(target) else false;
            if (first or adding) try appendRow(section, cc, a, &rows, if (first) title else "", if (first) description else "", target, null, i18n.tr("Not assigned"), false, first and saving.canReset(effective, defaults, action));
        };
        if (searching and rows.items.len == 1) continue;
        if (expanded and group == catalog.group(.{ .custom_command = "" })) {
            try rows.insert(a, 1, .{ .kind = .container, .padding = ui.layout.Edges.xy(12, 8), .children = try children(a, &.{
                button(cc, 0, i18n.tr("Add Custom Command"), null, addCommand),
            }) });
        }
        section.groups[section.group_count] = .{ .name = "shortcuts", .kind = .{ .rect = .{ .color = palette.settings_card_bg, .radius = palette.settings_card_radius, .border_width = 1, .border_color = palette.window_divider, .relief = palette.settings_card_relief } }, .direction = .column, .width = .{ .percent = 1 }, .children = rows.items };
        section.group_count += 1;
    }
    if (searching and section.group_count == 1) {
        section.groups[1] = text(i18n.tr("No matching shortcuts. Try an action name, command, or key combination."), true);
        section.group_count = 2;
    }
}

fn searchField(section: *Section, cc: *panel.ControlCenter) !W {
    if (section.search_field.kind != .text_input) {
        section.search_field = .{ .name = "shortcut_search", .kind = .{ .text_input = .{
            .field = .{ .leading_icon = .search },
            .placeholder = i18n.tr("Search shortcuts…"),
            .value = try gpa.dupe(u8, ""),
            .owner = cc,
            .on_change = searchChanged,
        } }, .width = .{ .percent = 1 }, .height = .{ .fixed = 36 }, .justify = .end, .@"align" = .center, .padding = .{ .right = 3 } };
    }
    const has_query = section.search_field.kind.text_input.value.len > 0;
    section.search_field.kind.text_input.placeholder = i18n.tr("Search shortcuts…");
    section.search_field.kind.text_input.field.trailing = if (has_query) .accessory else .none;
    section.search_clear = button(cc, 0, i18n.tr("Clear shortcut search"), .close, clearSearch);
    section.search_clear.automation_id = "shortcut_search_clear";
    section.search_field.children = if (has_query) (&section.search_clear)[0..1] else &.{};
    return .{ .kind = .container, .width = .{ .percent = 1 }, .children = (&section.search_field)[0..1] };
}

fn searchChanged(context: ?*anyopaque, _: usize, _: []const u8) void {
    const cc = owner(context);
    cc.shortcuts.cancel();
    cc.shortcuts.search_focus = true;
    cc.refresh();
}

fn clearSearch(context: ?*anyopaque, _: usize) void {
    const cc = owner(context);
    const empty = gpa.dupe(u8, "") catch return;
    const field = &cc.shortcuts.search_field.kind.text_input;
    gpa.free(field.value);
    field.value = empty;
    field.cursor_pos = 0;
    field.selection_anchor = null;
    searchChanged(cc, 0, empty);
}

fn resetBar(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator, enabled: bool) !W {
    var widgets: std.ArrayList(W) = .empty;
    if (section.confirm_reset) {
        try widgets.append(a, text(i18n.tr("Restore factory bindings for built-in actions in this desktop mode. Custom commands are kept."), true));
        var ordered: [2]W = undefined;
        try widgets.append(a, .{ .kind = .container, .gap = 8, .children = try children(a, panel.footerButtons(&.{
            .{ .widget = button(cc, 0, i18n.tr("Reset built-in shortcuts"), null, confirmReset), .role = .primary },
            .{ .widget = button(cc, 0, i18n.tr("Cancel"), null, cancelClicked), .role = .cancel },
        }, &ordered)) });
    } else {
        var reset = button(cc, 0, i18n.tr("Reset All Shortcuts"), null, requestReset);
        if (!enabled) reset.kind.button.state = .disabled;
        try widgets.append(a, reset);
    }
    if (section.editing == null and section.message.len != 0) try widgets.append(a, text(section.message, true));
    return .{ .kind = .container, .direction = .column, .@"align" = .start, .gap = 8, .children = widgets.items };
}

fn appendSlotRow(
    section: *Section,
    cc: *panel.ControlCenter,
    a: std.mem.Allocator,
    rows: *std.ArrayList(W),
    title: []const u8,
    description: []const u8,
    action_target: Target,
    command: ?[]const u8,
    assigned: slots.Slots,
    reset: bool,
) !void {
    const palette = panel.palette();
    const binds = cc.server.config.activeKeybinds();
    var controls: std.ArrayList(W) = .empty;
    var recorder: ?usize = null;

    if (action_target.action == .custom_command and command != null) {
        const entry = try section.inlineCommand(
            action_target.action.custom_command,
            command.?,
        );
        entry.control_center = cc;
        var data = entry.data;
        data.owner = entry;
        var fields: std.ArrayList(W) = .empty;
        try fields.append(a, .{
            .name = "shortcut_command",
            .kind = .{ .text_input = data },
            .width = .{ .percent = 1 },
            .height = .{ .fixed = 36 },
        });
        if (entry.validation_error) |message|
            try fields.append(a, text(message, true));
        entry.widget = &fields.items[0];
        try controls.append(a, .{
            .kind = .container,
            .direction = .column,
            .width = .{ .flex = 1 },
            .children = fields.items,
        });
    } else {
        try controls.append(a, .{
            .kind = .container,
            .direction = .column,
            .width = .{ .flex = 1 },
            .gap = 3,
            .children = try children(a, &.{
                text(title, false),
                text(description, true),
            }),
        });
    }

    for ([_]slots.Slot{ .primary, .alternate }) |slot| {
        var target = action_target;
        target.slot = slot;
        target.assigned = assigned;
        target.chord = assigned.get(slot);
        const id = section.targets.items.len;
        try section.targets.append(a, target);

        const editing = if (section.editing) |active|
            active.eql(target)
        else
            false;
        const label = if (target.chord) |value|
            if (slots.lookup(binds, value)) |bind|
                saving.format(a, bind) catch i18n.tr("Unknown key")
            else
                i18n.tr("Not assigned")
        else
            i18n.tr("Not assigned");

        var chip = button(cc, id, label, null, edit);
        chip.name = switch (slot) {
            .primary => "shortcut_primary",
            .alternate => "shortcut_alternate",
        };
        chip.width = .{ .fixed = if (cc.panel_box.width < 660) 112 else 156 };
        if (action_target.action == .custom_command and
            !cc.server.config.shortcut_commands.contains(action_target.action.custom_command))
        {
            chip.kind.button.state = .disabled;
        }
        if (editing) {
            chip.kind.button.variant = .primary;
            recorder = id;
        }
        try controls.append(a, chip);
    }

    const reset_id = section.targets.items.len;
    try section.targets.append(a, action_target);
    var restore = if (action_target.action == .custom_command)
        button(cc, reset_id, i18n.tr("Delete command"), .close, deleteInlineCommand)
    else
        button(cc, reset_id, i18n.tr("Restore factory bindings"), .refresh, resetClicked);
    if (action_target.action == .custom_command) {
        restore.name = "delete_command";
    } else {
        restore.name = "reset_shortcut";
        if (!reset) restore.kind.button.state = .disabled;
    }
    try controls.append(a, restore);

    try rows.append(a, .{
        .kind = .{ .rect = .{ .color = palette.window_divider } },
        .height = .{ .fixed = 1 },
        .width = .{ .percent = 1 },
    });
    // A payload-free action needs no labels or user command data to scope
    // its primary and alternate controls in the widget tree.
    const automation_id: ?[]const u8 = switch (action_target.action) {
        inline else => |payload, tag| if (@TypeOf(payload) == void)
            try std.fmt.allocPrint(a, "shortcut_action_{s}", .{@tagName(tag)})
        else
            null,
    };
    try rows.append(a, .{
        .automation_id = automation_id,
        .kind = .container,
        .direction = .row,
        .height = .{ .fixed = 60 },
        .width = .{ .percent = 1 },
        .padding = ui.layout.Edges.xy(12, 0),
        .gap = 8,
        .@"align" = .center,
        .children = controls.items,
    });

    if (recorder) |id| {
        const prompt = if (section.message.len != 0)
            section.message
        else if (section.candidate) |candidate|
            saving.format(a, candidate) catch i18n.tr("Unknown key")
        else
            i18n.tr("Press keys to record. Esc cancels.");

        var confirm = button(
            cc,
            id,
            i18n.tr("Save shortcut"),
            .checkmark,
            confirmClicked,
        );
        confirm.name = "save";
        confirm.kind.button.variant = .primary;
        if (section.candidate == null)
            confirm.kind.button.state = .disabled;

        var clear = button(
            cc,
            id,
            i18n.tr("Clear shortcut"),
            null,
            disableClicked,
        );
        clear.name = "unassign";
        if (section.targets.items[id].chord == null)
            clear.kind.button.state = .disabled;

        var cancel_btn = button(
            cc,
            id,
            i18n.tr("Cancel"),
            .close,
            cancelClicked,
        );
        cancel_btn.name = "cancel";

        var caption = text(prompt, true);
        caption.width = .{ .flex = 1 };
        try rows.append(a, .{
            .kind = .container,
            .direction = .row,
            .height = .{ .fixed = 44 },
            .width = .{ .percent = 1 },
            .padding = ui.layout.Edges.xy(12, 0),
            .gap = 8,
            .@"align" = .center,
            .children = try children(a, &.{
                caption, clear, confirm, cancel_btn,
            }),
        });
    }
}

fn appendRow(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator, rows: *std.ArrayList(W), title: []const u8, description: []const u8, action_target: Target, bind: ?keys.Keybind, label: []const u8, add: bool, reset: bool) !void {
    const palette = panel.palette();
    const id = section.targets.items.len;
    var target = action_target;
    if (bind) |binding| target.chord = keys.pack(binding.modifiers, binding.sym);
    try section.targets.append(a, target);
    const editing = if (section.editing) |active| active.eql(target) else false;
    const caption = if (editing)
        (if (section.message.len > 0) section.message else i18n.tr("Press keys to record. Esc cancels."))
    else if (description.len == 0 and bind != null and bind.?.inherited)
        i18n.tr("Inherited shortcut")
    else
        description;
    const shortcut = if (editing)
        if (section.candidate) |candidate| saving.format(a, candidate) catch i18n.tr("Unknown key") else i18n.tr("Press new shortcut…")
    else
        label;
    var controls: std.ArrayList(W) = .empty;
    try controls.append(a, .{ .kind = .container, .direction = .column, .width = .{ .flex = 1 }, .gap = 3, .children = try children(a, &.{ text(title, false), text(caption, true) }) });
    var chip = button(cc, id, shortcut, null, edit);
    if (target.action == .noop) chip.kind.button.state = .disabled;
    chip.name = "shortcut";
    chip.width = .{ .fixed = if (cc.panel_box.width < 660) 140 else 190 };
    if (editing) chip.kind.button.variant = .primary;
    try controls.append(a, chip);
    if (editing) {
        var confirm = button(cc, id, i18n.tr("Save shortcut"), .checkmark, confirmClicked);
        confirm.name = "save";
        confirm.kind.button.variant = .primary;
        if (section.candidate == null) confirm.kind.button.state = .disabled;
        try controls.append(a, confirm);
        var cancel_btn = button(cc, id, i18n.tr("Cancel"), .close, cancelClicked);
        cancel_btn.name = "cancel";
        try controls.append(a, cancel_btn);
    } else {
        if (bind != null and target.action != .noop) {
            var remove = button(cc, id, i18n.tr("Unassign shortcut"), .close, disableClicked);
            remove.name = "unassign";
            try controls.append(a, remove);
        }
        if (add) try controls.append(a, button(cc, id, i18n.tr("Add shortcut"), .plus, addClicked));
        if (title.len != 0 and keys.isBuiltIn(target.action)) {
            var restore = button(cc, id, i18n.tr("Restore factory bindings"), .refresh, resetClicked);
            if (!reset) restore.kind.button.state = .disabled;
            try controls.append(a, restore);
        }
    }
    try rows.append(a, .{ .kind = .{ .rect = .{ .color = palette.window_divider } }, .height = .{ .fixed = 1 }, .width = .{ .percent = 1 } });
    try rows.append(a, .{ .kind = .container, .direction = .row, .height = .{ .fixed = 60 }, .width = .{ .percent = 1 }, .padding = ui.layout.Edges.xy(12, 0), .gap = 8, .@"align" = .center, .children = controls.items });
}

fn owner(context: ?*anyopaque) *panel.ControlCenter {
    return @ptrCast(@alignCast(context.?));
}

fn addCommand(context: ?*anyopaque, _: usize) void {
    const cc = owner(context);
    const shortcuts = &cc.shortcuts;
    const entry = shortcuts.createInlineCommand(&cc.server.config) catch return;
    shortcuts.cancel();
    shortcuts.inline_focus = entry.id;
    shortcuts.reveal_inline_focus = true;
    shortcuts.collapsed[catalog.group(.{ .custom_command = "" })] = false;
    if (shortcuts.search_field.kind == .text_input) {
        const field = &shortcuts.search_field.kind.text_input;
        field.value = gpa.realloc(field.value, 0) catch unreachable;
        field.cursor_pos = 0;
        field.selection_anchor = null;
    }
    shortcuts.search_focus = false;
    cc.refresh();
}

fn deleteInlineCommand(context: ?*anyopaque, i: usize) void {
    const cc = owner(context);
    const shortcuts = &cc.shortcuts;
    const target = shortcuts.targets.items[i];
    if (target.action != .custom_command) return;

    const id = target.action.custom_command;
    const config = &cc.server.config;
    for (shortcuts.inline_commands.items) |entry| {
        if (entry.deleted) continue;
        if (!std.mem.eql(u8, entry.id, id)) continue;

        if (entry.save_pending) return;
        const exists = config.shortcut_commands.contains(id);
        if (entry.is_new) {
            if (exists) return;
        } else if (exists) {
            _ = target.resolve(config) catch return;
            const expected = shortcut_disk.Expected.capture(config, .{ .id = id, .text = config.shortcut_commands.get(id) });
            const completion: InlineSave = .{ .window_id = cc.toplevel.id, .id = id, .value = null };
            save_jobs.queueWith(cc.server, shortcut_disk.writeCommand, .{ expected, id, @as(?[]const u8, null) }, .{ .reload = true }, completion, commandSaved) catch |err| {
                shortcuts.message = inlineErrorMessage(err);
                cc.refresh();
                return;
            };
            entry.save_pending = true;
            return;
        }

        shortcuts.inline_focus = null;
        shortcuts.cancel();
        entry.deleted = true;
        cc.refresh();
        return;
    }
}

fn startRecording(cc: *panel.ControlCenter, target: Target) bool {
    const shortcuts = &cc.shortcuts;
    if (shortcuts.binding_save_pending) return false;
    shortcuts.cancel();
    shortcuts.editing = target.copy(shortcuts.editing_arena.allocator()) catch {
        shortcuts.cancelRecording();
        cc.refresh();
        return false;
    };
    cc.refresh();
    return true;
}

fn edit(context: ?*anyopaque, i: usize) void {
    const cc = owner(context);
    const target = cc.shortcuts.targets.items[i];
    _ = target.resolve(&cc.server.config) catch return;
    _ = startRecording(cc, target);
}
fn addClicked(context: ?*anyopaque, i: usize) void {
    const cc = owner(context);
    var target = cc.shortcuts.targets.items[i];
    _ = target.resolve(&cc.server.config) catch return;
    target.chord = null;
    _ = startRecording(cc, target);
}
fn collapse(context: ?*anyopaque, i: usize) void {
    const cc = owner(context);
    cc.shortcuts.collapsed[i] = !cc.shortcuts.collapsed[i];
    cc.shortcuts.cancel();
    cc.refresh();
}
fn cancelClicked(context: ?*anyopaque, _: usize) void {
    const cc = owner(context);
    cc.shortcuts.cancel();
    cc.refresh();
}
fn confirmClicked(context: ?*anyopaque, i: usize) void {
    const section = &owner(context).shortcuts;
    if (section.editing) |active| {
        if (active.eql(section.targets.items[i])) section.pending = .record;
    }
}

fn resetClicked(context: ?*anyopaque, i: usize) void {
    const cc = owner(context);
    cc.shortcuts.cancel();
    cc.shortcuts.pending = .{ .reset = cc.shortcuts.targets.items[i] };
}

fn requestReset(context: ?*anyopaque, _: usize) void {
    const cc = owner(context);
    if (cc.shortcuts.rendered_mode != cc.server.config.compositor.desktop_mode) return;
    cc.shortcuts.cancel();
    cc.shortcuts.confirm_reset = true;
    cc.refresh();
}

fn confirmReset(context: ?*anyopaque, _: usize) void {
    const cc = owner(context);
    if (!cc.shortcuts.confirm_reset) return;
    cc.shortcuts.confirm_reset = false;
    cc.shortcuts.pending = .{ .reset = null };
}

fn disableClicked(context: ?*anyopaque, i: usize) void {
    const cc = owner(context);
    const target = cc.shortcuts.targets.items[i];
    const index = (target.resolve(&cc.server.config) catch return) orelse return;
    const bind = cc.server.config.activeKeybinds()[index];
    if (!startRecording(cc, target)) return;
    cc.shortcuts.candidate = .{ .sym = bind.sym, .modifiers = bind.modifiers, .action = .noop };
    cc.shortcuts.pending = .record;
}


const InlineSave = struct {
    window_id: u64,
    id: []const u8,
    value: ?[]const u8,
};

fn commandSaved(server: *Server, save: InlineSave, result: anyerror!void) void {
    const cc = server.input.open_control_center orelse return;
    if (cc.toplevel.id != save.window_id) return;
    const shortcuts = &cc.shortcuts;
    for (shortcuts.inline_commands.items) |entry| {
        if (!std.mem.eql(u8, entry.id, save.id)) continue;
        entry.save_pending = false;
        result catch |err| {
            entry.validation_error = inlineErrorMessage(err);
            shortcuts.close_after_saves = false;
            shortcuts.page_after_saves = null;
            cc.refresh();
            return;
        };
        if (save.value) |value| {
            const published = server.config.shortcut_commands.get(save.id);
            if (published == null or !std.mem.eql(u8, published.?, value)) {
                entry.validation_error = inlineErrorMessage(error.CommandChanged);
                shortcuts.close_after_saves = false;
                shortcuts.page_after_saves = null;
                cc.refresh();
                return;
            }
            const original = gpa.dupe(u8, value) catch return;
            gpa.free(entry.original);
            entry.original = original;
            entry.is_new = false;
            entry.validation_error = null;
            if (entry.isDirty()) {
                if (cc.shortcut_autosave_timer) |timer| timer.timerUpdate(2000) catch {};
            }
        } else {
            shortcuts.inline_focus = null;
            shortcuts.cancel();
            entry.deleted = true;
        }
        if (!shortcuts.savingInline()) {
            if (shortcuts.close_after_saves) {
                shortcuts.close_after_saves = false;
                cc.close();
                return;
            }
            if (shortcuts.page_after_saves) |page| {
                shortcuts.page_after_saves = null;
                cc.selectSearchPage(page);
                return;
            }
        }
        cc.refresh();
        return;
    }
}

fn bindingSaved(server: *Server, window_id: u64, result: anyerror!void) void {
    const cc = server.input.open_control_center orelse return;
    if (cc.toplevel.id != window_id) return;
    const section = &cc.shortcuts;
    section.binding_save_pending = false;
    result catch |err| {
        section.message = switch (err) {
            error.ShortcutConflict => i18n.tr("A factory shortcut is in use. Unassign it before resetting."),
            else => i18n.tr("Could not save. Check the configuration file and try again."),
        };
        cc.refresh();
        return;
    };
    section.cancel();
    cc.refresh();
}
