//! Native host of the exact production Transfers panel rows, graph and
//! controls. Intents carry a live connection and semantic job stamp, not a
//! pointer or a row index that can be reused after a disconnect.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const panel = @import("../transfers/panel_contract.zig");
const rows = @import("../transfers/popup_rows.zig");
const model_mod = @import("../transfers/model.zig");
const Box = @import("native.zig").Box;
const Position = @import("config").types.TaskbarPosition;
const placement = @import("native_popup.zig");
const Rect = ui.widgets.field.Rect;
const Button = ui.widgets.button;
const Model = model_mod.Model;
const Job = model_mod.Job;
const Focus = panel.Focus;
const Hit = panel.Hit;
const Menu = @This();
const surface = @import("../shell_surface_geometry.zig");
const Raster = surface.Raster;

pub const Intent = struct { role: Focus, id: u64, epoch: u64, stamp: u64 };

open: bool = false,
box: Box = .{},
factor: f32 = 1,
tail: placement.Tail = .{},
height: f32 = 300,
footer_height: f32 = panel.footer,
list_top: f32 = panel.header,
content_height: f32 = 0,
scroll: f32 = 0,
selected: ?u64 = null,
armed_cancel: ?u64 = null,
armed_stamp: u64 = 0,
pointer: ?[2]f32 = null,
pressed: ?Intent = null,
focus: ?Intent = null,
hits: [288]Hit = undefined,
hit_count: usize = 0,
paint_stamps: [288]?u64 = @splat(null),
painting_model: ?*const Model = null,
epoch: u64 = 0,
paint_epoch: u64 = 0,
painted: ?struct { raster: Raster, model: *const Model, revision: u64 } = null,

pub fn show(self: *Menu, model: *const Model, epoch: u64) void {
    if (!model.present()) return;
    self.* = .{ .open = true, .epoch = epoch };
}

pub fn dismiss(self: *Menu) void {
    self.* = .{};
}

fn fixed(role: Focus) bool {
    return role == .pause_all or role == .open_files or role == .clear_done;
}

fn contains(rect: Rect, p: [2]f32) bool {
    return p[0] >= rect.x and p[0] < rect.x + rect.w and p[1] >= rect.y and p[1] < rect.y + rect.h;
}

fn clipped(rect: Rect, clip: Rect) Rect {
    const x = @max(rect.x, clip.x);
    const y = @max(rect.y, clip.y);
    return .{ .x = x, .y = y, .w = @max(0, @min(rect.x + rect.w, clip.x + clip.w) - x), .h = @max(0, @min(rect.y + rect.h, clip.y + clip.h) - y) };
}

fn jobFor(model: *const Model, role: Focus, id: u64) ?*const Job {
    const jobs = if (role == .done_row or role == .show or role == .dismiss_done) model.doneJobs() else model.liveJobs();
    for (jobs) |*job| if (job.id == id) return job;
    return null;
}

fn jobHash(hash: *std.hash.Wyhash, job: *const Job) void {
    std.hash.autoHash(hash, job.id);
    std.hash.autoHash(hash, job.started_at_ms);
    std.hash.autoHash(hash, job.kind);
    std.hash.autoHash(hash, job.state);
    std.hash.autoHash(hash, job.cancel_requested);
    std.hash.autoHash(hash, job.conflict);
    std.hash.autoHash(hash, job.choose_files);
    std.hash.autoHash(hash, job.retryable);
    hash.update(job.destination.slice());
}

