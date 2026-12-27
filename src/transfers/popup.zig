//! The Transfers panel above its taskbar item, in the Wi-Fi popup's frame:
//! a header with Pause all / Resume all, the last minute's total speed,
//! the running jobs, the finished ones and a footer. Rows are painted in
//! `popup_rows.zig`; this file keeps the state, input and frame.
//!
//! Cancel takes two presses: the first arms the row's button, which then
//! reads "Cancel" in the danger color; anything else disarms it. Finished
//! jobs stay listed until "Clear" (the list is the panel's, not Files').
const i18n = @import("i18n");
const std = @import("std");
const popup_style = @import("../popup_style.zig");
const laser_scene = @import("../effects/laser_scene.zig");
const material_scene = @import("../effects/material_scene.zig");
const glass = @import("../glass.zig");
const popup_foreground = @import("../popup_foreground.zig");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const Output = @import("../Output.zig");
const scene = @import("../scene_data.zig");
const gpa = @import("../main.zig").gpa;
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const paint = @import("ui").paint;
const theme = @import("ui").theme;
const scrollbar = @import("ui").widgets.scrollbar;
const button = @import("ui").widgets.button;
const interaction_surface = @import("ui").interaction_surface;
const Rect = @import("ui").widgets.field.Rect;
const anim = @import("ui").anim;
const present = @import("../panel_present.zig");
const model_mod = @import("model.zig");
const Client = @import("client.zig").Client;
const rows = @import("popup_rows.zig");
const glyphs = @import("glyphs.zig");
const center_view = @import("../notifications/center_view.zig");
const countdown = @import("../notifications/countdown.zig");
pub const Mode = enum { transfers, notifications };

const contract = @import("panel_contract.zig");
pub const width = contract.width;
pub const header = contract.header;
pub const graph_height = contract.graph_height;
pub const footer = contract.footer;
const slide_distance: f32 = 20;
const popup_tail: f32 = 12;

// The bottom pointer occupies buffer space, not usable panel space.
fn footerHeight(blur: bool, top: bool) f32 {
    return footer + (if (!blur and !top) popup_tail else 0);
}

test "footer reserves the bottom pointer outside the controls" {
    try std.testing.expectEqual(footer + popup_tail, footerHeight(false, false));
    try std.testing.expectEqual(footer, footerHeight(false, true));
    try std.testing.expectEqual(footer, footerHeight(true, false));
    try std.testing.expectEqual(footer, footerHeight(true, true));
}

pub const Focus = contract.Focus;
pub const Hit = contract.Hit;

