//! Update one [input] or [compositor] setting without replacing unrelated
//! settings or comments.
const std = @import("std");
const Io = std.Io;
const loader = @import("loader.zig");
const effects = @import("effects.zig");
const theme = @import("ui").theme;
pub const saveInputDevice = @import("input_device_save.zig").save;
pub const resetInputDevice = @import("input_device_save.zig").reset;
pub const saveTouchOutput = @import("input_device_save.zig").saveOutput;
pub const unsetTouchOutput = @import("input_device_save.zig").unsetOutput;
pub const withTouchOutput = @import("input_device_save.zig").withOutput;

pub fn savePower(allocator: std.mem.Allocator, io: Io, path: []const u8, source: ?@import("power.zig").Source, comptime key: []const u8, value: anytype) !void {
    if (source) |which| switch (which) {
        .on_battery => try save(allocator, io, path, "power.on_battery", key, value),
        .plugged_in => try save(allocator, io, path, "power.plugged_in", key, value),
    } else try save(allocator, io, path, "power", key, value);
}

pub fn saveInput(allocator: std.mem.Allocator, io: Io, path: []const u8, comptime key: []const u8, value: @FieldType(loader.InputConfig, key)) !void {
    try save(allocator, io, path, "input", key, value);
}

/// Native Settings can be the first config writer. Create only if the path is
/// still absent, and retry the ordinary checked edit if another writer wins.
pub fn saveInputOrCreate(a: std.mem.Allocator, io: Io, path: []const u8, comptime key: []const u8, value: @FieldType(loader.InputConfig, key)) !void {
    if (saveInput(a, io, path, key, value)) {
        return;
    } else |err| if (err != error.FileNotFound) return err;
    const text = try patch(a, "", "input", key, value);
    defer a.free(text);
    var checked = try loader.parse(a, text, path);
    defer checked.deinit();
    if (std.fs.path.dirname(path)) |dir| try Io.Dir.cwd().createDirPath(io, dir);
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{});
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.file.sync(io);
    file.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => return saveInput(a, io, path, key, value),
        else => return err,
    };
}

/// Xcursor choice and clearing `hyprcursor_theme` land in one write, so a
/// reload never applies one without the other.
pub fn saveCursorThemes(allocator: std.mem.Allocator, io: Io, path: []const u8, xcursor: []const u8, hyprcursor: []const u8) !void {
    if (path.len == 0) return error.NoConfigPath;
    const original = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(original);
    var old = try loader.parse(allocator, original, path);
    defer old.deinit();
    const with_xcursor = try patch(allocator, original, "input", "cursor_theme", xcursor);
    defer allocator.free(with_xcursor);
    const result = try patch(allocator, with_xcursor, "input", "hyprcursor_theme", hyprcursor);
    defer allocator.free(result);
    try writeChecked(allocator, io, path, result, original);
}

/// Save a material selection as one transaction. None retains the preset.
pub fn saveMaterial(a: std.mem.Allocator, io: Io, path: []const u8, comptime key: []const u8, preset: ?@FieldType(loader.CompositorConfig, key)) !void {
    if (path.len == 0) return error.NoConfigPath;
    const original = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    defer a.free(original);
    const enabled = try patch(a, original, "compositor", key ++ "_enabled", preset != null);
    defer a.free(enabled);
    const selected = if (preset) |value| try patch(a, enabled, "compositor", key, value) else null;
    defer if (selected) |value| a.free(value);
    try writeChecked(a, io, path, selected orelse enabled, original);
}

pub fn saveCompositor(allocator: std.mem.Allocator, io: Io, path: []const u8, comptime key: []const u8, value: @FieldType(loader.CompositorConfig, key)) !void {
    if (@typeInfo(@TypeOf(value)) == .optional) {
        try save(allocator, io, path, "compositor", key, value orelse return error.InvalidValue);
    } else try save(allocator, io, path, "compositor", key, value);
}

pub fn saveSecretService(allocator: std.mem.Allocator, io: Io, path: []const u8, enabled: bool) !void {
    try save(allocator, io, path, "services", "secret_service_enabled", enabled);
}

/// Stores the independent preference only; never invokes authentication.
pub fn saveSecretServiceLoginUnlock(allocator: std.mem.Allocator, io: Io, path: []const u8, enabled: bool) !void {
    try save(allocator, io, path, "services", "secret_service_login_unlock", enabled);
}

pub fn saveAutomount(allocator: std.mem.Allocator, io: Io, path: []const u8, value: bool) !void {
    try save(allocator, io, path, "storage", "automount_removable", value);
}

pub fn saveDesktop(allocator: std.mem.Allocator, io: Io, path: []const u8, comptime key: []const u8, value: bool) !void {
    try save(allocator, io, path, "desktop", key, value);
}

/// Files can run before RediWM creates its config. Publish a minimal file
/// only if the path is still absent, preserving any competing first save.
pub fn saveFilesAutoFolderSizes(a: std.mem.Allocator, io: Io, path: []const u8, on: bool) !void {
    try saveCompositorBoolOrCreate(a, io, path, "files_auto_folder_sizes", on);
}

pub fn saveScreenshotDestination(a: std.mem.Allocator, io: Io, path: []const u8, on: bool) !void {
    try saveCompositorBoolOrCreate(a, io, path, "screenshot_save_to_disk", on);
}

