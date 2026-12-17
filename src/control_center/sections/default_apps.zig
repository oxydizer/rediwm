const Server = @import("../../Server.zig");
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const i18n = @import("i18n");
const std = @import("std");
const panel = @import("../panel.zig");
const ui = @import("ui");
const defaults = @import("../../config_runtime/default_apps.zig");
const W = ui.layout.Widget;
const gpa = @import("../../main.zig").gpa;

pub const Section = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    root: W = undefined,
    values: [2][]const []const u8 = .{ &.{}, &.{} },
    message: []const u8 = "",
};
pub fn build(section: *Section, cc: *panel.ControlCenter) void {
    _ = section.arena.reset(.retain_capacity);
    section.values = .{ &.{}, &.{} };
    section.root = tree(section, cc, section.arena.allocator()) catch panel.outOfMemory();
}
fn tree(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    const snapshot = cc.server.start_menu_catalog.retainSnapshot();
    defer snapshot.release();
    const children = try a.alloc(W, 4);
    children[0] = panel.sectionTitle(i18n.tr("Default applications"));
    inline for (.{ defaults.Kind.file_manager, defaults.Kind.terminal }, 0..) |kind, index| {
        var labels: std.ArrayList([]const u8) = .empty;
        var values: std.ArrayList([]const u8) = .empty;
        try labels.append(a, if (kind == .file_manager) i18n.tr("RediWM Files (built-in)") else i18n.tr("Automatic ($TERMINAL / RediTerm)"));
        try values.append(a, "");
        const selected = if (kind == .file_manager) cc.server.config.compositor.default_file_manager else cc.server.config.compositor.default_terminal;
        var selected_index: usize = 0;
        for (snapshot.entries) |entry| {
            if (!defaults.matches(entry, kind)) continue;
            try labels.append(a, try a.dupe(u8, entry.name));
            try values.append(a, try a.dupe(u8, entry.id));
            if (std.mem.eql(u8, entry.id, selected)) selected_index = values.items.len - 1;
        }
        if (selected.len > 0 and selected_index == 0) {
            try labels.append(a, try i18n.allocPrint(a, i18n.tr("Unavailable: {name}"), .{ .name = selected }));
            try values.append(a, try a.dupe(u8, selected));
            selected_index = values.items.len - 1;
        }
        section.values[index] = values.items;
        children[index + 1] = try panel.allocatedRow(a, if (kind == .file_manager) i18n.tr("File Manager") else i18n.tr("Terminal"), .{
            .name = "default_" ++ @tagName(kind),
            .kind = .{ .select = .{ .labels = labels.items, .selected = selected_index, .notify_on_reselect = kind == .file_manager, .owner = cc, .on_change = if (kind == .file_manager) fileChanged else terminalChanged } },
        });
    }
    children[3] = panel.description(if (section.message.len > 0) section.message else i18n.tr("Used for desktop folders, app shortcuts and apps that run in a terminal."));
    return panel.card(children);
}
fn save(owner: ?*anyopaque, comptime kind: defaults.Kind, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const server = cc.server;
    const values = cc.default_apps.values[@intFromEnum(kind)];
    if (index >= values.len) return;
    const value = values[index];
    const key = "default_" ++ @tagName(kind);
    const Completion = struct {
        fn done(target: *Server, saved: []const u8, result: anyerror!void) void {
            result catch |err| {
                std.log.warn("could not save default application: {}", .{err});
                appSaveMessage(target, i18n.tr("Could not save the default application."));
                return;
            };
            @field(target.config.compositor, key) = target.config.arena.allocator().dupe(u8, saved) catch return;
            if (comptime kind == .file_manager) {
                save_jobs.queue(target, associationWorker, .{saved}, .{ .path = ".", .done = associationSaved }) catch |err|
                    associationSaved(target, err);
            } else {
                appSaveMessage(target, i18n.tr("Saved. Your choice applies immediately."));
            }
        }
    };
    save_jobs.queueWith(server, @import("config").setting_save.saveCompositor, .{ key, value }, .{}, value, Completion.done) catch |err|
        Completion.done(server, value, err);
}
extern fn g_desktop_app_info_new(id: [*:0]const u8) ?*anyopaque;
extern fn g_app_info_set_as_default_for_type(app: *anyopaque, content_type: [*:0]const u8, err: ?*?*anyopaque) c_int;
extern fn g_app_info_reset_type_associations(content_type: [*:0]const u8) void;
extern fn g_object_unref(object: *anyopaque) void;

fn setDirectoryDefault(id: []const u8) !void {
    const terminated = try gpa.dupeSentinel(u8, if (id.len == 0) "rediwm-files.desktop" else id, 0);
    defer gpa.free(terminated);
    const app = g_desktop_app_info_new(terminated) orelse return error.ApplicationUnavailable;
    defer g_object_unref(app);
    if (g_app_info_set_as_default_for_type(app, "inode/directory", null) == 0) return error.AssociationFailed;
    // GIO checks the file: scheme before the path's MIME type. An old file
    // manager registered here overrides inode/directory (and regular files).
    // Let local URIs resolve through their individual MIME associations.
    g_app_info_reset_type_associations("x-scheme-handler/file");
}

fn fileChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    save(owner, .file_manager, index);
}
fn terminalChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    save(owner, .terminal, index);
}

fn appSaveMessage(server: *Server, message: []const u8) void {
    if (server.input.open_control_center) |cc| {
        cc.default_apps.message = message;
        cc.refresh();
    }
}

fn associationWorker(_: std.mem.Allocator, _: std.Io, _: []const u8, id: []const u8) !void {
    try setDirectoryDefault(id);
}

fn associationSaved(server: *Server, result: anyerror!void) void {
    appSaveMessage(server, if (result) |_| i18n.tr("Saved. Your choice applies immediately.") else |_| i18n.tr("Saved for RediWM, but could not update the system folder association."));
}
