//! Gate session clients on publication and the first desktop frame. All
//! waiting uses the Wayland loop so startup never stalls input or rendering.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Server = @import("../Server.zig");
const activation = @import("activation.zig");
const startup = @import("../startup.zig");
const gpa = @import("../main.zig").gpa;

const Startup = @This();
server: ?*Server = null,
readiness: activation.Readiness = .{},
timer: ?*wl.EventSource = null,
frame_timer: ?*wl.EventSource = null,
waiting_for_frame: bool = false,
output_failed: bool = false,
retry_gles: bool = false,
acknowledged: bool = false,
presented: bool = false,
launched: bool = false,
failure: ?anyerror = null,

pub fn start(self: *Startup, server: *Server) !void {
    self.server = server;
    var env = try server.environ.createMap(gpa);
    defer env.deinit();
    try server.applyChildEnv(&env);
    try self.readiness.start(gpa, server.io, server.environ, &env, server.wl_server.getEventLoop(), self, onReady);
    self.refreshFrameWait();
}

pub fn deinit(self: *Startup) void {
    self.readiness.deinit();
    if (self.frame_timer) |timer| timer.remove();
    self.frame_timer = null;
    if (self.timer) |timer| timer.remove();
    self.timer = null;
}

pub fn onPresented(self: *Startup) void {
    if (self.presented) return;
    self.presented = true;
    if (self.launched) if (self.server) |server| server.warm_apps.schedule(server);
    self.refreshFrameWait();
    self.schedule();
}

/// A disconnected seat or a deliberately dark desktop has no presentation
/// deadline. A failed modeset can also leave the output list empty.
pub fn refreshFrameWait(self: *Startup) void {
    const server = self.server orelse return;
    if (server.shutting_down or server.greeter_mode or self.launched) return;
    if (server.outputs.length() == 0 and !self.output_failed) self.schedule();
    if (server.renderer.isGles2()) return;
    const waiting = !self.presented and self.expectsFrame(server);
    if (waiting == self.waiting_for_frame) return;
    self.waiting_for_frame = waiting;
    if (activation.sessionFd(server.environ) != null) {
        activation.reportFrameWait(server.environ, waiting);
        return;
    }
    // Direct launches have no supervisor. Use the same one-shot deadline
    // and unwind the server before trying the compatibility renderer.
    if (waiting) {
        if (self.frame_timer == null) self.frame_timer = server.wl_server.getEventLoop().addTimer(*Startup, frameTimeout, self) catch |err| return self.fail(err);
        self.frame_timer.?.timerUpdate(@import("renderer_state.zig").frame_timeout_ms) catch |err| self.fail(err);
    } else if (self.frame_timer) |timer| timer.timerUpdate(0) catch {};
}

fn expectsFrame(self: *const Startup, server: *Server) bool {
    if (server.session) |session| if (!session.active) return false;
    var blanked = false;
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (output.isAvailable() and !output.power_off) return true;
        if (output.idle_blanked or output.power_off) blanked = true;
    }
    // A saved-disabled connector is not a working alternative to one whose
    // modeset failed. Blanking an otherwise working output pauses the wait.
    return self.output_failed and !blanked;
}

fn frameTimeout(self: *Startup) c_int {
    const server = self.server orelse return 0;
    self.refreshFrameWait();
    if (self.waiting_for_frame and !server.shutting_down and !server.restart_requested) {
        std.log.err("no visible Vulkan frame, restarting with GLES2", .{});
        self.retry_gles = true;
        server.wl_server.terminate();
    }
    return 0;
}

fn onReady(owner: *anyopaque, result: activation.Readiness.Failure!void) void {
    const self: *Startup = @ptrCast(@alignCast(owner));
    result catch |err| {
        self.fail(err);
        return;
    };
    self.acknowledged = true;
    startup.markSessionReady();
    if (self.server) |server| if (server.restart_requested) {
        server.wl_server.terminate();
        return;
    };
    self.schedule();
}

pub fn schedule(self: *Startup) void {
    const server = self.server orelse return;
    if (!server.startup_tasks.complete) return;
    if (!self.acknowledged or self.launched or self.timer != null or server.greeter_mode or server.shutting_down) return;
    // A session with no outputs must still be able to launch its clients.
    if (!self.presented and (server.outputs.length() != 0 or self.output_failed)) return;
    self.timer = server.wl_server.getEventLoop().addTimer(*Startup, launch, self) catch |err| {
        self.fail(err);
        return;
    };
    self.timer.?.timerUpdate(1) catch |err| self.fail(err);
}

fn launch(self: *Startup) c_int {
    if (self.timer) |timer| timer.remove();
    self.timer = null;
    const server = self.server orelse return 0;
    if (server.shutting_down or server.restart_requested or self.waiting_for_frame) return 0;
    self.launched = true;
    self.launchCommand(server) catch |err| {
        self.fail(err);
        return 0;
    };
    @import("../control_center/welcome.zig").showOnce(server);
    server.spawnAutostart();
    startup.markSessionClientsStarted();
    server.warm_apps.reconcile(server);
    return 0;
}

fn launchCommand(_: *Startup, server: *Server) !void {
    if (server.argv.len < 2) return;
    var env = try server.environ.createMap(gpa);
    defer env.deinit();
    try server.applyChildEnv(&env);
    const child = try std.process.spawn(server.io, .{
        .argv = &.{ "/bin/sh", "-c", std.mem.span(server.argv[1]) },
        .environ_map = &env,
    });
    if (child.id) |pid| {
        const app_scope = @import("app_scope.zig");
        app_scope.place(server, pid, app_scope.commandId(std.mem.span(server.argv[1])));
        if (server.services) |services| services.trackChild(pid) catch {};
    }
}

fn fail(self: *Startup, err: anyerror) void {
    self.failure = err;
    self.deinit();
    if (self.server) |server| server.terminate();
}