fn saveCompositorBoolOrCreate(a: std.mem.Allocator, io: Io, path: []const u8, comptime key: []const u8, on: bool) !void {
    if (saveCompositor(a, io, path, key, on)) {
        return;
    } else |err| if (err != error.FileNotFound) return err;
    if (std.fs.path.dirname(path)) |dir| try Io.Dir.cwd().createDirPath(io, dir);
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{});
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, if (on)
        "[compositor]\n" ++ key ++ " = true\n"
    else
        "[compositor]\n" ++ key ++ " = false\n");
    try file.file.sync(io);
    file.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => return saveCompositor(a, io, path, key, on),
        else => return err,
    };
}

/// Switching changes only the base: explicit preferences keep winning over
/// the new pack. Reset drops appearance overrides so defaults remain inherited,
/// rather than writing the current pack's defaults as personal preferences.
pub fn selectTheme(allocator: std.mem.Allocator, io: Io, path: []const u8, id: []const u8, reset: bool) !void {
    if (!@import("theme_pack.zig").validId(id)) return error.InvalidValue;
    const original = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(original);
    var old = try loader.parse(allocator, original, path);
    defer old.deinit();
    const cleared = if (reset) try clearThemeOverrides(allocator, original) else original;
    defer if (reset) allocator.free(cleared);
    const result = try withThemeBase(allocator, cleared, id);
    defer allocator.free(result);
    try writeChecked(allocator, io, path, result, original);
}

/// Produces a candidate for validation before a checked, atomic write.
pub fn withThemeBase(allocator: std.mem.Allocator, text: []const u8, id: []const u8) ![]u8 {
    if (!@import("theme_pack.zig").validId(id)) return error.InvalidValue;
    return patch(allocator, text, "theme", "base", id);
}

fn clearThemeOverrides(allocator: std.mem.Allocator, original: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var section: []const u8 = "";
    var lines = std.mem.splitScalar(u8, original, '\n');
    var offset: usize = 0;
    while (lines.next()) |raw| {
        const end = @min(original.len, offset + raw.len + 1);
        const line = theme.stripComment(std.mem.trim(u8, raw, " \t\r"));
        if (std.mem.startsWith(u8, line, "[")) section = line;
        var remove = std.mem.eql(u8, section, "[theme]") or std.mem.eql(u8, section, "[taskbar_theme]");
        if (std.mem.indexOfScalar(u8, line, '=')) |equals| {
            const key = std.mem.trim(u8, line[0..equals], " \t\"");
            if (std.mem.eql(u8, section, "[compositor]")) {
                inline for (@import("theme_pack.zig").Layout.keys ++ .{ "wallpaper", "dark_mode" }) |appearance_key| {
                    if (std.mem.eql(u8, key, appearance_key)) remove = true;
                }
            } else if (std.mem.eql(u8, section, "[input]") and std.mem.eql(u8, key, "cursor_theme")) remove = true;
        }
        if (!remove) try result.appendSlice(allocator, original[offset..end]);
        offset = end;
    }
    return result.toOwnedSlice(allocator);
}

pub fn saveRegion(allocator: std.mem.Allocator, io: Io, path: []const u8, comptime key: []const u8, value: @FieldType(loader.RegionConfig, key)) !void {
    try save(allocator, io, path, "region", key, value);
}

pub fn saveNightLight(allocator: std.mem.Allocator, io: Io, path: []const u8, comptime key: []const u8, value: @FieldType(loader.NightLightConfig, key)) !void {
    try save(allocator, io, path, "night_light", key, value);
}

pub fn saveNightLightConfig(allocator: std.mem.Allocator, io: Io, path: []const u8, cfg: loader.NightLightConfig) !void {
    return saveNightLightPatch(allocator, io, path, cfg.enabled, cfg.temperature);
}

/// Merge only fields requested by this job into the file as it exists on
/// the worker. Two queued partial changes must not overwrite one another.
pub fn saveNightLightPatch(a: std.mem.Allocator, io: Io, path: []const u8, enabled: ?bool, temperature: ?u16) !void {
    if (enabled == null and temperature == null) return;
    if (path.len == 0) return error.NoConfigPath;
    const original = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    defer a.free(original);
    const patched_enabled = if (enabled) |value| try patch(a, original, "night_light", "enabled", value) else null;
    defer if (patched_enabled) |bytes| a.free(bytes);
    const patched_temperature = if (temperature) |value|
        try patch(a, patched_enabled orelse original, "night_light", "temperature", value)
    else
        null;
    defer if (patched_temperature) |bytes| a.free(bytes);
    try writeChecked(a, io, path, patched_temperature orelse patched_enabled orelse original, original);
}

fn accentText(buf: []u8, color: [4]f32) ![]u8 {
    for (color) |component| if (!std.math.isFinite(component) or component < 0 or component > 1) return error.InvalidColor;
    return std.fmt.bufPrint(buf, "rgba({d},{d},{d},{d:.6})", .{
        @as(u8, @intFromFloat(@round(color[0] * 255))),
        @as(u8, @intFromFloat(@round(color[1] * 255))),
        @as(u8, @intFromFloat(@round(color[2] * 255))),
        color[3],
    });
}

pub fn saveAccent(allocator: std.mem.Allocator, io: Io, path: []const u8, color: [4]f32) !void {
    var buf: [64]u8 = undefined;
    try save(allocator, io, path, "theme", "accent", @as([]const u8, try accentText(&buf, color)));
}

pub fn withAccent(allocator: std.mem.Allocator, text: []const u8, color: [4]f32) ![]u8 {
    var buf: [64]u8 = undefined;
    return patch(allocator, text, "theme", "accent", @as([]const u8, try accentText(&buf, color)));
}

