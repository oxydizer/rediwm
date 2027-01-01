//! Editor owns only the main document's vertical viewport. The shared
//! AppKit client owns finger source/stop, model timing, and ABI capability.
const std = @import("std");
const ui = @import("ui");
const kinetic = @import("app_kit").touchpad_momentum;
const Client = @import("main.zig").Client;
const Port = @import("view.zig").Port;
const Rect = @import("layout.zig").Rect;
const clock = @import("platform").clock;
const log = std.log.scoped(.editor_touchpad);

const Stamp = struct {
    tab: usize,
    revision: usize,
    composition_generation: u64,
    cursor: usize,
    anchor: usize,
    layout_epoch: usize,
    viewport: Rect,
    scale: i32,
    titlebar: i32,
    wrap: bool,
    line_numbers: bool,
    scroll_x: f64,
};

/// Local cumulative pixel coordinate. The document itself never acquires a
/// global pixel offset, which would require measuring every preceding line.
pub const Target = struct {
    stamp: ?Stamp = null,
    painted: ?Stamp = null,
    anchor: ?Port.Anchor = null,
    generation: u64 = 0,
    offset: f64 = 0,
    source_finger: bool = false,
    coast_active: bool = false,
    ticks: u32 = 0,
    pixels: f64 = 0,

    fn reset(self: *Target) void {
        self.stamp = null;
        self.anchor = null;
        self.generation +%= 1;
        self.offset = 0;
    }
};

const Snapshot = struct { stamp: Stamp, anchor: Port.Anchor, port: Port };

fn stampOf(self: *Client, viewport: Rect) Stamp {
    const app = &self.app;
    const tab = app.current();
    return .{ .tab = tab.id, .revision = tab.doc.revision, .composition_generation = self.ime.composition_generation,
        .cursor = tab.doc.cursor,
        .anchor = tab.doc.anchor, .layout_epoch = app.layouts.epoch, .viewport = viewport, .scale = app.scale,
        .titlebar = self.titlebarHeight(), .wrap = app.wrap, .line_numbers = app.line_numbers, .scroll_x = tab.scroll_x };
}

fn samePaint(first: Stamp, second: Stamp) bool {
    var copy = first;
    // The viewport is still painted when only the caret moves.
    copy.cursor = second.cursor;
    copy.anchor = second.anchor;
    return std.meta.eql(copy, second);
}

/// Published only after a successful full surface commit; unpainted
/// document/layout changes cannot inherit an old kinetic hit receipt.
pub fn notePainted(self: *Client) void {
    if (!self.momentum.enabled() or self.app.closed or self.app.tabs.items.len == 0) return;
    self.kinetic_target.painted = stampOf(self, self.app.editorLayout().viewport);
}

fn snapshot(self: *Client) ?Snapshot {
    const app = &self.app;
    if (!self.momentum.enabled() or !self.running or !self.configured or !self.inside or
        !app.focused or app.closed or app.tabs.items.len == 0 or app.ctrl or app.shift or app.alt or
        ui.anim.reducedMotion() or self.header_primary.owned or self.content_primary or
        app.menu_open or app.close_tab != null or app.close_all or app.find_open or app.replace_open or
        app.search_dragging or app.dragging or app.drag_word != null or app.old_dragging or app.scroll_drag.active or
        app.drawer_motion.curve.active() or app.replace_motion.curve.active() or
        app.reflow.moving(ui.key_repeat.nowMs()) or app.preedit.items.len != 0 or
        self.ime.has_commit or self.ime.has_preedit or self.ime.before != 0 or self.ime.after != 0)
        return null;
    const painted = self.painted_geometry orelse return null;
    if (painted.w != app.w or painted.h != app.h or painted.tbh != self.titlebarHeight() or painted.strip_in_titlebar != app.strip_in_titlebar) return null;
    const tab = app.current();
    if (tab.compare != null or tab.doc.locked or tab.doc.cursor != tab.doc.anchor) return null;
    const x = self.pointer_x;
    const y = self.pointer_y - @as(f64, @floatFromInt(self.titlebarHeight()));
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    const viewport = app.editorLayout().viewport;
    const gutter = ui.widgets.scrollbar.gutter(ui.theme.global.scrollbar_width);
    if (!viewport.contains(x, y) or x >= @as(f64, @floatFromInt(app.w)) - @as(f64, gutter)) return null;
    // Configuring a changed layout advances its epoch; a retained sample
    // cannot survive a font, wrap, scale or viewport change.
    const port = app.port();
    const stamp = stampOf(self, viewport);
    if (self.kinetic_target.painted == null or !samePaint(self.kinetic_target.painted.?, stamp)) return null;
    return .{ .stamp = stamp, .anchor = port.anchor(), .port = port };
}

