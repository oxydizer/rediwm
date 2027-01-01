//! Live window surfaces for the Start and Launcher app detail view. UI layout and hit testing
//! stay in the widget tree; only intersecting cards borrow preview buffers.
const std = @import("std");
const gpa = @import("../main.zig").gpa;
const ui = @import("ui");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const binding = @import("../switcher/preview.zig");
const projection = @import("../projection.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const StartMenu = @import("StartMenu.zig");
const Widget = ui.layout.Widget;
const windows_view = @import("menu_view_windows.zig");
const geometry = @import("../switcher/preview_geometry.zig");

const max_visible = geometry.max_start_visible;
const Slot = struct {
    tree: *sn.Tree,
    chrome: *sn.Buffer,
    backing: *sn.Buffer,
    content: binding.Stack = .{},
    id: ?u64 = null,
    used: bool = false,
    stamp: ?u64 = null,
    width: i32 = 0,
    height: i32 = 0,
    scale: f32 = 0,

    fn create(parent: *sn.Tree) !Slot {
        const tree = try parent.createSceneTree();
        errdefer tree.node.destroy();
        const backing = try tree.createSceneBuffer(null);
        backing.point_accepts_input = noInput;
        const pixel = try PanelBuffer.create(1, 1, 1);
        defer pixel.base.drop();
        pixel.pixels[0] = @import("preview_card_paint.zig").backing_pixel;
        backing.setBuffer(&pixel.base);
        const body = try tree.createSceneTree();
        const chrome = try tree.createSceneBuffer(null);
        chrome.point_accepts_input = noInput;
        chrome.setFilterMode(.bilinear);
        var slot: Slot = .{ .tree = tree, .chrome = chrome, .backing = backing };
        errdefer slot.content.deinit();
        _ = try slot.content.addNode(body, noInput);
        return slot;
    }

    fn clear(slot: *Slot) void {
        if (slot.id == null) return;
        slot.tree.node.setEnabled(false);
        slot.content.clear();
        slot.chrome.setBuffer(null);
        slot.stamp = null;
        slot.id = null;
    }
};

pub const Previews = struct {
    root: ?*sn.Tree = null,
    slots: std.ArrayList(Slot) = .empty,
    chrome_stamp: u64 = 0,

    pub fn clear(self: *Previews) void {
        for (self.slots.items) |*slot| slot.clear();
    }

    pub fn deinit(self: *Previews) void {
        for (self.slots.items) |*slot| slot.content.deinit();
        self.slots.deinit(gpa);
        if (self.root) |root| root.node.destroy();
        self.* = .{};
    }

    fn claim(self: *Previews, root: *sn.Tree, id: u64) ?*Slot {
        switch (geometry.claim(self.slots.items, id)) {
            .reuse, .vacant => |index| return &self.slots.items[index],
            .full => return null,
            .create => {},
        }
        self.slots.ensureUnusedCapacity(gpa, 1) catch return null;
        self.slots.appendAssumeCapacity(Slot.create(root) catch return null);
        return &self.slots.items[self.slots.items.len - 1];
    }

    pub fn sync(self: *Previews, menu: *StartMenu, now: i64) void {
        // Keep the fallback card during projection/slide; live previews never
        // become another owner of the opening/closing animation.
        if (menu.drill == null or menu.state != .open or menu.server.locker != null or
            !menu.slide.settled(now) or menu.projector.progress(now) < 1 or !menu.buffer_node.node.enabled)
            return self.clear();
        const scroll = menu.resultsScroll() orelse return self.clear();
        const inset = @import("menu_preview_band.zig").width;
        var viewport = boxOf(scroll, 0) orelse return self.clear();
        if (ui.widgets.scroll_container.geometry(scroll)) |bar|
            viewport.width = @min(viewport.width, @as(i32, @intFromFloat(@floor(bar.track.x))) - viewport.x);
        if (viewport.width <= 0 or viewport.height <= 0) return self.clear();
        const root = self.root orelse blk: {
            const parent = menu.buffer_node.node.parent orelse return;
            const tree = parent.createSceneTree() catch return;
            self.root = tree;
            break :blk tree;
        };
        const panel = &menu.buffer_node.node;
        const above = if (menu.foreground.layers.tree) |tree| &tree.node else panel;
        root.node.placeAbove(above);
        root.node.setPosition(panel.x, panel.y);
        const Visible = struct { id: u64, row: *const Widget, box: wlr.Box, clip: wlr.Box };
        var visible: [max_visible]Visible = undefined;
        var visible_count: usize = 0;
        var cards: windows_view.CardIterator = .{ .lines = scroll.children };
        while (cards.next()) |row| {
            const index = windows_view.cardIndex(row) orelse continue;
            if (index >= menu.drill_windows.len) continue;
            const box = boxOf(row, inset) orelse continue;
            const clip = intersection(box, viewport) orelse continue;
            if (visible_count == visible.len) break;
            visible[visible_count] = .{ .id = menu.drill_windows[index], .row = row, .box = box, .clip = clip };
            visible_count += 1;
        }
        // Retire offscreen bindings before reusing the slots for newly visible cards.
        for (self.slots.items) |*slot| {
            slot.used = false;
            if (slot.id) |id| {
                if (!geometry.stillVisible(visible[0..visible_count], id)) slot.clear();
            }
        }
        for (visible[0..visible_count]) |card| {
            const id = card.id;
            const box = card.box;
            const clip = card.clip;
            const window = menu.server.findToplevelById(id) orelse continue;
            const slot = self.claim(root, id) orelse continue;
            slot.id = id;
            slot.used = true;
            const live = binding.followWindow(&slot.content, window) != null;
            if (!live or !paintChrome(slot, card.row, box, menu.wlr_output.scale, self.chrome_stamp, menu.dispatcher.focused)) {
                slot.clear();
                continue;
            }
            slot.tree.node.setPosition(box.x, box.y);
            const image = aspectFit(slot.content.width, slot.content.height, box.width, box.height);
            var shown = false;
            for (slot.content.active()) |layer| {
                const at = binding.placement(&slot.content, layer, image.width, image.height) orelse {
                    layer.node.node.setEnabled(false);
                    continue;
                };
                const dst: wlr.Box = .{
                    .x = box.x + image.x + at.left,
                    .y = box.y + image.y + at.top,
                    .width = at.right - at.left,
                    .height = at.bottom - at.top,
                };
                layer.node.setSourceBox(&at.crop);
                shown = placeClipped(layer.node, box, dst, clip) or shown;
            }
            if (!shown or !placeClipped(slot.backing, box, box, clip) or !placeClipped(slot.chrome, box, box, clip)) {
                slot.clear();
                continue;
            }
            slot.tree.node.setEnabled(true);
        }
        for (self.slots.items) |*slot| if (!slot.used) slot.clear();
    }

    pub fn frameDone(self: *const Previews, when: *const std.posix.timespec) void {
        for (self.slots.items) |slot| {
            if (slot.id == null) continue;
            for (slot.content.active()) |layer| {
                if (layer.node.node.visible()) if (binding.getSurface(layer.node)) |surface| surface.sendFrameDone(when);
            }
        }
    }
};

fn noInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

fn boxOf(widget: *const Widget, inset: i32) ?wlr.Box {
    const box = geometry.inwardRect(widget.computed_x, widget.computed_y, widget.computed_width, widget.computed_height, inset) orelse return null;
    return .fromModel(box);
}
fn intersection(a: wlr.Box, b: wlr.Box) ?wlr.Box {
    const clipped = geometry.intersection(a.toModel(), b.toModel()) orelse return null;
    return .fromModel(clipped);
}
fn aspectFit(w: i32, h: i32, max_w: i32, max_h: i32) wlr.Box {
    return .fromModel(geometry.aspectFit(w, h, max_w, max_h));
}

fn placeClipped(node: *sn.Buffer, card: wlr.Box, dst: wlr.Box, viewport: wlr.Box) bool {
    const visible = intersection(dst, viewport) orelse {
        node.node.setEnabled(false);
        return false;
    };
    const clip: ?wlr.Box = if (geometry.revealClip(dst.toModel(), visible.toModel())) |clipped| .fromModel(clipped) else null;
    const x = dst.x - card.x;
    const y = dst.y - card.y;
    if (node.node.x != x or node.node.y != y) node.node.setPosition(x, y);
    if (node.dst_width != dst.width or node.dst_height != dst.height) node.setDestSize(dst.width, dst.height);
    const accepted = projection.setRevealClip(&node.node, clip);
    node.node.setEnabled(accepted);
    return accepted;
}

fn paintChrome(slot: *Slot, row: *const Widget, box: wlr.Box, scale: f32, stamp: u64, focused: ?*const Widget) bool {
    if (slot.stamp == stamp and slot.width == box.width and slot.height == box.height and slot.scale == scale) return true;
    const buf = PanelBuffer.create(box.width, box.height, scale) catch return false;
    defer buf.base.drop();
    var renderer = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
    renderer.palette = @import("panel.zig").menuPalette();
    @import("preview_card_paint.zig").paint(&renderer, row, box, focused);
    slot.chrome.setBuffer(&buf.base);
    slot.stamp = stamp;
    slot.width = box.width;
    slot.height = box.height;
    slot.scale = scale;
    return true;
}

test "Start preview fits portrait and landscape without stretching" {
    try std.testing.expectEqualDeep(wlr.Box{ .x = 20, .y = 0, .width = 160, .height = 90 }, aspectFit(1920, 1080, 200, 90));
    try std.testing.expectEqualDeep(wlr.Box{ .x = 75, .y = 0, .width = 50, .height = 100 }, aspectFit(500, 1000, 200, 100));
}

test "Start preview only shows the card portion inside its viewport" {
    const card: wlr.Box = .{ .x = 10, .y = 10, .width = 200, .height = 148 };
    const viewport: wlr.Box = .{ .x = 5, .y = 30, .width = 210, .height = 55 };
    try std.testing.expectEqualDeep(@as(?wlr.Box, .{ .x = 10, .y = 30, .width = 200, .height = 55 }), intersection(card, viewport));
    try std.testing.expect(intersection(card, .{ .x = 5, .y = 158, .width = 210, .height = 55 }) == null);
}
