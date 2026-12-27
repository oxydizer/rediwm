//! Cover-flow presentation of the switcher: the windows in a row of cards on
//! a glossy floor, the selected one facing the viewer and the others turned
//! toward it. Each card's window is laid out flat in its own subtree (pane
//! `card`) and the output pass composes it and draws it turned, with
//! antialiased edges and a reflection (`scene_cover_flow.h`), the way
//! Panorama draws its panes.
//!
//! On a scrolling workspace the row is the taskbar's: the same windows in the
//! same order as its chips (`Taskbar.sortWindows`), the focused window
//! selected first, so Tab and Shift+Tab walk the strip right and left as the
//! taskbar maps it. Elsewhere the row is the switcher's MRU order.
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const Switcher = @import("../Switcher.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Toplevel = @import("../Toplevel.zig");
const Taskbar = @import("../Taskbar.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const projection = @import("../projection.zig");
const col = @import("../color.zig");
const ui = @import("ui");
const theme = ui.theme;
const Anim = ui.anim.Anim;
const gpa = @import("../main.zig").gpa;
pub const layout = @import("cover_flow_layout.zig");

/// `REDIWM_CARDS_MAX`: windows past it are left out of the row.
pub const max_cards = 64;

/// `struct rediwm_card` (scene_cover_flow.h).
pub const Card = extern struct {
    left: f64,
    right: f64,
    left_top: f64,
    left_bottom: f64,
    right_top: f64,
    right_bottom: f64,
    capture: wlr.Box,
    vanish: f32,
    opacity: f32,
    depth: f32,
    radius: f32,
    accent: f32,
    fold: f32 = 0,
};

/// `struct rediwm_cover_flow` (scene_cover_flow.h).
pub const Flow = extern struct {
    source: wlr.Box,
    count: u32,
    reflection: f32,
    reflection_gap: f32,
    reflection_depth: f32,
    accent: [4]f32,
    cards: [max_cards]Card,
};

/// The reflection's opacity at the floor, the gap above it and how far down
/// it fades out, in card heights.
const reflection = 0.3;
const reflection_gap = 0.012;
const reflection_depth = 0.5;
/// The selected window's icon, title and app below the row.
const label_width = 640;
const label_height = 52;
const icon_size = 40;

pub const State = struct {
    enabled: bool = false,
    stage: layout.Stage = undefined,
    area: wlr.Box = undefined,
    /// The shade the cards are drawn over (pane `cards`), under the switcher's tree.
    shade_tree: ?*sn.Tree = null,
    shade: ?*sn.Rect = null,
    label: ?*sn.Buffer = null,
    label_storage: ?*wlr.Buffer = null,
    label_for: ?usize = null,
    /// 0 to 1 as the row fades in.
    appear: Anim = .{},
    /// Last sent to the output, so a settled row sends nothing.
    flow: Flow = std.mem.zeroes(Flow),
};

/// Whether the area is large enough for a row.
pub fn fits(box: wlr.Box) bool {
    return box.width >= 480 and box.height >= 360;
}

pub fn open(self: *Switcher, server: *Server, output: *Output) !void {
    @import("../effects/desktop_cube.zig").cancelAll(server);
    const state = &self.cover;
    const box = output.usableBox();
    state.area = box;
    state.stage = layout.stage(.{ .x = f(box.x), .y = f(box.y), .width = f(box.width), .height = f(box.height) });
    _ = projection.setTreeInert(&self.tree.?.node, true);

    var windows: std.ArrayList(*Toplevel) = .empty;
    defer windows.deinit(gpa);
    const start = try collect(server, output, &windows);
    if (windows.items.len == 0) return;

    const shade_tree = try server.overlay_tree.createSceneTree();
    state.shade_tree = shade_tree;
    shade_tree.node.placeBelow(&self.tree.?.node);
    if (!projection.setTreeCard(&shade_tree.node, -1) or !projection.setTreeOutput(&shade_tree.node, output)) return error.OutOfMemory;
    shade_tree.node.setPosition(box.x, box.y);
    state.shade = try col.createRect(shade_tree, box.width, box.height, shadeColor(0));

    const fill = col.Straight.fromRgba(theme.global.switcherColors().item_bg).premultiply();
    for (windows.items[0..@min(windows.items.len, max_cards)], 0..) |window, index| {
        const tree = try server.overlay_tree.createSceneTree();
        var tree_owned = false;
        defer if (!tree_owned) tree.node.destroy();
        if (!projection.setTreeCard(&tree.node, @intCast(index)) or !projection.setTreeOutput(&tree.node, output)) return error.OutOfMemory;
        tree.node.placeBelow(&shade_tree.node);
        const backing = try col.createRect(tree, 1, 1, fill);
        const icon_image = try PanelBuffer.create(icon_size, icon_size, self.scale);
        defer icon_image.base.drop();
        var renderer = ui.paint.Renderer.init(icon_image.pixels, icon_image.width, icon_image.height, self.scale);
        renderer.fillRect(0, 0, icon_size, icon_size, .{ .color = theme.global.switcherColors().icon_bg, .radius = theme.global.switcher_icon_radius });
        renderer.drawIcon(5, 5, 30, 30, .{ .id = .generic, .color = theme.global.switcherColors().fg });
        const icon = try self.makeNode(&icon_image.base, icon_size, icon_size);
        icon.node.setEnabled(false);
        // Stored first: `cancel` then owns the card's tree and content.
        try self.cards.append(gpa, .{
            .id = window.id,
            .icon = icon,
            .icon_buffer = &icon_image.base,
            .icon_source = .{ .x = 0, .y = 0, .width = @floatFromInt(icon_image.width), .height = @floatFromInt(icon_image.height) },
            .tree = tree,
            .fill = backing,
        });
        tree_owned = true;
        const stored = &self.cards.items[self.cards.items.len - 1];
        _ = try stored.content.addNode(tree, Switcher.ignoreInput);
        Switcher.updatePreview(stored, window);
    }
    state.label = try self.tree.?.createSceneBuffer(null);
    state.label.?.setFilterMode(.bilinear);
    state.label.?.point_accepts_input = Switcher.ignoreInput;
    self.selected = start;
    self.scroll = .{ .to = @floatFromInt(start) };
    state.appear.pulseTo(Taskbar.nowMs(), 0, 1, ui.anim.curveFor(.switcher_open));
}

/// The row's windows, in order, and where the selection starts.
fn collect(server: *Server, output: *Output, windows: *std.ArrayList(*Toplevel)) !usize {
    const scrolling = @import("../scroll_tiling.zig").scrolling(server, output.workspace_id);
    if (scrolling) if (output.taskbar) |bar| {
        var iterator = server.world.toplevels.iterator(.forward);
        while (iterator.next()) |window| if (window.isMapped() and Taskbar.lists(bar, window)) try windows.append(gpa, window);
        Taskbar.sortWindows(bar, windows.items, true);
        // The focused window is the front of the focus stack.
        const focused = focused: {
            var front = server.world.toplevels.iterator(.forward);
            while (front.next()) |window| if (window.isMapped() and Taskbar.lists(bar, window)) break :focused window;
            break :focused null;
        };
        if (focused) |window| for (windows.items, 0..) |candidate, i| if (candidate == window) return @min(i, max_cards - 1);
        return 0;
    };
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |window| {
        if (!window.isMapped() or !@import("../workspaces.zig").visible(window)) continue;
        try windows.append(gpa, window);
    }
    return 0;
}

/// One card along: Tab, Shift+Tab, Left and Right. The row wraps.
pub fn step(self: *Switcher, reverse: bool) void {
    const count = self.cards.items.len;
    self.selected = if (reverse) (self.selected + count - 1) % count else (self.selected + 1) % count;
    self.scroll.retargetTo(Taskbar.nowMs(), @floatFromInt(self.selected), ui.anim.curveFor(.switcher_scroll));
}

fn quad(self: *const Switcher, index: usize, position: f64, focus: f64) layout.Quad {
    return layout.place(self.cover.stage, @as(f64, @floatFromInt(index)) - position, size(self, &self.cards.items[index]), focus);
}

/// The width the row opens around: the selected card's, blended between the
/// two cards the scroll is between.
fn focusWidth(self: *const Switcher, position: f64) f64 {
    if (self.cards.items.len == 0) return self.cover.stage.card_width;
    const last = self.cards.items.len - 1;
    const clamped = std.math.clamp(position, 0, @as(f64, @floatFromInt(last)));
    const below: usize = @intFromFloat(@floor(clamped));
    const above = @min(below + 1, last);
    const fraction = clamped - @floor(clamped);
    const below_width = size(self, &self.cards.items[below]).width;
    const above_width = size(self, &self.cards.items[above]).width;
    return below_width + (above_width - below_width) * fraction;
}

fn size(self: *const Switcher, card: *const Switcher.Card) layout.Size {
    const stack = &card.content;
    if (card.pw == 0 or stack.width <= 0 or stack.height <= 0) return layout.fit(self.cover.stage, 16, 10);
    return layout.fit(self.cover.stage, @floatFromInt(stack.width), @floatFromInt(stack.height));
}

/// The card under a layout point: nearest the selection first, as drawn.
pub fn hit(self: *const Switcher, now: i64, x: f64, y: f64) ?usize {
    const position: f64 = self.scroll.value(now);
    const focus = focusWidth(self, position);
    var best: ?usize = null;
    var best_depth: f32 = std.math.inf(f32);
    for (0..self.cards.items.len) |i| {
        const placed = quad(self, i, position, focus);
        if (placed.opacity <= 0 or !placed.contains(x, y) or placed.depth >= best_depth) continue;
        best = i;
        best_depth = placed.depth;
    }
    return best;
}

pub fn tick(self: *Switcher, output: *Output, now: i64) bool {
    const state = &self.cover;
    const server = output.server;
    const appear = std.math.clamp(state.appear.value(now), 0, 1);
    const position: f64 = self.scroll.value(now);
    const radius = theme.global.radius_lg;
    const focus = focusWidth(self, position);
    col.setRect(state.shade.?, shadeColor(appear * server.config.compositor.switcher_opacity));
    const accent = theme.shellPalette().accent;
    var flow = std.mem.zeroes(Flow);
    flow.source = state.area;
    flow.reflection = reflection;
    flow.reflection_gap = reflection_gap;
    flow.reflection_depth = reflection_depth;
    flow.accent = .{ accent[0], accent[1], accent[2], 1 };
    for (self.cards.items, 0..) |*card, i| {
        if (i >= max_cards) break;
        const flat = size(self, card);
        const placed = layout.place(state.stage, @as(f64, @floatFromInt(i)) - position, flat, focus);
        // Laid out flat at the middle of the area; only the card's own
        // texture ever shows it there.
        const w: i32 = @intFromFloat(@max(1, @round(flat.width)));
        const h: i32 = @intFromFloat(@max(1, @round(flat.height)));
        const capture: wlr.Box = .{
            .x = @intFromFloat(@round(state.stage.center_x - f(w) / 2)),
            .y = @intFromFloat(@round(state.stage.eye_y - f(h) / 2)),
            .width = w,
            .height = h,
        };
        const opacity: f32 = placed.opacity * appear;
        const tree = card.tree.?;
        tree.node.setEnabled(opacity > 0);
        tree.node.setPosition(capture.x, capture.y);
        card.fill.?.setSize(w, h);
        if (card.pw > 0) placeContent(card, w, h);
        flow.cards[i] = .{
            .left = placed.left,
            .right = placed.right,
            .left_top = placed.left_top,
            .left_bottom = placed.left_bottom,
            .right_top = placed.right_top,
            .right_bottom = placed.right_bottom,
            .capture = capture,
            .vanish = placed.vanish,
            .opacity = opacity,
            .depth = placed.depth,
            .radius = radius,
            .accent = if (self.hovered == i and i != self.selected) 1 else 0,
        };
        flow.count = @intCast(i + 1);
    }
    if (!std.meta.eql(flow, state.flow)) {
        state.flow = flow;
        if (server.scene_outputs.get(output.wlr_output)) |out| out.setCoverFlow(&state.flow);
    }
    updateLabel(self, output);
    _ = self.scroll.sampleChanged(now, 0.001);
    _ = state.appear.sampleChanged(now, 0.001);
    return !self.scroll.settled(now) or !state.appear.settled(now);
}

/// The window's surfaces inside its flat card of `w`×`h`, each cut to the
/// window's own bounds like the scene cuts a real one.
fn placeContent(card: *Switcher.Card, w: i32, h: i32) void {
    const stack = &card.content;
    const fx = f(w) / f(stack.width);
    const fy = f(h) / f(stack.height);
    for (stack.active()) |layer| {
        const x1 = @max(layer.x, 0);
        const y1 = @max(layer.y, 0);
        const x2 = @min(layer.x + layer.width, stack.width);
        const y2 = @min(layer.y + layer.height, stack.height);
        const left: i32 = @intFromFloat(@round(f(x1) * fx));
        const top: i32 = @intFromFloat(@round(f(y1) * fy));
        const right: i32 = @intFromFloat(@round(f(x2) * fx));
        const bottom: i32 = @intFromFloat(@round(f(y2) * fy));
        if (right <= left or bottom <= top) {
            layer.node.node.setEnabled(false);
            continue;
        }
        const lw = f(layer.width);
        const lh = f(layer.height);
        const crop: wlr.FBox = .{
            .x = layer.source.x + layer.source.width * f(x1 - layer.x) / lw,
            .y = layer.source.y + layer.source.height * f(y1 - layer.y) / lh,
            .width = layer.source.width * f(x2 - x1) / lw,
            .height = layer.source.height * f(y2 - y1) / lh,
        };
        layer.node.setSourceBox(&crop);
        layer.node.setDestSize(right - left, bottom - top);
        layer.node.node.setPosition(left, top);
        layer.node.node.setEnabled(true);
    }
}

/// The selected window's icon, title and app id, centered below the row.
/// Repainted only when the selection changes.
fn updateLabel(self: *Switcher, output: *Output) void {
    const state = &self.cover;
    const label = state.label orelse return;
    const box = state.area;
    const stage = state.stage;
    const top = stage.eye_y + stage.card_height / 2 + stage.card_height * 0.12;
    const x: i32 = @intFromFloat(@round(stage.center_x - label_width / 2));
    const y: i32 = @intFromFloat(@round(top));
    // The tree sits at the switcher's own origin.
    var ox: c_int = 0;
    var oy: c_int = 0;
    _ = self.tree.?.node.coords(&ox, &oy);
    for (self.cards.items, 0..) |*card, i| {
        self.refreshIcon(card);
        card.icon.node.setEnabled(i == self.selected);
        if (i == self.selected) card.icon.node.setPosition(x - ox + (label_width - icon_size) / 2, y - oy);
    }
    if (state.label_for == self.selected) return;
    const window = output.server.findToplevelById(self.cards.items[self.selected].id) orelse return;
    const width = @min(label_width, box.width);
    const image = PanelBuffer.create(width, label_height, self.scale) catch return;
    defer image.base.drop();
    var renderer = ui.paint.Renderer.init(image.pixels, image.width, image.height, self.scale);
    renderer.drawTextCentered(0, 0, @floatFromInt(width), 26, .{ .content = window.title(), .font_size = theme.global.switcher_title_size, .color = theme.global.switcherColors().fg });
    renderer.drawTextCentered(0, 28, @floatFromInt(width), 22, .{ .content = window.appId(), .font_size = theme.global.switcher_app_size, .color = theme.global.switcherColors().dim });
    _ = image.base.lock();
    if (state.label_storage) |old| old.unlock();
    state.label_storage = &image.base;
    label.setBuffer(&image.base);
    label.setDestSize(width, label_height);
    label.node.setPosition(x - ox + @divTrunc(label_width - width, 2), y - oy + icon_size + 8);
    state.label_for = self.selected;
}

fn shadeColor(alpha: f64) col.Premul {
    const background = theme.global.switcherColors().bg;
    return col.Straight.fromRgba(.{ background[0], background[1], background[2], @floatCast(alpha * 0.82) }).premultiply();
}

/// Ends the row on its output. The card subtrees live beside the switcher's
/// tree, so they go here; `Switcher.cancel` frees the rest.
pub fn deinit(self: *Switcher) void {
    const state = &self.cover;
    if (!state.enabled) return;
    for (self.cards.items) |*card| if (card.tree) |tree| {
        tree.node.destroy();
        card.tree = null;
    };
    if (state.shade_tree) |tree| tree.node.destroy();
    if (state.label_storage) |buffer| buffer.unlock();
    if (self.output) |output| {
        if (output.server.scene_outputs.get(output.wlr_output)) |out| out.setCoverFlow(null);
        output.server.output_renderer.releaseCoverFlow();
    }
    state.* = .{};
}

fn f(value: anytype) f64 {
    return @floatFromInt(value);
}
