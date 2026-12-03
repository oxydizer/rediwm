//! Output-local shell chrome. Window projections stop at the content edge, so
//! these widgets stay the same size at every zone zoom.
const std = @import("std");
const ui = @import("ui");
const W = ui.layout.Widget;
const zones = @import("hybrid_zones.zig");
const format = @import("config").workspace_layout;
const Output = @import("Output.zig");
const sn = @import("node.zig");
const Box = @import("wlroots").Box;
const i18n = @import("i18n");
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const Self = @This();

const labels = [_]i18n.Message{ i18n.msg("Classic"), i18n.msg("Canvas"), i18n.msg("Tiling"), i18n.msg("Scrolling"), i18n.msg("Master–stack") };
const Header = struct {
    node: ?*sn.Buffer = null,
    key: ?Key = null,
    mode: W = .{ .kind = .container },
    zoom: W = .{ .kind = .container },
};
const Key = struct {
    box: Box,
    scale: f32,
    mode: format.ZoneMode,
    percent: u8,
    active: bool,
    id: u8,
};
headers: [2]Header = .{ .{}, .{} },
divider: ?*sn.Rect = null,
hit_strip: ?*sn.Rect = null,
grab: ?struct { id: u8, initial: u8 } = null,

pub fn deinit(self: *Self) void {
    for (&self.headers) |*h| if (h.node) |n| n.node.destroy();
    if (self.divider) |r| r.node.destroy();
    if (self.hit_strip) |r| r.node.destroy();
    self.* = .{};
}

pub fn sync(self: *Self, out: *Output) void {
    const ws = &out.server.world.workspaces;
    const id = out.workspace_id;
    if (id == 0 or !ws.active or ws.slots[id - 1].zones == null or out.server.world.panorama.output == out or out.server.world.overview.active()) {
        if (out.server.input.zone_divider == out) out.server.input.zone_divider = null;
        if (self.headers[0].node != null or self.headers[1].node != null or self.divider != null) self.deinit();
        return;
    }
    const pair = ws.slots[id - 1].zones.?;
    const area = out.usableBox();
    const palette = ui.theme.shellPalette();
    for (&self.headers, 0..) |*h, i| {
        const first = i == 0;
        const slot: u8 = if (first) id + format.workspace_count else id;
        const z = if (first) pair.first else pair.second;
        const v = zones.View.geometry(area, pair, first);
        if (v.header.width <= 0 or v.header.height <= 0) {
            if (h.node) |n| n.node.setEnabled(false);
            h.key = null;
            continue;
        }
        const key: Key = .{ .box = v.header, .scale = out.wlr_output.scale, .mode = z.mode, .percent = z.zoom, .active = pair.first_active == first, .id = slot };
        if (h.key) |old| if (std.meta.eql(old, key)) continue;
        const node = h.node orelse out.server.desktop_tree.createSceneBuffer(null) catch continue;
        h.node = node;
        const buf = PanelBuffer.create(v.header.width, v.header.height, key.scale) catch continue;
        defer buf.base.drop();
        const w: f32 = @floatFromInt(v.header.width);
        const height: f32 = @floatFromInt(v.header.height);
        var r = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, key.scale);
        r.palette = palette;
        @memset(buf.pixels, 0);
        r.fillRect(0, 0, w, height, .{ .color = palette.surface });
        const zw = @min(122, w / 2);
        const mw = @min(410, @max(0, w - zw - 38));
        r.drawTextCentered(0, 0, 28, height, .{ .content = if (first) "A" else "B", .font_size = 14, .color = if (key.active) palette.accent else palette.fg });
        h.mode = .{ .kind = .{ .button = .{ .label = labels[@backingInt(z.mode)].get(), .selected = key.active, .owner = out, .id = slot, .on_click = cycleMode } }, .computed_x = 28, .computed_y = 2, .computed_width = mw, .computed_height = height - 4 };
        if (mw >= 350) h.mode.kind = .{ .segmented = .{ .labels = @import("control_center/panel.zig").translatedLabels(&labels), .selected = @backingInt(z.mode), .owner = out, .id = slot, .on_change = selectMode } };
        h.zoom = .{ .kind = .{ .stepper = .{ .min = 50, .max = 150, .step = 5, .unit = "%", .value = @floatFromInt(z.zoom), .owner = out, .id = slot, .on_change = zoomChanged } }, .computed_x = w - zw - 4, .computed_y = 2, .computed_width = zw, .computed_height = height - 4 };
        ui.paint.paint(&h.mode, &r);
        ui.paint.paint(&h.zoom, &r);
        if (key.active) r.fillRect(0, height - 1, w, 1, .{ .color = palette.accent });
        node.setDestSize(v.header.width, v.header.height);
        buf.publish(node, key.scale, null);
        node.node.setPosition(v.header.x, v.header.y);
        node.node.setEnabled(true);
        h.key = key;
    }
    const geometry = splitter(out, pair);
    const rows = pair.orientation == .rows;
    const strip = self.hit_strip orelse @import("color.zig").createRect(out.server.desktop_tree, 1, 1, .transparent) catch return;
    self.hit_strip = strip;
    strip.node.setPosition(@as(i32, @intFromFloat(geometry.x)) - @as(i32, if (rows) 0 else 4), @as(i32, @intFromFloat(geometry.y)) - @as(i32, if (rows) 4 else 0));
    strip.setSize(if (rows) area.width else 8, if (rows) 8 else area.height);
    const line = geometry.line(self.grab != null);
    const color = @import("color.zig").Straight.fromRgba(ui.widgets.splitter.color(self.grab != null)).premultiply();
    const divider = self.divider orelse @import("color.zig").createRect(out.server.desktop_tree, 1, 1, color) catch return;
    self.divider = divider;
    @import("color.zig").setRect(divider, color);
    divider.setSize(@intFromFloat(line.w), @intFromFloat(line.h));
    divider.node.setPosition(@intFromFloat(line.x), @intFromFloat(line.y));
}