pub fn saveAnimations(allocator: std.mem.Allocator, io: Io, path: []const u8, comptime key: []const u8, value: anytype) !void {
    try save(allocator, io, path, "animations", key, value);
}

/// Writes the toggled effect's `enabled`; a binding that stopped following
/// `window_move` with it also gets its `preset`, so reloading reads back what
/// was running. One validated write.
pub fn saveEffect(allocator: std.mem.Allocator, io: Io, path: []const u8, cfg: effects.Config, kind: effects.Target, pinned: effects.Config.Pinned) !void {
    if (path.len == 0) return error.NoConfigPath;
    const original = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(original);
    var old = try loader.parse(allocator, original, path);
    defer old.deinit();
    const result = try patchEffect(allocator, original, cfg, kind, pinned);
    defer allocator.free(result);
    try writeValidated(allocator, io, path, result);
}

fn patchEffect(allocator: std.mem.Allocator, original: []const u8, cfg: effects.Config, kind: effects.Target, pinned: effects.Config.Pinned) ![]u8 {
    var text = try allocator.dupe(u8, original);
    errdefer allocator.free(text);
    inline for (.{ effects.Target.window_move, effects.Target.window_minimize, effects.Target.window_resize }) |target| {
        const binding = switch (target) {
            .window_move => cfg.window_move,
            .window_minimize => cfg.minimize(),
            .window_resize => cfg.resize(),
        };
        const pin = switch (target) {
            .window_move => false,
            .window_minimize => pinned.window_minimize,
            .window_resize => pinned.window_resize,
        };
        if (kind == target or pin) {
            const section = "effects." ++ @tagName(target);
            const enabled = try patch(allocator, text, section, "enabled", binding.enabled);
            allocator.free(text);
            text = enabled;
            if (pin) {
                const preset = try patch(allocator, text, section, "preset", binding.preset);
                allocator.free(text);
                text = preset;
            }
        }
    }
    return text;
}

fn save(allocator: std.mem.Allocator, io: Io, path: []const u8, comptime section: []const u8, comptime key: []const u8, value: anytype) !void {
    if (path.len == 0) return error.NoConfigPath;
    const original = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(original);
    var old = try loader.parse(allocator, original, path);
    defer old.deinit();
    const result = try patch(allocator, original, section, key, value);
    defer allocator.free(result);
    try writeChecked(allocator, io, path, result, original);
}

/// The keyboard layout lists (`input_sources.zig`) in one write, so a reload
/// never sees a layout list paired with the previous variants.
pub fn saveInputSources(allocator: std.mem.Allocator, io: Io, path: []const u8, layout: []const u8, variant: []const u8, labels: []const u8) !void {
    if (path.len == 0) return error.NoConfigPath;
    const original = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(original);
    const with_layout = try patch(allocator, original, "input", "xkb_layout", layout);
    defer allocator.free(with_layout);
    const with_variant = try patch(allocator, with_layout, "input", "xkb_variant", variant);
    defer allocator.free(with_variant);
    const result = try patch(allocator, with_variant, "input", "xkb_labels", labels);
    defer allocator.free(result);
    try writeValidated(allocator, io, path, result);
}

/// Persist missing material keys and any already-prepared legacy cleanup
/// together, using the original on-disk bytes as the concurrency check.
pub fn migrateTaskbarMaterial(a: std.mem.Allocator, io: Io, path: []const u8, original: []const u8, cleaned: ?[]const u8, cfg: *const loader.Config) !bool {
    if (cleaned == null and cfg.taskbar_material_present and cfg.taskbar_material_intensity_present) return false;
    const base = cleaned orelse original;
    const preset = if (!cfg.taskbar_material_present)
        try patch(a, base, "compositor", "taskbar_material", cfg.compositor.taskbar_material)
    else
        null;
    defer if (preset) |value| a.free(value);
    const intensity = if (!cfg.taskbar_material_intensity_present)
        try patch(a, preset orelse base, "compositor", "taskbar_material_intensity", cfg.compositor.taskbar_material_intensity)
    else
        null;
    defer if (intensity) |value| a.free(value);
    try writeChecked(a, io, path, intensity orelse preset orelse base, original);
    return true;
}

pub fn writeValidated(allocator: std.mem.Allocator, io: Io, path: []const u8, result: []const u8) !void {
    try writeChecked(allocator, io, path, result, null);
}

/// A save takes milliseconds; its temporary file never gets this old.
fn abandoned(io: Io, temporary: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, temporary, .{}) catch return false;
    return stat.mtime.durationTo(Io.Clock.real.now(io)).toSeconds() > 30;
}

pub fn writeChecked(allocator: std.mem.Allocator, io: Io, path: []const u8, result: []const u8, expected: ?[]const u8) !void {
    var checked = try loader.parse(allocator, result, path);
    defer checked.deinit();
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    const temporary = try std.fmt.allocPrint(allocator, "{s}.setting-save.tmp", .{path});
    defer allocator.free(temporary);
    const file = Io.Dir.cwd().createFile(io, temporary, .{ .exclusive = true, .permissions = stat.permissions }) catch |err| blk: {
        // One left by a process that was killed while saving.
        if (err != error.PathAlreadyExists or !abandoned(io, temporary)) return err;
        try Io.Dir.cwd().deleteFile(io, temporary);
        break :blk try Io.Dir.cwd().createFile(io, temporary, .{ .exclusive = true, .permissions = stat.permissions });
    };
    defer file.close(io);
    errdefer Io.Dir.cwd().deleteFile(io, temporary) catch {};
    try file.writeStreamingAll(io, result);
    try file.sync(io);
    // Check the read-modify-write source while holding the exclusive
    // temporary path. A concurrent Settings or Files save may have won.
    if (expected) |original| {
        const current = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
        defer allocator.free(current);
        if (!std.mem.eql(u8, current, original)) return error.ConfigChanged;
    }
    try Io.Dir.rename(.cwd(), temporary, .cwd(), path, io);
}

