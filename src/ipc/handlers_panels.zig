//! IPC panel registry: the shell panels widget queries can resolve.

const std = @import("std");
const wlr = @import("wlroots");
const Output = @import("../Output.zig");
const ControlCenter = @import("../control_center/panel.zig").ControlCenter;
const protocol = @import("protocol.zig");
const ui = @import("ui");

pub const ClipRect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    pub fn intersect(first: ClipRect, second: ClipRect) ClipRect {
        const x1 = @max(first.x, second.x);
        const y1 = @max(first.y, second.y);
        const x2 = @min(first.x + first.width, second.x + second.width);
        const y2 = @min(first.y + first.height, second.y + second.height);
        return .{
            .x = x1,
            .y = y1,
            .width = @max(0, x2 - x1),
            .height = @max(0, y2 - y1),
        };
    }
};

pub const PanelRoot = struct {
    root: *ui.layout.Widget,
    box: wlr.Box,
    toplevel: ?*@import("../Toplevel.zig") = null,
    /// Layout pixels per retained widget unit for a fitted or projected popup.
    popup_scale: ?[2]f32 = null,
    popup_clip: ?ClipRect = null,

    pub fn walk(resolved: PanelRoot, widgets: *std.ArrayList(protocol.WidgetNodeData), allocator: std.mem.Allocator, name: []const u8) !void {
        try @import("widget_tree.zig").walkWidgetTree(resolved.root, widgets, allocator, name, null, resolved.box.x, resolved.box.y, resolved.popup_clip);
        if (resolved.popup_scale) |scale| {
            for (widgets.items) |*widget| {
                const box = widget.box;
                const left: i32 = @intFromFloat(@round(asFloat(box.x) * scale[0]));
                const top: i32 = @intFromFloat(@round(asFloat(box.y) * scale[1]));
                const right: i32 = @intFromFloat(@round(asFloat(box.x + box.width) * scale[0]));
                const bottom: i32 = @intFromFloat(@round(asFloat(box.y + box.height) * scale[1]));
                widget.global_box = .{ .x = resolved.box.x + left, .y = resolved.box.y + top, .width = right - left, .height = bottom - top };
            }
        }
        const top = resolved.toplevel orelse return;
        const panorama = @import("../world/panorama.zig");
        if (panorama.membership(top) == .none and @import("../hybrid_zones.zig").forWindow(top) == null) return;
        for (widgets.items) |*widget| {
            const box = widget.global_box orelse continue;
            const shown = panorama.layoutBoxFor(top, .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height });
            widget.global_box = .{ .x = shown.x, .y = shown.y, .width = shown.width, .height = shown.height };
        }
    }
};

pub const PanelRegistryEntry = struct {
    name: []const u8,
    resolve: *const fn (*Output) ?PanelRoot,
};

pub fn resolveStartMenu(out: *Output) ?PanelRoot {
    const start_menu = out.start_menu orelse return null;
    // History and its search field are private, even to widget inspection.
    if (start_menu.mode == .clipboard) return null;
    return .{ .root = &start_menu.root, .box = start_menu.panel_box };
}

pub fn resolveControlCenter(out: *Output) ?PanelRoot {
    const cc = out.server.input.open_control_center orelse return null;
    return .{ .root = &cc.root, .box = cc.screenBox(), .toplevel = cc.toplevel };
}

pub fn controlCenterState(cc: *const ControlCenter, now: i64) protocol.PanelStateData {
    const box = @import("../world/panorama.zig").layoutBoxFor(cc.toplevel, cc.screenBox());
    const toplevel = cc.toplevel;
    const opened = toplevel.map_motion.settled(now) and toplevel.map_opacity.settled(now);
    return .{
        .state = if (toplevel.minimized) "minimized" else "open",
        .progress = toplevel.map_opacity.value(now),
        .is_settled = opened and cc.settled(),
        .box = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height },
        .category = @tagName(cc.page),
    };
}

pub fn resolvePowerMenu(out: *Output) ?PanelRoot {
    const power_menu = out.power_menu orelse return null;
    return .{ .root = &power_menu.root, .box = power_menu.panel_box };
}

