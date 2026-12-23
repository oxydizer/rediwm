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
/// Stable selected toplevel for a private window recording.
window_id: ?u64 = null,

pub fn start(self: *Self, server: *Server, output: *Output, crop: ?wlr.Box) void {
    self.launch(server, output, crop, null) catch |err| {
        std.log.warn("could not start screen recording: {}", .{err});
        report(server, i18n.tr("Recording failed"), i18n.tr("Could not start the screen recorder."));
    };
}

pub fn startWindow(self: *Self, server: *Server, output: *Output, id: u64) void {
    self.launch(server, output, null, id) catch |err| {
        std.log.warn("could not start window recording: {}", .{err});
        report(server, i18n.tr("Recording failed"), i18n.tr("Could not start the screen recorder."));
    };
}

fn launch(self: *Self, server: *Server, output: *Output, crop: ?wlr.Box, window_id: ?u64) !void {
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null or
        server.capture_mgr == null or !output.isAvailable()) return error.CaptureUnavailable;
    if (self.child != null) return error.RecordingInProgress;
    const identifier = if (window_id) |id| blk: {
        const top = server.findToplevelById(id) orelse return error.CaptureUnavailable;
        if (!@import("../screenshot/capture.zig").selectableWindow(top)) return error.CaptureUnavailable;
        break :blk std.mem.span((top.foreign_handle orelse return error.CaptureUnavailable).identifier);
    } else null;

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
    const args = [_][]const u8{ platform.exe.siblingOrName(&executable, "rediwm-recorder"), if (identifier != null) "--managed-window" else "--managed", identifier orelse std.mem.span(output.wlr_output.name), base };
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
    self.window_id = window_id;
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

pub fn stopForWindow(self: *Self, id: u64) void {
    if (self.window_id == id) self.stop();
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
    self.window_id = null;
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
                @import("folders.zig").remember(server, .recordings, published_path);
                report(server, i18n.tr("Recording saved"), published_path);
                return;
            }
            // Publication may already have succeeded, but without a valid
            // receipt we cannot identify the file. Never guess, retry or
            // remove any destination pathname.
            std.log.warn("screen recorder exited successfully without a valid published path receipt", .{});
            report(server, i18n.tr("Recording failed"), i18n.tr("The recorder could not confirm the saved video's location."));
            return;
        }
        // The recorder's own log lines (same stderr) say why it failed. Its
        // staging file is gone with the process; no destination name was
        // ever ours to remove.
        std.log.warn("screen recorder exited abnormally (status {d})", .{value});
    }
    report(server, i18n.tr("Recording failed"), i18n.tr("The screen recorder did not save a video."));
}

/// Parse exactly one complete newline-terminated path receipt. The child
/// already published the file; failure here must never remove or republish it.
fn parsePublishedReceipt(receipt: []const u8, base: []const u8) ?[]const u8 {
    const destination = @import("destination.zig");
    if (receipt.len < 2 or receipt.len > destination.max_path + 1) return null;
    if (receipt[receipt.len - 1] != '\n') return null;
    const line = receipt[0 .. receipt.len - 1];
    if (std.mem.indexOfScalar(u8, line, '\n') != null or
        std.mem.indexOfScalar(u8, line, '\r') != null or
        std.mem.indexOfScalar(u8, line, 0) != null) return null;
    if (std.mem.eql(u8, line, base)) return line;
    const extension = std.fs.path.extension(base);
    if (extension.len == 0 or !std.mem.endsWith(u8, line, extension)) return null;
    const stem = base[0 .. base.len - extension.len];
    if (!std.mem.startsWith(u8, line, stem)) return null;
    const suffix = line[stem.len .. line.len - extension.len];
    if (suffix.len != 4 or suffix[0] != '-') return null;
    const number = std.fmt.parseInt(u16, suffix[1..], 10) catch return null;
    if (number == 0 or number > destination.max_suffix) return null;
    for (suffix[1..]) |digit| if (digit < '0' or digit > '9') return null;
    return line;
}

/// The recorder's stdout has one bounded line. Read after child exit; reject
/// missing, truncated or extra data. No stdout contents are trusted as paths
/// unless they match the frozen capture base plus an allowed collision suffix.
fn readPublished(fd: c_int, base: []const u8) ?[]u8 {
    if (fd < 0) return null;
    const destination = @import("destination.zig");
    var buf: [destination.max_path + 2]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const count = c.read(fd, buf[len..].ptr, buf.len - len);
        if (count < 0) {
            if (std.posix.errno(count) == .INTR) continue;
            return null;
        }
        if (count == 0) break;
        len += @intCast(count);
    }
    // An oversized or unterminated receipt is not a successful report.
    if (len == buf.len) return null;
    const line = parsePublishedReceipt(buf[0..len], base) orelse return null;
    return gpa.dupe(u8, line) catch null;
}

test "recording receipt requires one complete path matching the frozen base" {
    const testing = std.testing;
    const base = "/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00.mp4";
    try testing.expectEqualStrings(base, parsePublishedReceipt(base ++ "\n", base).?);
    try testing.expectEqualStrings(
        "/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00-001.mp4",
        parsePublishedReceipt("/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00-001.mp4\n", base).?,
    );
    for ([_][]const u8{
        "",
        base,
        base ++ "\n\n",
        base ++ "\n" ++ base ++ "\n",
        base ++ "\r\n",
        base ++ "other\n",
        "/tmp/Videos/Recordings/other.mp4\n",
        "/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00-000.mp4\n",
        "/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00-1000.mp4\n",
        "/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00-abc.mp4\n",
        "/tmp/Videos/Recordings/sub/Recording-2026-12-12_16-46-00.mp4\n",
    }) |invalid| try testing.expect(parsePublishedReceipt(invalid, base) == null);
}

fn report(server: *Server, title: []const u8, body: []const u8) void {
    if (server.notifications) |manager| {
        _ = manager.postNotification(i18n.tr("Screen recording"), 0, "", title, body, &.{}, 1, false, true, 5500, "", null) catch {};
    }
}
