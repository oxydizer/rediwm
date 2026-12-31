//! IPC operations that use the live native session and its display clocks.
const std = @import("std");
const native = @import("c_native");
const anim = @import("ui").anim;
const Host = @import("native_desktop.zig").Host;
const protocol = @import("ipc/protocol.zig");
const Caller = @import("ipc/native_server.zig").Caller;

pub fn animations(host: *Host, a: std.mem.Allocator) !protocol.Response {
    const slide = host.bar.slide;
    var list: std.ArrayList(protocol.AnimationData) = .empty;
    const site: []const u8 = switch (slide.menu) {
        .start, .emoji => "start_menu.slide",
        .power_menu => "power_menu.slide",
        else => try std.fmt.allocPrint(a, "{s}.slide", .{@tagName(slide.menu)}),
    };
    try @import("ipc/animations.zig").appendLive(a, &list, site, slide.anim, anim.nowMs());
    return .{ .ok = .{ .animations = list.items } };
}

pub fn action(context: *anyopaque, caller: Caller, _: std.mem.Allocator, request: protocol.Action) !?protocol.Response {
    const host = Host.from(context);
    if (host.session_locked) return error.SessionLocked;
    switch (request) {
        .set_anim_time, .advance_idle_time, .set_night_light_clock => {
            if (!@import("native_options").test_input or !@import("native_test_motion.zig").isolatedFixture(host))
                return error.Unsupported;
        },
        else => {},
    }
    switch (request) {
        .theme_install => |args| {
            try @import("native_ipc_jobs.zig").install(host, caller, args);
            return null;
        },
        .set_service_mode => |args| return try @import("native_services.zig").setMode(host, args),
        .set_idle_config => |args| try host.screen_off.configure(host, args),
        .advance_idle_time => |args| try host.screen_off.advance(host, args.seconds),
        .set_night_light => |args| {
            if (!host.managed_seat) return error.Unsupported;
            try @import("native_config_reload.zig").editForClient(host, caller, .{ .night_light = args });
            return null;
        },
        .set_night_light_clock => |args| {
            // Keep the local-time conversion and the following day representable.
            if (args.unix_seconds) |seconds| {
                const last_second_of_9999 = 253402300799;
                const first_second_of_year_one = -62135596800;
                if (seconds < first_second_of_year_one or seconds > last_second_of_9999) return error.InvalidRequest;
            }
            host.night_light.override_seconds = args.unix_seconds;
            @import("native_night_light.zig").update(host);
        },
        .set_anim_time => |args| {
            if (args.ms) |value| if (value < 0 or value > std.math.maxInt(i64) / 2) return error.InvalidRequest;
            anim.setNowMs(args.ms);
            host.bar.dirty = true;
            native.desktop_repaint(host.server);
        },
        .stop_xwayland => {
            if (!@import("native_options").xwayland or host.xserver.displayName() == null) return error.XwaylandNotRunning;
            const child = host.xserver.child orelse return error.XwaylandNotRunning;
            child.signal(.TERM);
        },
        .restart_shell => {
            if (!host.can_restart) return error.Unsupported;
            if (host.supervised_session and !host.session_ready) return error.Busy;
            host.restart_requested = true;
            native.desktop_session_quit(host.server);
        },
        else => return error.Unsupported,
    }
    return .{ .ok = .handled };
}
