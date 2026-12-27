//! Native, modal region picker. All geometry is output-local logical pixels.
const i18n = @import("i18n");
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const col = @import("../color.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const ui = @import("ui");
const Self = @This();
const stats = @import("../ipc/stats.zig");
const Toolbar = @import("toolbar.zig");
const Mode = Toolbar.Mode;

fn paintRect(box: Toolbar.Box) ui.widgets.button.Rect {
    return .{ .x = @floatFromInt(box.x), .y = @floatFromInt(box.y), .w = @floatFromInt(box.width), .h = @floatFromInt(box.height) };
}

output: ?*Output = null,
mode: Mode = .screenshot,
window_pick: bool = false,
window_hover_id: ?u64 = null,
tree: ?*sn.Tree = null,
toolbar: *sn.Buffer = undefined,
toolbar_layout: Toolbar = undefined,
tip: @import("../ui_tooltip.zig") = .{},
tip_target: ?Toolbar.Control = null,
destination_menu: ?Toolbar.DestinationMenu = null,
destination_node: ?*sn.Buffer = null,
destination_hover: ?Toolbar.Destination = null,
shades: [4]?*sn.Rect = @splat(null),
borders: [4]?*sn.Buffer = @splat(null),
// GLES can release SceneBuffer.buffer after uploading its pixels. Keep the
// immutable strip dimensions here; geometry must not borrow that buffer later.
strip_sizes: [2]struct { width: f64 = 0, height: f64 = 0 } = @splat(.{}),
corners: [8]?*sn.Rect = @splat(null),
label: ?*sn.Buffer = null,
label_width: i32 = -1,
label_height: i32 = -1,
dirty: bool = false,
box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
start_x: i32 = 0,
start_y: i32 = 0,
end_x: i32 = 0,
end_y: i32 = 0,
dragging: bool = false,
fn selectionBorder() col.Straight {
    return col.Straight.fromRgba(ui.theme.global.screenshotBorderColor());
}
fn selectionWhite() col.Straight {
    return col.Straight.fromRgba(ui.theme.global.screenshot_fg);
}

pub fn cancel(self: *Self) void {
    self.tip.deinit();
    if (self.tree) |tree| tree.node.destroy();
    if (self.output) |output| output.server.input.setDefaultCursor();
    self.* = .{};
}

pub fn open(self: *Self, server: *Server) !void {
    return self.openMode(server, .screenshot);
}

pub fn openMode(self: *Self, server: *Server, mode: Mode) !void {
    if (server.prompt_capture.blocked or server.locker != null or server.polkit_dialog != null or server.input.active_buttons != 0 or server.input.cursor_mode != .passthrough) return;
    self.cancel();
    var bars = server.outputs.iterator(.forward);
    while (bars.next()) |out| {
        if (out.taskbar) |bar| bar.pointerLeave();
    }
    server.switcher.cancel();
    // Keep open panels in the scene being captured. Modal input routing keeps
    // selection gestures from activating or dismissing them.
    const output = server.getDefaultOutput() orelse return;
    server.world.mini_map.hide();
    self.output = output;
    @import("../taskbar/preview.zig").invalidate(server);
    self.mode = mode;
    errdefer self.cancel();
    server.output_layout.getBox(output.wlr_output, &self.box);
    self.tree = try server.overlay_tree.createSceneTree();
    // The modal input route owns picker controls; normal scene picking must
    // see the window below our full-screen tint and preview outline.
    if (!@import("../projection.zig").setTreeInert(&self.tree.?.node, true)) return error.OutOfMemory;
    stats.global_stats.screenshot_selection.scene_nodes_created += 1;
    self.tree.?.node.setPosition(self.box.x, self.box.y);
    self.tree.?.node.raiseToTop();
    server.input.seat.pointerNotifyClearFocus();
    server.input.setNamedCursor("crosshair");
    try self.createSelection();
    self.toolbar_layout = Toolbar.layout(self.box.width, toolbarRoom(self.output.?.wlr_output.scale));
    const toolbar_box = self.toolbar_layout.box;
    self.toolbar = try self.tree.?.createSceneBuffer(null);
    stats.global_stats.screenshot_selection.scene_nodes_created += 1;
    self.toolbar.setDestSize(toolbar_box.width, Toolbar.height);
    self.toolbar.node.setPosition(toolbar_box.x, toolbar_box.y);
    try self.paintToolbar(mode);
    if (self.tip.create(self.tree.?)) {
        stats.global_stats.screenshot_selection.scene_nodes_created += 1;
    } else |_| {}
    self.dirty = true;
    self.flush(output);
}

fn setRect(node: *sn.Rect, x: i32, y: i32, width: i32, height: i32) void {
    node.node.setEnabled(width > 0 and height > 0);
    if (width <= 0 or height <= 0) return;
    node.node.setPosition(x, y);
    node.setSize(width, height);
}

// Four immutable dash strips replace hundreds of individual scene rectangles.
// Crop the strips as the region grows: never stretch the dash pattern.
fn createSelection(self: *Self) !void {
    const tree = self.tree.?;
    const scale = self.output.?.wlr_output.scale;
    for (&self.shades) |*node| node.* = try col.createRect(tree, 0, 0, col.Straight.fromRgba(ui.theme.global.screenshot_shade).premultiply());
    for (0..2) |axis| {
        const horizontal = axis == 0;
        const image = try PanelBuffer.create(if (horizontal) self.box.width else 1, if (horizontal) 1 else self.box.height, scale);
        defer image.base.drop();
        self.strip_sizes[axis] = .{ .width = @floatFromInt(image.width), .height = @floatFromInt(image.height) };
        for (image.pixels, 0..) |*pixel, i| {
            const device_pos = if (horizontal) i % @as(usize, @intCast(image.width)) else i / @as(usize, @intCast(image.width));
            const logical_pos: usize = @intFromFloat(@as(f64, @floatFromInt(device_pos)) / scale);
            pixel.* = if (logical_pos % 12 < 7) selectionBorder().argb() else selectionWhite().argb();
        }
        for (0..2) |edge| {
            self.borders[axis * 2 + edge] = try tree.createSceneBuffer(&image.base);
            self.borders[axis * 2 + edge].?.node.setEnabled(false);
        }
    }
    for (&self.corners, 0..) |*node, i| {
        node.* = try col.createRect(tree, if (i % 2 == 0) 13 else 9, if (i % 2 == 0) 13 else 9, (if (i % 2 == 0) selectionBorder() else selectionWhite()).premultiply());
        node.*.?.node.setEnabled(false);
    }
    self.label = try tree.createSceneBuffer(null);
    self.label.?.setDestSize(116, 30);
    self.label.?.node.setEnabled(false);
    stats.global_stats.screenshot_selection.scene_nodes_created += 17;
}

fn setBorder(self: *Self, index: usize, x: i32, y: i32, length: i32) void {
    const node = self.borders[index].?;
    const selected = self.dragging or self.window_hover_id != null;
    node.node.setEnabled(length > 0 and selected);
    if (length <= 0 or !selected) return;
    const horizontal = index < 2;
    const size = self.strip_sizes[index / 2];
    const span = @as(f64, @floatFromInt(length)) * self.output.?.wlr_output.scale;
    node.setSourceBox(&.{
        .x = 0,
        .y = 0,
        .width = if (horizontal) @min(span, size.width) else size.width,
        .height = if (horizontal) size.height else @min(span, size.height),
    });
    node.setDestSize(if (horizontal) length else 1, if (horizontal) 1 else length);
    node.node.setPosition(x, y);
}

/// Called once at the beginning of the target output's frame, before glass and
/// capture. Motion only replaces pending geometry, so unseen positions cost O(1).
pub fn flush(self: *Self, output: *Output) void {
    if (self.output != output or !self.dirty) return;
    self.dirty = false;
    const started = stats.nowNs();
    defer {
        stats.global_stats.screenshot_selection.updates += 1;
        stats.global_stats.screenshot_selection.update_ns += stats.nowNs() -% started;
    }
    self.updateSelection() catch |err| {
        const title = if (self.mode == .recording) i18n.tr("Recording failed") else i18n.tr("Screenshot failed");
        self.cancel();
        report(output.server, title, @errorName(err));
    };
}

fn updateSelection(self: *Self) !void {
    const x = @min(self.start_x, self.end_x);
    const y = @min(self.start_y, self.end_y);
    const w: i32 = @intCast(@abs(self.end_x - self.start_x));
    const h: i32 = @intCast(@abs(self.end_y - self.start_y));
    const right = x + w;
    const bottom = y + h;
    const selected = self.dragging or self.window_hover_id != null;
    if (selected) {
        setRect(self.shades[0].?, 0, 0, self.box.width, y);
        setRect(self.shades[1].?, 0, bottom, self.box.width, self.box.height - bottom);
        setRect(self.shades[2].?, 0, y, x, h);
        setRect(self.shades[3].?, right, y, self.box.width - right, h);
    } else {
        setRect(self.shades[0].?, 0, 0, self.box.width, self.box.height);
        for (self.shades[1..]) |node| node.?.node.setEnabled(false);
    }
    self.setBorder(0, x, y, w);
    self.setBorder(1, x, bottom, w);
    self.setBorder(2, x, y, h);
    self.setBorder(3, right, y, h);
    for ([_]i32{ x, right }, 0..) |cx, ix| for ([_]i32{ y, bottom }, 0..) |cy, iy| {
        const outer = self.corners[(ix * 2 + iy) * 2].?;
        const inner = self.corners[(ix * 2 + iy) * 2 + 1].?;
        outer.node.setEnabled(selected);
        inner.node.setEnabled(selected);
        outer.node.setPosition(cx - 6, cy - 6);
        inner.node.setPosition(cx - 4, cy - 4);
    };
    const label_node = self.label.?;
    label_node.node.setEnabled(self.dragging);
    if (!self.dragging) return;
    if (self.label_width != w or self.label_height != h) {
        var buf: [64]u8 = undefined;
        const label = try std.fmt.bufPrint(&buf, "{d} × {d}", .{ w, h });
        const image = try PanelBuffer.create(116, 30, self.output.?.wlr_output.scale);
        defer image.base.drop();
        var renderer = ui.paint.Renderer.init(image.pixels, image.width, image.height, self.output.?.wlr_output.scale);
        renderer.fillRect(0, 0, 116, 30, .{ .color = ui.theme.global.screenshot_label_bg, .radius = 5, .border_width = 1, .border_color = ui.theme.global.screenshot_label_border });
        renderer.drawText(10, 4, 100, 22, .{ .content = label, .font_size = 13, .color = selectionWhite().toRgba() });
        label_node.setBuffer(&image.base);
        self.label_width = w;
        self.label_height = h;
        stats.global_stats.screenshot_selection.label_paints += 1;
    }
    label_node.node.setPosition(std.math.clamp(right - 116, 0, @max(0, self.box.width - 116)), @min(bottom + 10, self.box.height - 30));
}

const button_padding = 8;
const hint_size = 13;

fn modeLabel(mode: Mode) []const u8 {
    return switch (mode) {
        .screenshot => i18n.tr("Screenshot"),
        .recording => i18n.tr("Video"),
    };
}

fn monitorLabel(mode: Mode) []const u8 {
    return if (mode == .recording) i18n.tr("Record Screen") else i18n.tr("Full Screen");
}

fn hint(mode: Mode, window_pick: bool, save_to_disk: bool) []const u8 {
    return if (window_pick) i18n.tr("Click a window · Esc to cancel") else if (mode == .recording) i18n.tr("Drag to record a region · Esc to cancel") else if (save_to_disk) i18n.tr("Drag to save and copy · Esc to cancel") else i18n.tr("Drag to copy · Esc to cancel");
}

fn labelRoom(label: []const u8, scale: f32) f32 {
    const tokens = ui.theme.shellPalette();
    const font_size = ui.widgets.button.metrics(.md, tokens).font_size;
    const text = ui.measure.textNaturalAtScale(label, .sans, 600, font_size, scale);
    return @ceil(ui.widgets.button.naturalSize(.{ .label = label, .horizontal_padding = button_padding }, tokens, text.w).w);
}

/// The bar keeps one size in both modes, so its buttons stay put.
fn toolbarRoom(scale: f32) Toolbar.Room {
    const window_width = labelRoom(i18n.tr("Window"), scale);
    var monitor_width: f32 = 0;
    var hint_width: f32 = 0;
    for (std.enums.values(Mode)) |mode| {
        monitor_width = @max(monitor_width, labelRoom(monitorLabel(mode), scale));
        for ([_][]const u8{ hint(mode, false, true), hint(mode, false, false), hint(mode, true, true) }) |label| {
            hint_width = @max(hint_width, @ceil(ui.measure.textNaturalAtScale(label, .sans, 400, hint_size, scale).w));
        }
    }
    return .{ .window = @intFromFloat(window_width), .monitor = @intFromFloat(monitor_width), .hint = @intFromFloat(hint_width) };
}

fn paintToolbar(self: *Self, mode: Mode) !void {
    const layout = self.toolbar_layout;
    const width: f32 = @floatFromInt(layout.box.width);
    const scale = self.output.?.wlr_output.scale;
    const image = try PanelBuffer.create(layout.box.width, Toolbar.height, scale);
    defer image.base.drop();
    var renderer = ui.paint.Renderer.init(image.pixels, image.width, image.height, scale);
    const palette = ui.theme.shellPalette();
    renderer.palette = palette;
    renderer.fillRect(0, 0, width, Toolbar.bar_height, .{ .color = palette.window_bg, .radius = 9, .border_width = 1, .border_color = palette.border_hover });
    const buttons = ui.widgets.button;
    const server = self.output.?.server;
    const screenshot_variant: buttons.Variant = if (mode == .screenshot) .primary else .ghost;
    // Match Files' Search split control: one connected background, separate
    // primary glyph and chevron hit targets.
    buttons.paintBackground(&renderer, paintRect(layout.screenshotSplit()), .{ .variant = screenshot_variant }, .{});
    buttons.paintContent(&renderer, paintRect(layout.modes[0]), .{
        .variant = screenshot_variant,
        .icon = .camera,
        .label = modeLabel(.screenshot),
    }, .{});
    buttons.paintContent(&renderer, paintRect(layout.destination), .{
        .variant = screenshot_variant,
        .icon = .chevron_down,
        .icon_scale = 0.5,
        .label = i18n.tr("Screenshot destination"),
    }, .{ .pointer = if (mode != .screenshot or server.screenshot_save_pending) .disabled else .idle });
    buttons.paint(&renderer, paintRect(layout.modes[1]), .{
        .variant = if (mode == .recording) .primary else .ghost,
        .icon = .video_camera,
        .label = modeLabel(.recording),
    }, .{});
    buttons.paint(&renderer, paintRect(layout.window), .{
        .variant = if (self.window_pick) .primary else .secondary,
        .label = i18n.tr("Window"),
        .horizontal_padding = button_padding,
    }, .{});
    buttons.paint(&renderer, paintRect(layout.monitor), .{
        .variant = .secondary,
        .label = monitorLabel(mode),
        .horizontal_padding = button_padding,
    }, .{});
    buttons.paint(&renderer, paintRect(layout.cancel), .{ .variant = .chrome, .icon = .close, .label = i18n.tr("Cancel") }, .{});
    renderer.drawText(Toolbar.hint_inset, Toolbar.bar_height + 6, @max(0, width - 2 * Toolbar.hint_inset), 22, .{ .content = hint(mode, self.window_pick, server.config.compositor.screenshot_save_to_disk), .font_size = hint_size, .color = selectionWhite().toRgba() });
    self.toolbar.setBuffer(&image.base);
    stats.global_stats.screenshot_selection.toolbar_paints += 1;
}

/// Repaint only while a picker is live. The preference belongs to the
/// session and its config job, not to a particular picker instance.
pub fn preferenceChanged(self: *Self) void {
    const output = self.output orelse return;
    self.hideTip();
    self.closeDestinationMenu();
    self.paintToolbar(self.mode) catch |err| {
        std.log.warn("could not repaint screenshot destination preference: {}", .{err});
        return;
    };
    output.wlr_output.scheduleFrame();
}

fn pickerSaveDone(server: *Server, result: anyerror!void) void {
    if (result) |_| {} else |_| report(server, i18n.tr("Screenshot failed"), i18n.tr("Could not save. Check the configuration file and try again."));
}

pub fn destinationLabel(option: Toolbar.Destination) []const u8 {
    return switch (option) {
        .save_to_disk => i18n.tr("Save to disk"),
        .clipboard_only => i18n.tr("Clipboard only"),
    };
}

fn chooseDestination(self: *Self, desired: bool) void {
    const server = (self.output orelse return).server;
    if (self.mode != .screenshot or server.screenshot_save_pending or
        server.config.compositor.screenshot_save_to_disk == desired) return;
    @import("capture.zig").setSaveToDisk(server, desired, pickerSaveDone) catch |err| {
        pickerSaveDone(server, err);
        return;
    };
    self.preferenceChanged();
}

fn openDestinationMenu(self: *Self) void {
    const output = self.output orelse return;
    if (self.mode != .screenshot or output.server.screenshot_save_pending) return;
    if (self.destination_menu != null) {
        self.closeDestinationMenu();
        return;
    }
    const menu = Toolbar.DestinationMenu.layout(self.toolbar_layout, self.box.width, self.box.height) orelse return;
    if (self.destination_node == null) {
        self.destination_node = self.tree.?.createSceneBuffer(null) catch return;
        stats.global_stats.screenshot_selection.scene_nodes_created += 1;
        self.destination_node.?.node.setEnabled(false);
    }
    self.hideTip();
    self.destination_menu = menu;
    self.destination_hover = null;
    self.window_hover_id = null;
    self.dragging = false;
    self.paintDestinationMenu() catch {
        self.closeDestinationMenu();
        return;
    };
    self.invalidate();
}

fn closeDestinationMenu(self: *Self) void {
    if (self.destination_menu == null) return;
    self.destination_menu = null;
    self.destination_hover = null;
    if (self.destination_node) |node| node.node.setEnabled(false);
    if (self.output) |output| output.wlr_output.scheduleFrame();
}

/// Escape closes the dropdown first, retaining the picker.
pub fn escape(self: *Self) void {
    if (self.destination_menu != null) self.closeDestinationMenu() else self.cancel();
}

fn paintDestinationMenu(self: *Self) !void {
    const menu = self.destination_menu orelse return;
    const output = self.output orelse return;
    const node = self.destination_node orelse return;
    const scale = output.wlr_output.scale;
    const image = try PanelBuffer.create(menu.box.width, menu.box.height, scale);
    defer image.base.drop();
    var renderer = ui.paint.Renderer.init(image.pixels, image.width, image.height, scale);
    const palette = ui.theme.shellPalette();
    renderer.palette = palette;
    renderer.fillRect(0, 0, @floatFromInt(menu.box.width), @floatFromInt(menu.box.height), .{ .color = palette.window_bg, .radius = 8, .border_width = 1, .border_color = palette.border_hover });
    for (Toolbar.destinations) |option| {
        var row = menu.optionBox(option);
        row.x -= menu.box.x;
        row.y -= menu.box.y;
        const selected = output.server.config.compositor.screenshot_save_to_disk == (option == .save_to_disk);
        ui.widgets.button.paint(&renderer, paintRect(row), .{
            .variant = .ghost,
            .label = destinationLabel(option),
            .trailing_icon = if (selected) .checkmark else null,
            .alignment = .left,
            .horizontal_padding = 10,
        }, .{
            .selected = selected,
            .pointer = if (self.destination_hover == option) .hover else .idle,
        });
    }
    node.setBuffer(&image.base);
    node.setDestSize(menu.box.width, menu.box.height);
    node.node.setPosition(menu.box.x, menu.box.y);
    node.node.raiseToTop();
    node.node.setEnabled(true);
    output.wlr_output.scheduleFrame();
}

fn selectMode(self: *Self, mode: Mode) void {
    self.selectPickerMode(mode, false);
}

fn selectPickerMode(self: *Self, mode: Mode, window_pick: bool) void {
    if (self.mode == mode and self.window_pick == window_pick) return;
    const previous = self.window_pick;
    self.window_pick = window_pick;
    self.paintToolbar(mode) catch |err| {
        self.window_pick = previous;
        std.log.warn("could not repaint screen capture controls: {}", .{err});
        return;
    };
    self.mode = mode;
    self.dragging = false;
    self.window_hover_id = null;
    self.invalidate();
}

fn windowAt(self: *Self, x: f64, y: f64) ?*@import("../Toplevel.zig") {
    const output = self.output orelse return null;
    const local_x = x - @as(f64, @floatFromInt(self.box.x));
    const local_y = y - @as(f64, @floatFromInt(self.box.y));
    if (local_x < 0 or local_y < 0 or local_x >= @as(f64, @floatFromInt(self.box.width)) or local_y >= @as(f64, @floatFromInt(self.box.height))) return null;
    if (self.toolbar_layout.box.containsPoint(local_x, local_y)) return null;
    const server = output.server;
    if (server.prompt_capture.blocked or server.locker != null or server.polkit_dialog != null) return null;
    server.world.syncPresentationForInput();
    const hit = server.world.projection.nodeAt(x, y) orelse return null;
    const data = @import("../scene_data.zig").SceneData.fromNodeOrParents(hit.own) orelse return null;
    const top = switch (data.role) {
        .toplevel => |top| top,
        .chrome => |top| top,
        else => return null,
    };
    if (!@import("capture.zig").selectableWindow(top)) return null;
    if (self.mode == .recording and top.foreign_handle == null) return null;
    return top;
}

fn hoverWindow(self: *Self, x: f64, y: f64) void {
    const top = self.windowAt(x, y) orelse {
        if (self.window_hover_id != null) {
            self.window_hover_id = null;
            self.invalidate();
        }
        return;
    };
    const origin = top.frameWorld(0, 0);
    const corner = top.frameWorld(@floatFromInt(top.chrome_width), @floatFromInt(top.chrome_height));
    const pano = @import("../world/panorama.zig");
    const hybrid = @import("../hybrid_zones.zig").forWindow(top) != null;
    const projected_origin = top.server.world.toLayout(origin.x, origin.y);
    const projected_corner = top.server.world.toLayout(corner.x, corner.y);
    const first = .{ .x = if (hybrid) origin.x else projected_origin.x, .y = if (hybrid) origin.y else projected_origin.y };
    const last = .{ .x = if (hybrid) corner.x else projected_corner.x, .y = if (hybrid) corner.y else projected_corner.y };
    const left: i32 = @intFromFloat(@round(@min(first.x, last.x)));
    const upper: i32 = @intFromFloat(@round(@min(first.y, last.y)));
    const right: i32 = @intFromFloat(@round(@max(first.x, last.x)));
    const lower: i32 = @intFromFloat(@round(@max(first.y, last.y)));
    const bounds = pano.layoutBoxFor(top, .{ .x = left, .y = upper, .width = right - left, .height = lower - upper });
    const start_x = std.math.clamp(bounds.x - self.box.x, 0, self.box.width);
    const start_y = std.math.clamp(bounds.y - self.box.y, 0, self.box.height);
    const end_x = std.math.clamp(bounds.x + bounds.width - self.box.x, 0, self.box.width);
    const end_y = std.math.clamp(bounds.y + bounds.height - self.box.y, 0, self.box.height);
    const id: ?u64 = if (end_x > start_x and end_y > start_y) top.id else null;
    if (self.window_hover_id == id and self.start_x == start_x and self.start_y == start_y and self.end_x == end_x and self.end_y == end_y) return;
    self.window_hover_id = id;
    self.start_x = start_x;
    self.start_y = start_y;
    self.end_x = end_x;
    self.end_y = end_y;
    self.invalidate();
}

pub fn tipLabel(self: *const Self, control: Toolbar.Control) ?[]const u8 {
    return switch (control) {
        .screenshot => i18n.tr("Screenshot"),
        .video => i18n.tr("Video"),
        .cancel => i18n.tr("Cancel"),
        .destination => if (self.mode == .recording)
            i18n.tr("Save screenshots to disk (unavailable while recording)")
        else if (self.output.?.server.config.compositor.screenshot_save_to_disk)
            i18n.tr("Save screenshots to disk: On")
        else
            i18n.tr("Save screenshots to disk: Off"),
        else => null,
    };
}

fn hideTip(self: *Self) void {
    self.tip_target = null;
    if (self.tip.hide()) if (self.output) |output| output.wlr_output.scheduleFrame();
}

fn updateTip(self: *Self, x: f64, y: f64) void {
    const output = self.output orelse return;
    const target = if (self.dragging) null else self.toolbar_layout.controlAt(x - @as(f64, @floatFromInt(self.box.x)), y - @as(f64, @floatFromInt(self.box.y)));
    const symbol = if (target) |control| if (self.tipLabel(control) != null) control else null else null;
    if (symbol == self.tip_target) return;
    self.hideTip();
    self.tip_target = symbol;
    if (symbol != null) self.tip.arm(output.server.wl_server.getEventLoop(), self, tipExpired);
}

fn tipExpired(owner: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(owner));
    const output = self.output orelse return;
    if (self.dragging) return;
    const target = self.tip_target orelse return;
    const label = self.tipLabel(target) orelse return;
    const control = self.toolbar_layout.controlBox(target);
    const toolbar = self.toolbar_layout.box;
    const anchor: wlr.Box = .{
        .x = self.box.x + toolbar.x + control.x,
        .y = self.box.y + toolbar.y,
        .width = control.width,
        .height = Toolbar.height,
    };
    self.tip.show(label, anchor, self.box, .bottom, self.box.x, self.box.y, output.wlr_output.scale) catch return;
    if (self.tip.box != null) output.wlr_output.scheduleFrame();
}

