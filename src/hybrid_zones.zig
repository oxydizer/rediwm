//! A numbered workspace owns two independently arranged and projected views.
//! Its normal slot holds zone B and its companion (id + count) holds zone A.
const std = @import("std");
const format = @import("config").workspace_layout;
const WS = @import("workspaces.zig");
const Server = @import("Server.zig");
const Top = @import("Toplevel.zig");
const Output = @import("Output.zig");
const Box = @import("wlroots").Box;
const Vec = @import("camera.zig").Vec;
const gpa = @import("main.zig").gpa;

pub fn owner(id: u8) u8 {
    return if (id > WS.count) id - WS.count else id;
}

pub fn active(ws: *const WS, id: u8) u8 {
    if (id == 0 or id > WS.count) return id;
    const pair = ws.slots[id - 1].zones orelse return id;
    return if (pair.first_active) id + WS.count else id;
}

pub fn activate(ws: *WS, id: u8) void {
    if (id == 0) return;
    if (ws.slots[owner(id) - 1].zones) |*pair| pair.first_active = id > WS.count;
}

pub fn settings(ws: *const WS, id: u8) ?format.Zone {
    if (id == 0 or id > WS.slot_count or !ws.active) return null;
    const pair = ws.slots[owner(id) - 1].zones orelse return null;
    return if (id > WS.count) pair.first else pair.second;
}

pub fn edit(ws: *WS, id: u8) ?*format.Zone {
    if (id == 0 or id > WS.slot_count) return null;
    const pair = &(ws.slots[owner(id) - 1].zones orelse return null);
    return if (id > WS.count) &pair.first else &pair.second;
}

pub const View = struct {
    header: Box,
    content: Box,
    logical: Box,
    scale: f64,

    pub fn source(self: View, x: f64, y: f64) Vec {
        return .{ .x = f(self.logical.x) + (x - f(self.content.x)) / self.scale, .y = f(self.logical.y) + (y - f(self.content.y)) / self.scale };
    }
    pub fn display(self: View, x: f64, y: f64) Vec {
        return .{ .x = f(self.content.x) + (x - f(self.logical.x)) * self.scale, .y = f(self.content.y) + (y - f(self.logical.y)) * self.scale };
    }

    pub fn geometry(area: Box, pair: format.Zones, first: bool) View {
        var region = area;
        const rows = pair.orientation == .rows;
        const extent = if (rows) area.height else area.width;
        const cut = @divTrunc(extent * @as(i32, pair.first_percent), 100);
        const len = if (first) cut else extent - cut;
        if (rows) {
            region.height = len;
            if (!first) region.y += cut;
        } else {
            region.width = len;
            if (!first) region.x += cut;
        }
        // Leave the splitter's full pointer target between the two views.
        const gutter = @min(4, @max(0, len - 1));
        if (rows) {
            region.height -= gutter;
            if (!first) region.y += gutter;
        } else {
            region.width -= gutter;
            if (!first) region.x += gutter;
        }
        var header = region;
        header.height = @min(32, @max(0, region.height - 1));
        var content = region;
        content.y += header.height;
        content.height = @max(1, region.height - header.height);
        const zone = if (first) pair.first else pair.second;
        const scale = f(zone.zoom) / 100;
        return .{ .header = header, .content = content, .scale = scale, .logical = .{
            .x = area.x + if (zone.mode == .canvas) zone.pan_x else 0,
            .y = area.y + if (zone.mode == .canvas) zone.pan_y else 0,
            .width = @max(1, round(f(content.width) / scale)),
            .height = @max(1, round(f(content.height) / scale)),
        } };
    }
};

pub fn view(out: *Output, id: u8) ?View {
    if (id == 0 or !out.server.world.workspaces.active or out.server.world.panorama.output == out) return null;
    const pair = out.server.world.workspaces.slots[owner(id) - 1].zones orelse return null;
    return View.geometry(out.usableBox(), pair, id > WS.count);
}

pub fn forWindow(top: *const Top) ?View {
    if (top.fullscreen or top.server.world.overview.contains(top.id)) return null;
    if (settings(&top.server.world.workspaces, top.workspace_id) == null) return null;
    var parent = @constCast(top).parentWindow();
    for (0..32) |_| {
        const p = parent orelse break;
        if (p.fullscreen) return null;
        parent = p.parentWindow();
    }
    return view(WS.outputFor(top) orelse return null, top.workspace_id);
}

pub fn scaleFor(top: *const Top) f64 {
    return if (forWindow(top)) |v| v.scale else 1;
}

pub fn contains(box: Box, x: f64, y: f64) bool {
    return x >= f(box.x) and y >= f(box.y) and x < f(box.x + box.width) and y < f(box.y + box.height);
}

