//! Scene side of the laser projection (`laser.zig`): one `Projector` per
//! projected surface (a taskbar popup, the start menu, a window preview) and
//! the server's `Hub`, which keeps surfaces whose owner already closed until
//! their beam has run back into the trigger, and paces the smoke's drift for
//! beams and popup background materials (`material_scene.zig`).
//!
//! A projector only places the surface's own buffer node (position, size,
//! opacity), a beam node below it and the scan line above it, in the same
//! tree: the surface keeps its rasters, glass, input and dismissal. The beam
//! is a ribbon mesh (mode 5) that takes no input. The smoke behind the
//! controls is the popup's background material, not the projection's. With the ribbon program unavailable the surface still
//! grows out of its trigger, without the beam.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const ui = @import("ui");
const anim = ui.anim;
const sn = @import("../node.zig");
const glass = @import("../glass.zig");
const geometry = @import("../geometry.zig");
const scene_data = @import("../scene_data.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const CompositorConfig = @import("config").loader.CompositorConfig;
const gpa = @import("../main.zig").gpa;
const laser = @import("laser.zig");
const laser_motion = @import("laser_motion.zig");
const mesh_scene = @import("ribbon_scene.zig");
const material_scene = @import("material_scene.zig");
const laser_focus = @import("laser_focus.zig");

const log = std.log.scoped(.laser);

pub const Kind = enum { popup, start, preview };

/// Drift pacing: the smoke moves at most this often while nothing else animates.
const drift_interval_ms: i64 = 33;
/// Radians per second at drift speed 1: one turn through the noise in ~18 s.
const drift_rate: f32 = 0.35;

/// Whether any projection or popup material needs the ribbon program.
pub fn wanted(config: CompositorConfig) bool {
    return config.popup_projection or config.start_projection or config.taskbar_previews or config.popup_material_enabled;
}

pub fn enabled(server: *const Server, kind: Kind) bool {
    if (server.greeter_mode) return false;
    const config = server.config.compositor;
    return switch (kind) {
        .popup => config.popup_projection,
        .start => config.start_projection,
        .preview => config.taskbar_previews,
    };
}

/// Background opacity for projected popup surfaces, or null when popups
/// keep their theme's own look.
pub fn popupSurfaceAlpha(server: *const Server) ?f32 {
    if (!enabled(server, .popup)) return null;
    return surfaceAlpha(server);
}

/// Background opacity of any projected surface.
pub fn surfaceAlpha(server: *const Server) f32 {
    return std.math.clamp(server.config.compositor.projection_surface_opacity, 0.55, 0.92);
}

/// The projection's backdrop blur in logical px, 0 for none.
pub fn blur(server: *const Server) f32 {
    return std.math.clamp(server.config.compositor.projection_blur, 0, 32);
}

pub fn edgeFor(server: *const Server) laser.Edge {
    return switch (server.config.compositor.taskbar_position) {
        .top => .top,
        .bottom => .bottom,
        .left => .left,
        .right => .right,
    };
}

pub fn rectOf(box: wlr.Box) laser.Rect {
    return .{ .x = @floatFromInt(box.x), .y = @floatFromInt(box.y), .w = @floatFromInt(box.width), .h = @floatFromInt(box.height) };
}

/// A taskbar item's visible tile: its column, cut to the tray hit height.
pub fn trayTrigger(item: wlr.Box, hit: i32) wlr.Box {
    const h = @min(item.height, hit);
    return .{ .x = item.x, .y = item.y + @divTrunc(item.height - h, 2), .width = item.width, .height = h };
}

fn noInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

pub const Projector = struct {
    output: ?*Output = null,
    kind: Kind = .popup,
    aperture: ?laser.Aperture = null,
    motion: laser.Motion = .{},
    outline_motion: laser.Motion = .{},
    beam: ?*sn.Buffer = null,
    /// The scan line, above the controls; takes no input.
    scan_node: ?*sn.Buffer = null,
    /// The settled box last presented, and what is on screen now.
    final: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    shown: [4]i32 = .{ 0, 0, 0, 0 },
    /// Accent while the trigger is active; the chip palette otherwise.
    active: bool = true,
    /// How it appears, fixed when it starts opening.
    opening: @import("config").types.ProjectionOpening = .grow,
    /// When it last finished opening and tracing its outline; passes are
    /// timed from here (`laser_motion.restingSince`).
    opened_ms: ?i64 = null,
    /// Widget projection (`laser_focus.zig`): the control under the pointer,
    /// its beams below the surface and its outline above it.
    focus: laser_focus.Focus = .{},
    focus_beam: ?*sn.Buffer = null,
    focus_outline: ?*sn.Buffer = null,
    /// The node shows part of its buffer (a scan-in reveal in progress).
    cropped: bool = false,
    drawn: ?Drawn = null,

    /// What the beam on screen was built from: any change rebuilds it.
    const Drawn = struct { aperture: laser.Aperture, rect: laser.Rect, progress: f32, look: laser.Look };

    /// Start growing out of `trigger`. False, and nothing changes, when
    /// projection is off for `kind`; the caller keeps its own presentation.
    pub fn begin(self: *Projector, output: *Output, kind: Kind, trigger: wlr.Box, now_ms: i64) bool {
        const server = output.server;
        if (!enabled(server, kind) or trigger.width <= 0 or trigger.height <= 0) return false;
        self.release();
        server.laser.live.append(gpa, self) catch return false;
        self.* = .{ .output = output, .kind = kind, .aperture = laser.aperture(rectOf(trigger), edgeFor(server)), .opening = server.config.compositor.projection_opening };
        self.motion.retarget(now_ms, 1, laser.duration(server.config.compositor.projection_duration_ms));
        const spawn_ms = laser.duration(server.config.compositor.projection_duration_ms);
        self.outline_motion.retarget(
            now_ms + @as(i64, spawn_ms) + 400,
            1,
            if (Hub.motionAllowed(server)) 1000 else 0,
        );
        server.laser.wake(server, now_ms);
        return true;
    }

    pub fn on(self: *const Projector) bool {
        return self.aperture != null;
    }

    /// The trigger moved (taskbar relayout): the beam follows it.
    pub fn retrigger(self: *Projector, trigger: wlr.Box) void {
        const output = self.output orelse return;
        if (self.aperture == null or trigger.width <= 0 or trigger.height <= 0) return;
        self.aperture = laser.aperture(rectOf(trigger), edgeFor(output.server));
    }

    /// Run back into the trigger (a surface that stays alive while closing).
    pub fn close(self: *Projector, now_ms: i64) void {
        const output = self.output orelse return;
        self.opened_ms = null;
        self.motion.retarget(now_ms, 0, laser.duration(output.server.config.compositor.projection_duration_ms));
        self.outline_motion.retarget(now_ms, 0, laser.duration(output.server.config.compositor.projection_duration_ms));
    }

    pub fn reopen(self: *Projector, now_ms: i64) void {
        const output = self.output orelse return;
        self.opened_ms = null;
        self.motion.retarget(now_ms, 1, laser.duration(output.server.config.compositor.projection_duration_ms));
        self.outline_motion.retarget(now_ms, 1, if (Hub.motionAllowed(output.server)) 1000 else 0);
    }

    /// Grown or revealed all the way and not closing; its outline may still
    /// be tracing.
    fn openAtRest(self: *const Projector, now_ms: i64) bool {
        return self.motion.to == 1 and self.motion.settled(now_ms);
    }

    pub fn settled(self: *const Projector, now_ms: i64) bool {
        return self.aperture == null or (self.motion.settled(now_ms) and self.focus.settled(now_ms));
    }

    /// Light `target`, a control in the surface's own (settled) coordinates,
    /// or nothing. Only on a surface at rest, with widget projection on:
    /// never while it opens or closes, so the opening is never restarted.
    /// Callers pass null during a drag. Asks for a frame only on a change.
    pub fn focusWidget(self: *Projector, target: ?@import("ui").input.ProjectionTarget, now_ms: i64) void {
        const output = self.output orelse return;
        if (self.aperture == null) return;
        const server = output.server;
        const allowed = server.config.compositor.projection_widget_focus and self.openAtRest(now_ms);
        const next: ?laser_focus.Target = if (!allowed) null else if (target) |t| .{
            .id = t.id,
            .rect = .{ .x = @as(f32, @floatFromInt(self.final.x)) + t.x, .y = @as(f32, @floatFromInt(self.final.y)) + t.y, .w = t.w, .h = t.h },
            .radius = t.radius,
        } else null;
        const before = self.focus;
        if (!allowed) self.focus.clear() else self.focus.aim(next, now_ms, if (Hub.motionAllowed(server)) .{} else .instant);
        if (!std.meta.eql(before, self.focus)) output.wlr_output.scheduleFrame();
    }

    /// Keep the widget beams right below the surface after something else
    /// was placed there (its background material).
    pub fn restack(self: *Projector, node: *sn.Buffer) void {
        if (self.focus_beam) |focus_beam| focus_beam.node.placeBelow(&node.node);
    }

    pub fn progress(self: *const Projector, now_ms: i64) f32 {
        return if (self.aperture == null) 1 else self.motion.progress(now_ms);
    }

    /// Place `node` for this frame, growing from the aperture to `final`, and
    /// the beam behind it. True while it still moves.
    pub fn present(self: *Projector, node: *sn.Buffer, final: wlr.Box, now_ms: i64) bool {
        const ap = self.aperture orelse return false;
        const p = self.motion.progress(now_ms);
        self.final = final;
        // Grow: the whole surface scales from the aperture. Scan-in: the
        // part nearest the trigger shows at full size, cropped, and grows.
        const reveal = self.opening == .scan_in;
        const rect = if (reveal) laser.revealRect(rectOf(final), ap.edge, p) else laser.rectAt(ap, rectOf(final), p);
        const box = if (p >= 1) [4]i32{ final.x, final.y, final.width, final.height } else laser.snap(rect);
        if (node.node.x != box[0] or node.node.y != box[1]) node.node.setPosition(box[0], box[1]);
        // Against the node itself: a repaint may have reset it meanwhile.
        if (node.dst_width != box[2] or node.dst_height != box[3]) node.setDestSize(box[2], box[3]);
        self.shown = box;
        self.crop(node, reveal and p < 1, ap.edge);
        // A short fade so the first, thinnest frames are not a bright sliver.
        const opacity = std.math.clamp(p / (if (reveal) @as(f32, 0.15) else 0.3), 0, 1);
        if (node.opacity != opacity) node.setOpacity(opacity);
        node.node.setEnabled(p > 0);
        const at_rest = self.motion.settled(now_ms);
        // Kept once set: a jump to a future outline start reads as now.
        self.opened_ms = if (laser_motion.restingSince(self.motion, self.outline_motion, now_ms)) |since|
            self.opened_ms orelse since
        else
            null;
        const pass = self.passAt(ap.edge, p, at_rest, now_ms);
        self.drawBeam(node, ap, rect, p, pass, reveal, self.outline_motion.time(now_ms));
        // Opening or closing: no widget beams (none restart it). The outline
        // may still be tracing: hover answers as soon as the surface is open.
        if (!self.openAtRest(now_ms)) self.focus.clear();
        self.drawFocus(node, ap, now_ms);
        return !at_rest or (self.motion.to == 1 and !self.outline_motion.settled(now_ms)) or !self.focus.settled(now_ms);
    }

    /// What moves on the beam now: the reveal's bright edge while a scan-in
    /// surface opens or closes, then the configured passes.
    fn passAt(self: *const Projector, edge: laser.Edge, p: f32, at_rest: bool, now_ms: i64) laser.Pass {
        const output = self.output orelse return .{};
        const server = output.server;
        if (!at_rest) return if (self.opening == .scan_in) laser_motion.revealPass(p) else .{};
        const opened = self.opened_ms orelse return .{};
        if (!Hub.motionAllowed(server)) return .{};
        return laser_motion.passAt(laser_motion.Settings.from(server.config.compositor), now_ms - opened, edge);
    }

    /// Show only the shown part of the buffer during a reveal, the whole of
    /// it otherwise. Without a known buffer size the node scales instead.
    fn crop(self: *Projector, node: *sn.Buffer, partial: bool, edge: laser.Edge) void {
        const bw: f64 = @floatFromInt(node.buffer_width);
        const bh: f64 = @floatFromInt(node.buffer_height);
        if (!partial or bw <= 0 or bh <= 0 or self.final.width <= 0 or self.final.height <= 0) {
            if (self.cropped) node.setSourceBox(null);
            self.cropped = false;
            return;
        }
        const fx = @as(f64, @floatFromInt(self.shown[2])) / @as(f64, @floatFromInt(self.final.width));
        const fy = @as(f64, @floatFromInt(self.shown[3])) / @as(f64, @floatFromInt(self.final.height));
        const box: wlr.FBox = switch (edge) {
            .bottom => .{ .x = 0, .y = bh * (1 - fy), .width = bw, .height = bh * fy },
            .top => .{ .x = 0, .y = 0, .width = bw, .height = bh * fy },
            .right => .{ .x = bw * (1 - fx), .y = 0, .width = bw * fx, .height = bh },
            .left => .{ .x = 0, .y = 0, .width = bw * fx, .height = bh },
        };
        node.setSourceBox(&box);
        self.cropped = true;
    }

    fn drawBeam(self: *Projector, node: *sn.Buffer, ap: laser.Aperture, rect: laser.Rect, p: f32, pass: laser.Pass, reveal: bool, outline_progress: f32) void {
        const output = self.output orelse return;
        const server = output.server;
        if (!server.ribbons_ready or p <= 0) return self.hideBeam();
        const config = server.config.compositor;
        // The surface's corners shrink with it while it grows; a reveal
        // shows them at full size.
        const shrink = if (reveal) 1 else if (self.final.width > 0 and self.final.height > 0)
            @min(rect.w / @as(f32, @floatFromInt(self.final.width)), rect.h / @as(f32, @floatFromInt(self.final.height)))
        else
            1;
        const look: laser.Look = .{
            .outline_progress = outline_progress,
            .beams = config.projection_beams,
            .radius = cornerRadius(self.kind) * std.math.clamp(shrink, 0, 1),
            .color = beamColor(self.active),
            .intensity = std.math.clamp(config.projection_beam_intensity, 0.08, 1),
            .haze = @import("popup_material.zig").beamHaze(config),
            .sheen = config.projection_sheen,
            .drift = server.laser.drift,
            .pass = pass,
        };
        if (self.drawn) |drawn| if (std.meta.eql(drawn.aperture, ap) and drawn.rect.eql(rect) and drawn.progress == p and std.meta.eql(drawn.look, look)) {
            if (self.beam) |beam| beam.node.placeBelow(&node.node);
            if (self.scan_node) |scan_node| scan_node.node.placeAbove(&node.node);
            return;
        };
        const g = laser.beam(ap, rect, look, p) orelse return self.hideBeam();
        const parent = node.node.parent orelse return;
        const beam = self.beam orelse created: {
            const created = mesh_scene.create(parent) orelse return;
            self.beam = created;
            break :created created;
        };
        // Right below the surface: above its glass, so the drifting smoke
        // never re-blurs the backdrop. Callers attach the glass first; a
        // beam that started below it would stay in a kept blur.
        beam.node.placeBelow(&node.node);
        mesh_scene.present(beam, &g);
        if (laser.scanOverlay(ap, rect, look, p)) |line| {
            const scan_node = self.scan_node orelse created: {
                const created = mesh_scene.create(parent) orelse return;
                self.scan_node = created;
                break :created created;
            };
            scan_node.node.placeAbove(&node.node);
            mesh_scene.present(scan_node, &line);
        } else if (self.scan_node) |scan_node| scan_node.node.setEnabled(false);
        self.drawn = .{ .aperture = ap, .rect = rect, .progress = p, .look = look };
    }

    fn drawFocus(self: *Projector, node: *sn.Buffer, ap: laser.Aperture, now_ms: i64) void {
        const output = self.output orelse return;
        const server = output.server;
        const shown = self.focus.shown(now_ms) orelse return self.hideFocus();
        if (!server.ribbons_ready) return self.hideFocus();
        const parent = node.node.parent orelse return;
        const look: laser_focus.Look = .{
            .shown = shown,
            .color = beamColor(self.active),
            .intensity = std.math.clamp(server.config.compositor.projection_beam_intensity, 0.08, 1),
            .drift = server.laser.drift,
        };
        // Independent of `projection_beams`, which governs the emitter's own
        // beam: widget projection has its own switch.
        if (laser_focus.beam(ap, look)) |g| {
            const mesh = self.focus_beam orelse created: {
                const created = mesh_scene.create(parent) orelse return;
                self.focus_beam = created;
                break :created created;
            };
            mesh_scene.present(mesh, &g);
            // Behind the controls.
            mesh.node.placeBelow(&node.node);
        } else if (self.focus_beam) |mesh| mesh.node.setEnabled(false);
        if (laser_focus.outline(ap, look)) |g| {
            const mesh = self.focus_outline orelse created: {
                const created = mesh_scene.create(parent) orelse return;
                self.focus_outline = created;
                break :created created;
            };
            mesh_scene.present(mesh, &g);
            // The one part above the controls: a thin outline outside them.
            mesh.node.placeAbove(&node.node);
        } else if (self.focus_outline) |mesh| mesh.node.setEnabled(false);
    }

    fn hideFocus(self: *Projector) void {
        if (self.focus_beam) |mesh| mesh.node.setEnabled(false);
        if (self.focus_outline) |mesh| mesh.node.setEnabled(false);
    }

    fn dropFocusNodes(self: *Projector) void {
        if (self.focus_beam) |mesh| mesh.node.destroy();
        if (self.focus_outline) |mesh| mesh.node.destroy();
        self.focus_beam = null;
        self.focus_outline = null;
    }

    fn hideBeam(self: *Projector) void {
        if (self.beam) |beam| beam.node.setEnabled(false);
        if (self.scan_node) |scan_node| scan_node.node.setEnabled(false);
        self.drawn = null;
    }

    /// A layout point in the surface's natural (settled) coordinates: input
    /// lands where it is drawn while the surface grows.
    pub fn localPoint(self: *const Projector, node: *sn.Buffer, lx: f64, ly: f64) geometry.Vec2 {
        const local = scene_data.toNodeLocal(&node.node, lx, ly);
        const ap = self.aperture orelse return local;
        if (self.final.width <= 0 or self.final.height <= 0) return local;
        const shown: [2]f32 = .{ @floatFromInt(self.shown[2]), @floatFromInt(self.shown[3]) };
        const natural: [2]f32 = .{ @floatFromInt(self.final.width), @floatFromInt(self.final.height) };
        if (self.cropped) {
            // A reveal shows part of the surface unscaled.
            const offset = laser.revealOffset(ap.edge, shown, natural);
            return .{ .x = local.x + offset[0], .y = local.y + offset[1] };
        }
        const mapped = laser.toNatural(
            .{ @floatCast(local.x), @floatCast(local.y) },
            .{ @floatFromInt(self.shown[2]), @floatFromInt(self.shown[3]) },
            .{ @floatFromInt(self.final.width), @floatFromInt(self.final.height) },
        );
        return .{ .x = mapped[0], .y = mapped[1] };
    }

    /// Drop the beam and stop projecting; the surface is the caller's.
    pub fn release(self: *Projector) void {
        if (self.beam) |beam| beam.node.destroy();
        if (self.scan_node) |scan_node| scan_node.node.destroy();
        self.dropFocusNodes();
        if (self.output) |output| output.server.laser.forget(self);
        self.* = .{};
    }

    /// Hand a closing surface over so it can run back into its trigger after
    /// its owner is gone: the hub then owns `node` (and `effect`, and the
    /// surface's `material`), which take no more input. False when there is
    /// nothing to animate; the caller then destroys them itself.
    pub fn retire(self: *Projector, node: *sn.Buffer, effect: ?*glass.Effect, material: *material_scene.Material, now_ms: i64) bool {
        const output = self.output orelse return false;
        const server = output.server;
        if (self.aperture == null or output.laser_gone or anim.clockOverridden() or
            laser.duration(server.config.compositor.projection_duration_ms) == 0) return false;
        const retired = gpa.create(Retired) catch return false;
        server.laser.retired.ensureUnusedCapacity(gpa, 1) catch {
            gpa.destroy(retired);
            return false;
        };
        server.laser.live.ensureUnusedCapacity(gpa, 1) catch {
            gpa.destroy(retired);
            return false;
        };
        node.node.data = null;
        node.point_accepts_input = noInput;
        server.laser.forget(self);
        retired.* = .{ .projector = self.*, .node = node, .effect = effect, .material = material.take() };
        self.* = .{};
        retired.projector.close(now_ms);
        server.laser.live.appendAssumeCapacity(&retired.projector);
        server.laser.retired.appendAssumeCapacity(retired);
        output.wlr_output.scheduleFrame();
        return true;
    }
};

/// The corner radius each kind of surface is drawn with, logical px.
fn cornerRadius(kind: Kind) f32 {
    const tokens = ui.theme.global;
    return switch (kind) {
        .popup, .preview => tokens.popup_radius,
        .start => tokens.start_menu_radius,
    };
}

pub fn beamColor(active: bool) [3]f32 {
    const color = if (active)
        ui.theme.shellPalette().accent
    else
        @import("../taskbar/chip_button.zig").palette().border;
    return .{ color[0], color[1], color[2] };
}

const Retired = struct {
    projector: Projector,
    node: *sn.Buffer,
    effect: ?*glass.Effect,
    material: material_scene.Material,

    fn finish(self: *Retired) void {
        self.projector.release();
        self.material.release();
        glass.Effect.detach(self.effect);
        self.node.node.destroy();
        gpa.destroy(self);
    }
};

pub const Hub = struct {
    /// Every projector that is on, retired ones included.
    live: std.ArrayList(*Projector) = .empty,
    retired: std.ArrayList(*Retired) = .empty,
    /// Every popup background material that has synced since it was made.
    materials: std.ArrayList(*material_scene.Material) = .empty,
    /// The smoke's drift angle, radians in [0, 2 pi).
    drift: f32 = 0,
    drift_ms: ?i64 = null,
    timer: ?*wl.EventSource = null,

    fn forget(self: *Hub, projector: *Projector) void {
        for (self.live.items, 0..) |item, i| if (item == projector) {
            _ = self.live.swapRemove(i);
            return;
        };
    }

    pub fn forgetMaterial(self: *Hub, material: *material_scene.Material) void {
        for (self.materials.items, 0..) |item, i| if (item == material) {
            _ = self.materials.swapRemove(i);
            return;
        };
    }

    /// Whether anything on the beam may move: smoke drift and passes.
    pub fn motionAllowed(server: *const Server) bool {
        return anim.enabled() and !anim.reducedMotion() and !anim.clockOverridden() and server.locker == null;
    }

    /// Advance the drift to `now_ms` and keep it moving while any beam or
    /// drifting material shows.
    fn wake(self: *Hub, server: *Server, now_ms: i64) void {
        const visible = for (self.live.items) |projector| {
            if (projector.beam != null and projector.drawn != null) break true;
        } else for (self.materials.items) |material| {
            if (material.moving()) break true;
        } else false;
        if (!visible or !motionAllowed(server)) {
            self.drift_ms = null;
            if (self.timer) |timer| timer.timerUpdate(0) catch {};
            return;
        }
        const last = self.drift_ms orelse now_ms;
        const elapsed = now_ms - last;
        if (elapsed >= drift_interval_ms or self.drift_ms == null) {
            const seconds: f32 = @as(f32, @floatFromInt(@min(@max(elapsed, 0), 250))) / 1000;
            const speed = std.math.clamp(server.config.compositor.projection_drift_speed, 0.2, 2);
            self.drift = @mod(self.drift + seconds * speed * drift_rate, 2 * std.math.pi);
            self.drift_ms = now_ms;
        }
        const timer = self.timer orelse blk: {
            const source = server.wl_server.getEventLoop().addTimer(*Server, wakeDrift, server) catch return;
            self.timer = source;
            break :blk source;
        };
        const delay = drift_interval_ms - std.math.clamp(now_ms - self.drift_ms.?, 0, drift_interval_ms - 1);
        timer.timerUpdate(@intCast(delay)) catch {};
    }

    fn wakeDrift(server: *Server) c_int {
        for (server.laser.live.items) |projector| {
            if (projector.beam != null) if (projector.output) |output| output.wlr_output.scheduleFrame();
        }
        for (server.laser.materials.items) |material| {
            if (material.moving()) if (material.output) |output| output.wlr_output.scheduleFrame();
        }
        return 0;
    }
};

/// Per output frame, after the projected surfaces have presented: runs
/// retired surfaces back into their triggers and paces the drift. True while
/// anything here still moves.
pub fn tick(output: *Output, now_ms: i64) bool {
    const hub = &output.server.laser;
    var animating = false;
    var i: usize = 0;
    while (i < hub.retired.items.len) {
        const retired = hub.retired.items[i];
        if (retired.projector.output != output) {
            i += 1;
            continue;
        }
        const moving = retired.projector.present(retired.node, retired.projector.final, now_ms);
        retired.material.follow(retired.node);
        // The backdrop blur fades with the surface it is behind.
        glass.Effect.configure(retired.effect, ui.theme.global.popup_radius, retired.node.opacity);
        if (moving) {
            animating = true;
            i += 1;
            continue;
        }
        _ = hub.retired.swapRemove(i);
        retired.finish();
    }
    hub.wake(output.server, now_ms);
    return animating;
}

/// Drop every beam (the ribbon program may go away) and finish every
/// retired surface at once. Live projectors draw a new beam on their next
/// frame if the program is still there.
pub fn releaseAll(server: *Server) void {
    const hub = &server.laser;
    while (hub.retired.pop()) |retired| retired.finish();
    for (hub.live.items) |projector| {
        if (projector.beam) |beam| beam.node.destroy();
        projector.beam = null;
        if (projector.scan_node) |scan_node| scan_node.node.destroy();
        projector.scan_node = null;
        projector.dropFocusNodes();
        projector.drawn = null;
    }
    for (hub.materials.items) |material| material.dropNode();
}

/// The output is going away: nothing of it may linger.
pub fn outputGone(output: *Output) void {
    output.laser_gone = true;
    const hub = &output.server.laser;
    var i: usize = 0;
    while (i < hub.retired.items.len) {
        const retired = hub.retired.items[i];
        if (retired.projector.output == output) {
            _ = hub.retired.swapRemove(i);
            retired.finish();
        } else i += 1;
    }
    for (hub.live.items) |projector| if (projector.output == output) {
        if (projector.beam) |beam| beam.node.destroy();
        projector.beam = null;
        if (projector.scan_node) |scan_node| scan_node.node.destroy();
        projector.scan_node = null;
        projector.dropFocusNodes();
        projector.drawn = null;
    };
    for (hub.materials.items) |material| if (material.output == output) material.dropNode();
}

pub fn deinit(server: *Server) void {
    const hub = &server.laser;
    while (hub.retired.pop()) |retired| retired.finish();
    if (hub.live.items.len > 0) log.warn("{d} projectors still live at shutdown", .{hub.live.items.len});
    if (hub.materials.items.len > 0) log.warn("{d} popup materials still live at shutdown", .{hub.materials.items.len});
    hub.live.deinit(gpa);
    hub.materials.deinit(gpa);
    hub.retired.deinit(gpa);
    if (hub.timer) |timer| timer.remove();
    hub.* = .{};
}