fn patch(allocator: std.mem.Allocator, original: []const u8, comptime section: []const u8, comptime key: []const u8, value: anytype) ![]u8 {
    const list_value = if (@TypeOf(value) == []const []const u8) try serializeStrings(allocator, value) else "";
    defer if (@TypeOf(value) == []const []const u8) allocator.free(list_value);
    const taskbar_value = if (@TypeOf(value) == loader.TaskbarItems) try value.serialize(allocator) else "";
    defer if (@TypeOf(value) == loader.TaskbarItems) allocator.free(taskbar_value);
    const field = if (@TypeOf(value) == []const []const u8)
        try std.fmt.allocPrint(allocator, key ++ " = {s}\n", .{list_value})
    else if (@TypeOf(value) == loader.TaskbarItems)
        try std.fmt.allocPrint(allocator, key ++ " = {s}\n", .{taskbar_value})
    else if (@TypeOf(value) == bool)
        try std.fmt.allocPrint(allocator, key ++ " = {}\n", .{value})
    else if (@typeInfo(@TypeOf(value)) == .@"enum")
        try std.fmt.allocPrint(allocator, key ++ " = \"{s}\"\n", .{@tagName(value)})
    else if (@TypeOf(value) == [2]f32)
        try std.fmt.allocPrint(allocator, key ++ " = [{d}, {d}]\n", .{ value[0], value[1] })
    else if (@TypeOf(value) == []const u8) blk: {
        // Plain names only: nothing that would need TOML escaping.
        if (std.mem.indexOfAny(u8, value, "\"\\\n\r") != null) return error.InvalidValue;
        break :blk try std.fmt.allocPrint(allocator, key ++ " = \"{s}\"\n", .{value});
    } else try std.fmt.allocPrint(allocator, key ++ " = {d}\n", .{value});
    defer allocator.free(field);
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var in_section = false;
    var header_end: ?usize = null;
    var replaced = false;
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, original, '\n');
    while (lines.next()) |raw| {
        const end = @min(original.len, offset + raw.len + 1);
        const left = std.mem.trimStart(u8, raw, " \t\r");
        const line = theme.stripComment(std.mem.trimEnd(u8, left, " \t\r"));
        if (std.mem.startsWith(u8, line, "[")) {
            in_section = std.mem.eql(u8, line, "[" ++ section ++ "]");
            try result.appendSlice(allocator, original[offset..end]);
            if (in_section and header_end == null) header_end = result.items.len;
            offset = end;
            continue;
        }
        const equals = std.mem.indexOfScalar(u8, line, '=');
        const matches = in_section and if (equals) |i| std.mem.eql(u8, std.mem.trim(u8, line[0..i], " \t\""), key) else false;
        if (!matches) {
            try result.appendSlice(allocator, original[offset..end]);
        } else {
            const value_end = raw.len - left.len + line.len;
            const suffix = original[offset + value_end .. end];
            if (!replaced) {
                const old_value = std.mem.trimStart(u8, line[equals.? + 1 ..], " \t");
                const value_start = value_end - old_value.len;
                try result.appendSlice(allocator, raw[0..value_start]);
                try result.appendSlice(allocator, field[(key ++ " = ").len .. field.len - 1]);
                try result.appendSlice(allocator, suffix);
                replaced = true;
            } else if (std.mem.startsWith(u8, std.mem.trimStart(u8, suffix, " \t"), "#")) {
                // Keep duplicate-key comments, without confusing a # inside a quoted value for one.
                try result.appendSlice(allocator, suffix);
            }
        }
        offset = end;
    }
    if (!replaced) {
        if (header_end) |position| {
            if (result.items[position - 1] == '\n') {
                try result.insertSlice(allocator, position, field);
            } else {
                try result.append(allocator, '\n');
                try result.appendSlice(allocator, field);
            }
        } else {
            try result.appendSlice(allocator, "\n[" ++ section ++ "]\n");
            try result.appendSlice(allocator, field);
        }
    }
    return result.toOwnedSlice(allocator);
}

test "updating an existing setting retains its position, spelling and suffix" {
    const a = std.testing.allocator;
    const original = "[input]\r\n\t\"cursor_theme\"\t=  \"before#inside\" \t# keep this comment\r\nkey_repeat_delay = 450";
    const updated = try patch(a, original, "input", "cursor_theme", @as([]const u8, "after#inside"));
    defer a.free(updated);
    try std.testing.expectEqualStrings(
        "[input]\r\n\t\"cursor_theme\"\t=  \"after#inside\" \t# keep this comment\r\nkey_repeat_delay = 450",
        updated,
    );
}