pub const Popup = struct {
    output: *Output,
    mode: Mode = .transfers,
    center: center_view.State = .{},
    countdown_running: bool = false,
    countdown_painted_ms: i64 = 0,
    buffer_node: *sn.Buffer,
    node_data: scene.SceneData = undefined,
    glass_effect: ?*glass.Effect = null,
    foreground: popup_foreground.Surface = .{},
    factor: f32 = 1,
    height: f32 = 300,
    footer_height: f32 = footer,
    panel_box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    slide: anim.Anim = .{},
    hits: [288]Hit = undefined,
    hit_count: usize = 0,
    hover: ?usize = null,
    /// Pointer position in logical popup coordinates; null once the pointer
    /// has left. Drives the shared proximity glow, never keyboard focus.
    pointer: ?[2]f32 = null,
    hover_paint: popup_style.HoverPaint = .{},
    /// Glow state for the controls of the last paint, recorded in paint
    /// order beside the hit array. The popup is destroyed on close, so no
    /// stale proximity survives a reopen.
    glow: [288]interaction_surface.GlowEntry = @splat(.{}),
    glow_count: usize = 0,
    /// Keyboard focus, by kind and job.
    focus: ?Focus = null,
    focus_id: u64 = 0,
    /// The expanded row, which shows its speed and destination.
    selected: ?u64 = null,
    /// The job whose cancel button waits for a second press.
    armed_cancel: ?u64 = null,
    scroll: f32 = 0,
    content_height: f32 = 0,
    list_top: f32 = header,
    projector: laser_scene.Projector = .{},
    /// The background material behind the controls (`effects/popup_material.zig`).
    material: material_scene.Material = .{},

    pub fn create(output: *Output) !*Popup {
        return createFor(output, .transfers);
    }

    pub fn createFor(output: *Output, mode: Mode) !*Popup {
        const self = try gpa.create(Popup);
        errdefer gpa.destroy(self);
        const node = try output.server.overlay_tree.createSceneBuffer(null);
        self.* = .{ .output = output, .buffer_node = node, .mode = mode };
        self.node_data = .{ .role = .{ .transfers_popup = self } };
        scene.SceneData.attach(&self.node_data, &node.node);
        node.setFilterMode(.bilinear);
        self.slide.retargetTo(anim.nowMs(), 1, anim.curveFor(.panel_slide));
        // The newest running job opens expanded, so its speed shows at once.
        if (self.client()) |found| {
            var i = found.model.liveJobs().len;
            while (i > 0) {
                i -= 1;
                const job = found.model.liveJobs()[i];
                if (job.state == .running and !job.conflict) {
                    self.selected = job.id;
                    break;
                }
            }
        }
        if (self.trigger()) |trigger_box| _ = self.projector.begin(output, .popup, trigger_box, anim.nowMs());
        self.refresh();
        return self;
    }

    pub fn anchorItem(self: *const Popup) @import("config").taskbar_items.Item {
        return if (self.mode == .notifications) .notifications else .transfers;
    }

    pub fn anchorKind(self: *const Popup) @import("../Taskbar.zig").TrayKind {
        return if (self.mode == .notifications) .notifications else .transfers;
    }

    fn trigger(self: *const Popup) ?wlr.Box {
        const bar = self.output.taskbar orelse return null;
        return laser_scene.trayTrigger(bar.itemBox(self.anchorItem()) orelse return null, @import("../Taskbar.zig").trayHit());
    }

    pub fn destroy(self: *Popup) void {
        if (self.output.server.input.open_transfers == self) self.output.server.input.open_transfers = null;
        self.foreground.retire(self.buffer_node, self.projector.on());
        if (!self.projector.retire(self.buffer_node, self.glass_effect, &self.material, anim.nowMs())) {
            self.projector.release();
            self.material.release();
            self.buffer_node.node.destroy();
        }
        gpa.destroy(self);
    }

    fn place(self: *Popup, now: i64) bool {
        const moving = self.placeBuffer(now);
        popup_style.syncMaterial(&self.material, self.output, self.buffer_node, self.panel_box, &self.projector);
        self.foreground.place(self.output.server, self.buffer_node, self.projector.reveal, self.glass_effect);
        return moving;
    }

    fn placeBuffer(self: *Popup, now: i64) bool {
        if (self.projector.on()) return self.projector.present(self.buffer_node, self.panel_box, now);
        present.applyTaskbarSlide(self.buffer_node, self.panel_box, self.slide.value(now), slide_distance, self.output.server.config.compositor.taskbar_position);
        return !self.slide.settled(now);
    }

    pub fn client(self: *Popup) ?*Client {
        return if (self.mode == .transfers) self.output.server.transfers else null;
    }

    pub fn tick(self: *Popup, now: i64) bool {
        const deck_changed = if (self.mode == .notifications) self.center.step(now, self.output.server.notifications) else false;
        const ring_due = self.mode == .notifications and self.countdown_running and self.output.server.locker == null and
            (!countdown.enabled() or countdown.due(now, self.countdown_painted_ms));
        if (deck_changed or ring_due or self.hover_paint.pending or self.foreground.active != popup_foreground.Surface.wanted(self.output.server)) self.refresh();
        _ = self.slide.sampleChanged(now, anim.quantum_alpha);
        popup_style.configureGlass(&self.glass_effect, self.output.server.glass_engine, self.buffer_node, self.factor, popup_style.surfaceFor(self.output.server, self.projector.on()));
        // The trigger can move after opening (taskbar relayout): the beam follows.
        if (self.trigger()) |trigger_box| self.projector.retrigger(trigger_box);
        const moving = self.place(now);
        const ring_running = self.mode == .notifications and self.countdown_running and countdown.enabled() and self.output.server.locker == null;
        return moving or ring_running or (self.mode == .notifications and self.center.animating());
    }

    /// The model changed: drop state that names jobs that are gone.
    pub fn changed(self: *Popup) void {
        if (self.mode != .transfers) return;
        if (self.client()) |found| {
            if (self.armed_cancel) |id| if (found.model.find(id) == null) {
                self.armed_cancel = null;
            };
        }
        self.refresh();
    }

    pub fn motion(self: *Popup, sx: f64, sy: f64) void {
        const x: f32 = @floatCast(sx / self.factor);
        const y: f32 = @floatCast(sy / self.factor);
        const next = self.hit(x, y);
        self.pointer = .{ x, y };
        // Proximity follows every motion, not only hovered-hit transitions:
        // samples compare equal beyond glow reach, so distant or stationary
        // pointers still request nothing.
        const glow_moved = interaction_surface.resampleGlow(self.glow[0..self.glow_count], self.pointer);
        if (next == self.hover and !glow_moved) return;
        self.hover = next;
        self.hover_paint.request(self.output);
    }

    pub fn pointerLeave(self: *Popup) void {
        self.pointer = null;
        const glow_cleared = interaction_surface.resampleGlow(self.glow[0..self.glow_count], null);
        // The stale hover kept a row painted as hovered after the pointer
        // left the popup; leave clears it like the wheel does.
        const had_hover = self.hover != null;
        self.hover = null;
        if (glow_cleared or had_hover) self.hover_paint.request(self.output);
    }

    /// The scrolled list's rows are clipped to this strip.
    pub fn listClip(self: *Popup) Rect {
        return .{ .x = 8, .y = self.list_top, .w = width - 16, .h = self.height - self.list_top - self.footer_height };
    }

    /// Records one control's glow surface beside the hit just added and
    /// samples it against the stored pointer. `clip` limits the visible
    /// bounds the sample respects (the scrolled strip for list controls);
    /// the sample's painter clips its own pixels.
    pub fn addGlow(self: *Popup, surface: Rect, enabled: bool, radius: f32, clip: ?Rect) interaction_surface.ProximitySample {
        if (self.glow_count == self.glow.len) return interaction_surface.inactive_sample;
        const entry = &self.glow[self.glow_count];
        entry.rect = surface;
        entry.enabled = enabled;
        entry.radius = radius;
        entry.clip = clip;
        self.glow_count += 1;
        return interaction_surface.glowEntrySample(entry, self.pointer);
    }

    /// One hit plus its glow sample, as the row buttons take both together.
    pub fn hitGlow(self: *Popup, box: Rect, focus: Focus, id: u64, clip: ?Rect) button.State {
        const state = self.addHit(box, focus, id);
        const sample = self.addGlow(box, true, 0, clip);
        return .{
            .focused = state.focused,
            .pointer = state.pointer,
            .proximity_distance = sample.distance,
            .proximity_x = sample.x,
            .proximity_y = sample.y,
        };
    }

    fn hit(self: *Popup, x: f32, y: f32) ?usize {
        var i = self.hit_count;
        while (i > 0) {
            i -= 1;
            const h = self.hits[i];
            // Other outputs may still hold their previous painted revision
            // after a history change. Do not advertise any stale row target
            // (including its X and chevron) before that output repaints.
            if (self.mode == .notifications and center_view.recordHit(h.focus)) {
                const mgr = self.output.server.notifications orelse continue;
                if (self.center.revision != mgr.history_revision) continue;
            }
            if (!fixed(h.focus) and (y < self.list_top or y >= self.height - self.footer_height)) continue;
            if (x >= h.box.x and x < h.box.x + h.box.w and y >= h.box.y and y < h.box.y + h.box.h) return i;
        }
        return null;
    }

    /// Header and footer controls, outside the scrolled list.
    fn fixed(focus: Focus) bool {
        return focus == .pause_all or focus == .open_files or focus == .clear_done or focus == .notifications_mark_all or focus == .notifications_clear or focus == .notifications_dnd or focus == .notifications_grouping;
    }

    pub fn inspectAt(self: *Popup, sx: f64, sy: f64) ?struct { widget: []const u8, notification_id: ?u32 } {
        const index = self.hit(@floatCast(sx / self.factor), @floatCast(sy / self.factor)) orelse return null;
        const target = self.hits[index];
        return .{
            .widget = @tagName(target.focus),
            .notification_id = if (self.mode == .notifications) center_view.recordId(target) else null,
        };
    }

    pub fn widgetAt(self: *Popup, sx: f64, sy: f64) ?[]const u8 {
        return (self.inspectAt(sx, sy) orelse return null).widget;
    }

    pub fn press(self: *Popup, sx: f64, sy: f64) void {
        const index = self.hit(@floatCast(sx / self.factor), @floatCast(sy / self.factor)) orelse {
            self.armed_cancel = null;
            return self.refresh();
        };
        self.focus = null;
        self.run(self.hits[index]);
    }

    pub fn scrollWheel(self: *Popup, delta: f32) void {
        self.scroll = std.math.clamp(self.scroll + delta, 0, self.maxScroll());
        self.hover = null;
        self.refresh();
    }

    fn maxScroll(self: *const Popup) f32 {
        return @max(0, self.content_height - (self.height - self.list_top - self.footer_height));
    }

    /// Tab and the arrows walk the controls in paint order.
    pub fn navigate(self: *Popup, backward: bool) void {
        if (self.hit_count == 0) return;
        var index: usize = if (backward) 0 else self.hit_count - 1;
        if (self.focus) |focus| for (self.hits[0..self.hit_count], 0..) |h, i| if (h.focus == focus and h.id == self.focus_id) {
            index = i;
            break;
        };
        index = (index + (if (backward) self.hit_count - 1 else 1)) % self.hit_count;
        const next = self.hits[index];
        self.focus = next.focus;
        self.focus_id = next.id;
        if (!fixed(next.focus)) {
            const bottom = self.height - self.footer_height;
            if (next.box.y < self.list_top) self.scroll += next.box.y - self.list_top;
            if (next.box.y + next.box.h > bottom) self.scroll += next.box.y + next.box.h - bottom;
            self.scroll = std.math.clamp(self.scroll, 0, self.maxScroll());
        }
        self.refresh();
    }

    pub fn activate(self: *Popup) void {
        const focus = self.focus orelse return;
        for (self.hits[0..self.hit_count]) |h| if (h.focus == focus and h.id == self.focus_id) return self.run(h);
    }

    fn run(self: *Popup, h: Hit) void {
        if (self.mode == .notifications) {
            self.center.run(h, self.output.server.notifications, anim.nowMs());
            self.hover = null;
            self.refresh();
            return;
        }
        const found = self.client() orelse return;
        if (h.focus != .cancel) self.armed_cancel = null;
        switch (h.focus) {
            .pause_all => {
                const summary = found.model.summary();
                const resuming = summary.all_paused;
                for (found.model.liveJobs()) |job| {
                    if (job.state.isTerminal() or job.state == .seeding or job.choose_files or job.kind == .extract) continue;
                    if (resuming and job.state == .paused) found.control(.@"resume", job.id);
                    if (!resuming and job.state != .paused) found.control(.pause, job.id);
                }
            },
            .row => self.selected = if (self.selected == h.id) null else h.id,
            .pause => if (found.model.find(h.id)) |job| found.control(if (job.state == .paused) .@"resume" else .pause, job.id),
            .@"resume" => if (found.model.find(h.id)) |job| {
                if (job.canRetry()) found.control(.@"resume", job.id);
            },
            .cancel => {
                if (self.armed_cancel == h.id) {
                    self.armed_cancel = null;
                    found.control(.cancel, h.id);
                } else self.armed_cancel = h.id;
            },
            .resolve => {
                const job = found.model.find(h.id) orelse return;
                const path = if (job.destination.len > 0) job.destination.slice() else home();
                found.openWindow(path, job.id);
                return self.output.closeTransfers();
            },
            // Files opens the download as a folder, to tick its files.
            .choose => {
                const job = found.model.find(h.id) orelse return;
                const path = if (job.destination.len > 0) job.destination.slice() else home();
                found.openWindow(path, job.id);
                return self.output.closeTransfers();
            },
            // Stopping a seeding download is pausing it: it then completes.
            .stop_seeding => found.control(.pause, h.id),
            .destination => {
                const job = found.model.find(h.id) orelse return;
                if (job.destination.len == 0) return;
                found.openWindow(job.destination.slice(), null);
                return self.output.closeTransfers();
            },
            .done_row, .show => {
                for (found.model.doneJobs()) |job| if (job.id == h.id and job.destination.len > 0) {
                    found.openWindow(job.destination.slice(), null);
                    return self.output.closeTransfers();
                };
            },
            .open_files => {
                found.openWindow(home(), null);
                return self.output.closeTransfers();
            },
            .dismiss_done => {
                self.hover = null;
                self.focus = null;
                if (found.model.liveJobs().len == 0 and found.model.doneJobs().len == 1 and found.model.doneJobs()[0].id == h.id)
                    self.output.closeTransfers();
                return found.dismissDone(h.id);
            },
            .deck_toggle, .notification_read, .notification_action, .notification_dismiss, .notifications_mark_all, .notifications_clear, .notifications_dnd, .notifications_grouping => unreachable,
            .clear_done => {
                if (found.model.liveJobs().len == 0)
                    self.output.closeTransfers();
                return found.clearDone();
            },
        }
        self.refresh();
    }

    pub fn addHit(self: *Popup, box: Rect, focus: Focus, id: u64) button.State {
        const i = self.hit_count;
        if (i == self.hits.len) return .{};
        self.hits[i] = .{ .box = box, .focus = focus, .id = id };
        self.hit_count += 1;
        return .{ .focused = self.focus == focus and self.focus_id == id, .pointer = if (self.hover == i) .hover else .idle };
    }

    // Layout prepares the new history revision before buffer allocation. If
    // allocation fails, the old pixels may remain on screen, but their hit
    // table no longer identifies the prepared content. Fail closed and leave
    // the revision dirty for a subsequent ordinary frame.
    fn invalidateFailedNotificationPaint(self: *Popup, previous_revision: u64) void {
        self.hit_count = 0;
        self.glow_count = 0;
        self.hover = null;
        self.focus = null;
        self.focus_id = 0;
        self.countdown_running = false;
        self.center.revision = previous_revision;
    }

    pub fn refresh(self: *Popup) void {
        self.hover_paint.pending = false;
        const bar = self.output.taskbar orelse return;
        const anchor = bar.itemBox(self.anchorItem()) orelse return;
        const side = bar.position.vertical();
        const model = if (self.client()) |found| &found.model else null;
        if (self.mode == .transfers and model == null) return;
        var output_box: wlr.Box = undefined;
        self.output.server.output_layout.getBox(self.output.wlr_output, &output_box);
        if (side) output_box = self.output.taskbarPopupBounds();
        const room = @as(f32, @floatFromInt(@max(1, output_box.height - @import("../Taskbar.zig").barHeight() - 24)));
        self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, output_box.width - 24))) / width, room / 240));
        const has_live = if (model) |m| m.liveJobs().len > 0 else false;
        self.list_top = header + (if (has_live) graph_height else 0);
        const previous_center_revision = self.center.revision;
        if (self.mode == .notifications) {
            if (self.focus) |focus| {
                if (center_view.recordHit(focus)) {
                    if (self.output.server.notifications) |mgr| {
                        if (self.center.revision != mgr.history_revision) self.focus = null;
                    }
                }
            }
            self.center.prepare(self.output.server.notifications);
            self.content_height = self.center.contentHeight();
        } else self.content_height = rows.contentHeight(self, model.?);
        const tokens = theme.shellPalette();
        const top = self.output.server.config.compositor.taskbar_position == .top;
        self.footer_height = footerHeight(tokens.popup_blur, top);
        self.height = @min(self.list_top + self.content_height + self.footer_height, @max(240, room / self.factor));
        self.scroll = std.math.clamp(self.scroll, 0, self.maxScroll());
        const w: i32 = @intFromFloat(@round(width * self.factor));
        const h: i32 = @intFromFloat(@round(self.height * self.factor));
        const left = std.math.clamp(anchor.x + @divTrunc(anchor.width - w, 2), output_box.x + 12, @max(output_box.x + 12, output_box.x + output_box.width - w - 12));
        self.panel_box = self.output.sideTaskbarPopup(anchor.y + @divTrunc(anchor.height, 2), w, h, 12) orelse
            .{ .x = left, .y = self.output.taskbarPopupY(h, 12), .width = w, .height = h };
        const scale = self.output.wlr_output.scale;
        const buf = PanelBuffer.create(w, h, scale) catch {
            if (self.mode == .notifications) self.invalidateFailedNotificationPaint(previous_center_revision);
            return;
        };
        defer buf.base.drop();
        var renderer: paint.Renderer = .{ .pixels = buf.pixels, .width = buf.width, .height = buf.height, .scale = scale * self.factor };
        var cutouts: @import("ui").paint.ProjectionCutouts = .{};
        if (self.projector.on()) renderer.projection_cutouts = &cutouts;
        renderer.palette = tokens;
        const tip = std.math.clamp(@as(f32, @floatFromInt(anchor.x + @divTrunc(anchor.width, 2) - left)) / self.factor, 24, width - 24);
        const surface = popup_style.surfaceFor(self.output.server, self.projector.on());
        popup_style.background(&renderer, buf, width, self.height, if (side) 0 else popup_tail, tip, top, surface);
        const adaptive = popup_foreground.Surface.wanted(self.output.server);
        var frame: ?popup_foreground.Frame = if (adaptive)
            popup_foreground.Frame.init(w, h, scale, self.factor) catch null
        else
            null;
        defer if (frame) |*ink| ink.atlas.base.drop();
        if (frame) |*ink| ink.bind(&renderer);
        self.hit_count = 0;
        self.glow_count = 0;
        self.countdown_running = false;
        self.countdown_painted_ms = anim.nowMs();
        if (model) |m| {
            self.paintHeader(&renderer, m.summary());
            if (has_live) rows.paintTotal(&renderer, m);
        } else center_view.paintHeader(self, &renderer);
        renderer.clip = .{ .x = 8, .y = self.list_top, .w = width - 16, .h = self.height - self.list_top - self.footer_height };
        if (model) |m| rows.paintList(self, &renderer, m) else center_view.paintList(self, &renderer);
        renderer.clip = null;
        const viewport = self.height - self.list_top - self.footer_height;
        const strip = scrollbar.gutter(theme.global.scrollbar_width);
        if (scrollbar.Geometry.compute(.vertical, .{ .x = width - strip, .y = self.list_top, .w = strip, .h = viewport }, viewport, self.content_height, self.scroll)) |geometry|
            scrollbar.paint(&renderer, scrollbar.look(geometry, .{}, theme.global.scrollbar_width, tokens));
        if (model) |m| self.paintFooter(&renderer, m) else center_view.paintFooter(self, &renderer);
        self.foreground.publish(self.buffer_node, buf, if (frame) |*ink| ink else null, scale, adaptive);
        self.projector.cutouts = cutouts;
        self.buffer_node.setBuffer(&buf.base);
        self.buffer_node.setDestSize(w, h);
        if (self.trigger()) |trigger_box| self.projector.retrigger(trigger_box);
        popup_style.configureGlass(&self.glass_effect, self.output.server.glass_engine, self.buffer_node, self.factor, surface);
        _ = self.place(anim.nowMs());
        self.output.wlr_output.scheduleFrame();
    }

    pub fn paintHeader(self: *Popup, renderer: *paint.Renderer, summary: model_mod.Summary) void {
        rows.paintHeader(self, renderer, summary);
    }

    pub fn paintFooter(self: *Popup, renderer: *paint.Renderer, model: *const model_mod.Model) void {
        rows.paintFooter(self, renderer, model);
    }
};