pub fn at(out: *Output, x: f64, y: f64) ?u8 {
    const id = out.workspace_id;
    if (id == 0) return null;
    const first = view(out, id + WS.count) orelse return null;
    if (contains(first.content, x, y) or contains(first.header, x, y)) return id + WS.count;
    const second = view(out, id) orelse return null;
    return if (contains(second.content, x, y) or contains(second.header, x, y)) id else null;
}

pub fn setArrangement(server: *Server, selected: u8, choice: usize) void {
    if (selected == 0 or selected > WS.count or choice > 2) return;
    var id = selected;
    const ws = &server.world.workspaces;
    if (choice == 0 and ws.slots[id - 1].zones == null) return;
    if (!ws.active) {
        const display = server.getDefaultOutput() orelse return;
        @import("config_runtime/workspace_controls.zig").chooseMode(server, .tiling);
        id = display.workspace_id;
        if (id == 0) return;
    }
    const slot = &ws.slots[id - 1];
    const out = slot.output orelse server.getDefaultOutput() orelse return;
    if (server.world.panorama.output == out) @import("world/panorama.zig").close(server);
    if (server.layout_autosave) |a| a.touch(&.{ id, id + WS.count });
    WS.cancelGestures(server);
    WS.finishTransitions(server);
    const peer = &ws.slots[id + WS.count - 1];
    if (choice == 0) {
        merge(server, id);
    } else {
        if (slot.zones == null) {
            slot.exists = true;
            slot.output = out;
            slot.zones = .{};
            peer.* = .{ .exists = true, .output = out, .box = out.usableBox() };
        }
        slot.zones.?.orientation = if (choice == 1) .rows else .columns;
    }
    server.undo.clear();
    changed(server, id);
}

/// Merge live memberships before discarding the companion layout. This also
/// handles loading a single-zone snapshot over a split workspace.
pub fn merge(server: *Server, id: u8) void {
    const ws = &server.world.workspaces;
    const companion = id + WS.count;
    var it = server.world.toplevels.iterator(.forward);
    while (it.next()) |top| if (top.workspace_id == companion) {
        top.workspace_id = id;
        top.auto_seen = null;
        top.auto_anchor = null;
        top.auto_reinsert = null;
        if (top.activated) ws.slots[id - 1].focus = top.id;
    };
    ws.slots[companion - 1] = .{};
    ws.tiler.trees[companion - 1].deinit(gpa);
    ws.tiler.strips[companion - 1].deinit(gpa);
    ws.tiler.motions[companion - 1] = .{};
    if (ws.slots[id - 1].zones) |pair| pair.deinit(gpa);
    ws.slots[id - 1].zones = null;
    if (server.input.open_control_center) |cc| @import("control_center/sections/zone_wallpaper.zig").workspaceMerged(cc, id);
}

/// Fit a newly mapped floating window, or a Classic window whose header
/// would otherwise be outside its fixed view. Canvas positions stay free.
pub fn fitWindow(top: *Top, initial: bool) void {
    if (top.fullscreen or top.maximized or top.tile != null or top.auto_target != null) return;
    const v = forWindow(top) orelse return;
    const z = settings(&top.server.world.workspaces, top.workspace_id).?;
    if (z.mode != .classic and !initial) return;
    const box = v.logical;
    const grip = @min(32, @max(1, top.chrome_width));
    const x = std.math.clamp(top.x, box.x - @max(0, top.chrome_width - grip), box.x + @max(0, box.width - grip));
    const y = std.math.clamp(top.y, box.y, box.y + @max(0, box.height - @max(24, top.titlebarHeight())));
    if (top.x != x or top.y != y) top.setPosition(x, y);
}

pub fn cameraAction(server: *Server, action: @import("config").keybinds.Action) bool {
    const ws = &server.world.workspaces;
    if (!ws.active) return false;
    const focused = @import("ipc/handlers.zig").findFocusedToplevel(server);
    const out = (if (focused) |top| WS.outputFor(top) else null) orelse server.getDefaultOutput() orelse return false;
    const id = active(ws, out.workspace_id);
    const z = edit(ws, id) orelse return false;
    switch (action) {
        .camera_zoom_in, .camera_zoom_out, .camera_zoom_reset => {
            z.zoom = switch (action) {
                .camera_zoom_in => @min(150, z.zoom + 5),
                .camera_zoom_out => @max(50, z.zoom - 5),
                else => 100,
            };
            changed(server, id);
        },
        .pan_left, .pan_right, .pan_up, .pan_down => {
            if (z.mode != .canvas) return false;
            const v = view(out, id) orelse return false;
            switch (action) {
                .pan_left => z.pan_x -= v.logical.width,
                .pan_right => z.pan_x += v.logical.width,
                .pan_up => z.pan_y -= v.logical.height,
                .pan_down => z.pan_y += v.logical.height,
                else => unreachable,
            }
            z.pan_x = std.math.clamp(z.pan_x, -(1 << 20), 1 << 20);
            z.pan_y = std.math.clamp(z.pan_y, -(1 << 20), 1 << 20);
            panChanged(server, id);
        },
        else => return false,
    }
    return true;
}

