const i18n = @import("i18n");
const std = @import("std");
const popup_style = @import("../popup_style.zig");
const laser_scene = @import("../effects/laser_scene.zig");
const material_scene = @import("../effects/material_scene.zig");
const glass = @import("../glass.zig");
const popup_foreground = @import("../popup_foreground.zig");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const xkb = @import("xkbcommon");
const Output = @import("../Output.zig");
const scene = @import("../scene_data.zig");
const gpa = @import("../main.zig").gpa;
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const paint = @import("ui").paint;
const theme = @import("ui").theme;
const scrollbar = @import("ui").widgets.scrollbar;
const field = @import("ui").widgets.field;
const button = @import("ui").widgets.button;
const toggle = @import("ui").widgets.toggle;
const checkbox = @import("ui").widgets.checkbox;
const interaction_surface = @import("ui").interaction_surface;
const Secret = @import("ui").widgets.secret_input.Input;
const Caret = @import("../caret_overlay.zig").CaretOverlay;
const hover_glide = @import("ui").hover_glide;
const network = @import("manager.zig");
const sonar = @import("sonar.zig");
const secure = @import("secure_allocator.zig").allocator;
const anim = @import("ui").anim;
const present = @import("../panel_present.zig");
const Rect = field.Rect;
const width: f32 = 420;
const header: f32 = 70;
const footer: f32 = 64;
const row_height: f32 = 64;
const Focus = enum { toggle, row, hidden, ssid, security, security_option, password, reveal, autojoin, join, cancel, settings };
const Hit = struct { box: Rect, focus: Focus, index: usize = 0 };
/// One inline form region (a network row's or the hidden-network form) and
/// its eased height. `net == null` means the hidden-network form.
const Expansion = struct {
    open: bool = false,
    net: ?network.Network = null,
    height: anim.Anim = .{},
    shown: f32 = 0,
    fn matches(self: Expansion, net: ?network.Network) bool {
        if (!self.open) return false;
        const current = self.net orelse return net == null;
        const other = net orelse return false;
        return network.sameNetwork(current, other);
    }
};
const expand_curve: anim.Curve = .{ .duration = .{ .ms = 220, .ease = .out_cubic } };

