//! Seat-owned, frozen MRU indices. Only the last successfully bound snapshot
//! participates in pointer picking. No client buffer or app-id pointer escapes.
const std = @import("std");
const c = @import("native_scene");
const ui = @import("ui");
const layout = @import("switcher/layout.zig");
const identity = @import("switcher/app_identity.zig").appIdentity;
const Anim = ui.anim.Anim;
const max = c.NATIVE_SWITCHER_MAX_WINDOWS;
const Card = struct { group: usize, member: usize, hover: Anim = .{}, stack: Anim = .{} };
const Group = struct { first: usize, front: usize, count: usize = 0 };
const Snapshot = struct { index: usize, placement: layout.CardPlacement };
const Self = @This();

groups: [max]Group = undefined,
cards: [max]Card = undefined,
count: usize = 0,
total: usize = 0,
current: ?usize = null,
scroll: Anim = .{},
expand: Anim = .{},
appear: Anim = .{},
arrow: Anim = .{},
hovered: ?usize = null,
closing: bool = false,
handoff: u64 = 0,

box: c.struct_rediwm_snap,
visible: [max]Snapshot = undefined,
used: usize = 0,

pub fn init(work: c.struct_rediwm_snap, apps: []const []const u8, now: i64) Self {
    const size = layout.diameter(work.width, work.height);
    var self: Self = .{ .box = .{ .x = work.x + @divTrunc(work.width - size, 2), .y = work.y + @divTrunc(work.height - size, 2), .width = size, .height = size }, .total = apps.len };
    for (apps, 0..) |raw, i| {
        const app = identity(raw);
        var g: usize = 0;
        while (g < self.count) : (g += 1) {
            if (app.len != 0 and std.mem.eql(u8, app, identity(apps[self.groups[g].first]))) break;
        }
        if (g == self.count) {
            self.groups[g] = .{ .first = i, .front = i };
            self.count += 1;
        }
        self.cards[i] = .{ .group = g, .member = self.groups[g].count };
        self.cards[i].stack.cancel(@floatFromInt(self.cards[i].member));
        self.groups[g].count += 1;
    }
    self.appear.retargetTo(now, 1, ui.anim.curveFor(.switcher_open));
    return self;
}

pub fn next(self: *const Self, selected: usize, reverse: bool, member: bool) u32 {
    const card = self.cards[selected];
    if (!member and self.count > 1) {
        return @intCast(self.groups[(card.group + (if (reverse) self.count - 1 else 1)) % self.count].front);
    }
    var i = selected;
    while (true) {
        i = (i + (if (reverse) self.total - 1 else 1)) % self.total;
        if (self.cards[i].group == card.group) return @intCast(i);
    }
}

fn depth(self: *const Self, card: Card) usize {
    const g = self.groups[card.group];
    return layout.stackDepth(card.member, g.count, self.cards[g.front].member);
}

pub fn select(self: *Self, selected: usize, now: i64) void {
    const g = self.cards[selected].group;
    self.groups[g].front = selected;
    const curve = ui.anim.curveFor(.switcher_scroll);
    for (self.cards[0..self.total]) |*card| {
        if (card.group == g) card.stack.retargetTo(now, @floatFromInt(self.depth(card.*)), curve);
    }
    if (self.current != g) {
        self.expand.cancel(0);
        if (self.groups[g].count > 1) self.expand.retargetTo(now, 1, curve);
    }
    const page = g / layout.page_size;
    const target: f32 = @floatCast(layout.slotAngle(g, layout.slotCount(self.count, page)));
    if (self.current == null or self.current.? / layout.page_size != page) {
        self.scroll.cancel(target);
    } else {
        const delta = @mod(target - self.scroll.to + std.math.pi, 2 * std.math.pi) - std.math.pi;
        self.scroll.retargetTo(now, self.scroll.to + delta, curve);
    }
    self.current = g;
}

pub fn sample(self: *Self, now: i64) bool {
    const g = self.current.?;
    const frame = layout.Frame.init(self.box.width, self.count, g / layout.page_size, g, self.scroll.value(now), self.expand.value(now), self.appear.value(now));
    var moving = !self.scroll.settled(now) or !self.expand.settled(now) or !self.appear.settled(now);
    self.used = 0;
    // Back to front. A departing fourth card can still be moving through
    // the last visible stack slot until its animated depth reaches three.
    var z: usize = 4;
    while (z > 0) {
        z -= 1;
        for (self.cards[0..self.total], 0..) |*card, i| {
            if (@min(3, self.depth(card.*)) != z) continue;
            if (!card.stack.settled(now)) moving = true;
            const at = frame.place(card.group, card.stack.value(now)) orelse continue;
            self.visible[self.used] = .{ .index = i, .placement = at };
            self.used += 1;
        }
    }
    return moving;
}

pub fn updateHover(self: *Self, now: i64, hovered: ?usize, selected: usize) bool {
    self.hovered = if (self.closing) null else hovered;
    var moving = false;
    for (self.cards[0..self.total], 0..) |*card, i| {
        const target: f32 = if (self.hovered == i and i != selected) 1 else 0;
        if (card.hover.to != target) card.hover.retargetTo(now, target, ui.anim.curveFor(.titlebar_hover));
        if (!card.hover.settled(now)) moving = true;
    }
    @import("switcher/hub.zig").steer(&self.arrow, now, self.count, self.current.? / layout.page_size, if (self.hovered) |i| self.cards[i].group else null, self.scroll.value(now));
    return moving or !self.arrow.settled(now);
}

pub fn pick(self: *const Self, x: f64, y: f64) ?usize {
    var hit: layout.Hit = .{};
    for (self.visible[0..self.used]) |v| {
        const at = v.placement;
        if (at.depth > hit.depth or (at.depth == hit.depth and v.index >= hit.index.?)) continue;
        if (at.sector.arc.radii[1] > at.sector.arc.radii[0] and layout.contains(at.sector, x - @as(f64, @floatFromInt(self.box.x)), y - @as(f64, @floatFromInt(self.box.y)))) hit = .{ .depth = at.depth, .index = v.index };
    }
    return hit.index;
}