test "input changes survive parsing while preserving other settings and comments" {
    const a = std.testing.allocator;
    const original = "# user config\n[input]\n\"pointer_speed\" = -0.3 # mouse\ntap_drag = false\n[theme]\nfont = \"Example\"\n[[outputs]]\nname = \"HEADLESS-1\"\nscale = 1.5\n";
    const updated = try patch(a, original, "input", "pointer_speed", @as(f32, 0.7));
    defer a.free(updated);
    const repeated = try patch(a, updated, "input", "pointer_speed", @as(f32, 0.2));
    defer a.free(repeated);
    const touchpad = try patch(a, repeated, "input", "disable_while_typing_touchpad", false);
    defer a.free(touchpad);
    var cfg = try loader.parse(a, touchpad, "test");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(f32, 0.2), cfg.input.pointer_speed);
    try std.testing.expect(!cfg.input.disable_while_typing_touchpad);
    try std.testing.expect(!cfg.input.tap_drag);
    try std.testing.expectEqualStrings("Example", cfg.theme.font);
    try std.testing.expectEqual(@as(?f32, 1.5), cfg.outputs[0].scale);
    try std.testing.expect(std.mem.indexOf(u8, touchpad, "# mouse") != null);
}

test "input save handles missing sections and missing final newline" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "", "[input]", "[theme]\nfont = \"Example\"" }) |original| {
        const updated = try patch(a, original, "input", "key_repeat_delay", @as(u32, 650));
        defer a.free(updated);
        var cfg = try loader.parse(a, updated, "test");
        defer cfg.deinit();
        try std.testing.expectEqual(@as(u32, 650), cfg.input.key_repeat_delay);
    }
}

test "string settings save quoted and reject values needing escapes" {
    const a = std.testing.allocator;
    const result = try patch(a, "[input]\ncursor_theme = \"default\" # theme\n", "input", "cursor_theme", @as([]const u8, "phinger-cursors-light"));
    defer a.free(result);
    var parsed = try loader.parse(a, result, "test.toml");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("phinger-cursors-light", parsed.input.cursor_theme);
    try std.testing.expectError(error.InvalidValue, patch(a, "", "input", "cursor_theme", @as([]const u8, "bad\"name")));
}

test "touchpad speed persists independently of mouse speed" {
    const a = std.testing.allocator;
    const updated = try patch(a, "[input]\npointer_speed = 0.7\n", "input", "pointer_speed_touchpad", @as(f32, -0.6));
    defer a.free(updated);
    var cfg = try loader.parse(a, updated, "test");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(f32, 0.7), cfg.input.pointer_speed);
    try std.testing.expectEqual(@as(f32, -0.6), cfg.input.pointer_speed_touchpad);
}

test "compositor dark_mode saves beside other compositor keys and matching key names in other sections" {
    const a = std.testing.allocator;
    const original = "[input]\ntap_drag = false\n[compositor]\nwindow_gap = 12\ndark_mode = false # apps\n";
    const updated = try patch(a, original, "compositor", "dark_mode", true);
    defer a.free(updated);
    var cfg = try loader.parse(a, updated, "test");
    defer cfg.deinit();
    try std.testing.expect(cfg.compositor.dark_mode);
    try std.testing.expectEqual(@as(u32, 12), cfg.compositor.windowGap());
    try std.testing.expect(!cfg.input.tap_drag);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, updated, "dark_mode"));
    try std.testing.expect(std.mem.indexOf(u8, updated, "# apps") != null);

    for ([_][]const u8{ "", "[input]\nnatural_scroll = false" }) |bare| {
        const added = try patch(a, bare, "compositor", "dark_mode", true);
        defer a.free(added);
        var added_cfg = try loader.parse(a, added, "test");
        defer added_cfg.deinit();
        try std.testing.expect(added_cfg.compositor.dark_mode);
    }
}

test "global Xwayland factor persists without changing display scale or native policy" {
    const a = std.testing.allocator;
    const original = "[compositor]\nxwayland_native_scaling = true\nxwayland_scale = 0 # render density\n[[outputs]]\nname = \"DP-1\"\nscale = 1.5\n";
    for ([_]f64{ 0, 1, 1.1, 1.5, 1.9, 2, 3.7, 4 }) |factor| {
        const updated = try patch(a, original, "compositor", "xwayland_scale", factor);
        defer a.free(updated);
        var cfg = try loader.parse(a, updated, "test");
        defer cfg.deinit();
        try std.testing.expectEqual(factor, cfg.compositor.xwayland_scale);
        try std.testing.expect(cfg.compositor.xwayland_native_scaling);
        try std.testing.expectEqual(@as(?f32, 1.5), cfg.outputs[0].scale);
        try std.testing.expect(std.mem.indexOf(u8, updated, "# render density") != null);
    }
    for ([_][]const u8{ "-1", "5", "0.5", "nan", "inf" }) |invalid| {
        const config = try std.fmt.allocPrint(a, "[compositor]\nxwayland_scale = {s}\n", .{invalid});
        defer a.free(config);
        try std.testing.expectError(error.InvalidConfig, loader.parse(a, config, "invalid"));
    }
}

test "taskbar item order and visibility save without changing other settings" {
    const a = std.testing.allocator;
    const original = "[compositor]\nwindow_gap = 12 # keep\n";
    var items: loader.TaskbarItems = .{};
    items.move(3, false);
    items.visible[0] = false;
    const updated = try patch(a, original, "compositor", "taskbar_items", items);
    defer a.free(updated);
    var cfg = try loader.parse(a, updated, "test");
    defer cfg.deinit();
    try std.testing.expectEqualDeep(items, cfg.compositor.taskbar_items);
    try std.testing.expectEqual(@as(u32, 12), cfg.compositor.windowGap());
    try std.testing.expect(std.mem.indexOf(u8, updated, "# keep") != null);
}