pub const home = contract.home;

comptime {
    _ = glyphs;
}

test "failed notification paint retires cached action targets and preserves dirty revision" {
    var popup: Popup = .{ .output = undefined, .buffer_node = undefined, .mode = .notifications };
    popup.center.revision = 12;
    popup.hits[0] = .{ .box = .{ .x = 20, .y = 60, .w = 120, .h = 60 }, .focus = .notification_read, .id = 7 };
    popup.hits[1] = .{ .box = .{ .x = 30, .y = 125, .w = 100, .h = 34 }, .focus = .notification_action, .id = @as(u64, 7) << 32 };
    popup.hit_count = 2;
    popup.glow_count = 2;
    popup.hover = 1;
    popup.focus = .notification_action;
    popup.focus_id = @as(u64, 7) << 32;

    // Exact cleanup used when the new layout was prepared but the panel
    // buffer could not be allocated. No output is needed to prove that the
    // cached pointer and keyboard targets can no longer dispatch.
    popup.invalidateFailedNotificationPaint(11);
    try std.testing.expectEqual(@as(u64, 11), popup.center.revision);
    try std.testing.expectEqual(@as(usize, 0), popup.hit_count);
    try std.testing.expectEqual(@as(usize, 0), popup.glow_count);
    try std.testing.expect(popup.hover == null and popup.focus == null);
    try std.testing.expect(popup.widgetAt(40, 80) == null);
    try std.testing.expect(popup.widgetAt(40, 135) == null);
    try std.testing.expectEqual(@as(u64, 0), popup.focus_id);
}
