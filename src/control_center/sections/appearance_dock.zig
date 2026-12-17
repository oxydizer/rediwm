//! Appearance dock callbacks.

const Server = @import("../../Server.zig");
const save_jobs = @import("../../config_runtime/save_jobs.zig");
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
    commitDock(server, "dock_enabled", on);
}

pub fn onDockAutoHideChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    commitDock(server, "dock_auto_hide", on);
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
    save_jobs.queue(server, setting_save.saveCompositor, .{ "dock_opacity", opacity }, .{}) catch |err| {
        std.log.warn("could not save dock_opacity: {}", .{err});
    };
}

pub fn onDockActiveHighlightChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    commitDock(server, "dock_active_highlight", on);
}

pub fn onDockShowTrashChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    commitDock(server, "dock_show_trash", on);
}

pub fn onDockPositionChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index >= 4) return;
    const self = section(owner);
    const server = self.cc.server;
    const position: @TypeOf(server.config.compositor.dock_position) = @enumFromInt(index);
    commitDock(server, "dock_position", position);
}

pub fn onDockHeightChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self = section(owner);
    const server = self.cc.server;
    const height: u32 = @intFromFloat(std.math.clamp(@round(value), @as(f32, @floatFromInt(loader.dock_height_min)), @as(f32, @floatFromInt(loader.dock_height_max))));
    if (height == server.config.compositor.dock_height) return;
    const dragging = @import("../slider_live.zig").hold(self.cc, "dock_height");
    if (!dragging) {
        commitDock(server, "dock_height", height);
        return;
    }
    server.config.compositor.dock_height = height;
    // Windows leave the strip when the drag ends. The dock itself follows now.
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
    if (!dragging) {
        commitDock(server, "dock_hover_zoom", zoom);
        return;
    }
    server.config.compositor.dock_hover_zoom = zoom;
    updateDockZoomLabel(self);
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| output.dock.invalidate();
    server.scheduleFrames();
}

fn commitDock(server: *Server, comptime key: []const u8, value: @FieldType(loader.CompositorConfig, key)) void {
    const Value = @FieldType(loader.CompositorConfig, key);
    const Completion = struct {
        fn done(target: *Server, saved: Value, result: anyerror!void) void {
            result catch |err| {
                std.log.warn("could not save '{s}': {}", .{ key, err });
                if (target.input.open_control_center) |cc| cc.refresh();
                return;
            };
            const reserved = dock_mod.reserves(&target.config.compositor);
            @field(target.config.compositor, key) = saved;
            if (comptime std.mem.eql(u8, key, "dock_enabled") or
                std.mem.eql(u8, key, "dock_auto_hide") or
                std.mem.eql(u8, key, "dock_position") or
                std.mem.eql(u8, key, "dock_height"))
            {
                if (reserved or dock_mod.reserves(&target.config.compositor)) target.applyTaskbarPosition();
            }
            if (target.input.window_menu.dock != null) target.input.window_menu.close();
            var outputs = target.outputs.iterator(.forward);
            while (outputs.next()) |output| output.dock.invalidate();
            target.scheduleFrames();
            if (target.input.open_control_center) |cc| cc.refresh();
        }
    };
    save_jobs.queueWith(server, setting_save.saveCompositor, .{ key, value }, .{}, value, Completion.done) catch |err|
        Completion.done(server, value, err);
}