test "animations settings save and preserve other settings" {
    const a = std.testing.allocator;
    const anim = @import("ui").anim;
    const original = "[compositor]\nwindow_gap = 8\n[animations]\nenabled = true\nspeed = 1.0\nreduced_motion = \"auto\"\n";
    const patched1 = try patch(a, original, "animations", "enabled", false);
    defer a.free(patched1);
    const patched2 = try patch(a, patched1, "animations", "speed", @as(f32, 1.5));
    defer a.free(patched2);
    const patched3 = try patch(a, patched2, "animations", "reduced_motion", anim.ReducedMotion.on);
    defer a.free(patched3);
    var cfg = try loader.parse(a, patched3, "test");
    defer cfg.deinit();
    try std.testing.expect(!cfg.animations.enabled);
    try std.testing.expectEqual(@as(f32, 1.5), cfg.animations.speed);
    try std.testing.expectEqual(anim.ReducedMotion.on, cfg.animations.reduced_motion);
    try std.testing.expectEqual(@as(u32, 8), cfg.compositor.windowGap());
}

test "window switching modes persist without replacing unrelated configuration" {
    const allocator = std.testing.allocator;
    const FocusZoom = @import("types.zig").FocusZoom;
    const original = "[compositor]\nfocus_zoom = \"boost\" # switching\nwindow_gap = 12\n[input]\npan_speed = 2\n";
    for ([_]FocusZoom{ .keep, .boost, .camera }) |mode| {
        const updated = try patch(allocator, original, "compositor", "focus_zoom", mode);
        defer allocator.free(updated);
        var cfg = try loader.parse(allocator, updated, "test");
        defer cfg.deinit();
        try std.testing.expectEqual(mode, cfg.compositor.focus_zoom);
        try std.testing.expectEqual(@as(u32, 12), cfg.compositor.windowGap());
        try std.testing.expect(std.mem.indexOf(u8, updated, "# switching") != null);
    }
    try std.testing.expectError(error.InvalidConfig, loader.parse(allocator, "[compositor]\nfocus_zoom = \"unknown\"\n", "test"));
}

fn serializeStrings(a: std.mem.Allocator, values: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '[');
    for (values, 0..) |value, i| {
        if (i != 0) try out.appendSlice(a, ", ");
        try out.append(a, '"');
        for (value) |char| switch (char) {
            '"', '\\' => {
                try out.append(a, '\\');
                try out.append(a, char);
            },
            0...31, 127 => return error.InvalidValue,
            else => try out.append(a, char),
        };
        try out.append(a, '"');
    }
    try out.append(a, ']');
    return out.toOwnedSlice(a);
}

test "app list saves escaped identities and preserves unrelated settings" {
    const a = std.testing.allocator;
    const apps: []const []const u8 = &.{ "kitty", "app\\path", "app\"name" };
    const updated = try patch(a, "# keep\n[compositor]\nfocus_follows_mouse = true\n", "compositor", "floating_apps", apps);
    defer a.free(updated);
    var cfg = try loader.parse(a, updated, "test");
    defer cfg.deinit();
    try std.testing.expect(cfg.compositor.focus_follows_mouse);
    try std.testing.expectEqual(@as(usize, 3), cfg.compositor.floating_apps.len);
    for (apps, cfg.compositor.floating_apps) |want, got| try std.testing.expectEqualStrings(want, got);
    const cleared = try patch(a, updated, "compositor", "floating_apps", @as([]const []const u8, &.{}));
    defer a.free(cleared);
    var empty = try loader.parse(a, cleared, "test");
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.compositor.floating_apps.len);
}

test "region preferences preserve unrelated settings and reject invalid weekdays" {
    const a = std.testing.allocator;
    const original = "# keep\n[input]\ntap_drag = false\n[region]\nfirst_day_of_week = \"sunday\" # calendar\n";
    const day = try patch(a, original, "region", "first_day_of_week", @as(@FieldType(loader.RegionConfig, "first_day_of_week"), .monday));
    defer a.free(day);
    const result = try patch(a, day, "region", "clock_24h", true);
    defer a.free(result);
    const zone = try patch(a, result, "region", "timezone", @as([]const u8, "Pacific/Auckland"));
    defer a.free(zone);
    const language = try patch(a, zone, "region", "language", @as([]const u8, "C.utf8"));
    defer a.free(language);
    const formats = try patch(a, language, "region", "formats", @as([]const u8, "en_NZ.utf8"));
    defer a.free(formats);
    var cfg = try loader.parse(a, formats, "test");
    defer cfg.deinit();
    try std.testing.expect(!cfg.region.clock_show_seconds);
    try std.testing.expect(cfg.region.clock_show_day);
    try std.testing.expectEqual(.below, cfg.region.clock_date_position);
    const seconds = try patch(a, formats, "region", "clock_show_seconds", true);
    defer a.free(seconds);
    const no_day = try patch(a, seconds, "region", "clock_show_day", false);
    defer a.free(no_day);
    const beside = try patch(a, no_day, "region", "clock_date_position", @as(@FieldType(loader.RegionConfig, "clock_date_position"), .beside));
    defer a.free(beside);
    var clock = try loader.parse(a, beside, "test");
    defer clock.deinit();
    try std.testing.expect(clock.region.clock_show_seconds);
    try std.testing.expect(!clock.region.clock_show_day);
    try std.testing.expectEqual(.beside, clock.region.clock_date_position);
    try std.testing.expectEqualStrings("%H:%M:%S", clock.region.taskbarTimeFormat());
    clock.region.clock_24h = false;
    try std.testing.expectEqualStrings("%l:%M:%S %p", clock.region.taskbarTimeFormat());
    try std.testing.expectEqualStrings("%l:%M %p", clock.region.timeFormat());
    clock.region.clock_show_seconds = false;
    try std.testing.expectEqualStrings("%l:%M %p", clock.region.taskbarTimeFormat());
    try std.testing.expectEqualStrings("Pacific/Auckland", cfg.region.timezone);
    try std.testing.expectEqualStrings("C.utf8", cfg.region.language);
    try std.testing.expectEqualStrings("en_NZ.utf8", cfg.region.formats);
    try std.testing.expect(cfg.region.clock_24h);
    try std.testing.expectEqual(.monday, cfg.region.first_day_of_week);
    try std.testing.expect(!cfg.input.tap_drag);
    try std.testing.expect(std.mem.indexOf(u8, result, "# calendar") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result, "first_day_of_week"));
    try std.testing.expectError(error.InvalidConfig, loader.parse(a, "[region]\nfirst_day_of_week = \"funday\"\n", "invalid"));
    try std.testing.expectError(error.InvalidConfig, loader.parse(a, "[region]\nclock_24h = \"yes\"\n", "invalid"));
    try std.testing.expectError(error.InvalidConfig, loader.parse(a, "[region]\nclock_show_seconds = 1\n", "invalid"));
    try std.testing.expectError(error.InvalidConfig, loader.parse(a, "[region]\nclock_show_day = \"yes\"\n", "invalid"));
}