fn scoped(self: *Client, live: Snapshot) kinetic.Scope {
    return .{ .viewport = live.stamp.tab, .generation = self.kinetic_target.generation,
        .x = self.pointer_x, .y = self.pointer_y, .offset = @floatCast(self.kinetic_target.offset) };
}

fn scope(self: *Client) ?kinetic.Scope {
    const live = snapshot(self) orelse return null;
    const target = &self.kinetic_target;
    if (target.stamp == null or !std.meta.eql(target.stamp.?, live.stamp) or
        target.anchor == null or !std.meta.eql(target.anchor.?, live.anchor)) {
        // A change not made by our own live or coast scroll is a fresh
        // viewport receipt; the old scope cannot match it.
        target.reset();
        target.stamp = live.stamp;
        target.anchor = live.anchor;
    }
    return scoped(self, live);
}

pub fn beforeAxis(self: *Client) ?kinetic.Scope {
    if (!self.momentum.enabled() or !self.kinetic_target.source_finger) return null;
    if (!self.momentum.hasScope() and !self.momentum.coasting()) self.kinetic_target.reset();
    return scope(self);
}

fn afterScroll(self: *Client, before: kinetic.Scope) ?kinetic.Sample {
    const target = &self.kinetic_target;
    const live = snapshot(self) orelse return null;
    const old = target.anchor orelse return null;
    if (target.stamp == null or !std.meta.eql(target.stamp.?, live.stamp) or before.generation != target.generation)
        return null;
    const actual = live.port.displacementFrom(old) orelse return null;
    if (!std.math.isFinite(actual) or !std.math.isFinite(target.offset + actual) or @abs(target.offset + actual) > 32768)
        return null;
    target.offset += actual;
    target.anchor = live.anchor;
    return .{ .before = before, .after = scoped(self, live) };
}

pub fn afterAxis(self: *Client, horizontal: bool, raw_delta: f64, before: ?kinetic.Scope) void {
    if (!self.momentum.enabled()) return;
    // Existing Editor finger delivery uses the same multiplier as wheel.
    // Only the model sees this logical amount; live delivery is unchanged.
    const sample = if (!horizontal and before != null) afterScroll(self, before.?) else null;
    self.momentum.axis(horizontal, raw_delta * 3, sample);
    noteEnd(self);
}

fn noteEnd(self: *Client) void {
    const target = &self.kinetic_target;
    if (target.coast_active and !self.momentum.coasting()) {
        log.info("coast_end ticks={d} pixels={d}", .{ target.ticks, target.pixels });
        target.coast_active = false;
    }
}

pub fn axisSource(self: *Client, finger: bool) void {
    self.kinetic_target.source_finger = finger;
    self.momentum.axisSource(finger);
    noteEnd(self);
}

pub fn axisFrame(self: *Client) void {
    defer self.kinetic_target.source_finger = false;
    if (!self.momentum.enabled()) return;
    self.momentum.frame(clock.monotonicNs(), if (self.momentum.hasScope()) scope(self) else null);
    const target = &self.kinetic_target;
    if (self.momentum.coasting() and !target.coast_active) {
        target.coast_active = true;
        target.ticks = 0;
        target.pixels = 0;
        log.info("coast_begin document_viewport", .{});
    }
    noteEnd(self);
}

pub fn interrupt(self: *Client) void {
    if (!self.momentum.enabled() and self.kinetic_target.stamp == null and !self.kinetic_target.coast_active) return;
    if (self.momentum.enabled()) self.momentum.interrupt();
    self.kinetic_target.reset();
    noteEnd(self);
}

pub fn step(self: *Client) void {
    if (!self.momentum.hasScope() and !self.momentum.coasting()) return;
    const current = scope(self) orelse return interrupt(self);
    if (self.momentum.currentScope()) |expected| {
        if (!expected.matches(current)) return interrupt(self);
    }
    const delta = self.momentum.tick(clock.monotonicNs(), current) orelse {
        noteEnd(self);
        return;
    };
    if (delta == 0) {
        noteEnd(self);
        return;
    }
    // The lease validated the exact document; the coast cannot enter the
    // tab strip, search, compare pane, scrollbar or ordinary UI dispatcher.
    self.app.port().scrollBy(delta);
    const sample = afterScroll(self, current) orelse {
        self.app.dirty = true;
        return interrupt(self);
    };
    const moved = @as(f64, sample.after.offset) - @as(f64, sample.before.offset);
    self.kinetic_target.ticks +|= 1;
    self.kinetic_target.pixels += moved;
    if (moved != 0) self.app.dirty = true;
    if (moved == 0 or @abs(moved - delta) > 0.125) return interrupt(self);
    if (self.momentum.coasting()) self.momentum.advance(sample.after);
    noteEnd(self);
}
