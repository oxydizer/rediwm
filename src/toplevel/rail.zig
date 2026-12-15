//! Per-window rail transitions. Keep the outer frame stable while the client
//! commits the new content size. A parked window keeps its underlying layout.
const std = @import("std");
const wl = @import("wayland").server.wl;
const ui = @import("ui");
const widget = ui.widgets.title_rail;
const anim = ui.anim;
const sn = @import("../node.zig");
const chrome = @import("../chrome.zig");
const glass = @import("../glass.zig");
const Toplevel = @import("../Toplevel.zig");
const Panel = @import("../panel_buffer.zig").PanelBuffer;
const Hit = ui.widgets.title_tabs.Hit;
const empty: chrome.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
const Overlay = struct {
    node: ?*sn.Buffer = null,
    backdrop: ?*glass.Effect = null,
    key: ?u64 = null,
    fn hide(self: *Overlay) void {
        if (self.node) |node| node.node.setEnabled(false);
    }
    fn show(self: *Overlay, top: *Toplevel, box: chrome.Rect, key: u64, background: u32) !?*Panel {
        if (box.w <= 0 or box.h <= 0) {
            self.hide();
            return null;
        }
        if (self.node == null) {
            const node = try top.frame_tree.createSceneBuffer(null);
            node.setFilterMode(.bilinear);
            node.point_accepts_input = Toplevel.chromeAcceptsInput;
            top.chrome_data.attach(&node.node);
            self.node = node;
        }
        const node = self.node.?;
        node.node.setPosition(box.x, box.y);
        node.node.setEnabled(true);
        if (self.key == key) return null;
        const buffer = try Panel.createUninitialized(box.w, box.h, top.render_scale);
        @memset(buffer.pixels, background);
        return buffer;
    }
    // Attach immediately behind the label, above the client. The scene owns
    // the effect and follows the target as it slides, hides or is destroyed.
    fn flyoutTint(self: *Overlay, top: *Toplevel) [4]f32 {
        const node = self.node.?;
        const tokens = &ui.theme.global;
        if (self.backdrop == null) self.backdrop = glass.Engine.attach(top.server.glass_engine, node, &node.node, .panel);
        glass.Effect.configure(self.backdrop, tokens.radius, top.shape_opacity);
        var tint = tokens.glass_strong;
        const minimum_alpha: f32 = if (self.backdrop == null) 0.96 else 0.74;
        tint[3] = @max(tint[3], minimum_alpha);
        return tint;
    }
    fn publish(self: *Overlay, buf: *Panel, box: chrome.Rect, key: u64) void {
        const node = self.node.?;
        node.setBuffer(&buf.base);
        node.setDestSize(box.w, box.h);
        buf.base.drop();
        self.key = key;
    }
};
pub const Band = enum { none, top_tabs, side_tabs };

pub fn secondaryBand(top: *const Toplevel) Band {
    if (!top.hasTabStrip() or !top.hasServerDecorations()) return .none;
    if (top.verticalChrome()) return if (top.sideTabs()) .none else .top_tabs;
    return if (top.sideTabs()) .side_tabs else .none;
}

pub const State = struct {
    band: Band = .none,
    extra: i32 = 0,
    width: anim.Anim = .{},
    outer: i32 = 0,
    wait: Toplevel.ConfigureWait = .none,
    hover: widget.Action = .none,
    highlight: anim.Anim = .{ .property = .opacity },
    reveal: anim.Anim = .{},
    hide_timer: ?*wl.EventSource = null,
    header: chrome.Rect = empty,
    title: Overlay = .{},
    fly: Overlay = .{},
    fly_id: u64 = 0,
    fly_box: chrome.Rect = empty,
    fly_close: chrome.Rect = empty,
    fly_motion: anim.Anim = .{},
    parked: bool = false,
    park: anim.Anim = .{},
    order: u64 = 0,
    dx: i32 = 0,
    dy: i32 = 0,
    pub fn flyHit(self: *const State, x: f64, y: f64) ?Hit {
        if (self.fly_id == 0 or !self.fly_box.contains(x, y)) return null;
        if (self.fly_close.contains(x, y)) return .{ .close = self.fly_id };
        return .{ .tab = self.fly_id };
    }
};