test "effect toggles are independent and read back as they were running" {
    const a = std.testing.allocator;
    const original = "[effects.window_move]\nenabled = true # trails\npreset = \"calm\"\n[effects.presets.calm]\ntype = \"flame_ribbon\"\nopacity = 0.5\n";
    var cfg = try loader.parse(a, original, "test");
    defer cfg.deinit();
    // Minimizing and resizing follow window_move, preset included, until a toggle is touched.
    try std.testing.expect(cfg.effects.minimize().enabled and cfg.effects.resize().enabled);
    const pinned = cfg.effects.setEnabled(.window_move, false);
    try std.testing.expect(pinned.window_minimize and pinned.window_resize);
    try std.testing.expect(!cfg.effects.window_move.enabled and cfg.effects.minimize().enabled and cfg.effects.resize().enabled);
    const text = try patchEffect(a, original, cfg.effects, .window_move, pinned);
    defer a.free(text);
    var reloaded = try loader.parse(a, text, "test");
    defer reloaded.deinit();
    try std.testing.expect(!reloaded.effects.window_move.enabled and reloaded.effects.minimize().enabled and reloaded.effects.resize().enabled);
    try std.testing.expectEqualStrings("calm", reloaded.effects.minimize().preset);
    try std.testing.expect(std.mem.indexOf(u8, text, "# trails") != null);

    // A binding that already follows nothing is only touched for `enabled`.
    var fresh = try loader.parse(a, "", "test");
    defer fresh.deinit();
    try std.testing.expect(!fresh.effects.window_move.enabled and !fresh.effects.minimize().enabled and !fresh.effects.resize().enabled);
    const resize_only = fresh.effects.setEnabled(.window_resize, true);
    try std.testing.expect(resize_only.window_resize and !resize_only.window_minimize);
    const only = try patchEffect(a, "", fresh.effects, .window_resize, resize_only);
    defer a.free(only);
    try std.testing.expect(std.mem.indexOf(u8, only, "window_move") == null and std.mem.indexOf(u8, only, "window_minimize") == null);
    var only_cfg = try loader.parse(a, only, "test");
    defer only_cfg.deinit();
    try std.testing.expect(!only_cfg.effects.window_move.enabled and !only_cfg.effects.minimize().enabled and only_cfg.effects.resize().enabled);
}

test "Files auto folder sizes saves to a new and an existing configuration" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &root);
    const path = try std.fs.path.join(a, &.{ root[0..len], "settings/config.toml" });
    defer a.free(path);
    try saveFilesAutoFolderSizes(a, io, path, true);
    try saveCompositor(a, io, path, "files_folders_first", false);
    try saveFilesAutoFolderSizes(a, io, path, false);
    const contents = try tmp.dir.readFileAlloc(io, "settings/config.toml", a, .limited(4096));
    defer a.free(contents);
    var cfg = try loader.parse(a, contents, path);
    defer cfg.deinit();
    try std.testing.expect(!cfg.compositor.files_auto_folder_sizes);
    try std.testing.expect(!cfg.compositor.files_folders_first);
    try std.testing.expect(cfg.compositor.files_single_click_open);
}

test "interactive screenshot disk preference defaults on and survives a save and reload" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    const config_path = try std.fs.path.join(a, &.{ path, "config.toml" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "[compositor]\nfiles_folders_first = false\n" });
    var default_cfg = try loader.parse(a, "[compositor]\n", "test");
    defer default_cfg.deinit();
    try std.testing.expect(default_cfg.compositor.screenshot_save_to_disk);
    for ([_]bool{ false, true }) |enabled| {
        try saveCompositor(a, io, config_path, "screenshot_save_to_disk", enabled);
        const bytes = try tmp.dir.readFileAlloc(io, "config.toml", a, .limited(4096));
        defer a.free(bytes);
        var cfg = try loader.parse(a, bytes, config_path);
        defer cfg.deinit();
        try std.testing.expectEqual(enabled, cfg.compositor.screenshot_save_to_disk);
        try std.testing.expect(!cfg.compositor.files_folders_first);
    }
}

