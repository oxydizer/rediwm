//! Scene side of popup background materials (`popup_material.zig`): one
//! `Material` per popup surface, a ribbon node right below the surface's own
//! buffer node in the same tree. That puts it above the backdrop blur and the
//! laser beam and below the controls, so it never covers a widget. It follows
//! wherever the popup places its buffer this frame (grown, revealed, slid or
//! fading) and takes no input.
//!
//! It moves without repainting the popup: only its mesh changes. The laser
//! hub (`laser_scene.Hub`) paces its drift together with the beams' and stops
//! the timer once nothing visible moves (static, hidden, disabled, reduced
//! motion).
const std = @import("std");
const wlr = @import("wlroots");
const ui = @import("ui");
const sn = @import("../node.zig");
const projection = @import("../projection.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const gpa = @import("../main.zig").gpa;
const laser = @import("laser.zig");
const laser_scene = @import("laser_scene.zig");
const popup_material = @import("popup_material.zig");
const mesh_scene = @import("ribbon_scene.zig");

/// Whether the ribbon program can draw materials (else popups keep their
/// conventional background).
pub fn available(server: *const Server) bool {
    return server.ribbons_ready and !server.greeter_mode;
}

/// The material a popup shows now, or null for its theme's own background.
/// Painting (`popup_style.zig`) and the scene read the same answer.
pub fn current(server: *const Server) ?popup_material.Look {
    if (server.greeter_mode) return null;
    return popup_material.resolve(server.config.compositor, available(server), laser_scene.Hub.motionAllowed(server));
}

pub fn currentTaskbar(server: *const Server) ?popup_material.Look {
    return popup_material.resolveTaskbar(server.config.compositor, available(server));
}

pub fn frosted(server: *const Server) ?popup_material.Look {
    if (!available(server)) return null;
    return popup_material.look(.{ .enabled = true, .preset = .frosted, .intensity = 1, .animated = false }, false);
}

/// How the surface behind which a material draws is shown.
pub const Surface = struct {
    /// Its settled box: corners shrink with it while it grows.
    final: wlr.Box,
    /// Its corner radius, logical px, when settled.
    radius: f32,
    /// A scan-in reveal shows the corners unscaled.
    reveal: ?wlr.Box = null,
    /// The theme fill it replaces, straight RGB(A).
    fill: [4]f32,
    forced_frosted: bool = false,
    taskbar: bool = false,
    /// `Projector.restack` keeps the mesh in order, not the material.
    projected: bool = false,
};

pub const Material = struct {
    output: ?*Output = null,
    node: ?*sn.Buffer = null,
    /// The look and surface of its last sync: the hub reads `look.moving`,
    /// a retired surface follows `surface`.
    look: ?popup_material.Look = null,
    surface: ?Surface = null,
    drawn: ?Drawn = null,
    /// In the hub's list (at this address).
    listed: bool = false,

    const Drawn = struct { rect: laser.Rect, radius: f32, look: popup_material.Look, fill: [4]f32, smoke: [3]f32, drift: f32, opacity: f32 };

    /// Draw behind `node` as it is placed now; call after placing it every
    /// frame it shows.
    pub const Presentation = enum { conventional, material, clear };

    pub fn sync(self: *Material, output: *Output, node: *sn.Buffer, surface: Surface) void {
        _ = self.syncChecked(output, node, surface);
    }

    fn fallback(self: *Material) Presentation {
        self.hide();
        return .conventional;
    }

    pub fn syncChecked(self: *Material, output: *Output, node: *sn.Buffer, surface: Surface) Presentation {
        const server = output.server;
        if (self.output != null and self.output != output) self.dropNode();
        self.output = output;
        self.surface = surface;
        if (!self.listed) {
            if (server.laser.materials.append(gpa, self)) |_| {
                self.listed = true;
            } else |_| {
                // Keep the material eligible for registration on the next sync.
            }
        }
        self.look = if (surface.taskbar) currentTaskbar(server) else if (surface.forced_frosted) frosted(server) else current(server);
        const look = self.look orelse return self.fallback();
        const w: f32 = @floatFromInt(node.dst_width);
        const h: f32 = @floatFromInt(node.dst_height);
        if (!node.node.enabled or node.opacity <= 0 or w <= 0 or h <= 0) return self.fallback();
        if (!look.drawn()) {
            self.hide();
            return .clear;
        }
        const rect: laser.Rect = .{ .x = @floatFromInt(node.node.x), .y = @floatFromInt(node.node.y), .w = w, .h = h };
        const final_w: f32 = @floatFromInt(surface.final.width);
        const final_h: f32 = @floatFromInt(surface.final.height);
        const shrink = if (surface.reveal != null or final_w <= 0 or final_h <= 0) 1 else std.math.clamp(@min(w / final_w, h / final_h), 0, 1);
        const accent = ui.theme.shellPalette().accent;
        const drawn: Drawn = .{
            .rect = rect,
            .radius = surface.radius * shrink,
            .look = look,
            .fill = surface.fill,
            .smoke = laser.coreColor(.{ accent[0], accent[1], accent[2] }),
            // Still smoke keeps one shape rather than freezing mid-drift.
            .drift = if (look.moving) server.laser.drift else 0,
            .opacity = node.opacity,
        };
        if (self.node) |existing| if (self.drawn) |last| if (std.meta.eql(last, drawn)) {
            if (!applyReveal(existing, node, surface.reveal)) return self.fallback();
            if (!surface.projected) existing.node.placeBelow(&node.node);
            return .material;
        };
        const g = popup_material.geometry(drawn.rect, drawn.radius, look, drawn.fill[0..3].*, drawn.smoke, drawn.drift, drawn.opacity) orelse return self.fallback();
        const parent = node.node.parent orelse return self.fallback();
        const mesh = self.node orelse created: {
            const created = mesh_scene.create(parent) orelse return self.fallback();
            self.node = created;
            break :created created;
        };
        if (!mesh_scene.presentChecked(mesh, &g) or !mesh.node.enabled) return self.fallback();
        if (!applyReveal(mesh, node, surface.reveal)) return self.fallback();
        // Right below the controls: above the beam the projector placed
        // there this frame, and above the glass, so drifting smoke never
        // re-blurs the backdrop.
        if (!surface.projected or self.drawn == null) mesh.node.placeBelow(&node.node);
        self.drawn = drawn;
        return .material;
    }

    /// Follow `node` with the surface of the last sync (a retired popup
    /// running back into its trigger).
    fn applyReveal(mesh: *sn.Buffer, node: *sn.Buffer, reveal: ?wlr.Box) bool {
        const clip: ?wlr.Box = if (reveal) |r| .{
            .x = node.node.x + r.x - mesh.node.x,
            .y = node.node.y + r.y - mesh.node.y,
            .width = r.width, .height = r.height,
        } else null;
        return projection.setRevealClip(&mesh.node, clip);
    }

    pub fn cutOutSmoke(self: *Material, node: *sn.Buffer, cutouts: *const ui.paint.ProjectionCutouts) void {
        const mesh = self.node orelse return;
        const no_cutouts: ui.paint.ProjectionCutouts = .{};
        mesh_scene.setCutouts(mesh, node, if (self.look) |look| if (look.smoke > 0) cutouts else &no_cutouts else &no_cutouts, true);
    }

    pub fn follow(self: *Material, node: *sn.Buffer, reveal: ?wlr.Box) void {
        const output = self.output orelse return;
        var surface = self.surface orelse return;
        surface.reveal = reveal;
        self.sync(output, node, surface);
    }

    pub fn hide(self: *Material) void {
        if (self.node) |mesh| mesh.node.setEnabled(false);
        self.drawn = null;
    }

    /// Whether it shows smoke that drifts (the hub keeps time for it).
    pub fn moving(self: *const Material) bool {
        const look = self.look orelse return false;
        return look.moving and self.drawn != null and self.node != null;
    }

    /// Drop the node, keeping the material: it draws again on its next sync
    /// if it can (the ribbon program went away, the output is going).
    pub fn dropNode(self: *Material) void {
        if (self.node) |mesh| mesh.node.destroy();
        self.node = null;
        self.drawn = null;
    }

    /// Move it to a new owner (a retired surface): the returned copy lists
    /// itself again at its own address on its next sync.
    pub fn take(self: *Material) Material {
        if (self.output) |output| output.server.laser.forgetMaterial(self);
        var moved = self.*;
        moved.listed = false;
        self.* = .{};
        return moved;
    }

    pub fn release(self: *Material) void {
        self.dropNode();
        if (self.output) |output| output.server.laser.forgetMaterial(self);
        self.* = .{};
    }
};