pub fn reset(top: *Toplevel) void {
    const state = &top.rail;
    cancelHide(top);
    state.title.hide();
    state.fly.hide();
    if (state.parked or state.park.active()) {
        top.content_tree.setSurfaceOpacity(1);
        top.content_tree.node.setEnabled(true);
        state.dx = 0;
        state.dy = 0;
        top.applyVisualTransform(Toplevel.nowMs());
    }
    state.* = .{ .title = state.title, .fly = state.fly, .extra = state.extra };
    state.width.cancel(@floatFromInt(state.extra));
}

// A window can lose its last published tab while the rail is expanded.
// Return the borrowed space to a floating client and discard stale flyouts.
pub fn syncLayout(top: *Toplevel) void {
    const state = &top.rail;
    const band = secondaryBand(top);
    if (!top.hasRail() or state.band != band) reset(top);
    state.band = band;
    if (!top.sideTabs() and (state.extra != 0 or state.outer != 0)) {
        const extra = state.extra;
        state.extra = 0;
        state.outer = 0;
        state.wait = .none;
        state.width.cancel(0);
        if (extra > 0 and top.in_world and top.hasServerDecorations() and
            !top.maximized and top.tile == null and top.auto_target == null)
        {
            const client = top.clientGeometry();
            _ = top.requestSize(client.width + extra, client.height);
        }
    }
}

fn refresh(top: *Toplevel) void {
    top.syncChrome(true, Toplevel.nowMs()) catch {};
    top.server.scheduleFrames();
}

fn toggleWidth(top: *Toplevel) void {
    const state = &top.rail;
    const density = top.chromeDensity();
    const base = top.horizontalFrame() - state.extra;
    const outer = if (state.outer != 0) state.outer else top.clientGeometry().width + base + state.extra;
    const min_client = @max(1, top.sizeConstraints().min_width);
    const max_extra: i32 = @intFromFloat(@round((widget.expanded_width - widget.compact_width) * density));
    const limit = @min(@divTrunc(outer * 55, 100) - base, outer - base - min_client);
    const extra = if (state.width.to > 0) @as(i32, 0) else @min(max_extra, limit);
    if (extra != 0 and extra < @as(i32, @intFromFloat(widget.label_threshold * density))) return;
    state.outer = outer;
    state.width.retarget(Toplevel.nowMs(), @floatFromInt(extra), 240, .out_cubic);
    state.fly_motion.cancel(0);
    state.fly_id = 0;
    refresh(top);
}

// Size requests follow the frame clock, with at most one outstanding
// configure. A slow client skips intermediate widths.
fn resize(top: *Toplevel, now: i64) void {
    const state = &top.rail;
    if (state.outer == 0 or state.wait != .none) return;
    const next: i32 = @intFromFloat(@round(state.width.value(now)));
    if (next != state.extra) {
        const delta = next - state.extra;
        state.extra = next;
        const width = @max(1, state.outer - top.horizontalFrame());
        inline for (.{ "tile_target", "maximize_target", "auto_target", "pending_restore" }) |field| {
            if (@field(top, field)) |*target| target.width = @max(1, target.width - delta);
        }
        state.wait = top.requestSize(width, top.clientGeometry().height);
    }
    if (state.width.settled(now) and state.wait == .none) state.outer = 0;
}

pub fn committed(top: *Toplevel) void {
    const state = &top.rail;
    if (state.wait == .none) return;
    if (state.wait == .x11_commit or top.configureCompleted(state.wait)) {
        state.wait = .none;
        top.server.scheduleFrames();
    }
}

pub fn setParked(top: *Toplevel, on: bool) void {
    const state = &top.rail;
    if (on == state.parked) return;
    if (on) {
        var iterator = top.server.world.toplevels.iterator(.forward);
        state.order = 1;
        while (iterator.next()) |other| if (other.rail.parked) {
            state.order = @max(state.order, other.rail.order + 1);
        };
    }
    state.parked = on;
    if (on and top.activated) @import("../workspaces.zig").focusFallback(top.server, if (top.server.world.workspaces.active) top.workspace_id else null);
    state.park.retarget(Toplevel.nowMs(), if (on) 1 else 0, 280, .out_cubic);
    leave(top);
    refresh(top);
}

pub fn press(top: *Toplevel, x: f64, y: f64) bool {
    if (!top.hasRail()) return false;
    switch (top.railLayout().action(x, y)) {
        .toggle => toggleWidth(top),
        .collapse => if (top.rail.parked) top.server.world.focus(top) else setParked(top, true),
        .maximize => {
            if (top.rail.parked) top.server.world.focus(top);
            top.toggleMaximize();
        },
        .close, .minimize => return false,
        .none => {
            if (!top.rail.parked) return false;
            if (top.tabAt(x, y) != .none) return false;
            top.server.input.rail_drag = top;
        },
    }
    return true;
}