fn stamp(model: *const Model, role: Focus, id: u64) ?u64 {
    var hash = std.hash.Wyhash.init(0);
    std.hash.autoHash(&hash, role);
    switch (role) {
        .open_files => {},
        .clear_done => {
            if (model.doneJobs().len == 0) return null;
            for (model.doneJobs()) |*job| jobHash(&hash, job);
        },
        .pause_all => {
            if (model.summary().pausable == 0) return null;
            for (model.liveJobs()) |*job| jobHash(&hash, job);
        },
        .row, .pause, .@"resume", .cancel, .resolve, .choose, .stop_seeding, .destination, .done_row, .dismiss_done, .show => {
            const job = jobFor(model, role, id) orelse return null;
            switch (role) {
                .cancel => if (job.cancel_requested or job.state.isTerminal() or job.state == .seeding) return null,
                .pause => if (job.state.isTerminal() or job.state == .seeding or job.kind == .extract or job.choose_files or job.cancel_requested) return null,
                .@"resume" => if (!job.canRetry()) return null,
                .resolve => if (!job.conflict) return null,
                .choose => if (!job.choose_files) return null,
                .stop_seeding => if (job.state != .seeding) return null,
                .destination, .done_row, .show => if (job.destination.len == 0) return null,
                else => {},
            }
            jobHash(&hash, job);
        },
        else => return null,
    }
    return hash.final();
}

pub fn valid(intent: Intent, model: *const Model, epoch: u64) bool {
    return intent.epoch == epoch and stamp(model, intent.role, intent.id) == intent.stamp;
}

fn makeIntent(self: *const Menu, model: *const Model, index: usize) ?Intent {
    const hit = self.hits[index];
    const painted = self.paint_stamps[index] orelse return null;
    const intent: Intent = .{ .role = hit.focus, .id = hit.id, .epoch = self.epoch, .stamp = painted };
    return if (valid(intent, model, self.epoch)) intent else null;
}

pub fn layout(self: *Menu, work: Box, anchor: Box, position: Position, model: *const Model, epoch: u64) void {
    self.painted = null;
    const previous = self.box;
    self.box = .{};
    defer if (!std.meta.eql(previous, self.box)) {
        self.pointer = null;
        self.pressed = null;
        self.hit_count = 0;
    };
    if (!self.open or !model.present() or anchor.width <= 0 or work.width <= 0 or work.height <= 0) {
        self.dismiss();
        return;
    }
    if (self.epoch != epoch) {
        self.epoch = epoch;
        self.pressed = null;
        self.focus = null;
        self.selected = null;
        self.armed_cancel = null;
        self.hit_count = 0;
    }
    if (self.selected) |id| if (jobFor(model, .row, id) == null) {
        self.selected = null;
    };
    if (self.armed_cancel) |id| if (stamp(model, .cancel, id) != self.armed_stamp) {
        self.armed_cancel = null;
    };
    const room_w: f32 = @floatFromInt(@max(1, work.width - 24));
    const room_h: f32 = @floatFromInt(@max(1, work.height - 24));
    // At least one list row remains visible even with the speed graph.
    self.list_top = panel.header + (if (model.liveJobs().len > 0) panel.graph_height else 0);
    self.factor = @min(1, @min(room_w / panel.width, room_h / (self.list_top + panel.footer + 78)));
    self.tail = .on(position, panel.tail);
    self.footer_height = panel.footerHeight(ui.theme.shellPalette().popup_blur, position == .top);
    self.content_height = rows.contentHeight(self, model);
    self.height = @min(self.list_top + self.content_height + self.footer_height, room_h / self.factor);
    self.scroll = std.math.clamp(self.scroll, 0, self.maxScroll());
    const w: i32 = @min(work.width, @max(1, @as(i32, @intFromFloat(@round(panel.width * self.factor)))));
    const h: i32 = @min(work.height, @max(1, @as(i32, @intFromFloat(@round(self.height * self.factor)))));
    self.box = placement.place(work, anchor, position, w, h, .difference);
    self.tail.aim(anchor, self.box, self.factor, panel.width);
}

fn maxScroll(self: *const Menu) f32 {
    return @max(0, self.content_height - (self.height - self.list_top - self.footer_height));
}

pub fn listClip(self: *Menu) Rect {
    return .{ .x = 8, .y = self.list_top, .w = panel.width - 16, .h = self.height - self.list_top - self.footer_height };
}