fn cycleMode(raw: ?*anyopaque, id: usize) void {
    const out: *Output = @ptrCast(@alignCast(raw orelse return));
    const z = zones.settings(&out.server.world.workspaces, @intCast(id)) orelse return;
    zones.changeMode(out.server, @intCast(id), @fromBackingInt(@intCast((@backingInt(z.mode) + 1) % labels.len)));
}

fn selectMode(raw: ?*anyopaque, id: usize, index: usize) void {
    const out: *Output = @ptrCast(@alignCast(raw orelse return));
    zones.changeMode(out.server, @intCast(id), @fromBackingInt(@intCast(index)));
}

pub fn invalidate(self: *Self) void {
    for (&self.headers) |*h| h.key = null;
}

fn zoomChanged(raw: ?*anyopaque, id: usize, pct: f32) void {
    const out: *Output = @ptrCast(@alignCast(raw orelse return));
    const z = zones.edit(&out.server.world.workspaces, @intCast(id)) orelse return;
    z.zoom = @intFromFloat(pct);
    zones.changed(out.server, @intCast(id));
}

fn splitter(out: *Output, pair: format.Zones) ui.widgets.splitter.Geometry {
    const a = out.usableBox();
    const b = zones.View.geometry(a, pair, false).header;
    return .{ .axis = if (pair.orientation == .rows) .horizontal else .vertical, .x = zones.f(if (pair.orientation == .columns) b.x - 4 else b.x), .y = zones.f(if (pair.orientation == .rows) b.y - 4 else b.y), .w = zones.f(a.width), .h = zones.f(a.height) };
}

/// Check the topmost projected node before dispatch so popups and fullscreen
/// windows retain their normal priority.
pub fn press(out: *Output, x: f64, y: f64) bool {
    const self = &out.zone_headers;
    const ws = &out.server.world.workspaces;
    const id = out.workspace_id;
    if (id == 0 or !ws.active) return false;
    const pair = ws.slots[id - 1].zones orelse return false;
    const hit = out.server.world.projection.nodeAt(x, y) orelse return false;
    const on_divider = (if (self.divider) |r| hit.own == &r.node else false) or (if (self.hit_strip) |r| hit.own == &r.node else false);
    for (&self.headers) |*h| {
        const key = h.key orelse continue;
        const on_header = if (h.node) |node| hit.own == &node.node else false;
        if (!on_header and !on_divider) continue;
        if (splitter(out, pair).contains(x, y)) {
            self.grab = .{ .id = id, .initial = pair.first_percent };
            out.server.input.zone_divider = out;
            out.wlr_output.scheduleFrame();
            return true;
        }
        if (!on_header) continue;
        zones.activate(ws, key.id);
        @import("workspaces.zig").focusFallback(out.server, key.id);
        const lx: f32 = @floatCast(x - zones.f(key.box.x));
        const ly: f32 = @floatCast(y - zones.f(key.box.y));
        if (ui.input.hitTest(&h.zoom, lx, ly) != null) {
            ui.widgets.stepper.clickAt(&h.zoom, lx);
        } else if (ui.input.hitTest(&h.mode, lx, ly) != null) {
            if (h.mode.kind == .segmented) ui.widgets.segmented.selectAt(&h.mode, lx) else ui.widgets.button.press(&h.mode);
        }
        out.wlr_output.scheduleFrame();
        if (out.server.layout_autosave) |save| save.changed();
        return true;
    }
    return false;
}

pub fn drag(server: *@import("Server.zig"), release: bool, cancel: bool) bool {
    const out = server.input.zone_divider orelse return false;
    const self = &out.zone_headers;
    const g = self.grab orelse return false;
    if (release or cancel or out.workspace_id != g.id) {
        self.grab = null;
        server.input.zone_divider = null;
        out.wlr_output.scheduleFrame();
    }
    if (out.workspace_id != g.id) return true;
    const pair = &(server.world.workspaces.slots[g.id - 1].zones orelse return true);
    const area = out.usableBox();
    const ratio = if (pair.orientation == .rows) (server.input.cursor.y - zones.f(area.y)) / zones.f(@max(1, area.height)) else (server.input.cursor.x - zones.f(area.x)) / zones.f(@max(1, area.width));
    const percent: u8 = if (cancel) g.initial else @intFromFloat(@round(std.math.clamp(ratio, 0.15, 0.85) * 100));
    if (percent != pair.first_percent) {
        pair.first_percent = percent;
        zones.changed(server, g.id);
    }
    return true;
}