pub fn reveal(top: *Top) void {
    const z = edit(&top.server.world.workspaces, top.workspace_id) orelse return;
    if (z.mode != .canvas or !top.in_world or top.minimized) return;
    const v = forWindow(top) orelse return;
    // Keep the titlebar accessible, even for a window larger than the zone.
    const width = @min(top.chrome_width, v.logical.width);
    const height = @min(top.chrome_height, v.logical.height);
    const x = std.math.clamp(v.logical.x, top.x + width - v.logical.width, top.x);
    const y = std.math.clamp(v.logical.y, top.y + height - v.logical.height, top.y);
    if (x == v.logical.x and y == v.logical.y) return;
    z.pan_x = std.math.clamp(z.pan_x + (x - v.logical.x), -(1 << 20), 1 << 20);
    z.pan_y = std.math.clamp(z.pan_y + (y - v.logical.y), -(1 << 20), 1 << 20);
    panChanged(top.server, top.workspace_id);
}

pub fn changed(server: *Server, id: u8) void {
    const ws = &server.world.workspaces;
    const out = ws.slots[owner(id) - 1].output orelse return;
    ws.tiler.quiet = true;
    ws.tiler.schedule(server);
    server.world.presented = null;
    var it = server.world.toplevels.iterator(.forward);
    while (it.next()) |top| {
        if (owner(top.workspace_id) != owner(id)) continue;
        if (top.maximized and !top.fullscreen) top.setMaximizedOn(out) else if (top.tile) |tile| top.setTiledOn(out, tile) else fitWindow(top, false);
        top.applyVisualTransform(Top.nowMs());
    }
    syncUnmanaged(server);
    if (server.scene_outputs.get(out.wlr_output)) |scene| scene.damageWhole();
    server.scheduleFrames();
    if (server.input.open_control_center) |cc| if (cc.showingPage(.desktop)) cc.refresh();
}

pub fn panChanged(server: *Server, id: u8) void {
    var it = server.world.toplevels.iterator(.forward);
    while (it.next()) |top| if (top.workspace_id == id) top.applyVisualTransform(Top.nowMs());
    server.world.presented = null;
    syncUnmanaged(server);
    if (server.layout_autosave) |a| a.changed();
    server.scheduleFrames();
}

fn syncUnmanaged(server: *Server) void {
    if (server.xwayland == null) return;
    var nodes = server.world.tree.children.iterator(.forward);
    while (nodes.next()) |node| {
        const data = @import("scene_data.zig").SceneData.fromNode(node) orelse continue;
        if (data.role == .xwayland_unmanaged) data.role.xwayland_unmanaged.syncWorkspaceVisibility();
    }
}

pub fn changeMode(server: *Server, id: u8, mode: format.ZoneMode) void {
    const z = edit(&server.world.workspaces, id) orelse return;
    if (z.mode == mode) return;
    z.mode = mode;
    if (server.layout_autosave) |a| a.touch(&.{id});
    if (mode == .scrolling) @import("scroll_tiling.zig").arrangeSnapped(server, id);
    changed(server, id);
}

pub fn destination(top: *const Top) ?u8 {
    const out = WS.outputFor(top) orelse return null;
    const input = &top.server.input;
    const dest = at(out, input.cursor.x, input.cursor.y) orelse return null;
    return if (owner(dest) == owner(top.workspace_id) and dest != top.workspace_id) dest else null;
}

pub fn preview(top: *Top) bool {
    const id = destination(top) orelse return false;
    const v = view(WS.outputFor(top).?, id) orelse return false;
    top.server.input.move_snap.preview.show(top.server.overlay_tree, v.content);
    return true;
}

pub fn drop(top: *Top, offset: ?Vec) bool {
    const id = destination(top) orelse return false;
    const out = WS.outputFor(top) orelse return false;
    const v = view(out, id) orelse return false;
    const pos = v.source(top.server.input.cursor.x, top.server.input.cursor.y);
    const ws = &top.server.world.workspaces;
    @import("layout_undo.zig").includeDestination(top.server, id);
    ws.moveBetweenPanes(top, id, false);
    if (!ws.tiles(id)) {
        top.clearAutoTile(true);
        const grab = offset orelse Vec{ .x = f(top.chrome_width) / 2, .y = f(top.titlebarHeight()) / 2 };
        top.setPosition(round(pos.x - grab.x), round(pos.y - grab.y));
    }
    return true;
}

pub fn round(v: f64) i32 {
    return @intFromFloat(@round(v));
}
pub fn f(v: anytype) f64 {
    return @floatFromInt(v);
}