test "desktop visibility saves independently and survives reloading the config" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "[desktop]\nenabled = true\n\n[compositor]\nfiles_folders_first = false\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = original });
    const path = try tmp.dir.realPathFileAlloc(io, "config.toml", a);
    defer a.free(path);
    inline for (.{ "show_home", "show_trash", "show_home" }, .{ false, false, true }, .{ true, false, false }) |key, on, other_on| {
        try saveDesktop(a, io, path, key, on);
        const contents = try tmp.dir.readFileAlloc(io, "config.toml", a, .limited(4096));
        defer a.free(contents);
        var reloaded = try loader.parse(a, contents, path);
        defer reloaded.deinit();
        try std.testing.expect(loader.desktopEnabled(&reloaded));
        try std.testing.expect(!reloaded.compositor.files_folders_first);
        try std.testing.expectEqual(on, @field(reloaded.desktop, key));
        const other_key = comptime if (std.mem.eql(u8, key, "show_home")) "show_trash" else "show_home";
        try std.testing.expectEqual(other_on, @field(reloaded.desktop, other_key));
    }
}

test "setting saves leave a concurrently updated configuration intact" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "[compositor]\nfiles_folders_first = false\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "config.toml", a);
    defer a.free(path);
    try std.testing.expectError(error.ConfigChanged, writeChecked(a, io, path, "[compositor]\nfiles_auto_folder_sizes = true\n", ""));
    const contents = try tmp.dir.readFileAlloc(io, "config.toml", a, .limited(4096));
    defer a.free(contents);
    try std.testing.expectEqualStrings("[compositor]\nfiles_folders_first = false\n", contents);
    try saveFilesAutoFolderSizes(a, io, path, true);
}

test "queued Night Light patches preserve fields set by the preceding save" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "[night_light]\nenabled = false # retain\ntemperature = 3500\nschedule = \"always\"\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = original });
    const path = try tmp.dir.realPathFileAlloc(io, "config.toml", a);
    defer a.free(path);
    try saveNightLightPatch(a, io, path, true, null);
    try saveNightLightPatch(a, io, path, null, 4100);
    const current = try tmp.dir.readFileAlloc(io, "config.toml", a, .limited(4096));
    defer a.free(current);
    try std.testing.expectEqualStrings(
        "[night_light]\nenabled = true # retain\ntemperature = 4100\nschedule = \"always\"\n",
        current,
    );
}

test "Secret Service preference defaults on and persists independently" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "[storage]\nautomount_removable = false\n# retain this comment\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = original });
    const path = try tmp.dir.realPathFileAlloc(io, "config.toml", a);
    defer a.free(path);
    var initial = try loader.parse(a, original, path);
    defer initial.deinit();
    try std.testing.expect(initial.secret_service_enabled);
    try std.testing.expect(!initial.secret_service_login_unlock);
    for ([_]bool{ false, true }) |enabled| {
        try saveSecretService(a, io, path, enabled);
        const contents = try tmp.dir.readFileAlloc(io, "config.toml", a, .limited(4096));
        defer a.free(contents);
        try std.testing.expect(std.mem.indexOf(u8, contents, original) != null);
        var reloaded = try loader.parse(a, contents, path);
        defer reloaded.deinit();
        try std.testing.expectEqual(enabled, reloaded.secret_service_enabled);
        try std.testing.expect(!reloaded.secret_service_login_unlock);
        try std.testing.expect(!reloaded.automount_removable);
    }
    try std.testing.expectError(error.InvalidConfig, loader.parse(a, "[services]\nsecret_service_enabled = maybe\n", path));
}

test "login unlock preference defaults off and persists independently of service startup" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "[services]\nsecret_service_enabled = false # keep\n[storage]\nautomount_removable = false\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = original });
    const path = try tmp.dir.realPathFileAlloc(io, "config.toml", a);
    defer a.free(path);

    for ([_]bool{ true, false, true }) |enabled| {
        try saveSecretServiceLoginUnlock(a, io, path, enabled);
        const contents = try tmp.dir.readFileAlloc(io, "config.toml", a, .limited(4096));
        defer a.free(contents);
        try std.testing.expect(std.mem.indexOf(u8, contents, "secret_service_enabled = false # keep") != null);
        var reloaded = try loader.parse(a, contents, path);
        defer reloaded.deinit();
        try std.testing.expectEqual(enabled, reloaded.secret_service_login_unlock);
        try std.testing.expect(!reloaded.secret_service_enabled);
        try std.testing.expect(!reloaded.automount_removable);
    }
    try saveSecretService(a, io, path, true);
    const contents = try tmp.dir.readFileAlloc(io, "config.toml", a, .limited(4096));
    defer a.free(contents);
    var reloaded = try loader.parse(a, contents, path);
    defer reloaded.deinit();
    try std.testing.expect(reloaded.secret_service_enabled);
    try std.testing.expect(reloaded.secret_service_login_unlock);
    try std.testing.expectError(error.InvalidConfig, loader.parse(a, "[services]\nsecret_service_login_unlock = maybe\n", path));
}

/// The text a save would write, for a preview nobody saves.
pub fn withCompositor(a: std.mem.Allocator, text: []const u8, comptime key: []const u8, value: @FieldType(loader.CompositorConfig, key)) ![]u8 {
    if (@typeInfo(@TypeOf(value)) == .optional) return patch(a, text, "compositor", key, value orelse return error.InvalidValue);
    return patch(a, text, "compositor", key, value);
}

pub fn withNightLight(a: std.mem.Allocator, text: []const u8, comptime key: []const u8, value: @FieldType(loader.NightLightConfig, key)) ![]u8 {
    return patch(a, text, "night_light", key, value);
}