pub fn motion(self: *Self, x: f64, y: f64) void {
    if (self.destination_menu) |menu| {
        const local_x = x - @as(f64, @floatFromInt(self.box.x));
        const local_y = y - @as(f64, @floatFromInt(self.box.y));
        const hover = menu.optionAt(local_x, local_y);
        if (hover != self.destination_hover) {
            self.destination_hover = hover;
            self.paintDestinationMenu() catch {};
        }
        return;
    }
    self.updateTip(x, y);
    if (self.window_pick) {
        self.hoverWindow(x, y);
        return;
    }
    if (!self.dragging) return;
    stats.global_stats.screenshot_selection.motion_events += 1;
    const end_x = std.math.clamp(@as(i32, @intFromFloat(x)) - self.box.x, 0, self.box.width);
    const end_y = std.math.clamp(@as(i32, @intFromFloat(y)) - self.box.y, 0, self.box.height);
    if (end_x == self.end_x and end_y == self.end_y and !self.dirty) return;
    self.end_x = end_x;
    self.end_y = end_y;
    self.invalidate();
}

fn invalidate(self: *Self) void {
    if (!self.dirty) self.output.?.wlr_output.scheduleFrame();
    self.dirty = true;
}

pub fn button(self: *Self, button_code: u32, pressed: bool, x: f64, y: f64) void {
    if (button_code == 273 and pressed) {
        self.escape();
        return;
    }
    if (button_code != 272) return;
    const lx = @as(i32, @intFromFloat(x)) - self.box.x;
    const ly = @as(i32, @intFromFloat(y)) - self.box.y;
    if (pressed) {
        self.hideTip();
        const layout = self.toolbar_layout;
        const local_x = x - @as(f64, @floatFromInt(self.box.x));
        const local_y = y - @as(f64, @floatFromInt(self.box.y));
        if (self.destination_menu) |menu| {
            if (menu.optionAt(local_x, local_y)) |option| {
                self.closeDestinationMenu();
                self.chooseDestination(option == .save_to_disk);
                return;
            }
            if (menu.box.containsPoint(local_x, local_y)) return;
            self.closeDestinationMenu();
            // Outside clicks close the menu but never start a capture behind it.
            const target = layout.controlAt(local_x, local_y) orelse return;
            if (target == .destination) return;
        }
        if (layout.box.containsPoint(local_x, local_y)) {
            if (layout.controlAt(local_x, local_y)) |control| switch (control) {
                .screenshot => self.selectMode(.screenshot),
                .video => self.selectMode(.recording),
                .window => self.selectPickerMode(self.mode, !self.window_pick),
                .monitor => self.capture(null),
                .destination => self.openDestinationMenu(),
                .cancel => self.cancel(),
            };
            return;
        }
        if (self.mode == .screenshot and self.output.?.server.screenshot_save_pending) return;
        if (self.window_pick) {
            if (self.windowAt(x, y)) |top| {
                const id = top.id;
                const output = self.output.?;
                const mode = self.mode;
                self.cancel();
                switch (mode) {
                    .screenshot => saveWindow(output.server, output, id) catch |err| report(output.server, i18n.tr("Screenshot failed"), @errorName(err)),
                    .recording => output.server.recording.startWindow(output.server, output, id),
                }
            }
            return;
        }
        if (lx < 0 or ly < 0 or lx >= self.box.width or ly >= self.box.height) return;
        self.start_x = lx;
        self.start_y = ly;
        self.dragging = true;
        self.invalidate();
        self.motion(x, y);
    } else if (self.dragging) {
        self.motion(x, y);
        if (self.output == null) return;
        const crop: wlr.Box = .{ .x = @min(self.start_x, self.end_x), .y = @min(self.start_y, self.end_y), .width = @intCast(@abs(self.end_x - self.start_x)), .height = @intCast(@abs(self.end_y - self.start_y)) };
        if (crop.width > 1 and crop.height > 1) self.capture(crop) else {
            self.dragging = false;
            self.invalidate();
        }
    }
}

