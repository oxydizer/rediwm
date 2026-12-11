//! Appearance dock callbacks.

const std = @import("std");
const layout = @import("ui").layout;
const Widget = layout.Widget;
const main = @import("../../main.zig");
const setting_save = @import("config").setting_save;
const loader = @import("config").loader;
const dock_mod = @import("../../Dock.zig");
const px_dock_height = @import("appearance.zig").px_dock_height;
const px_dock_hover_zoom = @import("appearance.zig").px_dock_hover_zoom;
const px_dock_opacity = @import("appearance.zig").px_dock_opacity;
const Section = @import("appearance.zig").Section;

pub fn section(owner: ?*anyopaque) *Section {
    return @ptrCast(@alignCast(owner.?));
}

pub fn onDockChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const server = section(owner).cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dock_enabled", on) catch |err| {
        std.log.warn("could not save dock: {}", .{err});
        section(owner).dock_children[1].kind.toggle.on = server.config.compositor.dock_enabled;
        section(owner).dock_children[1].markDirty();
        return;
    };
    const reserved = dock_mod.reserves(&server.config.compositor);
    server.config.compositor.dock_enabled = on;
    if (reserved or dock_mod.reserves(&server.config.compositor)) server.applyTaskbarPosition();
    server.scheduleFrames();
}

pub fn onDockAutoHideChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dock_auto_hide", on) catch |err| {
        std.log.warn("could not save dock auto-hide: {}", .{err});
        self.dock_auto_hide_children[1].kind.toggle.on = server.config.compositor.dock_auto_hide;
        self.dock_auto_hide_children[1].markDirty();
        return;
    };
    const reserved = dock_mod.reserves(&server.config.compositor);
    server.config.compositor.dock_auto_hide = on;
    // A docked dock keeps windows out of its strip; one that hides does not.
    if (reserved or dock_mod.reserves(&server.config.compositor)) server.applyTaskbarPosition();
    if (server.input.window_menu.dock != null) server.input.window_menu.close();
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| output.dock.invalidate();
    // A parked dock schedules no frame of its own.
    server.scheduleFrames();
}

/// The slider is 0-100 %. At 0 the dock is only its icons over the glass.
pub fn onDockOpacityChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self = section(owner);
    const server = self.cc.server;
    const opacity = std.math.clamp(@round(value), 0, 100) / 100;
    if (server.config.compositor.dock_opacity) |current| if (current == opacity) return;
    server.config.compositor.dock_opacity = opacity;
    self.px[px_dock_opacity].header_children[1].kind.text.content = std.fmt.bufPrint(&self.px[px_dock_opacity].value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(opacity * 100)))}) catch "?";
    self.px[px_dock_opacity].header_children[1].markDirty();
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| output.dock.invalidate();
    server.scheduleFrames();
    if (@import("../slider_live.zig").hold(self.cc, "dock_opacity")) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dock_opacity", opacity) catch |err| {
        std.log.warn("could not save dock_opacity: {}", .{err});
    };
}

pub fn onDockActiveHighlightChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dock_active_highlight", on) catch |err| {
        std.log.warn("could not save dock active highlight: {}", .{err});
        self.dock_active_children[1].kind.toggle.on = server.config.compositor.dock_active_highlight;
        self.dock_active_children[1].markDirty();
        return;
    };
    server.config.compositor.dock_active_highlight = on;
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| output.dock.invalidate();
    server.scheduleFrames();
}

pub fn onDockShowTrashChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dock_show_trash", on) catch |err| {
        std.log.warn("could not save dock_show_trash: {}", .{err});
        self.dock_trash_children[1].kind.toggle.on = server.config.compositor.dock_show_trash;
        self.dock_trash_children[1].markDirty();
        return;
    };
    server.config.compositor.dock_show_trash = on;
    if (server.input.window_menu.dock != null) server.input.window_menu.close();
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| output.dock.invalidate();
    server.scheduleFrames();
}

pub fn onDockPositionChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index >= 4) return;
    const self = section(owner);
    const server = self.cc.server;
    const position: @TypeOf(server.config.compositor.dock_position) = @enumFromInt(index);
    if (position == server.config.compositor.dock_position) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dock_position", position) catch |err| {
        std.log.warn("could not save dock position: {}", .{err});
        self.dock_position_children[1].kind.segmented.selected = @intFromEnum(server.config.compositor.dock_position);
        self.dock_position_children[1].markDirty();
        return;
    };
    const reserved = dock_mod.reserves(&server.config.compositor);
    server.config.compositor.dock_position = position;
    if (reserved) server.applyTaskbarPosition();
    if (server.input.window_menu.dock != null) server.input.window_menu.close();
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| output.dock.invalidate();
    server.scheduleFrames();
}

pub fn onDockHeightChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self = section(owner);
    const server = self.cc.server;
    const height: u32 = @intFromFloat(std.math.clamp(@round(value), @as(f32, @floatFromInt(loader.dock_height_min)), @as(f32, @floatFromInt(loader.dock_height_max))));
    if (height == server.config.compositor.dock_height) return;
    const dragging = @import("../slider_live.zig").hold(self.cc, "dock_height");
    if (!dragging) setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dock_height", height) catch |err| {
        std.log.warn("could not save dock height: {}", .{err});
        self.px[px_dock_height].header_children[0].kind.slider.value = @floatFromInt(server.config.compositor.dock_height);
        self.px[px_dock_height].header_children[0].markDirty();
        return;
    };
    const reserved = dock_mod.reserves(&server.config.compositor);
    server.config.compositor.dock_height = height;
    // Windows leave the strip when the drag ends. The dock itself follows now.
    if (!dragging and reserved) server.applyTaskbarPosition();
    const formatted = std.fmt.bufPrint(&self.px[px_dock_height].value_buf, "{d}px", .{height}) catch "?";
    self.px[px_dock_height].header_children[1].kind.text.content = formatted;
    self.px[px_dock_height].header_children[1].markDirty();
    if (server.input.window_menu.dock != null) server.input.window_menu.close();
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| output.dock.invalidate();
    server.scheduleFrames();
}

pub fn updateDockZoomLabel(self: *Section) void {
    self.px[px_dock_hover_zoom].header_children[1].kind.text.content = std.fmt.bufPrint(&self.px[px_dock_hover_zoom].value_buf, "{d:.2}×", .{self.cc.server.config.compositor.dock_hover_zoom}) catch "?";
    self.px[px_dock_hover_zoom].header_children[1].markDirty();
}

pub fn onDockHoverZoomChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self = section(owner);
    const server = self.cc.server;
    const zoom = std.math.clamp(@round(value * 20) / 20, 1, loader.dock_hover_zoom_max);
    if (zoom == server.config.compositor.dock_hover_zoom) return;
    const dragging = @import("../slider_live.zig").hold(self.cc, "dock_hover_zoom");
    if (!dragging) setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dock_hover_zoom", zoom) catch |err| {
        std.log.warn("could not save dock hover zoom: {}", .{err});
        self.px[px_dock_hover_zoom].header_children[0].kind.slider.value = server.config.compositor.dock_hover_zoom;
        self.px[px_dock_hover_zoom].header_children[0].markDirty();
        return;
    };
    server.config.compositor.dock_hover_zoom = zoom;
    updateDockZoomLabel(self);
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| output.dock.invalidate();
    server.scheduleFrames();
}