pub fn addHit(self: *Menu, rect: Rect, role: Focus, id: u64) Button.State {
    const box = if (fixed(role)) rect else clipped(rect, self.listClip());
    if (box.w <= 0 or box.h <= 0 or self.hit_count == self.hits.len) return .{};
    self.hits[self.hit_count] = .{ .box = box, .focus = role, .id = id };
    self.paint_stamps[self.hit_count] = if (self.painting_model) |model| stamp(model, role, id) else null;
    self.hit_count += 1;
    return .{
        .focused = if (self.focus) |f| f.role == role and f.id == id else false,
        .pointer = if (self.pointer) |p| if (contains(box, p)) .hover else .idle else .idle,
    };
}

pub fn addGlow(self: *Menu, rect: Rect, enabled: bool, radius: f32, clip: ?Rect) ui.interaction_surface.ProximitySample {
    var entry: ui.interaction_surface.GlowEntry = .{ .rect = rect, .enabled = enabled, .radius = radius, .clip = clip };
    return ui.interaction_surface.glowEntrySample(&entry, self.pointer);
}

pub fn hitGlow(self: *Menu, rect: Rect, role: Focus, id: u64, clip: ?Rect) Button.State {
    const state = self.addHit(rect, role, id);
    const glow = self.addGlow(rect, true, 0, clip);
    return .{ .focused = state.focused, .pointer = state.pointer, .proximity_distance = glow.distance, .proximity_x = glow.x, .proximity_y = glow.y };
}

pub fn supportsSmoke(self: *const Menu, model: *const Model, epoch: u64) bool {
    // A pointed tail needs the conventional silhouette. Never truncate a long list.
    return self.open and self.epoch == epoch and model.present() and self.factor == 1 and
        self.box.width == 400 and self.box.height > 0 and self.box.height <= 710 and
        (self.tail.height == 0 or ui.theme.shellPalette().popup_blur);
}

pub fn paint(self: *Menu, model: *const Model, pixels: [*c]u32) bool {
    self.painted = null;
    return self.paintLayer(model, pixels, Raster.atDensity(self.box.width, self.box.height, 1) orelse return false, false);
}

pub fn paintAtScale(self: *Menu, model: *const Model, pixels: [*c]u32, width: i32, height: i32, density: f32) bool {
    self.painted = null;
    const raster = Raster.forMenu(self.box, Box{ .width = width, .height = height }) orelse return false;
    if (raster.scale != density or !self.paintLayer(model, pixels, raster, false)) return false;
    self.painted = .{ .raster = raster, .model = model, .revision = model.revision };
    return true;
}

pub fn paintControls(self: *const Menu, model: *const Model, epoch: u64, pixels: [*c]u32, raster: Raster) bool {
    const ink = self.painted orelse return false;
    if (!self.supportsSmoke(model, epoch) or self.paint_epoch != epoch or ink.model != model or
        ink.revision != model.revision or !std.meta.eql(ink.raster, raster)) return false;
    // The conventional pass alone owns hit registration and action stamps.
    var copy = self.*;
    return copy.paintLayer(model, pixels, raster, true);
}

