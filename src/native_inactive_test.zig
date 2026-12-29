//! Real scene ABI and rule resolver with a minimal preferences host.
const c = @import("native_scene");
const inactive = @import("native_inactive.zig");
const assert = @import("std").debug.assert;
const Prefs = struct {
    compositor: struct {
        inactive_dim: bool = true,
        inactive_dim_amount: f32 = 0.2,
        inactive_opacity: f32 = 0.5,
    } = .{},
    window_rules: []const @import("config").window_rules.WindowRule = &.{.{ .dialog = true, .opacity = 0.75 }},
};
pub const Host = struct {
    preferences: ?Prefs = .{},
    pub fn from(ctx: *anyopaque) *Host {
        return @ptrCast(@alignCast(ctx));
    }
};
export fn desktop_changed(_: *c.struct_server) void {}
pub fn main() void {
    var host: Host = .{};
    const api: c.struct_desktop_host = .{ .context = &host };
    var seat: c.struct_seat = .{};
    var server: c.struct_server = .{ .seat = &seat, .desktop_input = &api };
    c.wl_list_init(&server.surfaces);
    var token: u64 = 0;
    var buffer: c.struct_rediwm_buffer = .{ .image = @ptrCast(&token) };
    var parent: c.struct_surface = .{ .server = &server, .top = @ptrCast(&token), .base = @ptrCast(&token), .map_id = 1, .visual = .{ .buffer = &buffer } };
    var dialog = parent;
    dialog.owner = &parent;
    dialog.map_id = 2;
    c.wl_list_insert(&server.surfaces, &parent.link);
    c.wl_list_insert(&server.surfaces, &dialog.link);
    seat.focus = &dialog;
    inactive.sample(&server);
    assert(parent.frame_opacity == 0.5 and parent.frame_dim == 0.2);
    assert(dialog.frame_opacity == 0.75 and dialog.frame_dim == 0);
    parent.fullscreen = true;
    parent.map_id = 3;
    inactive.sample(&server);
    assert(parent.frame_dim == 0 and parent.frame_opacity == 0.5);
    const anim = @import("ui").anim;
    anim.setEnabled(true);
    anim.setReducedMotion(true);
    seat.focus = &parent;
    inactive.sample(&server);
    assert(parent.frame_opacity == 1 and dialog.frame_opacity == 0.375);
    const fade: *anim.Anim = @ptrCast(@alignCast(dialog.dim_motion.?));
    assert(!fade.settled(fade.start_ms + 1));
    assert(fade.settled(fade.start_ms + anim.reduced_opacity_ms));
    var content: c.struct_rediwm_content = .{ .opacity = 1 };
    assert(inactive.directAllowed(&content));
    content.dim_brightness = 0.125;
    assert(!inactive.directAllowed(&content));
    content.dim_saturation = 0.25;
    if (@hasDecl(c, "struct_shaped_uniforms")) {
        const params: c.struct_shaped_uniforms = .{ .dim = inactive.uniform(&content) };
        assert(params.dim[0] == 0.125 and params.dim[1] == 0.25);
    }
    server.locker = @ptrCast(&token);
    inactive.sample(&server);
    assert(parent.appearance_id == 0 and dialog.appearance_id == 0 and dialog.dim_motion == null);
    var tick: struct { changed: bool, active: bool } = .{ .changed = false, .active = false };
    inactive.step(&server, &tick);
    assert(!tick.changed and !tick.active);
}
