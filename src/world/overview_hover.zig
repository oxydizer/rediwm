//! Overview hover and wheel magnification. The preview under the pointer grows
//! a little and the wheel zooms it further about the pointer. Each is a
//! presentation offset relative to the card's grid rectangle. A magnified preview
//! is drawn above its neighbors; `restack` puts the scene order back on exit.
const World = @import("../World.zig");
const Top = @import("../Toplevel.zig");
const Self = @import("overview.zig");
const cards_mod = @import("overview_cards.zig");
const model = @import("desktop_model").overview;
const Rect = @import("desktop_model").geometry.FRect;
const scene_data = @import("../scene_data.zig");
const anim = @import("ui").anim;
const gpa = @import("../main.zig").gpa;

/// A preview raised above the frame that was directly over it.
pub const Lift = struct { id: u64, above: ?u64 };

/// Grid rectangle plus magnification, in layout coordinates.
pub fn rect(card: *const cards_mod.Card, now: i64) Rect {
    const magnify: f64 = card.magnify.value(now);
    return .{
        .x = card.target.x + card.shift_x.value(now),
        .y = card.target.y + card.shift_y.value(now),
        .width = card.target.width * magnify,
        .height = card.target.height * magnify,
    };
}

pub fn moving(self: *const Self, now: i64) bool {
    for (self.cards.items) |card| {
        if (!card.magnify.settled(now) or !card.shift_x.settled(now) or !card.shift_y.settled(now)) return true;
    }
    return false;
}

/// Follow the pointer: `id` is the preview under it, or null over empty space.
pub fn hover(self: *Self, world: *World, id: ?u64) void {
    if (self.hovered == id) return;
    world.server.input.zoom_scroll.reset();
    if (self.hovered) |old| if (cards_mod.find(self, old)) |card| settle(card, .{ .factor = 1, .rect = card.target });
    self.hovered = id;
    if (id) |new| if (cards_mod.find(self, new)) |card| {
        if (Self.find(world, new)) |top| lift(self, top);
        settle(card, model.hovered(card.target, cards_mod.area(self)));
    };
    world.server.scheduleFrames();
}

/// Wheel zoom of the hovered preview, keeping the point under (x, y) fixed.
/// Negative steps (wheel up) zoom in.
pub fn zoom(self: *Self, world: *World, steps: i32, x: f64, y: f64) void {
    if (self.returning) return;
    const id = self.hovered orelse return;
    const card = cards_mod.find(self, id) orelse return;
    const top = Self.find(world, id) orelse return;
    const current: f64 = card.magnify.to;
    const next = model.zoomed(card.target, .{ .factor = current, .rect = .{
        .x = card.target.x + card.shift_x.to,
        .y = card.target.y + card.shift_y.to,
        .width = card.target.width * current,
        .height = card.target.height * current,
    } }, steps, x, y, @floatFromInt(top.chrome_width), cards_mod.area(self)) orelse {
        world.server.input.zoom_scroll.reset();
        return;
    };
    settle(card, next);
    world.server.scheduleFrames();
}

/// Undo the scene raises, newest first, before the overview lets go of its windows.
pub fn restack(self: *Self, world: *World) void {
    var i = self.lifts.items.len;
    while (i > 0) {
        i -= 1;
        const entry = self.lifts.items[i];
        const top = byId(world, entry.id) orelse continue;
        const above = byId(world, entry.above orelse continue) orelse continue;
        if (top.frame_tree.node.parent != above.frame_tree.node.parent) continue;
        top.frame_tree.node.placeBelow(&above.frame_tree.node);
    }
    self.lifts.clearRetainingCapacity();
}

fn lift(self: *Self, top: *Top) void {
    const node = &top.frame_tree.node;
    const parent = node.parent orelse return;
    var above: ?u64 = null;
    var found = false;
    var iterator = parent.children.iterator(.forward);
    while (iterator.next()) |sibling| {
        if (sibling == node) {
            found = true;
            continue;
        }
        if (!found) continue;
        const data = scene_data.SceneData.fromNode(sibling) orelse continue;
        if (data.role != .toplevel) continue;
        above = data.role.toplevel.id;
        break;
    }
    // Already above every other window: nothing to raise or restore.
    const id = above orelse return;
    self.lifts.append(gpa, .{ .id = top.id, .above = id }) catch return;
    node.raiseToTop();
}

fn byId(world: *World, id: u64) ?*Top {
    var iterator = world.toplevels.iterator(.forward);
    while (iterator.next()) |top| if (top.id == id) return top;
    return null;
}

fn settle(card: *cards_mod.Card, goal: model.Magnified) void {
    const now = anim.nowMs();
    const curve = anim.curveFor(.window_zoom);
    card.magnify.retargetTo(now, @floatCast(goal.factor), curve);
    card.shift_x.retargetTo(now, @floatCast(goal.rect.x - card.target.x), curve);
    card.shift_y.retargetTo(now, @floatCast(goal.rect.y - card.target.y), curve);
}