pub fn resolveDock(output: *Output) ?PanelRoot {
    if (!output.dock.visible) return null;
    return .{ .root = &output.dock.root, .box = output.dock.box };
}

pub fn resolveWindowPicker(output: *Output) ?PanelRoot {
    const menu = &output.server.input.window_menu;
    if (menu.output != output or menu.node == null or menu.window_ids.len == 0) return null;
    return .{ .root = &menu.picker_root, .box = menu.box };
}

/// The taskbar's input source list: rows `source_<n>` and `input_settings`.
pub fn resolveInputSources(output: *Output) ?PanelRoot {
    const menu = &output.server.input.window_menu;
    if (menu.output != output or menu.node == null or menu.tray_menu != .sources) return null;
    return .{ .root = &menu.picker_root, .box = menu.box };
}

pub fn resolveCaptureFolders(output: *Output) ?PanelRoot {
    const menu = &output.server.input.window_menu;
    if (menu.output != output or menu.node == null or menu.tray_menu != .capture_folders) return null;
    return .{ .root = &menu.picker_root, .box = menu.box };
}

fn asFloat(value: i32) f32 {
    return @floatFromInt(value);
}

pub fn resolveVolumePopup(out: *Output) ?PanelRoot {
    const popup = out.server.input.open_volume orelse return null;
    if (!popup.content_presented or popup.layout_dirty) return null;
    const node = popup.buffer_node;
    const width = node.dst_width;
    const height = node.dst_height;
    if (width <= 0 or height <= 0) return null;
    var x: i32 = 0;
    var y: i32 = 0;
    if (!node.node.coords(&x, &y)) return null;
    const factor = popup.placement.factor;
    var scale: [2]f32 = .{ factor, factor };
    const projector = &popup.projector;
    // Inverse of Projector.localPoint and Popup.coordinate: grow scales the
    // whole surface; scan-in instead clips the settled layout.
    if (projector.on() and projector.opening != .scan_in and projector.final.width > 0 and projector.final.height > 0) {
        scale[0] *= asFloat(width) / asFloat(projector.final.width);
        scale[1] *= asFloat(height) / asFloat(projector.final.height);
    }
    const clip: ?ClipRect = if (projector.reveal) |shown| .{
        .x = asFloat(shown.x) / factor,
        .y = asFloat(shown.y) / factor,
        .width = asFloat(shown.width) / factor,
        .height = asFloat(shown.height) / factor,
    } else null;
    return .{
        .root = &popup.tree.root,
        .box = .{ .x = x, .y = y, .width = width, .height = height },
        .popup_scale = scale,
        .popup_clip = clip,
    };
}

/// The top toast of the notification stack that is not closing.
pub fn resolveToast(out: *Output) ?PanelRoot {
    const manager = out.server.notifications orelse return null;
    for (manager.toasts.items) |toast| {
        if (toast.closing) continue;
        const node = toast.buffer_node;
        var x: i32 = 0;
        var y: i32 = 0;
        if (node.dst_width <= 0 or node.dst_height <= 0 or !node.node.coords(&x, &y)) return null;
        return .{ .root = &toast.root, .box = .{ .x = x, .y = y, .width = node.dst_width, .height = node.dst_height } };
    }
    return null;
}

pub const panel_registry = [_]PanelRegistryEntry{
    .{ .name = "dock", .resolve = resolveDock },
    .{ .name = "window_picker", .resolve = resolveWindowPicker },
    .{ .name = "input_sources", .resolve = resolveInputSources },
    .{ .name = "capture_folders", .resolve = resolveCaptureFolders },
    .{ .name = "start_menu", .resolve = resolveStartMenu },
    .{ .name = "control_center", .resolve = resolveControlCenter },
    .{ .name = "power_menu", .resolve = resolvePowerMenu },
    .{ .name = "volume_popup", .resolve = resolveVolumePopup },
    .{ .name = "toast", .resolve = resolveToast },
};