// Drop a parked rail over another slot to exchange their order.
pub fn drop(top: *Toplevel, x: f64) void {
    if (!top.rail.parked) return;
    var iterator = top.server.world.toplevels.iterator(.forward);
    while (iterator.next()) |other| {
        if (other == top or !other.rail.parked or !other.frame_tree.node.enabled or other.currentOutput() != top.currentOutput()) continue;
        const local = other.frameLocal(x, top.server.input.cursor.y);
        if (local.x < 0 or local.x >= @as(f64, @floatFromInt(other.chrome_width))) continue;
        std.mem.swap(u64, &top.rail.order, &other.rail.order);
        refresh(top);
        refresh(other);
        return;
    }
    const local = top.frameLocal(x, top.server.input.cursor.y);
    if (local.x >= 0 and local.x < @as(f64, @floatFromInt(top.chrome_width))) top.server.world.focus(top);
}

fn blend(start: i32, end: i32, amount: f32) i32 {
    return start + @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(end - start)) * amount)));
}
pub fn frame(top: *Toplevel, width: i32, height: i32, now: i64) struct { w: i32, h: i32 } {
    const state = &top.rail;
    const outer = if (state.outer != 0) state.outer else width;
    if (!state.parked and !state.park.active()) return .{ .w = outer, .h = height };
    const amount = state.park.value(now);
    const output = top.currentOutput() orelse return .{ .w = outer, .h = height };
    const box = output.usableBox();
    var offset: i32 = 8;
    var iterator = top.server.world.toplevels.iterator(.forward);
    while (iterator.next()) |other| {
        if (other.rail.parked and other.rail.order < state.order and other.workspace_id == top.workspace_id and !other.minimized and other.currentOutput() == output)
            offset += @as(i32, @intFromFloat(@as(f64, @floatFromInt(other.railWidth() + chrome.frameBorder())) * other.worldScale())) + 8;
    }
    const parked_width = top.railWidth() + chrome.frameBorder();
    const viewport_width: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(parked_width)) * top.worldScale()));
    const side = if (ui.theme.global.stackLeft()) offset else box.width - offset - viewport_width;
    const point = top.server.world.toWorld(@floatFromInt(box.x + std.math.clamp(side, 0, @max(0, box.width - viewport_width))), @floatFromInt(box.y + 8));
    state.dx = blend(0, @as(i32, @intFromFloat(@round(point.x))) - top.x, amount);
    state.dy = blend(0, @as(i32, @intFromFloat(@round(point.y))) - top.y, amount);
    top.content_tree.setSurfaceOpacity(1 - amount);
    top.content_tree.node.setEnabled(amount < 1);
    top.applyVisualTransform(now);
    if (!state.parked and state.park.settled(now)) state.park.cancel(0);
    return .{ .w = blend(outer, parked_width, amount), .h = blend(height, @max(1, @as(i32, @intFromFloat(@as(f64, @floatFromInt(box.height - 16)) / top.worldScale()))), amount) };
}

pub fn surfaceMotion(top: *Toplevel) void {
    if (!top.hasRail()) return;
    const cursor = top.server.input.cursor;
    const local = top.frameLocal(cursor.x, cursor.y);
    const previous = top.tab_hover;
    top.tab_hover = 0;
    if (!hover(top, local.x, local.y, .none) and previous != 0) top.syncChrome(false, Toplevel.nowMs()) catch {};
}
pub fn leave(top: *Toplevel) void {
    if (!top.hasRail()) return;
    _ = hover(top, -1, -1, .none);
}
const header_hold_ms = 2500;
const header_motion_ms = 220;

pub fn cancelHide(top: *Toplevel) void {
    if (top.rail.hide_timer) |timer| timer.remove();
    top.rail.hide_timer = null;
}

fn hideHeader(top: *Toplevel) c_int {
    cancelHide(top);
    if (!top.in_world or !top.hasRail()) return 0;
    top.rail.reveal.retarget(Toplevel.nowMs(), 0, header_motion_ms, .out_cubic);
    refresh(top);
    return 0;
}