fn paintLayer(self: *Menu, model: *const Model, pixels: [*c]u32, raster: Raster, edge_only: bool) bool {
    if (!self.open or pixels == null) return false;
    const frame = surface.SurfaceFrame.init(raster, self.factor) orelse return false;
    const buf = pixels[0 .. frame.pixelCount() orelse return false];
    @memset(buf, 0);
    var renderer = ui.paint.Renderer.init(buf, raster.width, raster.height, frame.paintScale());
    const colors = ui.theme.shellPalette();
    renderer.palette = colors;
    if (edge_only) {
        @import("preview_frame.zig").paintEdge(&renderer, panel.width, self.height, .{ 0, 0, 0, 0 });
    } else self.tail.paint(&renderer, panel.width, self.height);
    self.hit_count = 0;
    self.paint_epoch = self.epoch;
    self.painting_model = model;
    defer self.painting_model = null;
    rows.paintHeader(self, &renderer, model.summary());
    if (model.liveJobs().len > 0) rows.paintTotal(&renderer, model);
    renderer.clip = self.listClip();
    rows.paintList(self, &renderer, model);
    renderer.clip = null;
    const scrollbar = ui.widgets.scrollbar;
    const viewport = self.height - self.list_top - self.footer_height;
    const strip = scrollbar.gutter(ui.theme.global.scrollbar_width);
    if (scrollbar.Geometry.compute(.vertical, .{ .x = panel.width - strip, .y = self.list_top, .w = strip, .h = viewport }, viewport, self.content_height, self.scroll)) |geometry|
        scrollbar.paint(&renderer, scrollbar.look(geometry, .{}, ui.theme.global.scrollbar_width, colors));
    rows.paintFooter(self, &renderer, model);
    return true;
}

pub fn motion(self: *Menu, x: f64, y: f64, inside: bool) bool {
    const next: ?[2]f32 = if (inside and self.open and self.box.contains(x, y))
        .{ @as(f32, @floatCast(x - @as(f64, @floatFromInt(self.box.x)))) / self.factor, @as(f32, @floatCast(y - @as(f64, @floatFromInt(self.box.y)))) / self.factor }
    else
        null;
    const changed = !std.meta.eql(next, self.pointer);
    self.pointer = next;
    return changed;
}

fn hitAt(self: *const Menu, model: *const Model) ?Intent {
    if (!self.open or self.paint_epoch != self.epoch) return null;
    const point = self.pointer orelse return null;
    var index = self.hit_count;
    while (index > 0) {
        index -= 1;
        const hit = self.hits[index];
        if (contains(hit.box, point)) return self.makeIntent(model, index);
    }
    return null;
}

fn run(self: *Menu, model: *const Model, intent: Intent) ?Intent {
    if (!valid(intent, model, self.epoch)) return null;
    if (intent.role != .cancel) self.armed_cancel = null;
    switch (intent.role) {
        .row => {
            self.selected = if (self.selected == intent.id) null else intent.id;
            self.hit_count = 0;
            return null;
        },
        .cancel => {
            if (self.armed_cancel == intent.id and self.armed_stamp == intent.stamp) {
                self.armed_cancel = null;
                return intent;
            }
            self.armed_cancel = intent.id;
            self.armed_stamp = intent.stamp;
            return null;
        },
        else => return intent,
    }
}

pub fn button(self: *Menu, model: *const Model, pressed: bool) ?Intent {
    const hit = self.hitAt(model);
    if (pressed) {
        self.pressed = hit;
        self.focus = hit;
        if (hit == null) self.armed_cancel = null;
        return null;
    }
    const before = self.pressed orelse return null;
    self.pressed = null;
    const after = hit orelse return null;
    if (!std.meta.eql(before, after)) return null;
    return self.run(model, before);
}

pub fn scrollBy(self: *Menu, delta: f64) bool {
    const old = self.scroll;
    self.scroll = std.math.clamp(old + @as(f32, @floatCast(delta)), 0, self.maxScroll());
    if (old == self.scroll) return false;
    self.hit_count = 0;
    self.pressed = null;
    self.focus = null;
    return true;
}

