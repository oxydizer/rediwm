//! The native GTK 3 Wayland backend reads the GNOME window-button key directly.
//! The GTK Settings portal exports the same key for GTK apps using the portal.
//! Change it only in the primary login session, on the app settings worker.
const std = @import("std");

extern fn g_settings_schema_source_get_default() ?*anyopaque;
extern fn g_settings_schema_source_lookup(*anyopaque, [*:0]const u8, c_int) ?*anyopaque;
extern fn g_settings_schema_has_key(*anyopaque, [*:0]const u8) c_int;
extern fn g_settings_schema_unref(*anyopaque) void;
extern fn g_settings_new_full(*anyopaque, ?*anyopaque, ?[*:0]const u8) *anyopaque;
extern fn g_settings_is_writable(*anyopaque, [*:0]const u8) c_int;
extern fn g_settings_get_string(*anyopaque, [*:0]const u8) [*:0]u8;
extern fn g_settings_get_user_value(*anyopaque, [*:0]const u8) ?*anyopaque;
extern fn g_settings_set_string(*anyopaque, [*:0]const u8, [*:0]const u8) c_int;
extern fn g_settings_reset(*anyopaque, [*:0]const u8) void;
extern fn g_settings_sync() void;
extern fn g_variant_get_string(*anyopaque, ?*usize) [*:0]const u8;
extern fn g_variant_unref(*anyopaque) void;
extern fn g_object_unref(*anyopaque) void;
extern fn g_free(?*anyopaque) void;

const schema_id = "org.gnome.desktop.wm.preferences";
const key = "button-layout";
const close_only = ":close";
const backup_name = "rediwm/gtk-window-controls.backup";
const max_backup = 4097;

pub fn apply(io: std.Io, config_home: []const u8, border: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ config_home, backup_name });
    const dir = std.Io.Dir.cwd();
    const backup = dir.readFileAlloc(io, path, a, .limited(max_backup)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (!border and backup == null) return;

    const source = g_settings_schema_source_get_default() orelse return;
    const schema = g_settings_schema_source_lookup(source, schema_id, 1) orelse return;
    defer g_settings_schema_unref(schema);
    if (g_settings_schema_has_key(schema, key) == 0) return;
    const settings = g_settings_new_full(schema, null, null);
    defer g_object_unref(settings);
    const current = g_settings_get_string(settings, key);
    defer g_free(current);
    const effective_close_only = std.mem.eql(u8, std.mem.span(current), close_only);
    const user_value = g_settings_get_user_value(settings, key);
    defer if (user_value) |value| g_variant_unref(value);
    const user_text = if (user_value) |value| std.mem.span(g_variant_get_string(value, null)) else null;
    const owns_value = effective_close_only and if (user_text) |text| std.mem.eql(u8, text, close_only) else false;

    if (backup) |bytes| {
        // Don't restore over changes made by the user or another desktop.
        if (!owns_value) return dir.deleteFile(io, path);
        if (border) return;
        if (g_settings_is_writable(settings, key) == 0) return error.ButtonLayoutLocked;
        if (std.mem.eql(u8, bytes, "0")) {
            g_settings_reset(settings, key);
        } else {
            if (bytes.len == 0 or bytes[0] != '1' or std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes[1..]))
                return error.InvalidButtonLayoutBackup;
            const previous = try a.dupeSentinel(u8, bytes[1..], 0);
            if (g_settings_set_string(settings, key, previous) == 0) return error.ButtonLayoutWriteFailed;
        }
        g_settings_sync();
        try dir.deleteFile(io, path);
        return;
    }
    if (effective_close_only or g_settings_is_writable(settings, key) == 0) return;
    if (user_text) |text| if (text.len >= max_backup) return error.ButtonLayoutTooLong;

    // Save the old user override first. A missing override must reset to the
    // schema default, not write an explicit copy of today's default.
    const saved = if (user_text) |text| try std.fmt.allocPrint(a, "1{s}", .{text}) else "0";
    var file = try dir.createFileAtomic(io, path, .{ .make_path = true, .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, saved);
    try file.file.sync(io);
    try file.link(io);
    if (g_settings_set_string(settings, key, close_only) == 0) return error.ButtonLayoutWriteFailed;
    g_settings_sync();
}