pub const Popup = struct {
    output: *Output,
    buffer_node: *sn.Buffer,
    sonar_node: *sn.Buffer,
    sonar_step: i64 = -1,
    sonar_shown: bool = false,
    sonar_fade_start: i64 = -1,
    node_data: scene.SceneData = undefined,
    glass_effect: ?*glass.Effect = null,
    foreground: popup_foreground.Surface = .{},
    projector: laser_scene.Projector = .{},
    /// The background material behind the controls (`effects/popup_material.zig`).
    material: material_scene.Material = .{},
    caret: Caret,
    factor: f32 = 1,
    height: f32 = 400,
    panel_box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    slide: anim.Anim = .{},
    password: Secret,
    name_bytes: [32]u8 = @splat(0),
    name: Secret = undefined,
    selected: ?network.Network = null,
    hidden: bool = false,
    security: network.Security = .personal,
    security_open: bool = false,
    revealed: bool = false,
    autojoin: bool = true,
    focus: Focus = .toggle,
    field_trace_phase: ?f32 = null,
    field_trace_strength: f32 = 0,
    focus_index: usize = 0,
    hover: ?usize = null,
    item_hover: hover_glide.Glide = .{},
    hits: [280]Hit = undefined,
    hit_count: usize = 0,
    /// Pointer position in logical popup coordinates; null once the pointer
    /// has left. Drives the shared proximity glow, never keyboard focus.
    pointer: ?[2]f32 = null,
    hover_paint: popup_style.HoverPaint = .{},
    /// Glow state for the controls of the last paint, recorded in paint
    /// order beside the hit array. The popup is destroyed on close, so no
    /// stale proximity survives a reopen.
    glow: [280]interaction_surface.GlowEntry = @splat(.{}),
    glow_count: usize = 0,
    scroll: f32 = 0,
    content_height: f32 = 0,
    status_height: f32 = 0,
    error_message: []const u8 = "",
    edit_ms: i64 = 0,
    caret_reported: bool = false,
    // The form being opened and the one collapsing out of the way.
    opening: Expansion = .{},
    closing: Expansion = .{},

    pub fn create(output: *Output) !*Popup {
        const self = try gpa.create(Popup);
        errdefer gpa.destroy(self);
        const bytes = try secure.alloc(u8, 128);
        errdefer secure.free(bytes);
        @memset(bytes, 0);
        const node = try output.server.overlay_tree.createSceneBuffer(null);
        errdefer node.node.destroy();
        const sonar_node = try output.server.overlay_tree.createSceneBuffer(null);
        errdefer sonar_node.node.destroy();
        sonar_node.setFilterMode(.bilinear);
        const caret = try Caret.create(output.server.overlay_tree);
        self.* = .{ .output = output, .buffer_node = node, .sonar_node = sonar_node, .caret = caret, .password = .{ .storage = bytes } };
        self.name = .{ .storage = &self.name_bytes };
        self.node_data = .{ .role = .{ .wifi_popup = self } };
        scene.SceneData.attach(&self.node_data, &node.node);
        // The caret belongs to the panel for hit testing too.
        scene.SceneData.attach(&self.node_data, &self.caret.node.node);
        scene.SceneData.attach(&self.node_data, &sonar_node.node);
        node.setFilterMode(.bilinear);
        self.slide.retargetTo(anim.nowMs(), 1, anim.curveFor(.panel_slide));
        if (self.manager()) |backend| {
            if (backend.available and backend.hardware and backend.enabled and backend.device.len != 0 and backend.count > 0) self.focus = .row;
        }
        if (trigger(output)) |trigger_box| _ = self.projector.begin(output, .popup, trigger_box, anim.nowMs());
        self.refresh();
        return self;
    }
    fn trigger(output: *Output) ?wlr.Box {
        const bar = output.taskbar orelse return null;
        return laser_scene.trayTrigger(bar.itemBox(.wifi) orelse return null, @import("../Taskbar.zig").trayHit());
    }
    fn placePanel(self: *Popup, now: i64) bool {
        const moving = self.placeBuffer(now);
        popup_style.syncMaterial(&self.material, self.output, self.buffer_node, self.panel_box, &self.projector);
        self.foreground.place(self.output.server, self.buffer_node, self.projector.reveal, self.glass_effect);
        return moving;
    }

    fn placeBuffer(self: *Popup, now: i64) bool {
        if (self.projector.on()) return self.projector.present(self.buffer_node, self.panel_box, now);
        present.applyTaskbarSlide(self.buffer_node, self.panel_box, self.slide.value(now), 20, self.output.server.config.compositor.taskbar_position);
        return !self.slide.settled(now);
    }
    pub fn destroy(self: *Popup) void {
        @import("../Keyboard.zig").forgetShellTarget(self.output.server, self);
        if (self.output.server.input.open_wifi == self) self.output.server.input.open_wifi = null;
        self.password.clear();
        secure.free(self.password.storage);
        self.caret.destroy();
        self.sonar_node.node.destroy();
        self.foreground.retire(self.buffer_node, self.projector.on());
        if (!self.projector.retire(self.buffer_node, self.glass_effect, &self.material, anim.nowMs())) {
            self.projector.release();
            self.material.release();
            self.buffer_node.node.destroy();
        }
        gpa.destroy(self);
    }
    fn openSettings(self: *Popup) void {
        const output = self.output;
        // Opening Settings destroys this popup; do not touch self afterwards.
        output.openNetworkSettings();
    }
    fn manager(self: *Popup) ?*network.Manager {
        return self.output.server.network;
    }
    pub fn tick(self: *Popup, now: i64) bool {
        if (self.foreground.active != popup_foreground.Surface.wanted(self.output.server)) self.refresh();
        _ = self.slide.sampleChanged(now, anim.quantum_alpha);
        popup_style.configureGlass(&self.glass_effect, self.output.server.glass_engine, self.buffer_node, self.factor, popup_style.surfaceFor(self.output.server, self.projector.on()));
        // The trigger can move after opening (taskbar relayout): the beam follows.
        if (trigger(self.output)) |trigger_box| self.projector.retrigger(trigger_box);
        const moving = self.placePanel(now);
        if (self.caret.placed) |*placed| placed.origin_y = @floatFromInt(self.buffer_node.node.y);
        const active = self.caret.frame(now);
        const trace_allowed = self.projector.progress(now) >= 1 and self.slide.settled(now) and self.canUse() and (self.focus == .ssid or self.focus == .password) and laser_scene.fieldTraceEnabled(self.output.server);
        const trace = self.output.server.laser.rim.sample(now);
        const strength = if (trace_allowed) trace.strength else 0;
        const phase: ?f32 = if (strength > 0) anim.outlinePhase(trace.reading_ms) else null;
        if (self.field_trace_phase != phase or self.field_trace_strength != strength) {
            self.field_trace_phase = phase;
            self.field_trace_strength = strength;
            self.refresh();
            anim.observeNoteChanged();
        }
        self.paintSonar(now);
        // The sonar sits at a fixed spot on the settled panel: not while it grows.
        if (moving and self.projector.on()) self.sonar_node.node.setEnabled(false);
        const row_quantum = anim.rasterPixelQuantum(self.output.wlr_output.scale) / (row_height * self.factor);
        const row_moved = self.item_hover.step(now, 1, row_quantum);
        const expanding = !self.opening.height.settled(now) or !self.closing.height.settled(now);
        // Sample both every frame: sampleChanged must run once per frame each.
        const quantum = 1 / (self.output.wlr_output.scale * self.factor);
        const moved_open = self.opening.height.sampleChanged(now, quantum);
        const moved_close = self.closing.height.sampleChanged(now, quantum);
        if (self.hover_paint.pending or row_moved or moved_open or moved_close) self.refresh();
        if ((moved_open or moved_close) and !self.opening.height.settled(now)) self.ensureFormVisible();
        return active or (trace_allowed and !self.output.server.laser.clock.stopped(now)) or expanding or self.item_hover.animating(now) or moving or self.sonarFading() or (self.sonarVisible() and self.searching() and anim.enabled() and !anim.reducedMotion());
    }
    fn searching(self: *Popup) bool {
        return if (self.manager()) |backend| backend.searching() else false;
    }
    fn sonarVisible(self: *Popup) bool {
        const backend = self.manager() orelse return false;
        return backend.available and backend.enabled and backend.hardware and backend.device.len != 0;
    }
    fn sonarFading(self: *Popup) bool {
        return self.sonar_shown and self.sonar_fade_start >= 0;
    }
    fn paintSonar(self: *Popup, now: i64) void {
        const available = self.sonarVisible();
        const searching_now = available and self.searching();
        var opacity: f32 = 1;
        if (searching_now) {
            self.sonar_shown = true;
            self.sonar_fade_start = -1;
        } else if (self.sonar_shown and available) {
            if (self.sonar_fade_start < 0) self.sonar_fade_start = now;
            const progress = @as(f32, @floatFromInt(now - self.sonar_fade_start)) / 300;
            if (progress >= 1) self.sonar_shown = false else opacity = 1 - progress;
        } else {
            self.sonar_shown = false;
        }
        self.sonar_node.node.setEnabled(self.sonar_shown);
        if (!self.sonar_shown) {
            self.sonar_step = -1;
            self.sonar_fade_start = -1;
            return;
        }
        self.sonar_node.setOpacity(opacity);
        const sonar_scale: f32 = 48 / sonar.size;
        const inset = (sonar.size - 48) / 2;
        self.sonar_node.node.setPosition(
            self.buffer_node.node.x + @as(i32, @intFromFloat(@round((100 + inset) * self.factor))),
            self.buffer_node.node.y + @as(i32, @intFromFloat(@round((8 + inset) * self.factor))),
        );
        if (self.sonarFading() and self.sonar_step >= 0) return;
        const moving = searching_now and anim.enabled() and !anim.reducedMotion();
        const step = if (moving) @divTrunc(now, 32) else 0;
        if (self.sonar_step == step) return;
        const side: i32 = @intFromFloat(@round(sonar.size * sonar_scale * self.factor));
        const buf = PanelBuffer.createUnpooled(side, side, self.output.wlr_output.scale) catch return;
        defer buf.base.drop();
        var renderer: paint.Renderer = .{ .pixels = buf.pixels, .width = buf.width, .height = buf.height, .scale = self.output.wlr_output.scale * self.factor * sonar_scale };
        const backend = self.manager().?;
        sonar.paint(&renderer, backend.networks[0..backend.count], if (moving) @as(f32, @floatFromInt(@mod(step, 100))) / 100 else null);
        self.sonar_node.setBuffer(&buf.base);
        self.sonar_node.setDestSize(side, side);
        self.sonar_step = step;
    }
    fn clearForm(self: *Popup) void {
        self.password.clear();
        self.name.clear();
        self.revealed = false;
        self.selected = null;
        self.hidden = false;
        self.security_open = false;
        self.error_message = "";
        self.focus = .toggle;
        self.caret.hide();
    }
    pub fn changed(self: *Popup) void {
        if (self.manager()) |backend| {
            if (!backend.available or !backend.enabled or !backend.hardware) self.clearForm();
            if (self.selected) |selected| {
                var found = false;
                for (backend.networks[0..backend.count]) |net| if (network.sameNetwork(net, selected)) {
                    self.selected = net;
                    if (net.connected) {
                        self.password.clear();
                        self.revealed = false;
                        if (self.focus == .password or self.focus == .reveal or self.focus == .join) self.focus = .toggle;
                    }
                    found = true;
                    break;
                };
                if (!found) self.clearForm();
            }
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
        const changed_row = next != self.hover;
        self.hover = next;
        if (changed_row) {
            const target: ?hover_glide.Cell = if (next) |i| if (self.hits[i].focus == .row)
                .{ .col = 0, .row = @intCast(self.hits[i].index) }
            else
                null else null;
            self.item_hover.setTarget(anim.nowMs(), target);
        }
        self.hover_paint.request(self.output);
    }

    pub fn pointerLeave(self: *Popup) void {
        self.pointer = null;
        const glow_cleared = interaction_surface.resampleGlow(self.glow[0..self.glow_count], null);
        // The stale hover kept the row glide animating after the pointer
        // left the popup; leave clears it like the wheel does.
        const had_hover = self.hover != null;
        self.hover = null;
        if (had_hover) self.item_hover.setTarget(anim.nowMs(), null);
        if (glow_cleared or had_hover) self.hover_paint.request(self.output);
    }

    /// The scrolled strip rows and forms are clipped to.
    fn viewportClip(self: *Popup) Rect {
        return .{ .x = 12, .y = header, .w = width - 24, .h = self.height - header - footer - self.status_height };
    }

    /// Records one control's glow surface beside the hit just added and
    /// samples it against the stored pointer. `clip` limits the visible
    /// bounds the sample respects (the scrolled viewport for list and form
    /// controls); the sample's painter clips its own pixels.
    fn addGlow(self: *Popup, surface: Rect, enabled: bool, radius: f32, clip: ?Rect) interaction_surface.ProximitySample {
        if (self.glow_count == self.glow.len) return interaction_surface.inactive_sample;
        const entry = &self.glow[self.glow_count];
        entry.rect = surface;
        entry.enabled = enabled;
        entry.radius = radius;
        entry.clip = clip;
        self.glow_count += 1;
        return interaction_surface.glowEntrySample(entry, self.pointer);
    }
    fn hit(self: *Popup, x: f32, y: f32) ?usize {
        // Forms are clipped between the fixed header and settings footer.
        var cursor = self.hit_count;
        while (cursor > 0) {
            cursor -= 1;
            const i = cursor;
            const h = self.hits[i];
            if (h.focus != .toggle and h.focus != .settings and (y < header or y >= self.height - footer - self.status_height)) continue;
            if (contains(h.box, x, y)) return i;
        }
        return null;
    }
    pub fn widgetAt(self: *Popup, sx: f64, sy: f64) ?[]const u8 {
        const index = self.hit(@floatCast(sx / self.factor), @floatCast(sy / self.factor)) orelse return null;
        return @tagName(self.hits[index].focus);
    }
    pub fn press(self: *Popup, sx: f64, sy: f64) void {
        const i = self.hit(@floatCast(sx / self.factor), @floatCast(sy / self.factor)) orelse return;
        const h = self.hits[i];
        if (h.focus == .settings) {
            self.openSettings();
            return;
        }
        self.focus = h.focus;
        self.focus_index = h.index;
        self.edit_ms = anim.nowMs();
        self.activate();
        self.refresh();
        self.ensureFormVisible();
        self.ensureFocusVisible();
    }
    pub fn scrollWheel(self: *Popup, delta: f32) void {
        self.scroll = std.math.clamp(self.scroll + delta, 0, @max(0, self.content_height - (self.height - header - footer - self.status_height)));
        self.hover = null;
        self.item_hover.setTarget(anim.nowMs(), null);
        self.refresh();
    }
    fn ensureFormVisible(self: *Popup) void {
        if (!self.hidden and self.selected == null) return;
        for (self.hits[0..self.hit_count]) |h| if (h.focus == .cancel) {
            const extra = h.box.y + h.box.h + 8 - self.height + footer + self.status_height;
            const previous = self.scroll;
            self.scroll = @min(self.scroll + @max(0, extra), @max(0, self.content_height - (self.height - header - footer - self.status_height)));
            if (self.scroll != previous) self.refresh();
            break;
        };
    }
    fn ensureFocusVisible(self: *Popup) void {
        for (self.hits[0..self.hit_count]) |h| {
            if (!self.focused(h.focus, h.index) or h.focus == .toggle or h.focus == .settings) continue;
            const previous = self.scroll;
            if (h.box.y < header) self.scroll += h.box.y - header;
            if (h.box.y + h.box.h > self.height - footer - self.status_height) self.scroll += h.box.y + h.box.h - self.height + footer + self.status_height;
            if (previous != self.scroll) self.refresh();
            break;
        }
    }
    fn canUse(self: *Popup) bool {
        const backend = self.manager() orelse return false;
        return backend.available and backend.hardware and backend.enabled and backend.device.len != 0 and !backend.busy;
    }
    fn formSecurity(self: *Popup) network.Security {
        return if (self.hidden) self.security else if (self.selected) |selected| selected.security else .open;
    }
    fn needsPassword(self: *Popup) bool {
        if (self.hidden) return self.security != .open;
        const selected = self.selected orelse return false;
        return (selected.security == .personal or selected.security == .sae) and !selected.connected;
    }
    fn activate(self: *Popup) void {
        const backend = self.manager() orelse return;
        if (self.focus == .toggle) {
            self.clearForm();
            backend.toggle();
            return;
        }
        if (self.focus == .cancel) {
            self.clearForm();
            return;
        }
        if (!self.canUse()) return;
        switch (self.focus) {
            .row => {
                if (self.focus_index >= backend.count) return;
                const net = backend.networks[self.focus_index];
                const same = if (self.selected) |selected| network.sameNetwork(selected, net) else false;
                self.clearForm();
                if (!same) {
                    self.selected = net;
                    self.focus = if (self.needsPassword()) .password else .join;
                }
            },
            .hidden => {
                const was = self.hidden;
                self.clearForm();
                self.hidden = !was;
                self.focus = if (self.hidden) .ssid else .hidden;
            },
            .security => self.security_open = !self.security_open,
            .security_option => {
                self.security = switch (self.focus_index) {
                    0 => .personal,
                    1 => .sae,
                    else => .open,
                };
                self.security_open = false;
                self.password.clear();
                self.revealed = false;
                self.focus = .security;
            },
            .reveal => self.revealed = !self.revealed,
            .autojoin => self.autojoin = !self.autojoin,
            .join => self.join(),
            else => {},
        }
    }
    fn join(self: *Popup) void {
        const backend = self.manager() orelse return;
        var net = self.selected orelse network.Network{ .security = self.security };
        if (self.hidden) {
            if (self.name.len == 0) {
                self.error_message = i18n.tr("Enter a network name.");
                self.focus = .ssid;
                return;
            }
            net.ssid.set(self.name.value());
        }
        if (net.connected) return;
        const password = self.password.value();
        if (network.joinError(net, password)) |message| {
            self.error_message = message;
            self.focus = .password;
            return;
        }
        self.error_message = "";
        backend.join(net, password, self.autojoin, self.hidden);
        self.password.clear();
        self.revealed = false;
    }
    pub fn keyRepeats(self: *Popup, sym: xkb.Keysym, utf8: []const u8) bool {
        if (self.focus != .password and self.focus != .ssid) return false;
        return switch (sym) {
            xkb.Keysym.BackSpace, xkb.Keysym.Delete, xkb.Keysym.Left, xkb.Keysym.Right => true,
            else => utf8.len > 0 and sym != xkb.Keysym.Return and sym != xkb.Keysym.Tab and sym != xkb.Keysym.Escape,
        };
    }
    pub fn key(self: *Popup, sym: xkb.Keysym, utf8: []const u8, mods: wlr.Keyboard.ModifierMask) void {
        if (self.focus == .settings and (sym == xkb.Keysym.Return or sym == xkb.Keysym.KP_Enter or sym == xkb.Keysym.space)) {
            self.openSettings();
            return;
        }
        if (sym == xkb.Keysym.Escape) {
            self.output.closeWifi();
            return;
        }
        if (sym == xkb.Keysym.Tab or sym == xkb.Keysym.ISO_Left_Tab) {
            self.navigate(mods.shift or sym == xkb.Keysym.ISO_Left_Tab);
            return;
        }
        if (sym == xkb.Keysym.Return or sym == xkb.Keysym.KP_Enter) {
            if (self.focus == .password or self.focus == .ssid) {
                if (self.canUse()) self.join();
            } else self.activate();
            self.refresh();
            self.ensureFormVisible();
            self.ensureFocusVisible();
            return;
        }
        if (self.focus == .password or self.focus == .ssid) {
            if (!self.canUse()) return;
            const input = if (self.focus == .password) &self.password else &self.name;
            if (mods.ctrl) {
                if (sym == xkb.Keysym.u) input.clear();
            } else if (!mods.alt and !mods.logo) switch (sym) {
                xkb.Keysym.BackSpace => input.backspace(),
                xkb.Keysym.Delete => input.delete(),
                xkb.Keysym.Left => input.left(),
                xkb.Keysym.Right => input.right(),
                xkb.Keysym.Home => input.cursor = 0,
                xkb.Keysym.End => input.cursor = input.len,
                else => {
                    if (utf8.len > 0) _ = input.insert(utf8);
                },
            };
            self.edit_ms = anim.nowMs();
            self.error_message = "";
            self.refresh();
            return;
        }
        if (sym == xkb.Keysym.Up or sym == xkb.Keysym.Down) {
            self.navigate(sym == xkb.Keysym.Up);
            return;
        }
        if (sym == xkb.Keysym.space) {
            self.activate();
            self.refresh();
            self.ensureFormVisible();
            self.ensureFocusVisible();
        }
    }
    fn navigate(self: *Popup, backward: bool) void {
        if (self.hit_count == 0) return;
        var index: usize = if (backward) 0 else self.hit_count - 1;
        for (self.hits[0..self.hit_count], 0..) |h, i| if (h.focus == self.focus and ((h.focus != .row and h.focus != .security_option) or h.index == self.focus_index)) {
            index = i;
            break;
        };
        index = (index + (if (backward) self.hit_count - 1 else 1)) % self.hit_count;
        const next = self.hits[index];
        self.focus = next.focus;
        self.focus_index = next.index;
        if (next.focus != .toggle and next.focus != .settings) {
            if (next.box.y < header) self.scroll += next.box.y - header;
            if (next.box.y + next.box.h > self.height - footer - self.status_height) self.scroll += next.box.y + next.box.h - self.height + footer + self.status_height;
        }
        self.edit_ms = anim.nowMs();
        self.refresh();
    }
    fn addHit(self: *Popup, box: Rect, focus: Focus, index: usize) bool {
        const i = self.hit_count;
        self.hits[i] = .{ .box = box, .focus = focus, .index = index };
        self.hit_count += 1;
        return self.hover == i;
    }
    fn focused(self: *Popup, focus: Focus, index: usize) bool {
        return self.focus == focus and ((focus != .row and focus != .security_option) or self.focus_index == index);
    }
    fn networkRowY(self: *Popup, index: usize) ?f32 {
        const backend = self.manager() orelse return null;
        if (!backend.available or !backend.enabled or !backend.hardware or backend.device.len == 0 or index >= backend.count) return null;
        var y = header - self.scroll;
        for (backend.networks[0..index]) |net| y += row_height + self.shownHeight(net);
        return y;
    }
    fn itemHoverBox(self: *Popup, row: f32) ?Rect {
        const backend = self.manager() orelse return null;
        if (backend.count == 0) return null;
        const bounded = std.math.clamp(row, 0, @as(f32, @floatFromInt(backend.count - 1)));
        const low: usize = @intFromFloat(@floor(bounded));
        const high = @min(low + 1, backend.count - 1);
        const low_y = self.networkRowY(low) orelse return null;
        const high_y = self.networkRowY(high) orelse return null;
        return .{ .x = 12, .y = low_y + (high_y - low_y) * (bounded - @floor(bounded)), .w = width - 24, .h = row_height };
    }
    fn formHeight(self: *Popup) f32 {
        if (self.hidden) return @as(f32, if (self.security == .open) 220 else 292) + @as(f32, if (self.security_open) 102 else 0);
        if (self.selected) |selected| {
            if (selected.connected) return 44;
            if (selected.security == .unsupported and selected.saved.len == 0) return 60;
            return if (self.needsPassword()) 144 else if (selected.saved.len != 0) 58 else 76;
        }
        return 0;
    }
    /// Retargets the eased form heights at the current selection; a newly
    /// opened form grows from zero while the previous one collapses.
    fn syncExpansion(self: *Popup, now: i64) void {
        const want = self.selected != null or self.hidden;
        const form: ?network.Network = if (self.hidden) null else self.selected;
        if (want and !self.opening.matches(form)) {
            // Reopening the form that is still collapsing reverses it.
            const previous = self.opening;
            if (self.closing.matches(form)) {
                self.opening = self.closing;
            } else {
                self.opening = .{ .open = true, .net = form };
            }
            self.closing = previous;
        } else if (!want and self.opening.open) {
            self.closing = self.opening;
            self.opening = .{};
        }
        if (self.opening.open) self.opening.net = form;
        if (self.opening.open) self.opening.height.retargetTo(now, self.formHeight(), expand_curve);
        if (self.closing.open) self.closing.height.retargetTo(now, 0, expand_curve);
        self.opening.shown = if (self.opening.open) @max(0, self.opening.height.value(now)) else 0;
        self.closing.shown = if (self.closing.open) @max(0, self.closing.height.value(now)) else 0;
        if (self.closing.open and self.closing.height.settled(now)) self.closing = .{};
    }
    /// Current eased height of the form below `net` (null = hidden form).
    fn shownHeight(self: *Popup, net: ?network.Network) f32 {
        if (self.opening.matches(net)) return self.opening.shown;
        if (self.closing.matches(net)) return self.closing.shown;
        return 0;
    }
    pub fn refresh(self: *Popup) void {
        self.hover_paint.pending = false;
        const bar = self.output.taskbar orelse return;
        const anchor = bar.itemBox(.wifi) orelse return;
        var output_box: wlr.Box = undefined;
        self.output.server.output_layout.getBox(self.output.wlr_output, &output_box);
        const side = bar.position.vertical();
        if (side) output_box = self.output.taskbarPopupBounds();
        self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, output_box.width - 24))) / width, @as(f32, @floatFromInt(@max(1, output_box.height - @import("../Taskbar.zig").barHeight() - 24))) / 200));
        const backend = self.manager();
        const enabled = if (backend) |found| found.available and found.enabled and found.hardware and found.device.len != 0 else false;
        const count = if (enabled) backend.?.count else 0;
        self.syncExpansion(anim.nowMs());
        self.content_height = if (enabled) @as(f32, @floatFromInt(count)) * row_height + 58 + self.opening.shown + self.closing.shown else 110;
        if (enabled and count == 0) self.content_height += row_height;
        const status = if (self.error_message.len != 0) self.error_message else if (backend) |found| found.message else i18n.tr("NetworkManager is unavailable");
        self.status_height = if (enabled and status.len != 0) 40 else 0;
        self.height = @min(header + self.content_height + footer + self.status_height, @max(160, @as(f32, @floatFromInt(output_box.height - @import("../Taskbar.zig").barHeight() - 24)) / self.factor));
        self.scroll = std.math.clamp(self.scroll, 0, @max(0, self.content_height - (self.height - header - footer - self.status_height)));
        const w: i32 = @intFromFloat(@round(width * self.factor));
        const h: i32 = @intFromFloat(@round(self.height * self.factor));
        const left = std.math.clamp(anchor.x + @divTrunc(anchor.width - w, 2), output_box.x + 12, @max(output_box.x + 12, output_box.x + output_box.width - w - 12));
        self.panel_box = self.output.sideTaskbarPopup(anchor.y + @divTrunc(anchor.height, 2), w, h, 12) orelse
            .{ .x = left, .y = self.output.taskbarPopupY(h, 12), .width = w, .height = h };
        const scale = self.output.wlr_output.scale;
        const buf = PanelBuffer.create(w, h, scale) catch return;
        defer buf.base.drop();
        var renderer: paint.Renderer = .{ .pixels = buf.pixels, .width = buf.width, .height = buf.height, .scale = scale * self.factor };
        var cutouts: @import("ui").paint.ProjectionCutouts = .{};
        if (self.projector.on()) renderer.projection_cutouts = &cutouts;
        const palette = theme.shellPalette();
        renderer.palette = palette;
        const tip = std.math.clamp(@as(f32, @floatFromInt(anchor.x + @divTrunc(anchor.width, 2) - left)) / self.factor, 24, width - 24);
        const surface = popup_style.surfaceFor(self.output.server, self.projector.on());
        popup_style.background(&renderer, buf, width, self.height, if (side) 0 else 12, tip, self.output.server.config.compositor.taskbar_position == .top, surface);
        const adaptive = popup_foreground.Surface.wanted(self.output.server);
        var frame: ?popup_foreground.Frame = if (adaptive)
            popup_foreground.Frame.init(w, h, scale, self.factor) catch null
        else
            null;
        defer if (frame) |*ink| ink.atlas.base.drop();
        if (frame) |*ink| ink.bind(&renderer);
        const card_t = popup_style.cardPalette(palette);
        self.hit_count = 0;
        self.glow_count = 0;
        label(&renderer, 24, 14, 180, 42, i18n.tr("Wi-Fi"), 23, palette.window_fg, true);
        // Same switch as Settings; the hit target is padded for the pointer.
        const toggle_box: Rect = .{ .x = 396 - toggle.width, .y = 35 - toggle.height / 2, .w = toggle.width, .h = toggle.height };
        _ = self.addHit(.{ .x = toggle_box.x - 8, .y = toggle_box.y - 8, .w = toggle_box.w + 16, .h = toggle_box.h + 16 }, .toggle, 0);
        const toggle_disabled = if (backend) |found| !found.available or !found.hardware or found.busy else true;
        toggle.paint(&renderer, toggle_box, .{ .style = .settings, .on = if (backend) |found| found.enabled else false, .focused = self.focus == .toggle, .disabled = toggle_disabled });
        const toggle_sample = self.addGlow(toggle_box, !toggle_disabled, palette.toggle_radius, null);
        interaction_surface.paintGlow(&renderer, toggle_box, palette.toggle_radius, toggle_sample);
        renderer.fillRect(20, 65, width - 40, 1, .{ .color = palette.border });
        renderer.clip = .{ .x = 12, .y = header, .w = width - 24, .h = self.height - header - footer - self.status_height };
        self.caret_reported = false;
        if (palette.popup_card_bg == null and self.item_hover.frame.alpha > 0) if (self.itemHoverBox(self.item_hover.frame.row)) |box| {
            var fill = palette.surface_hover;
            var border = palette.border_soft;
            fill[3] *= self.item_hover.frame.alpha;
            border[3] *= self.item_hover.frame.alpha;
            renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = fill, .radius = 5, .border_width = 1, .border_color = border });
        };
        var y = header - self.scroll;
        if (enabled) {
            if (count == 0) {
                label(&renderer, 28, y, width - 56, row_height, if (self.searching()) i18n.tr("Searching for networks…") else i18n.tr("No networks found. Try reopening to scan again."), 12, palette.window_dim, false);
                y += row_height;
            }
            for (backend.?.networks[0..count], 0..) |net, i| {
                const selected = if (self.selected) |selected_value| network.sameNetwork(selected_value, net) else false;
                const extra = self.shownHeight(net);
                const box: Rect = .{ .x = 12, .y = y, .w = width - 24, .h = row_height };
                _ = self.addHit(box, .row, i);
                if (palette.popup_card_bg != null) {
                    popup_style.card(&renderer, 16, y + 3, width - 32, row_height - 6);
                    const hover_alpha = self.item_hover.frame.alpha * @max(0, 1 - @abs(self.item_hover.frame.row - @as(f32, @floatFromInt(i))));
                    const alpha: f32 = if (selected or self.focused(.row, i)) 1 else hover_alpha;
                    if (alpha > 0) {
                        var fill = card_t.surface_hover;
                        var border = palette.accent;
                        fill[3] *= alpha;
                        border[3] *= alpha;
                        renderer.fillRect(16, y + 3, width - 32, row_height - 6, .{ .color = fill, .radius = palette.popup_card_radius, .border_width = 1, .border_color = border });
                    }
                } else if (selected or extra > 0 or net.connected or self.focused(.row, i)) renderer.fillRect(12, y, width - 24, row_height + extra, .{ .color = palette.surface_hover, .radius = 5 });
                if (net.connected or selected or extra > 0) {
                    if (palette.popup_card_bg != null) renderer.fillRect(19, y + 16, 3, row_height - 32, .{ .color = palette.accent, .radius = 1 }) else renderer.fillRect(12, y + 5, 3, row_height - 10 + extra, .{ .color = palette.accent, .radius = 1 });
                }
                // The row's edge light: above its card fill, below the icons
                // and labels drawn next.
                const carded = palette.popup_card_bg != null;
                const row_surface: Rect = if (carded) .{ .x = 16, .y = y + 3, .w = width - 32, .h = row_height - 6 } else box;
                const row_radius: f32 = if (carded) palette.popup_card_radius else 5;
                const row_sample = self.addGlow(row_surface, true, row_radius, self.viewportClip());
                interaction_surface.paintGlow(&renderer, row_surface, row_radius, row_sample);
                var signal_color = card_t.window_fg;
                signal_color[3] *= 0.45 + @as(f32, @floatFromInt(net.strength)) / 100 * 0.55;
                renderer.drawIcon(30, y + 18, 28, 28, .{ .id = .wifi, .color = signal_color });
                label(&renderer, 78, y + 8, 272, 26, network.networkName(&net), 16, card_t.window_fg, false);
                const subtitle = network.networkSubtitle(net);
                label(&renderer, 78, y + 34, 270, 22, subtitle, 12, card_t.window_dim, false);
                if (net.security != .open) renderer.drawIcon(353, y + 23, 18, 18, .{ .id = .lock, .color = card_t.window_dim });
                if (selected or net.connected) renderer.drawIcon(379, y + 25, 14, 14, .{ .id = if (selected) .chevron_up else .chevron_right, .color = card_t.window_fg });
                y += row_height;
                if (selected) self.paintFormClipped(&renderer, y, extra);
                y += extra;
            }
            renderer.fillRect(22, y + 6, width - 44, 1, .{ .color = palette.border });
            y += 10;
            const hidden_box: Rect = .{ .x = 22, .y = y, .w = width - 44, .h = 48 };
            const hover = self.addHit(hidden_box, .hidden, 0);
            const hidden_sample = self.addGlow(hidden_box, true, 0, null);
            button.paint(&renderer, hidden_box, .{ .variant = .ghost, .label = i18n.tr("Join Hidden Network"), .leading_icon = .plus, .trailing_icon = if (self.hidden) .chevron_up else .chevron_down }, .{ .focused = self.focus == .hidden, .pointer = if (hover) .hover else .idle, .proximity_distance = hidden_sample.distance, .proximity_x = hidden_sample.x, .proximity_y = hidden_sample.y });
            y += 48;
            const hidden_extra = self.shownHeight(null);
            if (self.hidden) self.paintFormClipped(&renderer, y, hidden_extra);
            y += hidden_extra;
        } else {
            const value = if (backend) |found| (if (!found.available) i18n.tr("NetworkManager is unavailable") else if (!found.hardware) i18n.tr("Wi-Fi is disabled by the hardware switch") else if (!found.enabled) i18n.tr("Wi-Fi is turned off") else i18n.tr("No Wi-Fi adapter found")) else i18n.tr("NetworkManager is unavailable");
            renderer.drawIcon(190, y + 16, 32, 32, .{ .id = .wifi, .color = palette.window_dim });
            label(&renderer, 28, y + 55, width - 56, 32, value, 13, palette.window_dim, false);
        }
        renderer.clip = null;
        if (self.status_height != 0) label(&renderer, 28, self.height - footer - self.status_height, width - 56, self.status_height, status, 11, if (backend.?.busy) palette.window_dim else palette.danger, false);
        const viewport = self.height - header - footer - self.status_height;
        const strip = scrollbar.gutter(theme.global.scrollbar_width);
        if (scrollbar.Geometry.compute(.vertical, .{ .x = width - strip, .y = header, .w = strip, .h = viewport }, viewport, self.content_height, self.scroll)) |geometry|
            scrollbar.paint(&renderer, scrollbar.look(geometry, .{}, theme.global.scrollbar_width, palette));
        renderer.fillRect(20, self.height - footer + 2, width - 40, 1, .{ .color = palette.border });
        const settings_box: Rect = .{ .x = 22, .y = self.height - footer + 7, .w = width - 44, .h = 40 };
        const settings_hovered = self.addHit(settings_box, .settings, 0);
        const settings_sample = self.addGlow(settings_box, true, 0, null);
        button.paint(&renderer, settings_box, .{ .variant = .ghost, .leading_icon = .settings, .label = i18n.tr("Network Settings"), .alignment = .left }, .{ .focused = self.focus == .settings, .pointer = if (settings_hovered) .hover else .idle, .proximity_distance = settings_sample.distance, .proximity_x = settings_sample.x, .proximity_y = settings_sample.y });
        self.foreground.publish(self.buffer_node, buf, if (frame) |*ink| ink else null, scale, adaptive);
        self.projector.cutouts = cutouts;
        self.buffer_node.setBuffer(&buf.base);
        self.buffer_node.setDestSize(w, h);
        if (trigger(self.output)) |trigger_box| self.projector.retrigger(trigger_box);
        popup_style.configureGlass(&self.glass_effect, self.output.server.glass_engine, self.buffer_node, self.factor, surface);
        _ = self.placePanel(anim.nowMs());
        self.sonar_step = -1;
        self.paintSonar(anim.nowMs());
        if (self.caret.placed) |*placed| {
            placed.origin_x = @floatFromInt(left);
            placed.origin_y = @floatFromInt(self.buffer_node.node.y);
        }
        if (!self.caret_reported) self.caret.hide();
        _ = self.caret.frame(anim.nowMs());
        self.output.wlr_output.scheduleFrame();
    }
    /// Paints the form laid out at full size, revealing only its eased height.
    fn paintFormClipped(self: *Popup, renderer: *paint.Renderer, top: f32, shown: f32) void {
        if (shown <= 0) return;
        const outer = renderer.clip.?;
        defer renderer.clip = outer;
        const y0 = @max(outer.y, top);
        const y1 = @min(outer.y + outer.h, top + shown);
        renderer.clip = .{ .x = outer.x, .y = y0, .w = outer.w, .h = @max(0, y1 - y0) };
        self.paintForm(renderer, top);
    }
    fn paintForm(self: *Popup, renderer: *paint.Renderer, top: f32) void {
        const palette = renderer.palette.?;
        var y = top + 4;
        if (self.selected) |net| {
            if (net.connected) {
                label(renderer, 78, y, 280, 32, i18n.tr("You're connected to this network"), 12, palette.window_dim, false);
                return;
            }
            if (net.security == .unsupported and net.saved.len == 0) {
                label(renderer, 28, y, 364, 48, i18n.tr("Configure this network with a network tool"), 12, palette.window_dim, false);
                return;
            }
        }
        if (self.hidden) {
            label(renderer, 28, y, 360, 20, i18n.tr("Network Name (SSID)"), 12, palette.window_dim, false);
            y += 22;
            self.paintInput(renderer, y, .ssid);
            y += 48;
            label(renderer, 28, y, 360, 20, i18n.tr("Security"), 12, palette.window_dim, false);
            y += 22;
            const box: Rect = .{ .x = 28, .y = y, .w = 364, .h = 34 };
            const hover = self.addHit(box, .security, 0);
            const security_sample = self.addGlow(box, self.canUse(), 0, self.viewportClip());
            button.paint(renderer, box, .{ .label = switch (self.security) {
                .open => i18n.tr("Open"),
                .sae => i18n.tr("WPA3 Personal"),
                else => i18n.tr("WPA2 / WPA3 Personal"),
            }, .trailing_icon = .chevron_down }, .{ .focused = self.focus == .security, .pointer = if (!self.canUse()) .disabled else if (hover) .hover else .idle, .proximity_distance = security_sample.distance, .proximity_x = security_sample.x, .proximity_y = security_sample.y });
            y += 42;
            if (self.security_open) {
                for ([_][]const u8{ i18n.tr("WPA2 / WPA3 Personal"), i18n.tr("WPA3 Personal"), i18n.tr("Open") }, 0..) |name, i| {
                    const choice: Rect = .{ .x = 28, .y = y, .w = 364, .h = 34 };
                    const hovered = self.addHit(choice, .security_option, i);
                    const option_sample = self.addGlow(choice, true, 0, self.viewportClip());
                    button.paint(renderer, choice, .{ .variant = .ghost, .label = name }, .{ .focused = self.focused(.security_option, i), .selected = @intFromEnum(self.security) == ([_]usize{ 1, 2, 0 })[i], .pointer = if (hovered) .hover else .idle, .proximity_distance = option_sample.distance, .proximity_x = option_sample.x, .proximity_y = option_sample.y });
                    y += 34;
                }
            }
        }
        if (self.needsPassword()) {
            label(renderer, 28, y, 360, 20, i18n.tr("Password"), 12, palette.window_dim, false);
            y += 22;
            self.paintInput(renderer, y, .password);
            y += 50;
        }
        const saved = if (self.selected) |selected| selected.saved.len != 0 else false;
        if (!saved) {
            const check_box: Rect = .{ .x = 28, .y = y, .w = 210, .h = 28 };
            _ = self.addHit(check_box, .autojoin, 0);
            // The glow surface is the checkbox's square, matching the tree.
            const square: Rect = .{ .x = check_box.x, .y = check_box.y + (check_box.h - checkbox.box_size) / 2, .w = checkbox.box_size, .h = checkbox.box_size };
            const autojoin_sample = self.addGlow(square, self.canUse(), palette.checkbox_radius, self.viewportClip());
            checkbox.paint(renderer, check_box, i18n.tr("Auto-join this network"), .{ .checked = self.autojoin, .focused = self.focus == .autojoin, .disabled = !self.canUse() });
            interaction_surface.paintGlow(renderer, square, palette.checkbox_radius, autojoin_sample);
            y += 32;
        }
        // Join and Cancel in the user's order. Hits are recorded as painted,
        // so clicks and Tab follow the order on screen.
        const JoinFooter = @import("ui").widgets.dialog_footer.Footer(enum { join, cancel });
        const actions = [_]JoinFooter.Action{
            .{ .id = .join, .role = .primary, .width = 96, .enabled = self.canUse() },
            .{ .id = .cancel, .role = .cancel, .width = 86 },
        };
        const placed = JoinFooter.layout(&actions, @import("ui").widgets.dialog_footer.preferred, .{ .x = 28, .y = y, .w = 364, .h = 34 }, .{ .height = 34, .min_width = 0 });
        for (placed.displayed()) |slot| switch (slot.action.id) {
            .join => {
                const hover_join = self.addHit(slot.rect, .join, 0);
                const join_sample = self.addGlow(slot.rect, self.canUse(), 0, self.viewportClip());
                button.paint(renderer, slot.rect, .{ .variant = .primary, .label = i18n.tr("Join") }, .{ .focused = self.focus == .join, .pointer = if (!self.canUse()) .disabled else if (hover_join) .hover else .idle, .proximity_distance = join_sample.distance, .proximity_x = join_sample.x, .proximity_y = join_sample.y });
            },
            .cancel => {
                const hover_cancel = self.addHit(slot.rect, .cancel, 0);
                const cancel_sample = self.addGlow(slot.rect, true, 0, self.viewportClip());
                button.paint(renderer, slot.rect, .{ .label = i18n.tr("Cancel") }, .{ .focused = self.focus == .cancel, .pointer = if (hover_cancel) .hover else .idle, .proximity_distance = cancel_sample.distance, .proximity_x = cancel_sample.x, .proximity_y = cancel_sample.y });
            },
        };
    }
    fn paintInput(self: *Popup, renderer: *paint.Renderer, y: f32, focus: Focus) void {
        const box: Rect = .{ .x = 28, .y = y, .w = 364, .h = 40 };
        const secret = focus == .password;
        const opts: field.Options = .{ .trailing = if (secret) .reveal else .none };
        _ = self.addHit(box, focus, 0);
        const field_radius = field.metrics(opts.size, renderer.palette.?).radius;
        const field_sample = self.addGlow(box, self.canUse(), field_radius, self.viewportClip());
        // Reverse hit testing lets the eye sit inside the field.
        if (secret) if (field.arrange(box, opts, renderer.palette.?).trailing) |eye| {
            _ = self.addHit(eye, .reveal, 0);
        };
        const route = renderer.ink_route;
        renderer.ink_route = null;
        defer renderer.ink_route = route;
        const layout = field.paintSecret(renderer, box, opts, .{ .focused = self.focus == focus, .trace_phase = self.field_trace_phase, .trace_strength = self.field_trace_strength, .disabled = !self.canUse(), .revealed = !secret or self.revealed, .trailing_focused = self.focus == .reveal, .external_caret = true }, if (secret) &self.password else &self.name, if (secret) (if (self.selected != null and self.selected.?.saved.len != 0) i18n.tr("Leave blank to use saved password") else i18n.tr("Enter password")) else i18n.tr("Enter network name"));
        interaction_surface.paintGlow(renderer, box, field_radius, field_sample);
        const visible = renderer.clip.?;
        if (layout.caret) |place| if (place.y >= visible.y and place.y + place.h <= visible.y + visible.h) {
            self.caret_reported = true;
            self.caret.update(anim.nowMs(), .{ .caret = place, .origin_x = @floatFromInt(self.panel_box.x), .origin_y = @floatFromInt(self.panel_box.y), .factor = self.factor, .scale = self.output.wlr_output.scale, .color = renderer.palette.?.caretColor() }, self.edit_ms);
        };
    }
};
fn contains(rect: Rect, x: f32, y: f32) bool {
    return x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h;
}
fn label(renderer: *paint.Renderer, x: f32, y: f32, w: f32, h: f32, content: []const u8, size: f32, color: [4]f32, bold: bool) void {
    renderer.drawText(x, y, w, h, .{ .content = content, .font_size = size, .color = color, .weight = if (bold) 700 else 400 });
}

