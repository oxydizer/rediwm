//! Scene side of the laser projection (`laser.zig`): one `Projector` per
//! projected surface (a taskbar popup, the start menu, a window preview) and
//! the server's `Hub`, which keeps surfaces whose owner already closed until
//! their beam has run back into the trigger, and paces the smoke's drift for
//! beams and popup background materials (`material_scene.zig`).
//!
//! A projector only places the surface's own buffer node (position, size,
//! opacity) and a smoke and rim mesh below it. A hovered control has a
//! separate thin edge light. Neither mesh takes input. The popup material
//! remains independent. Without the ribbon program, the surface still grows
//! out of its trigger.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const ui = @import("ui");
const anim = ui.anim;
const sn = @import("../node.zig");
const projection = @import("../projection.zig");
const glass = @import("../glass.zig");
const geometry = @import("../geometry.zig");
const scene_data = @import("../scene_data.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const CompositorConfig = @import("config").loader.CompositorConfig;
const gpa = @import("../main.zig").gpa;
const laser = @import("laser.zig");
const mesh_scene = @import("ribbon_scene.zig");
const material_scene = @import("material_scene.zig");
const laser_focus = @import("laser_focus.zig");
const IdleClock = @import("idle_clock.zig");

const log = std.log.scoped(.laser);

pub const Kind = enum { popup, start, preview };

/// Drift pacing: the smoke moves at most this often while nothing else animates.
const drift_interval_ms = anim.outline_tick_ms;
/// Radians per second at drift speed 1: one turn through the noise in ~18 s.
const drift_rate: f32 = 0.35;

/// Whether any projection or popup material needs the ribbon program.
pub fn wanted(config: CompositorConfig) bool {
    return config.popup_projection or config.start_projection or config.taskbar_previews or config.popup_material_enabled or config.taskbar_material_enabled;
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

/// Text fields are independent of surface projection and its trace toggle.
pub fn fieldTraceEnabled(server: *const Server) bool {
    return server.config.compositor.text_field_focus_trace and Hub.motionAllowed(server);
}

/// Advances the light around `dispatcher`'s focused field on the hub's clock.
/// `active` while it needs more frames: not once the clock has stopped.
pub fn stepFieldTrace(server: *const Server, dispatcher: *ui.input.Dispatcher, now_ms: i64, focused: bool) ui.input.Dispatcher.FieldTraceStep {
    const clock = server.laser.clock;
    const trace = server.laser.rim.sample(now_ms);
    var step = dispatcher.stepFieldTraceStrength(trace.reading_ms, focused and fieldTraceEnabled(server), trace.strength);
    step.active = step.active and !clock.stopped(now_ms);
    return step;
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
    beam: ?*sn.Buffer = null,
    /// The settled box last presented, and what is on screen now.
    final: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    shown: [4]i32 = .{ 0, 0, 0, 0 },
    /// Accent while the trigger is active; the chip palette otherwise.
    active: bool = true,
    /// How it appears, fixed when it starts opening.
    opening: @import("config").types.ProjectionOpening = .grow,
    /// Widget projection (`laser_focus.zig`): the control under the pointer,
    /// its beams below the surface and its outline above it.
    focus: laser_focus.Focus = .{},
    focus_beam: ?*sn.Buffer = null,
    focus_outline: ?*sn.Buffer = null,
    /// What the two were built from; null while they do not show.
    focus_drawn: ?FocusDrawn = null,
    /// Leaf-local reveal during Scan-in; null for unrestricted drawing.
    reveal: ?wlr.Box = null,
    drawn: ?Drawn = null,
    cutouts: ui.paint.ProjectionCutouts = .{},

    /// What the beam on screen was built from: any change rebuilds it.
    const Drawn = struct { aperture: laser.Aperture, rect: laser.Rect, progress: f32, look: laser.Look };

    const FocusDrawn = struct { aperture: laser.Aperture, look: laser_focus.Look };

    /// Start growing out of `trigger`. False, and nothing changes, when
    /// projection is off for `kind`; the caller keeps its own presentation.
    pub fn begin(self: *Projector, output: *Output, kind: Kind, trigger: wlr.Box, now_ms: i64) bool {
        const server = output.server;
        if (!enabled(server, kind) or trigger.width <= 0 or trigger.height <= 0) return false;
        self.release();
        server.laser.live.append(gpa, self) catch return false;
        self.* = .{ .output = output, .kind = kind, .aperture = laser.aperture(rectOf(trigger), edgeFor(server)), .opening = server.config.compositor.projection_opening };
        self.motion.retarget(now_ms, 1, laser.duration(server.config.compositor.projection_duration_ms));
        server.laser.noteInput(server, now_ms);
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
        self.motion.retarget(now_ms, 0, laser.duration(output.server.config.compositor.projection_duration_ms));
    }

    pub fn reopen(self: *Projector, now_ms: i64) void {
        const output = self.output orelse return;
        self.motion.retarget(now_ms, 1, laser.duration(output.server.config.compositor.projection_duration_ms));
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

    /// Put the meshes below the surface in order: the widget beam, its
    /// background material, the beam. Call every frame, after the material
    /// has synced. One place decides, or meshes that each claim the slot
    /// right below the surface would swap, and ask for a frame, forever.
    pub fn restack(self: *Projector, node: *sn.Buffer, material: ?*const material_scene.Material) void {
        var above = &node.node;
        const material_mesh = if (material) |m| m.node else null;
        for ([_]?*sn.Buffer{ self.focus_beam, material_mesh, self.beam }) |entry| {
            const mesh = entry orelse continue;
            mesh.node.placeBelow(above);
            above = &mesh.node;
        }
    }

    pub fn progress(self: *const Projector, now_ms: i64) f32 {
        return if (self.aperture == null) 1 else self.motion.progress(now_ms);
    }

    /// Place `node` for this frame, growing from the aperture to `final`, and
    /// the beam behind it. True while it still moves.
    pub fn present(self: *Projector, node: *sn.Buffer, final: wlr.Box, now_ms: i64) bool {
        const ap = self.aperture orelse return false;
        const output = self.output orelse return false;
        const p = self.motion.progress(now_ms);
        self.final = final;
        // Grow: the whole surface scales from the aperture. Scan-in: the
        // part nearest the trigger shows at full size, cropped, and grows.
        const reveal = self.opening == .scan_in;
        const rect = if (reveal) laser.revealRect(rectOf(final), ap.edge, p) else laser.rectAt(ap, rectOf(final), p);
        const box = if (p >= 1) [4]i32{ final.x, final.y, final.width, final.height } else laser.snap(rect);
        const dst = if (reveal) final else wlr.Box{ .x = box[0], .y = box[1], .width = box[2], .height = box[3] };
        if (node.node.x != dst.x or node.node.y != dst.y) node.node.setPosition(dst.x, dst.y);
        if (node.dst_width != dst.width or node.dst_height != dst.height) node.setDestSize(dst.width, dst.height);
        self.shown = box;
        self.reveal = if (reveal and p < 1) .{
            .x = box[0] - final.x, .y = box[1] - final.y,
            .width = @max(0, box[2]), .height = @max(0, box[3]),
        } else null;
        if (!projection.setRevealClip(&node.node, self.reveal)) {
            // Fail closed if the clip cannot be installed.
            node.node.setEnabled(false);
            return !self.motion.settled(now_ms);
        }
        // A short fade so the first, thinnest frames are not a bright sliver.
        const opacity = std.math.clamp(p / (if (reveal) @as(f32, 0.15) else 0.3), 0, 1);
        if (node.opacity != opacity) node.setOpacity(opacity);
        node.node.setEnabled(p > 0);
        const at_rest = self.motion.settled(now_ms);
        const rim = output.server.laser.rim.sample(now_ms);
        const trace = if (self.openAtRest(now_ms) and traceEnabled(output.server) and rim.strength > 0)
            anim.surfaceOutlinePhase(rim.reading_ms)
        else
            null;
        self.drawBeam(node, ap, rect, p, reveal, trace, if (trace != null) rim.strength else 0);
        // Opening or closing: no widget beams (none restart it). The outline
        // may still be tracing: hover answers as soon as the surface is open.
        if (!self.openAtRest(now_ms)) self.focus.clear();
        self.drawFocus(node, ap, now_ms);
        if (self.beam) |beam| mesh_scene.setCutouts(beam, node, &self.cutouts, false);
        if (self.focus_beam) |beam| mesh_scene.setCutouts(beam, node, &self.cutouts, false);
        return !at_rest or !self.focus.settled(now_ms);
    }

    fn traceEnabled(server: *const Server) bool {
        return server.config.compositor.projection_outline_trace and Hub.motionAllowed(server);
    }

    fn drawBeam(self: *Projector, node: *sn.Buffer, ap: laser.Aperture, rect: laser.Rect, p: f32, reveal: bool, outline_phase: ?f32, outline_strength: f32) void {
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
        const accent = ui.theme.shellPalette().accent;
        const look: laser.Look = .{
            .outline_phase = outline_phase,
            .outline_strength = outline_strength,
            .beams = config.projection_beams,
            .radius = cornerRadius(self.kind) * std.math.clamp(shrink, 0, 1),
            .color = beamColor(self.active),
            .rim_color = accent[0..3].*,
            .intensity = std.math.clamp(config.projection_beam_intensity, 0.08, 1),
            .haze = @import("popup_material.zig").beamHaze(config),
            .sheen = config.projection_sheen and Hub.motionAllowed(server),
            .drift = if (Hub.motionAllowed(server)) server.laser.drift else 0,
        };
        if (self.drawn) |drawn| if (std.meta.eql(drawn.aperture, ap) and drawn.rect.eql(rect) and drawn.progress == p and std.meta.eql(drawn.look, look)) return;
        const g = laser.beam(ap, rect, look, p) orelse return self.hideBeam();
        const parent = node.node.parent orelse return;
        const beam = self.beam orelse created: {
            const created = mesh_scene.create(parent) orelse return;
            // Right below the surface: above its glass, so the drifting smoke
            // never re-blurs the backdrop. Callers attach the glass first; a
            // beam that started below it would stay in a kept blur.
            created.node.placeBelow(&node.node);
            self.beam = created;
            break :created created;
        };
        mesh_scene.present(beam, &g);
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
            .drift = if (Hub.motionAllowed(server)) server.laser.drift else 0,
            // The hovered control has its own cone. Smoke and popup material
            // switches apply to the surface, not to this effect.
            .haze = std.math.clamp(server.config.compositor.projection_haze, 0, 1),
        };
        const drawn: FocusDrawn = .{ .aperture = ap, .look = look };
        // Presenting damages the mesh, and placing the outline swaps it with a
        // popup's foreground layer, even if nothing moved: each would ask for
        // a frame, forever.
        if (std.meta.eql(self.focus_drawn, @as(?FocusDrawn, drawn))) return;
        self.focus_drawn = null;
        if (laser_focus.beam(ap, look)) |g| {
            const mesh = self.focus_beam orelse created: {
                const created = mesh_scene.create(parent) orelse return;
                // Behind the controls.
                created.node.placeBelow(&node.node);
                self.focus_beam = created;
                break :created created;
            };
            mesh_scene.present(mesh, &g);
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
        self.focus_drawn = drawn;
    }

    fn hideFocus(self: *Projector) void {
        self.focus_drawn = null;
        if (self.focus_beam) |mesh| mesh.node.setEnabled(false);
        if (self.focus_outline) |mesh| mesh.node.setEnabled(false);
    }

    fn dropFocusNodes(self: *Projector) void {
        if (self.focus_beam) |mesh| mesh.node.destroy();
        if (self.focus_outline) |mesh| mesh.node.destroy();
        self.focus_beam = null;
        self.focus_outline = null;
        self.focus_drawn = null;
    }

    fn hideBeam(self: *Projector) void {
        if (self.beam) |beam| beam.node.setEnabled(false);
        self.drawn = null;
    }

    /// A layout point in the surface's natural (settled) coordinates: input
    /// lands where it is drawn while the surface grows.
    pub fn localPoint(self: *const Projector, node: *sn.Buffer, lx: f64, ly: f64) geometry.Vec2 {
        const local = scene_data.toNodeLocal(&node.node, lx, ly);
        if (self.aperture == null or self.opening == .scan_in) return local;
        if (self.final.width <= 0 or self.final.height <= 0) return local;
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
    /// `clock`'s reading at `drift_ms`.
    drift_clock_ms: i64 = 0,
    /// Times smoke drift and governs the shared idle timer.
    clock: IdleClock = .{},
    /// The surface and field dots fade in at their saved perimeter phase.
    rim: IdleClock.RimTrace = .{},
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

    /// The user did something, or a surface opened: the decorative loops
    /// run, resuming where they stopped.
    pub fn noteInput(self: *Hub, server: *Server, now_ms: i64) void {
        const stopped = self.clock.stopped(now_ms);
        self.clock.noteInput(now_ms);
        self.rim.noteInput(now_ms);
        if (stopped) server.scheduleFrames();
    }

    /// Whether anything on the beam may move: smoke drift and passes.
    pub fn motionAllowed(server: *const Server) bool {
        return anim.enabled() and !anim.reducedMotion() and !anim.clockOverridden() and server.locker == null;
    }

    fn projectorMoving(projector: *const Projector, server: *const Server) bool {
        if (projector.focus_beam) |beam| {
            if (beam.node.enabled) return true;
        }
        const drawn = projector.drawn orelse return false;
        return (drawn.look.beams and drawn.look.haze > 0) or
            (projector.motion.to == 1 and Projector.traceEnabled(server));
    }

    /// Pace visible smoke and rim loops on the same timer. A static rim
    /// with smoke off does not keep an output awake, nor does any of it once
    /// the clock has stopped; `noteInput` starts the timer again.
    fn wake(self: *Hub, server: *Server, now_ms: i64) void {
        const visible = for (self.live.items) |projector| {
            if (projectorMoving(projector, server)) break true;
        } else for (self.materials.items) |material| {
            if (material.moving()) break true;
        } else false;
        if (!visible or !motionAllowed(server)) {
            self.drift_ms = null;
            if (self.timer) |timer| timer.timerUpdate(0) catch {};
            return;
        }
        const last = self.drift_ms orelse now_ms;
        if (now_ms - last >= drift_interval_ms or self.drift_ms == null) {
            const reading = self.clock.read(now_ms);
            const elapsed = if (self.drift_ms == null) 0 else reading - self.drift_clock_ms;
            self.drift_clock_ms = reading;
            const seconds: f32 = @as(f32, @floatFromInt(std.math.clamp(elapsed, 0, 250))) / 1000;
            const speed = std.math.clamp(server.config.compositor.projection_drift_speed, 0.2, 2);
            self.drift = @mod(self.drift + seconds * speed * drift_rate, 2 * std.math.pi);
            self.drift_ms = now_ms;
        }
        if (self.clock.stopped(now_ms)) {
            if (self.timer) |timer| timer.timerUpdate(0) catch {};
            return;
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
        // A timer armed before a settings change must honor reduced motion.
        if (!motionAllowed(server)) return 0;
        for (server.laser.live.items) |projector| {
            if (projectorMoving(projector, server)) if (projector.output) |output| output.wlr_output.scheduleFrame();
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
        retired.material.follow(retired.node, retired.projector.reveal);
        retired.projector.restack(retired.node, &retired.material);
        retired.material.cutOutSmoke(retired.node, &retired.projector.cutouts);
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