fn capture(self: *Self, crop: ?wlr.Box) void {
    const output = self.output orelse return;
    const mode = self.mode;
    if (mode == .screenshot and output.server.screenshot_save_pending) return;
    self.cancel(); // Remove all picker pixels before the capture frame.
    switch (mode) {
        .screenshot => save(output.server, output, crop),
        .recording => output.server.recording.start(output.server, output, crop),
    }
}

pub fn save(server: *Server, output: *Output, crop: ?wlr.Box) void {
    saveInner(server, output, crop) catch |err| report(server, i18n.tr("Screenshot failed"), @errorName(err));
}

fn saveInner(server: *Server, output: *Output, crop: ?wlr.Box) !void {
    const gpa = @import("../main.zig").gpa;
    const mgr = server.screenshot_mgr orelse return error.CaptureUnavailable;
    var reply = std.heap.ArenaAllocator.init(gpa);
    defer reply.deinit();
    const result = try mgr.queuePickerRequest(.{ .output = std.mem.span(output.wlr_output.name), .crop = if (crop) |bounds| .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height } else null }, reply.allocator());
    if (result == .err) report(server, i18n.tr("Screenshot failed"), result.err);
}

fn saveWindow(server: *Server, output: *Output, id: u64) !void {
    const gpa = @import("../main.zig").gpa;
    const mgr = server.screenshot_mgr orelse return error.CaptureUnavailable;
    var reply = std.heap.ArenaAllocator.init(gpa);
    defer reply.deinit();
    const result = try mgr.queuePickerRequest(.{ .output = std.mem.span(output.wlr_output.name), .mode = "window-content", .window_id = id }, reply.allocator());
    if (result == .err) report(server, i18n.tr("Screenshot failed"), result.err);
}

pub fn report(server: *Server, title: []const u8, body: []const u8) void {
    if (server.notifications) |manager| {
        _ = manager.postNotification(i18n.tr("Screenshot"), 0, "", title, body, &.{}, 1, false, true, 3500, "", null) catch {};
    }
}

test "Classic screenshot selection strip and corner use the current shell accent or explicit override" {
    const saved = ui.theme.global;
    defer ui.theme.global = saved;
    ui.theme.global = .{ .shell_accent = .{ 0, 1, 0, 1 } };
    try std.testing.expectEqual(@as(u32, 0xff00ff00), selectionBorder().argb());
    ui.theme.global.screenshot_border = .{ 0, 0, 1, 1 };
    try std.testing.expectEqual(@as(u32, 0xff0000ff), selectionBorder().argb());
}
