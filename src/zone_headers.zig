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
const SceneData = @import("scene_data.zig").SceneData;
const Self = @This();

pub const Target = struct {
    output: *Output,
    part: enum { first, second, row_divider, column_divider },

    pub fn resizeCursor(target: Target) ?[*:0]const u8 {
        return switch (target.part) {
            .row_divider => "row-resize",
            .column_divider => "col-resize",
            .first, .second => null,
        };
    }
};

const labels = [_]i18n.Message{ i18n.msg("Classic"), i18n.msg("Canvas"), i18n.msg("Tiling"), i18n.msg("Scrolling"), i18n.msg("Master–stack") };
const Header = struct {
    node: ?*sn.Buffer = null,
    data: SceneData = undefined,
    key: ?Key = null,
    mode: W = .{ .kind = .container },
    settings: W = .{ .kind = .container },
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
tree: ?*sn.Tree = null,
wallpapers: @import("zone_wallpapers.zig") = .{},
divider_data: SceneData = undefined,
headers: [2]Header = .{ .{}, .{} },
divider: ?*sn.Rect = null,
hit_strip: ?*sn.Rect = null,
grab: ?struct { id: u8, initial: u8 } = null,

pub fn deinit(self: *Self) void {
    self.wallpapers.deinit();
    if (self.tree) |tree| tree.node.destroy();
    self.* = .{};
}

pub fn sync(self: *Self, out: *Output) void {
    const ws = &out.server.world.workspaces;
    const id = out.workspace_id;
    if (id == 0 or !ws.active or ws.slots[id - 1].zones == null or out.server.world.panorama.output == out or out.server.world.overview.active()) {
        if (out.server.input.zone_divider == out) out.server.input.zone_divider = null;
        if (self.tree != null) self.deinit();
        return;
    }
    // The desktop tiles own input even over transparent pixels. Keep both
    // paint and picking above them and below the window frames.
    const tree = self.tree orelse blk: {
        const tree = out.server.world.tree.createSceneTree() catch return;
        if (!@import("projection.zig").setTreeOutput(&tree.node, out)) {
            tree.node.destroy();
            return;
        }
        tree.node.placeAbove(&out.server.world_desktop_tree.node);
        self.tree = tree;
        break :blk tree;
    };
    const pair = ws.slots[id - 1].zones.?;
    const area = out.usableBox();
    const palette = ui.theme.shellPalette();
    for (&self.headers, 0..) |*h, i| {
        const first = i == 0;
        const slot: u8 = if (first) id + format.workspace_count else id;
        const z = if (first) pair.first else pair.second;
        const v = zones.View.geometry(area, pair, first);
        self.wallpapers.sync(out, slot, z.wallpaper, v.content);
        if (v.header.width <= 0 or v.header.height <= 0) {
            if (h.node) |n| n.node.setEnabled(false);
            h.key = null;
            continue;
        }
        const key: Key = .{ .box = v.header, .scale = out.wlr_output.scale, .mode = z.mode, .percent = z.zoom, .active = pair.first_active == first, .id = slot };
        if (h.key) |old| if (std.meta.eql(old, key)) continue;
        const node = h.node orelse blk: {
            const node = tree.createSceneBuffer(null) catch continue;
            h.data = .{ .role = .{ .zone_control = .{ .output = out, .part = if (first) .first else .second } } };
            h.data.attach(&node.node);
            h.node = node;
            break :blk node;
        };
        const buf = PanelBuffer.create(v.header.width, v.header.height, key.scale) catch continue;
        defer buf.base.drop();
        const w: f32 = @floatFromInt(v.header.width);
        const height: f32 = @floatFromInt(v.header.height);
        var r = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, key.scale);
        r.palette = palette;
        @memset(buf.pixels, 0);
        r.fillRect(0, 0, w, height, .{ .color = palette.surface });
        const zw = @min(122, w / 2);
        const cog_width = @min(32, @max(0, w - zw - 26));
        const cog_x = w - zw - 6 - cog_width;
        // On a narrow split the zone letter doubles as the mode button.
        const compact = cog_x < 88;
        const mode_x: f32 = if (compact) 2 else 28;
        const mw = @min(410, @max(0, cog_x - mode_x - 2));
        const letter: []const u8 = if (first) "A" else "B";
        if (!compact) r.drawTextCentered(0, 0, 28, height, .{ .content = letter, .font_size = 14, .color = if (key.active) palette.accent else palette.fg });
        h.mode = .{ .kind = .{ .button = .{ .label = if (compact) letter else labels[@backingInt(z.mode)].get(), .selected = key.active, .owner = out, .id = slot, .on_click = cycleMode } }, .computed_x = mode_x, .computed_y = 2, .computed_width = mw, .computed_height = height - 4 };
        if (mw >= 350) h.mode.kind = .{ .segmented = .{ .labels = @import("control_center/panel.zig").translatedLabels(&labels), .selected = @backingInt(z.mode), .owner = out, .id = slot, .on_change = selectMode } };
        h.settings = .{ .kind = .{ .button = .{ .variant = .ghost, .icon = .settings, .icon_scale = 0.56, .label = i18n.tr("Zone settings"), .owner = out, .id = slot, .on_click = openSettings } }, .computed_x = cog_x, .computed_y = 2, .computed_width = cog_width, .computed_height = height - 4 };
        h.zoom = .{ .kind = .{ .stepper = .{ .min = 50, .max = 150, .step = 5, .unit = "%", .value = @floatFromInt(z.zoom), .owner = out, .id = slot, .on_change = zoomChanged } }, .computed_x = w - zw - 4, .computed_y = 2, .computed_width = zw, .computed_height = height - 4 };
        ui.paint.paint(&h.mode, &r);
        ui.paint.paint(&h.settings, &r);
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
    self.divider_data = .{ .role = .{ .zone_control = .{ .output = out, .part = if (rows) .row_divider else .column_divider } } };
    const strip = self.hit_strip orelse @import("color.zig").createRect(tree, 1, 1, .transparent) catch return;
    self.hit_strip = strip;
    self.divider_data.attach(&strip.node);
    strip.node.setPosition(@as(i32, @intFromFloat(geometry.x)) - @as(i32, if (rows) 0 else 4), @as(i32, @intFromFloat(geometry.y)) - @as(i32, if (rows) 4 else 0));
    strip.setSize(if (rows) area.width else 8, if (rows) 8 else area.height);
    const line = geometry.line(self.grab != null);
    const color = @import("color.zig").Straight.fromRgba(ui.widgets.splitter.color(self.grab != null)).premultiply();
    const divider = self.divider orelse @import("color.zig").createRect(tree, 1, 1, color) catch return;
    self.divider = divider;
    self.divider_data.attach(&divider.node);
    @import("color.zig").setRect(divider, color);
    divider.setSize(@intFromFloat(line.w), @intFromFloat(line.h));
    divider.node.setPosition(@intFromFloat(line.x), @intFromFloat(line.y));
}

fn openSettings(raw: ?*anyopaque, id: usize) void {
    const out: *Output = @ptrCast(@alignCast(raw orelse return));
    @import("control_center/sections/zone_wallpaper.zig").open(out, @intCast(id));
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

pub fn press(target: Target, x: f64, y: f64) void {
    const out = target.output;
    const self = &out.zone_headers;
    const ws = &out.server.world.workspaces;
    const id = out.workspace_id;
    if (id == 0 or !ws.active) return;
    const pair = ws.slots[id - 1].zones orelse return;
    if (target.resizeCursor()) |cursor| {
        self.grab = .{ .id = id, .initial = pair.first_percent };
        out.server.input.zone_divider = out;
        out.server.input.setNamedCursor(cursor);
        out.wlr_output.scheduleFrame();
        return;
    }
    const h = &self.headers[if (target.part == .first) @as(usize, 0) else 1];
    const key = h.key orelse return;
    zones.activate(ws, key.id);
    @import("workspaces.zig").focusFallback(out.server, key.id);
    const lx: f32 = @floatCast(x - zones.f(key.box.x));
    const ly: f32 = @floatCast(y - zones.f(key.box.y));
    if (ui.input.hitTest(&h.zoom, lx, ly) != null) {
        ui.widgets.stepper.clickAt(&h.zoom, lx);
    } else if (ui.input.hitTest(&h.settings, lx, ly) != null) {
        ui.widgets.button.press(&h.settings);
    } else if (ui.input.hitTest(&h.mode, lx, ly) != null) {
        if (h.mode.kind == .segmented) ui.widgets.segmented.selectAt(&h.mode, lx) else ui.widgets.button.press(&h.mode);
    }
    out.wlr_output.scheduleFrame();
    if (out.server.layout_autosave) |save| save.changed();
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
