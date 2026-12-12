//! Shell recording owns a private Wayland connection. Destroying its server
//! endpoint stops capture synchronously, while the client finalizes its file.
const std = @import("std");
const c = @import("c");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const i18n = @import("i18n");
const platform = @import("platform");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Child = @import("../session/child.zig");
const gpa = @import("../main.zig").gpa;
const Self = @This();

client: ?*wl.Client = null,
client_destroy: wl.Listener(*wl.Client) = .init(disconnected),
child: ?*Child = null,
timer: ?*wl.EventSource = null,
/// The frozen default-destination base; the actual published path (collision
/// suffix included) arrives from the recorder over `publish_fd`.
path: ?[]const u8 = null,
/// Read end of the recorder's stdout: one line with the published path.
publish_fd: c_int = -1,
started_ms: i64 = 0,
elapsed_seconds: ?u64 = null,

pub fn start(self: *Self, server: *Server, output: *Output, crop: ?wlr.Box) void {
    self.launch(server, output, crop) catch |err| {
        std.log.warn("could not start screen recording: {}", .{err});
        report(server, i18n.tr("Recording failed"), i18n.tr("Could not start the screen recorder."));
    };
}

fn launch(self: *Self, server: *Server, output: *Output, crop: ?wlr.Box) !void {
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null or
        server.capture_mgr == null or !output.isAvailable()) return error.CaptureUnavailable;
    if (self.child != null) return error.RecordingInProgress;

    // The shared default destination, frozen at recording start: the
    // XDG_VIDEOS_DIR user directory (~/Videos without configuration) plus
    // Recordings, named Recording-YYYY-MM-DD_HH-MM-SS.mp4 from this
    // instant. No file is created at that name: the recorder owns only its
    // staging file, publishes with the shared no-replace suffix retry, and
    // reports the actual destination back on stdout — so a concurrent
    // capture or an unrelated file that takes the name mid-recording is
    // never overwritten, and the notification names the file that exists.
    const destination = @import("destination.zig");
    const now_ns = std.Io.Clock.real.now(server.io).nanoseconds;
    const base = try destination.defaultDestination(gpa, server.io, server.environ, destination.recording, @intCast(@divTrunc(now_ns, std.time.ns_per_s)));
    errdefer gpa.free(base);

    var sockets: [2]c_int = undefined;
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &sockets) != 0) return error.SocketFailed;
    const client = wl.Client.create(server.wl_server, sockets[0]) orelse {
        _ = c.close(sockets[0]);
        _ = c.close(sockets[1]);
        return error.CannotCreateCaptureClient;
    };
    errdefer client.destroy();
    const child_socket: std.Io.File = .{ .handle = sockets[1], .flags = .{ .nonblocking = false } };
    defer child_socket.close(server.io);

    var published: [2]c_int = undefined;
    if (c.pipe2(&published, c.O_CLOEXEC) != 0) return error.PipeFailed;
    var publish_read: c_int = published[0];
    var publish_write: c_int = published[1];
    errdefer {
        if (publish_read >= 0) _ = c.close(publish_read);
        if (publish_write >= 0) _ = c.close(publish_write);
    }
    const result_pipe: std.Io.File = .{ .handle = publish_write, .flags = .{ .nonblocking = false } };

    var executable: [platform.exe.max_path]u8 = undefined;
    const args = [_][]const u8{ platform.exe.siblingOrName(&executable, "rediwm-recorder"), "--managed", std.mem.span(output.wlr_output.name), base };
    var argv: std.ArrayList([]const u8) = .empty;
    var argument_storage: [4][16]u8 = undefined;
    var scale_storage: [32]u8 = undefined;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &args);
    if (crop) |box| {
        const values = [_]i32{ box.x, box.y, box.width, box.height };
        for (values, &argument_storage) |value, *storage| {
            try argv.append(gpa, try std.fmt.bufPrint(storage, "{d}", .{value}));
        }
        try argv.append(gpa, try std.fmt.bufPrint(&scale_storage, "{d}", .{output.wlr_output.scale}));
    }
    try argv.append(gpa, "--auto-destination");
    var env = try server.environ.createMap(gpa);
    defer env.deinit();
    try server.applyChildEnv(&env);

    const loop = server.wl_server.getEventLoop();
    const timer = try loop.addTimer(*Self, tick, self);
    errdefer timer.remove();
    var child = try std.process.spawn(server.io, .{
        .argv = argv.items,
        .environ_map = &env,
        .stdin = .{ .file = child_socket },
        .stdout = .{ .file = result_pipe },
    });
    errdefer child.kill(server.io);
    // The child holds the only write end now; ours would hold EOF back.
    _ = c.close(publish_write);
    publish_write = -1;
    const pid = child.id orelse return error.NoChildProcess;
    @import("../session/app_scope.zig").place(server, pid, "rediwm-recorder");
    self.child = try Child.watch(gpa, loop, pid, self, exited);
    self.client = client;
    client.addDestroyListener(&self.client_destroy);
    self.timer = timer;
    self.path = base;
    self.publish_fd = publish_read;
    publish_read = -1;
    self.started_ms = platform.clock.monotonicMs();
    self.elapsed_seconds = 0;
    timer.timerUpdate(1000) catch {};
    server.scheduleFrames();
}