// Arm once on exit. Motion elsewhere must not extend the deadline or
// keep the frame clock running while the header is stationary.
fn holdHeader(top: *Toplevel) bool {
    if (top.rail.hide_timer != null) return true;
    const timer = top.server.wl_server.getEventLoop().addTimer(*Toplevel, hideHeader, top) catch return false;
    timer.timerUpdate(header_hold_ms) catch {
        timer.remove();
        return false;
    };
    top.rail.hide_timer = timer;
    return true;
}

/// Returns true when a change also repainted the tab hover.
pub fn hover(top: *Toplevel, x: f64, y: f64, hit: Hit) bool {
    if (!top.hasRail()) return false;
    const state = &top.rail;
    const layout = top.railLayout();
    const now = Toplevel.nowMs();
    const action = layout.action(x, y);
    const id = switch (hit) {
        .tab, .close => |id| id,
        else => 0,
    };
    const can_show = state.band == .none and !state.parked and hit == .none and top.in_world;
    const over_header = y >= 0 and (y <= 5 or state.header.contains(x, y) or (layout.bounds().contains(x, y) and y <= 52));
    if (!can_show or over_header) cancelHide(top);
    const show = can_show and (over_header or (state.reveal.to != 0 and holdHeader(top)));
    const fly = layout.side_tabs and !layout.wide and !state.parked and id != 0 and !state.width.active();
    const changed = action != state.hover or show != (state.reveal.to != 0) or fly != (state.fly_motion.to != 0) or (fly and state.fly_id != id);
    if (action != state.hover and action != .none) state.highlight.pulse(now, 0, 1, 160);
    state.hover = action;
    if (show != (state.reveal.to != 0)) state.reveal.retarget(now, if (show) 1 else 0, header_motion_ms, .out_cubic);
    if (fly and state.fly_id != id) {
        state.fly_id = id;
        state.fly_motion.pulse(now, 0, 1, 240);
    } else if (fly != (state.fly_motion.to != 0)) state.fly_motion.retarget(now, if (fly) 1 else 0, 180, .out_cubic);
    if (changed) refresh(top);
    return changed;
}

pub fn tick(top: *Toplevel, now: i64) bool {
    if (!top.hasRail()) return false;
    const state = &top.rail;
    const resizing = state.outer != 0 and state.wait == .none;
    if (resizing) resize(top, now);
    if (state.width.active() and state.width.settled(now)) state.width.cancel(state.width.to);
    // Other rails may have closed, changed width or moved to a new slot.
    if (state.parked and !state.park.active() and !resizing) {
        const size = frame(top, top.chrome_width, top.chrome_height, now);
        if (size.h != top.chrome_height) top.syncChrome(true, now) catch {};
    }
    var changed = resizing;
    var running = state.outer != 0 and state.wait == .none;
    inline for (.{ "park", "reveal", "fly_motion", "highlight" }) |field| {
        const motion = &@field(state, field);
        if (motion.active()) {
            changed = true;
            if (!motion.settled(now)) running = true else if (motion != &state.park or state.parked) motion.cancel(motion.to);
        }
    }
    if (changed) top.syncChrome(state.parked or state.park.active(), now) catch {};
    return running;
}

fn overlayKey(state: chrome.ChromeState, box: chrome.Rect, text: []const u8) u64 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(std.mem.asBytes(&box));
    hash.update(std.mem.asBytes(&state.scale));
    hash.update(text);
    hash.update(std.mem.asBytes(&state.tabs.hover));
    hash.update(std.mem.asBytes(&ui.text.font_generation));
    return hash.final();
}
// The secondary band carries tabs alone when controls and tabs use different axes.
fn paintTabBand(top: *Toplevel, state: chrome.ChromeState, box: chrome.Rect, now: i64) !void {
    const rail = &top.rail;
    const layout = state.tabs.rail.?;
    const highlight = rail.highlight.value(now);
    const key = overlayKey(state, box, state.title) ^ ui.widgets.title_tabs.hash(state.tabs) ^
        std.hash.Wyhash.hash(0, std.mem.asBytes(&highlight)) ^ @as(u64, @backingInt(rail.hover)) ^
        (if (state.icon) |image| image.id else 0);
    const buffer = try rail.title.show(top, box, key, chrome.fillColor().argb()) orelse return;
    var renderer = ui.paint.Renderer.init(buffer.pixels, buffer.width, buffer.height, state.scale);
    const image_data: ?ui.paint.Image = if (state.icon) |image| .{ .pixels = image.pixels, .width = image.size, .height = image.size } else null;
    if (layout.separate) {
        widget.paint(&renderer, state.tabs, .{
            .app = "",
            .title = state.title,
            .image = image_data,
            .hover = rail.hover,
            .highlight = highlight,
            .maximized = state.maximized,
        });
    } else {
        var strip = state.tabs;
        strip.rail = null;
        strip.drag.x -= @floatFromInt(box.x);
        ui.widgets.title_tabs.paint(&renderer, box.w - state.inset_right, state.density, strip, .{ .image = image_data });
    }
    rail.title.publish(buffer, box, key);
}