pub fn key(self: *Menu, model: *const Model, sym: u32, shift: bool) ?Intent {
    switch (sym) {
        c.XKB_KEY_Escape => self.dismiss(),
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => if (self.focus) |f| return self.run(model, f),
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => {
            if (self.hit_count == 0) return null;
            var current: ?usize = null;
            if (self.focus) |f| for (self.hits[0..self.hit_count], 0..) |hit, i| {
                if (f.role == hit.focus and f.id == hit.id) {
                    current = i;
                    break;
                }
            };
            const reverse = shift or sym == c.XKB_KEY_ISO_Left_Tab;
            var next = if (current) |i| (if (reverse) i + self.hit_count - 1 else i + 1) % self.hit_count else if (reverse) self.hit_count - 1 else 0;
            for (0..self.hit_count) |_| {
                if (self.makeIntent(model, next)) |intent| {
                    self.focus = intent;
                    return null;
                }
                next = (if (reverse) next + self.hit_count - 1 else next + 1) % self.hit_count;
            }
            self.focus = null;
        },
        c.XKB_KEY_Up => _ = self.scrollBy(-40),
        c.XKB_KEY_Down => _ = self.scrollBy(40),
        else => {},
    }
    return null;
}

test "native transfer panel shares real row paint, stable progress hits and two-stage cancel" {
    const t = std.testing;
    var model: Model = .{};
    try t.expect(try model.applyLine(t.allocator, "{\"version\":1,\"event\":\"snapshot\",\"sequence\":1,\"jobs\":[{\"id\":17,\"kind\":\"copy\",\"state\":\"running\",\"label\":\"a.iso\",\"destination\":\"/tmp\",\"completed_bytes\":20,\"total_bytes\":100}]}"));
    var menu: Menu = .{};
    menu.show(&model, 9);
    const work: Box = .{ .width = 800, .height = 560 };
    const anchor: Box = .{ .x = 700, .y = 560, .width = 30, .height = 36 };
    menu.layout(work, anchor, .bottom, &model, 9);
    // Near the corner of the display the panel stays 12 px off its edge.
    try t.expectEqual(work.width - 12, menu.box.x + menu.box.width);
    try t.expectEqual(work.height - 12, menu.box.y + menu.box.height);
    const pixels = try t.allocator.alloc(u32, @intCast(menu.box.width * menu.box.height));
    defer t.allocator.free(pixels);
    try t.expect(menu.paint(&model, pixels.ptr) and pixels[pixels.len / 2] != 0);
    var cancel: ?Hit = null;
    var pause: ?Hit = null;
    for (menu.hits[0..menu.hit_count]) |hit| {
        if (hit.focus == .cancel) cancel = hit;
        if (hit.focus == .pause) pause = hit;
    }
    try t.expect(cancel != null and pause != null);
    const point = pause.?.box;
    _ = menu.motion(@as(f64, @floatFromInt(menu.box.x)) + (point.x + point.w / 2) * menu.factor, @as(f64, @floatFromInt(menu.box.y)) + (point.y + point.h / 2) * menu.factor, true);
    try t.expect(menu.button(&model, true) == null);
    model.live[0].completed_bytes = 30;
    const paused = menu.button(&model, false).?;
    try t.expect(paused.role == .pause and valid(paused, &model, 9) and !valid(paused, &model, 10));
    // A changed semantic button cannot be accepted against the old paint,
    // whereas ongoing byte progress does not invalidate a stable control.
    model.live[0].state = .paused;
    _ = menu.button(&model, true);
    try t.expect(menu.pressed == null and menu.button(&model, false) == null);
    model.live[0].state = .running;
    const cancel_box = cancel.?.box;
    _ = menu.motion(@as(f64, @floatFromInt(menu.box.x)) + (cancel_box.x + cancel_box.w / 2) * menu.factor, @as(f64, @floatFromInt(menu.box.y)) + (cancel_box.y + cancel_box.h / 2) * menu.factor, true);
    _ = menu.button(&model, true);
    try t.expect(menu.button(&model, false) == null and menu.armed_cancel == 17);
    _ = menu.button(&model, true);
    const canceled = menu.button(&model, false).?;
    try t.expect(canceled.role == .cancel and menu.armed_cancel == null);
    model.live[0].state = .completed;
    try t.expect(!valid(canceled, &model, 9));
    menu.layout(work, anchor, .bottom, &model, 10);
    try t.expect(menu.hit_count == 0 and menu.pressed == null);
}