test "wifi popup glow follows rows, the toggle and the form controls" {
    var storage: [128]u8 = @splat(0);
    var popup: Popup = .{
        .output = undefined,
        .buffer_node = undefined,
        .sonar_node = undefined,
        .caret = undefined,
        .password = .{ .storage = &storage },
    };
    popup.height = 400;
    popup.status_height = 0;

    // The toggle sits in the fixed header, outside the scrolled viewport.
    popup.pointer = .{ 388, 30 };
    const toggle_box: Rect = .{ .x = 396 - toggle.width, .y = 35 - toggle.height / 2, .w = toggle.width, .h = toggle.height };
    const toggle_sample = popup.addGlow(toggle_box, true, theme.global.toggle_radius, null);
    try std.testing.expectEqual(@as(f32, 0), toggle_sample.distance);

    // A row inside the viewport lights from within the strip.
    const row_box: Rect = .{ .x = 12, .y = header + 4, .w = width - 24, .h = row_height };
    popup.pointer = .{ 40, header + 20 };
    const row_sample = popup.addGlow(row_box, true, 5, popup.viewportClip());
    try std.testing.expectEqual(@as(f32, 0), row_sample.distance);

    // Motion far from every control clears the lit row once; further
    // distant motion compares equal.
    try std.testing.expect(interaction_surface.resampleGlow(popup.glow[0..popup.glow_count], .{ 40, popup.height + 110 }));
    try std.testing.expect(!interaction_surface.resampleGlow(popup.glow[0..popup.glow_count], .{ 60, popup.height + 130 }));

    // A row scrolled out of the viewport never lights: its visible part is
    // empty, so no motion near it can change the inactive sample.
    _ = popup.addGlow(.{ .x = 12, .y = popup.height + 100, .w = width - 24, .h = row_height }, true, 5, popup.viewportClip());
    try std.testing.expect(std.math.isInf(popup.glow[2].sample.distance));
    try std.testing.expect(!interaction_surface.resampleGlow(popup.glow[0..popup.glow_count], .{ 40, popup.height + 110 }));
    try std.testing.expect(std.math.isInf(popup.glow[2].sample.distance));

    // A disabled control (the Wi-Fi radio off) never lights.
    popup.pointer = .{ 40, header + 20 };
    _ = popup.addGlow(.{ .x = 28, .y = header + 120, .w = 364, .h = 34 }, false, 0, popup.viewportClip());
    try std.testing.expect(std.math.isInf(popup.glow[3].sample.distance));

    // Keyboard focus never touches the stored pointer: with none set,
    // every recorded sample stays inactive.
    var fresh: Popup = .{
        .output = undefined,
        .buffer_node = undefined,
        .sonar_node = undefined,
        .caret = undefined,
        .password = .{ .storage = &storage },
    };
    fresh.height = 400;
    fresh.status_height = 0;
    try std.testing.expect(std.math.isInf(fresh.addGlow(row_box, true, 5, fresh.viewportClip()).distance));
    try std.testing.expect(!interaction_surface.resampleGlow(fresh.glow[0..fresh.glow_count], null));
}