pub fn overlays(top: *Toplevel, state: chrome.ChromeState, now: i64) !void {
    const rail = &top.rail;
    const layout = state.tabs.rail.?;
    const tokens = &ui.theme.global;
    const width = top.chrome_width - layout.width;
    const start = if (layout.left) layout.width else 0;
    if (rail.band == .side_tabs) {
        rail.header = empty;
        try paintTabBand(top, state, layout.bounds(), now);
    } else if (rail.band == .top_tabs) {
        rail.header = .{ .x = start, .y = 0, .w = width, .h = top.titlebarHeight() };
        try paintTabBand(top, state, rail.header, now);
    } else {
        const header_h = blend(0, @min(top.chrome_height, 33), rail.reveal.value(now));
        rail.header = .{ .x = start, .y = 0, .w = width, .h = header_h };
        const title_key = overlayKey(state, rail.header, state.title) ^ (if (state.icon) |image| image.id else 0);
        if (try rail.title.show(top, rail.header, title_key, chrome.fillColor().argb())) |buffer| {
            var renderer = ui.paint.Renderer.init(buffer.pixels, buffer.width, buffer.height, state.scale);
            if (state.icon) |image| renderer.drawImageSmooth(12, 9, 15, 15, 0, .{ .pixels = image.pixels, .width = image.size, .height = image.size });
            renderer.drawText(37, 0, @floatFromInt(@max(0, width - 49)), 33, .{ .content = state.title, .font_size = tokens.title_size, .color = tokens.window_fg });
            rail.title.publish(buffer, rail.header, title_key);
        }
    }
    const amount = rail.fly_motion.value(now);
    rail.fly_box = empty;
    if (layout.side_tabs and amount > 0 and !layout.wide and width > 0) {
        const geom = layout.geometry(state.tabs);
        for (state.tabs.tabs[geom.first..][0..geom.count], 0..) |entry, i| {
            if (entry.id != rail.fly_id) continue;
            const tab = geom.tab(i);
            const join: i32 = @intFromFloat(if (layout.left) tab.x + tab.w else tab.x);
            const w = blend(0, @min(width, 168), amount);
            const box: chrome.Rect = .{ .x = if (layout.left) join else join - w, .y = @intFromFloat(tab.y), .w = w, .h = @intFromFloat(tab.h) };
            rail.fly_box = box;
            const side = @min(24, @max(0, @min(box.h - 4, w - 12)));
            rail.fly_close = .{ .x = if (layout.left) box.x + 6 else box.x + w - side - 6, .y = box.y + @divTrunc(box.h - side, 2), .w = side, .h = side };
            const key = overlayKey(state, box, entry.title) ^ @as(u64, @intFromBool(entry.active)) ^ @as(u64, @intFromBool(layout.left)) << 1;
            if (try rail.fly.show(top, box, key, 0)) |buffer| {
                var renderer = ui.paint.Renderer.init(buffer.pixels, buffer.width, buffer.height, state.scale);
                var area = widget.rect(box);
                area.x = 0;
                area.y = 0;
                renderer.fillRect(if (layout.left) -tokens.radius else 0, 0, area.w + tokens.radius, area.h, .{ .color = rail.fly.flyoutTint(top), .radius = tokens.radius, .border_width = 1, .border_color = tokens.border_hover });
                if (entry.active) renderer.fillRect(0, 0, area.w, area.h, .{ .color = tokens.surface_hover, .radius = tokens.radius });
                var close = widget.rect(rail.fly_close);
                close.x -= @floatFromInt(box.x);
                close.y -= @floatFromInt(box.y);
                widget.label(&renderer, area, close, entry.title, state.tabs.hover == ui.widgets.title_tabs.key(.{ .close = entry.id }), entry.active, layout.density);
                rail.fly.publish(buffer, box, key);
            }
            return;
        }
    }
    rail.fly.hide();
}