/// This closes the capture connection before any sensitive pixels can be
/// presented. Each recording owns its connection, so other streams keep running.
pub fn stop(self: *Self) void {
    if (self.client) |client| client.destroy();
}

pub fn deinit(self: *Self) void {
    self.stop();
    if (self.child) |child| child.detach();
    self.child = null;
    self.elapsed_seconds = null;
    if (self.publish_fd >= 0) {
        _ = c.close(self.publish_fd);
        self.publish_fd = -1;
    }
    if (self.path) |path| gpa.free(path);
    self.path = null;
}

pub fn toggle(server: *Server) void {
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null) return;
    if (server.recording.child != null) {
        server.recording.stop();
        return;
    }
    server.screenshot_selector.openMode(server, .recording) catch |err| {
        std.log.warn("could not open screen recording selector: {}", .{err});
        report(server, i18n.tr("Recording failed"), i18n.tr("Could not open the screen recording picker."));
    };
}

pub fn saving(self: *const Self) bool {
    return self.child != null and self.client == null;
}

pub fn label(seconds: u64, storage: []u8) []const u8 {
    return std.fmt.bufPrint(storage, "{s}  {d:0>2}:{d:0>2}", .{ i18n.tr("Stop recording"), seconds / 60, seconds % 60 }) catch i18n.tr("Stop recording");
}

fn tick(self: *Self) c_int {
    const server: *Server = @fieldParentPtr("recording", self);
    const elapsed = @max(0, platform.clock.monotonicMs() - self.started_ms);
    self.elapsed_seconds = @intCast(@divTrunc(elapsed, 1000));
    self.timer.?.timerUpdate(@intCast(1000 - @mod(elapsed, 1000))) catch {};
    server.scheduleFrames();
    return 0;
}

fn disconnected(listener: *wl.Listener(*wl.Client), _: *wl.Client) void {
    const self: *Self = @fieldParentPtr("client_destroy", listener);
    const server: *Server = @fieldParentPtr("recording", self);
    self.client_destroy.link.remove();
    self.client = null;
    if (self.timer) |timer| timer.remove();
    self.timer = null;
    server.scheduleFrames();
}

fn exited(owner: ?*anyopaque, _: *Child, status: ?u32) void {
    const self: *Self = @ptrCast(@alignCast(owner.?));
    const server: *Server = @fieldParentPtr("recording", self);
    self.child = null;
    self.stop();
    self.elapsed_seconds = null;
    server.scheduleFrames();
    const base = self.path.?;
    self.path = null;
    const result_fd = self.publish_fd;
    self.publish_fd = -1;
    defer {
        if (result_fd >= 0) _ = c.close(result_fd);
        gpa.free(base);
    }
    if (status) |value| {
        if (std.posix.W.IFEXITED(value) and std.posix.W.EXITSTATUS(value) == 0) {
            // The recorder reported the destination it actually published;
            // a name taken mid-recording was suffixed around, never
            // overwritten.
            if (readPublished(result_fd, base)) |published_path| {
                defer gpa.free(published_path);
                report(server, i18n.tr("Recording saved"), published_path);
                return;
            }
            // No usable report line: the recording exists, and the frozen
            // base is the best name we have for it.
            std.log.warn("screen recorder did not report its published path", .{});
            report(server, i18n.tr("Recording saved"), base);
            return;
        }
        // The recorder's own log lines (same stderr) say why it failed. Its
        // staging file is gone with the process; no destination name was
        // ever ours to remove.
        std.log.warn("screen recorder exited abnormally (status {d})", .{value});
    }
    report(server, i18n.tr("Recording failed"), i18n.tr("The screen recorder did not save a video."));
}

/// The recorder's stdout line naming the destination it published, read
/// after the child exited (EOF is guaranteed: it held the only write end).
/// null when nothing usable was reported; the base is the caller's
/// fallback. The child is trusted with pixels, not names: the reported
/// path must stay inside the frozen destination directory and keep the
/// recording's extension.
fn readPublished(fd: c_int, base: []const u8) ?[]u8 {
    if (fd < 0) return null;
    const destination = @import("destination.zig");
    var buf: [destination.max_path + 1]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const read = c.read(fd, buf[len..].ptr, buf.len - len);
        if (read <= 0) break;
        len += @intCast(read);
    }
    const line = std.mem.trim(u8, buf[0..len], " \t\r\n");
    const dir = std.fs.path.dirname(base) orelse return null;
    if (line.len <= dir.len + 1 or !std.mem.startsWith(u8, line, dir) or line[dir.len] != '/') return null;
    if (!std.mem.eql(u8, std.fs.path.extension(line), ".mp4")) return null;
    return gpa.dupe(u8, line) catch null;
}

fn report(server: *Server, title: []const u8, body: []const u8) void {
    if (server.notifications) |manager| {
        _ = manager.postNotification(i18n.tr("Screen recording"), 0, "", title, body, &.{}, 1, false, true, 5500, "", null) catch {};
    }
}
