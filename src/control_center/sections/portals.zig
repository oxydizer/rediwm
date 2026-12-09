const i18n = @import("i18n");
const std = @import("std");
const panel = @import("../panel.zig");
const ui = @import("ui");
const config = @import("config").portals;
const W = ui.layout.Widget;
const gpa = @import("../../main.zig").gpa;
pub const Section = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    root: W = undefined,
    message: []const u8 = "",
};
fn row(cc: *panel.ControlCenter, a: std.mem.Allocator, title: []const u8, name: []const u8, labels: []const []const u8, values: []const []const u8, selected: []const u8, callback: *const fn (?*anyopaque, usize, usize) void) !W {
    var index: usize = values.len;
    for (values, 0..) |value, i| if (std.mem.eql(u8, value, selected)) {
        index = i;
    };
    const options = try a.alloc([]const u8, labels.len + @as(usize, if (index == values.len) 1 else 0));
    @memcpy(options[0..labels.len], labels);
    if (index == values.len) options[index] = i18n.allocPrint(a, i18n.tr("Custom ({name})"), .{ .name = selected }) catch i18n.tr("Custom");
    return panel.allocatedRow(a, title, .{
        .name = name,
        .kind = .{ .select = .{ .labels = options, .selected = index, .owner = cc, .on_change = callback } },
    });
}
const default_values = [_][]const u8{ "gtk", "kde", "rediwm;gtk" };
const file_values = [_][]const u8{ "rediwm;gtk", "gtk", "kde", "*" };
pub fn build(section: *Section, cc: *panel.ControlCenter) void {
    _ = section.arena.reset(.retain_capacity);
    section.root = tree(section, cc, section.arena.allocator()) catch panel.outOfMemory();
}
fn tree(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    const content = config.load(a, cc.server.io, cc.server.environ) catch config.defaults;
    return panel.card(try a.dupe(W, &.{
        panel.sectionTitle(i18n.tr("Desktop portals")),
        panel.description(i18n.tr("Choose the services apps use for desktop dialogs. The selected backend must be installed.")),
        try row(cc, a, i18n.tr("Default backend"), "portal_default", &.{ "GTK", "KDE", "RediWM + GTK" }, &default_values, config.get(content, "default") orelse "gtk", defaultChanged),
        try row(cc, a, i18n.tr("File dialogs"), "portal_file_chooser", &.{ "RediWM", "GTK", "KDE", "Any available" }, &file_values, config.get(content, config.chooser_key) orelse config.get(content, "default") orelse "gtk", fileChanged),
        panel.description(if (section.message.len > 0) section.message else i18n.tr("Changes apply next time you sign in.")),
    }));
}
fn save(owner: ?*anyopaque, key: []const u8, value: []const u8) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    config.save(cc.server.io, cc.server.environ, key, value) catch {
        cc.portals.message = i18n.tr("Could not save portal preferences. Check your configuration directory.");
        cc.refresh();
        return;
    };
    cc.portals.message = i18n.tr("Saved. Changes apply next time you sign in.");
    cc.refresh();
}
fn defaultChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index < default_values.len) save(owner, "default", default_values[index]);
}
fn fileChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index < file_values.len) save(owner, config.chooser_key, file_values[index]);
}
