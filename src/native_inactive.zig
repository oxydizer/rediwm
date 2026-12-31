//! Sample the effective frame once per applied window, not per surface.
//! A transition borrows the existing shell animation clock only while moving.
const std = @import("std");
const c = @import("native_scene");
const ui = @import("ui");
const policy = @import("window_appearance.zig");
const root = @import("root");
const installed = @hasDecl(root, "Host");
const Surface = c.struct_surface;
const Server = c.struct_server;
const Surfaces = @import("native_resource.zig").Surfaces;
const role = @import("native_surface_role.zig");
const workspace = @import("native_workspace.zig");
const alloc = std.heap.c_allocator;

pub fn retire(s: *Surface) void {
    if (!installed) return;
    if (s.dim_motion) |ptr| alloc.destroy(@as(*ui.anim.Anim, @ptrCast(@alignCast(ptr))));
    s.dim_motion = null;
}

fn focused(server: *Server) ?*Surface {
    if (server.seat) |seat| {
        if (seat.*.focus) |focus| {
            var s: *Surface = focus;
            while (s.parent != null) s = s.parent;
            if (role.isWindow(s) and workspace.visible(s)) return s;
        }
    }
    // Classic falls back to the front toplevel only outside workspaces.
    if (server.workspace_enabled) return null;
    if (server.seat) |seat| if (seat.*.selected) |s| if (role.isWindow(s) and workspace.visible(s)) return s;
    return null;
}

pub fn sample(server: *Server) void {
    if (!installed) return;
    const host = server.desktop_input orelse return;
    const prefs = if (root.Host.from(host.*.context orelse return).preferences) |*p| p else return;
    const config = &prefs.compositor;
    const active = focused(server);
    const now = ui.anim.nowMs();
    var it = Surfaces.init(&server.surfaces);
    while (it.next()) |s| {
        if (!role.presentAny(s) or server.locker != null or s.minimized or !workspace.visible(s)) {
            retire(s);
            s.appearance_id = 0;
            continue;
        }
        const rule = if (prefs.window_rules.len == 0) null else @import("config").window_rules.resolve(prefs.window_rules, .{
            .app_id = if (s.app_id == null) "" else std.mem.span(s.app_id),
            .title = if (s.title == null) "" else std.mem.span(s.title),
            .backend = if (s.xwayland) .xwayland else .xdg,
            .dialog = s.owner != null,
        }).opacity;
        s.frame_opacity = policy.opacity(rule, config.inactive_opacity, s == active);
        // A request may start easing before the configure is applied. From
        // the first fullscreen buffer through the last, discard any residual
        // fade, including while an exit configure is still outstanding.
        const applied_fullscreen = s.window.ack.state == c.XDG_TOPLEVEL_STATE_FULLSCREEN;
        const target: f32 = if (s != active and policy.eligible(config.inactive_dim, config.inactive_dim_amount, false, s.fullscreen or applied_fullscreen)) 1 else 0;
        if (s.appearance_id != s.map_id or server.capture_suspended or applied_fullscreen) {
            retire(s);
            s.dim_target = target;
            s.appearance_id = s.map_id;
        }
        if (s.dim_target != target) {
            if (s.dim_motion == null) {
                if (alloc.create(ui.anim.Anim)) |motion| {
                    motion.* = .{ .to = s.dim_target, .property = .opacity };
                    s.dim_motion = motion;
                } else |_| {}
            }
            if (s.dim_motion) |ptr| {
                const motion: *ui.anim.Anim = @ptrCast(@alignCast(ptr));
                motion.retargetTo(now, target, ui.anim.curveFor(.window_dim));
                if (!motion.settled(now)) c.desktop_changed(server);
            }
            s.dim_target = target;
        }
        var level = target;
        if (s.dim_motion) |ptr| {
            const motion: *ui.anim.Anim = @ptrCast(@alignCast(ptr));
            level = motion.value(now);
            if (motion.settled(now)) retire(s);
        }
        s.frame_dim = policy.dim(level, 0, 0, config.inactive_dim_amount);
    }
}

pub fn step(server: *Server, result: anytype) void {
    if (!installed) return;
    const now = ui.anim.nowMs();
    var it = Surfaces.init(&server.surfaces);
    while (it.next()) |s| {
        const motion: *ui.anim.Anim = @ptrCast(@alignCast(s.dim_motion orelse continue));
        // The last sample repaints too, to retire the transition in sample().
        result.changed = true;
        if (!motion.settled(now)) result.active = true;
    }
}

pub fn apply(view: *c.struct_scene_view, owner: ?*Surface) void {
    const content = &view.item.content;
    content.dim_brightness = 0;
    content.dim_saturation = 0;
    const s = owner orelse return;
    if (s.appearance_id == 0 or s.appearance_id != s.map_id or view.preview_layer) return;
    if (view.surface) |leaf| {
        var base: *Surface = leaf;
        while (base.subsurface != null) base = base.parent orelse return;
        if (base != s) return;
    }
    content.opacity *= s.frame_opacity;
    content.dim_brightness = s.frame_dim;
    content.dim_saturation = s.frame_dim;
}

pub fn directAllowed(content: *const c.struct_rediwm_content) bool {
    return content.opacity == 1 and content.dim_brightness == 0 and content.dim_saturation == 0;
}

pub fn uniform(content: *const c.struct_rediwm_content) [2]f32 {
    return .{ content.dim_brightness, content.dim_saturation };
}
