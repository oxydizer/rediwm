//! The native desktop owns exactly one managed recorder and its private
//! Wayland connection. Destination I/O runs on the shared ordered disk lane;
//! stopping destroys only our connection and lets the existing recorder
//! finalize and atomically publish its MP4.
const std = @import("std");
const c = @import("c");
const native = @import("c_native");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const Child = @import("session/child.zig");
const Capture = @import("native_screenshot_host.zig");
const Destination = @import("capture/destination.zig");
const receipt = @import("capture/recording_receipt.zig");
const History = @import("capture/folder_history.zig").History;
const i18n = @import("i18n");
const a = std.heap.c_allocator;
const Manager = @This();

pub const Port = struct {
    server: *anyopaque,
    loop: *wl.EventLoop,
    io: std.Io,
    env: std.process.Environ,
    context: *anyopaque,
    history: *History,
    changed: *const fn (*anyopaque) void,
    report: *const fn (*anyopaque, []const u8, []const u8) void,
    scope: ?*const fn (*anyopaque, i32) void = null,
    // No runtime override; only the unit fixture may substitute its helper.
    test_executable: ?[]const u8 = null,
};

const Pending = struct {
    token: u64,
    request: native.struct_desktop_capture_request,
    source: native.struct_desktop_recording_source,
};

pub const Status = enum { idle, starting, recording, saving };

port: ?Port = null,
pending: ?Pending = null,
next_token: u64 = 0,
running: ?Pending = null,
client: ?*wl.Client = null,
client_destroy: wl.Listener(*wl.Client) = .init(disconnected),
child: ?*Child = null,
path: ?[]const u8 = null,
publish_fd: c_int = -1,
started_ms: i64 = 0,
elapsed_seconds: u64 = 0,
receipt_generation: u64 = 0,
closing: bool = false,
privacy_retired: bool = false,

pub fn status(self: *const Manager) Status {
    if (self.pending != null) return .starting;
    if (self.child != null) return if (self.client != null) .recording else .saving;
    return .idle;
}

fn changed(self: *Manager) void {
    if (!self.closing) if (self.port) |port| port.changed(port.context);
}

fn report(self: *Manager, title: []const u8, body: []const u8) void {
    if (self.closing or self.privacy_retired) return;
    const port = self.port orelse return;
    // Do not surface a private capture path through a lock/pause boundary.
    if (!native.desktop_hardware_active(port.server)) return;
    port.report(port.context, title, body);
}

fn resolve(self: *const Manager, request: *const native.struct_desktop_capture_request) ?native.struct_desktop_recording_source {
    const port = self.port orelse return null;
    var source: native.struct_desktop_recording_source = .{};
    if (!native.desktop_recording_source(port.server, request, &source)) return null;
    if (std.mem.sliceTo(&source.identifier, 0).len == 0) return null;
    return source;
}

pub fn begin(self: *Manager, target: Capture.Target) !u64 {
    if (self.closing or self.port == null) return error.CaptureUnavailable;
    if (self.status() != .idle) return error.RecordingInProgress;
    self.next_token +%= 1;
    if (self.next_token == 0) self.next_token = 1;
    const request = Capture.rawRequest(target, self.next_token);
    const source = self.resolve(&request) orelse return error.CaptureUnavailable;
    self.privacy_retired = false;
    self.pending = .{ .token = self.next_token, .request = request, .source = source };
    self.changed();
    return self.next_token;
}

fn stillValid(self: *const Manager, selection: Pending) bool {
    const current = self.resolve(&selection.request) orelse return false;
    return std.meta.eql(current, selection.source);
}

pub fn prepareFailed(self: *Manager, token: u64, failure: anyerror) void {
    const p = self.pending orelse return;
    if (p.token != token) return;
    self.pending = null;
    self.report(i18n.tr("Recording failed"), @errorName(failure));
    self.changed();
}

pub fn prepared(self: *Manager, token: u64, result: ?[]const u8, failure: ?anyerror) void {
    const selection = self.pending orelse return;
    if (selection.token != token or self.closing) return;
    if (failure) |err| return self.prepareFailed(token, err);
    if (!self.stillValid(selection)) {
        self.pending = null;
        self.changed();
        return;
    }
    const base = result orelse return self.prepareFailed(token, error.CaptureUnavailable);
    self.launch(selection, base) catch |err| return self.prepareFailed(token, err);
    self.pending = null;
    self.changed();
}

fn launch(self: *Manager, selection: Pending, base: []const u8) !void {
    const port = self.port orelse return error.CaptureUnavailable;
    const owned_path = try a.dupe(u8, base);
    errdefer a.free(owned_path);
    var sockets: [2]c_int = undefined;
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &sockets) != 0) return error.SocketFailed;
    const client_raw = native.desktop_recording_client_create(port.server, sockets[0]) orelse {
        _ = c.close(sockets[0]);
        _ = c.close(sockets[1]);
        return error.CannotCreateCaptureClient;
    };
    const client: *wl.Client = @ptrCast(@alignCast(client_raw));
    errdefer client.destroy();
    const child_socket: std.Io.File = .{ .handle = sockets[1], .flags = .{ .nonblocking = false } };
    defer child_socket.close(port.io);

    var published: [2]c_int = undefined;
    if (c.pipe2(&published, c.O_CLOEXEC) != 0) return error.PipeFailed;
    var publish_read = published[0];
    var publish_write = published[1];
    errdefer {
        if (publish_read >= 0) _ = c.close(publish_read);
        if (publish_write >= 0) _ = c.close(publish_write);
    }
    const result_pipe: std.Io.File = .{ .handle = publish_write, .flags = .{ .nonblocking = false } };

    var exe_storage: [platform.exe.max_path]u8 = undefined;
    const exe = if (@import("builtin").is_test and port.test_executable != null)
        port.test_executable.?
    else
        platform.exe.siblingOrName(&exe_storage, "rediwm-recorder");
    const source = selection.source;
    var argv: [10][]const u8 = undefined;
    argv[0..4].* = .{ exe, if (source.window) "--managed-window" else "--managed", std.mem.sliceTo(&source.identifier, 0), base };
    var len: usize = 4;
    var values_storage: [4][16]u8 = undefined;
    if (!source.window and source.width > 0 and source.height > 0) {
        for ([_]i32{ source.x, source.y, source.width, source.height }, &values_storage) |value, *storage| {
            argv[len] = try std.fmt.bufPrint(storage, "{d}", .{value});
            len += 1;
        }
        // Native capture resolves upright physical pixels, no rounding again.
        argv[len] = "1";
        len += 1;
    }
    argv[len] = "--auto-destination";
    len += 1;
    var env = try port.env.createMap(a);
    defer env.deinit();
    try @import("child_env.zig").apply(&env, .{});
    inline for (.{ "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "DISPLAY", "XAUTHORITY", "REDIWM_SOCKET", "REDIWM_NATIVE_PARENT", "REDIWM_NATIVE_CARD", "REDIWM_NATIVE_XWAYLAND" }) |key| _ = env.swapRemove(key);
    var child = try std.process.spawn(port.io, .{
        .argv = argv[0..len],
        .environ_map = &env,
        .stdin = .{ .file = child_socket },
        .stdout = .{ .file = result_pipe },
    });
    errdefer child.kill(port.io);
    _ = c.close(publish_write);
    publish_write = -1;
    const pid = child.id orelse return error.NoChildProcess;
    const watch = try Child.watch(a, port.loop, pid, self, exited);
    self.privacy_retired = false;
    self.child = watch;
    self.client = client;
    self.running = selection;
    self.publish_fd = publish_read;
    publish_read = -1;
    self.path = owned_path;
    self.started_ms = platform.clock.monotonicMs();
    self.elapsed_seconds = 0;
    client.addDestroyListener(&self.client_destroy);
    if (port.scope) |scope| scope(port.context, pid);
}

/// Stop acquiring immediately, preserving unrelated clients and allowing the
/// helper to finish its file. A queued preparation is simply retired.
pub fn stop(self: *Manager) void {
    const pending = self.pending != null;
    self.pending = null;
    if (self.client) |client| client.destroy();
    if (pending) self.changed();
}

/// Lock or session pause permanently suppresses this recording's UI receipt,
/// even if a fast unlock occurs before the pre-lock file is finalized.
pub fn retire(self: *Manager) void {
    if (self.child != null) self.privacy_retired = true;
    self.stop();
}

fn disconnected(listener: *wl.Listener(*wl.Client), _: *wl.Client) void {
    const self: *Manager = @fieldParentPtr("client_destroy", listener);
    self.client_destroy.link.remove();
    self.client = null;
    self.changed();
}

fn exited(owner: ?*anyopaque, _: *Child, status_code: ?u32) void {
    const self: *Manager = @ptrCast(@alignCast(owner.?));
    self.child = null;
    self.stop();
    self.running = null;
    defer self.changed();
    const base = self.path orelse return;
    self.path = null;
    defer a.free(base);
    const fd = self.publish_fd;
    self.publish_fd = -1;
    defer if (fd >= 0) {
        _ = c.close(fd);
    };
    if (status_code) |code| {
        if (std.posix.W.IFEXITED(code) and std.posix.W.EXITSTATUS(code) == 0) {
            if (receipt.readPublished(a, fd, base)) |actual| {
                defer a.free(actual);
                if (self.port) |port| {
                    // Pre-lock recording may finalize on disk, but never
                    // present private path or receipt while locked.
                    if (!self.privacy_retired and native.desktop_hardware_active(port.server)) {
                        if (port.history.remember(.recordings, actual)) self.receipt_generation +%= 1;
                    }
                }
                self.report(i18n.tr("Recording saved"), actual);
                return;
            }
            self.report(i18n.tr("Recording failed"), i18n.tr("The recorder could not confirm the saved video's location."));
            return;
        }
    }
    self.report(i18n.tr("Recording failed"), i18n.tr("The screen recorder did not save a video."));
}

/// Revalidate even if the client has not yet subscribed to its source. No
/// periodic wake while idle or while the encoder is finalizing.
pub fn step(self: *Manager, now: i64, delay: *c_int) bool {
    if (self.status() != .idle) if (self.port) |port| {
        if (!native.desktop_hardware_active(port.server)) {
            const was_live = self.client != null or self.pending != null;
            self.retire();
            return was_live;
        }
    };
    if (self.pending) |p| if (!self.stillValid(p)) {
        self.stop();
        return true;
    };
    if (self.running) |selection| if (self.client != null and !self.stillValid(selection)) {
        self.stop();
        return true;
    };
    if (self.status() != .recording) return false;
    const elapsed = @max(0, now - self.started_ms);
    const seconds: u64 = @intCast(@divTrunc(elapsed, 1000));
    const changed_seconds = self.elapsed_seconds != seconds;
    self.elapsed_seconds = seconds;
    const wait: c_int = @intCast(1000 - @mod(elapsed, 1000));
    delay.* = if (delay.* <= 0) wait else @min(delay.*, wait);
    return changed_seconds;
}

pub fn deinit(self: *Manager) void {
    self.closing = true;
    self.stop();
    if (self.child) |child| child.detach();
    self.child = null;
    self.running = null;
    if (self.publish_fd >= 0) _ = c.close(self.publish_fd);
    self.publish_fd = -1;
    if (self.path) |path| a.free(path);
    self.path = null;
    self.port = null;
}

pub fn PrepareTask(comptime Owner: type) type {
    return struct {
        const Self = @This();
        token: u64,
        env: std.process.Environ,
        epoch_sec: i64,
        path: ?[]u8 = null,
        failure: ?anyerror = null,

        pub fn run(self: *Self, io: std.Io) void {
            self.path = Destination.defaultDestination(a, io, self.env, Destination.recording, self.epoch_sec) catch |err| {
                self.failure = err;
                return;
            };
        }

        pub fn complete(self: *Self, owner: *Owner) void {
            owner.recordingPrepared(self.token, self.path, self.failure);
        }

        pub fn deinit(self: *Self) void {
            if (self.path) |path| a.free(path);
        }
    };
}

test "native recording manager retires stale preparations and owns a private child through receipt" {
    const t = std.testing;
    const scene = @import("native_scene");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(home);
    const home_entry = try std.fmt.allocPrintSentinel(a, "HOME={s}", .{home}, 0);
    defer a.free(home_entry);
    const config_entry = try std.fmt.allocPrintSentinel(a, "XDG_CONFIG_HOME={s}/config", .{home}, 0);
    defer a.free(config_entry);
    const entries = [_:null]?[*:0]const u8{ home_entry.ptr, config_entry.ptr };
    const env: std.process.Environ = .{ .block = .{ .slice = entries[0..2 :null] } };

    // A deliberately small test helper, not the actual video encoder. Its
    // only capture endpoint is stdin; EOF proves our connection was retired.
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "recorder-fixture",
        .data = "#!/bin/sh\n/bin/cat >/dev/null || exit 1\nprintf fixture > \"$3\" || exit 1\nprintf '%s\\n' \"$3\"\n",
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    const exe = try std.fs.path.join(a, &.{ home, "recorder-fixture" });
    defer a.free(exe);
    const display = try wl.Server.create();
    defer display.destroy();
    const Fixture = struct {
        manager: Manager = .{},
        preparations: usize = 0,
        notifications: usize = 0,
        fn publish(_: [*c]scene.struct_server) callconv(.c) bool {
            return true;
        }
        fn changed(_: *anyopaque) void {}
        fn report(ctx: *anyopaque, _: []const u8, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.notifications += 1;
        }
        pub fn recordingPrepared(self: *@This(), token: u64, path: ?[]const u8, failure: ?anyerror) void {
            self.preparations += 1;
            self.manager.prepared(token, path, failure);
        }
    };
    var fixture: Fixture = .{};
    var history: History = .{};
    var marker: u64 align(16) = 0;
    var server: scene.struct_server = .{
        .display = @ptrCast(display),
        .publish = Fixture.publish,
        .desktop_input = @ptrCast(&marker),
        .presentation_available = true,
        .head_count = 1,
        .capture_layout_revision = 1,
    };
    var seat: scene.struct_seat = .{ .server = &server, .active = true };
    server.seat = &seat;
    server.output = scene.pixman_image_create_bits(scene.PIXMAN_a8r8g8b8, 64, 48, null, 0) orelse return error.OutOfMemory;
    defer _ = scene.pixman_image_unref(server.output);
    server.heads[0] = .{ .index = 0, .global = @ptrCast(&marker), .box = .{ .width = 64, .height = 48 }, .pixels = .{ .width = 64, .height = 48 } };
    server.heads[0].mode.name[0..8].* = "NATIVE-1".*;
    const loop = display.getEventLoop();
    fixture.manager.port = .{ .server = &server, .loop = loop, .io = t.io, .env = env, .context = &fixture, .history = &history, .changed = Fixture.changed, .report = Fixture.report, .test_executable = exe };
    defer fixture.manager.deinit();
    const disk = try @import("config_runtime/disk_lane.zig").For(Fixture).createWith(&fixture, t.io, loop);
    defer disk.destroy();
    const output: Capture.Output = .{ .head = 0, .width = 64, .height = 48, .layout_revision = 1 };
    const first = try fixture.manager.begin(.{ .output = output });
    try disk.submit(PrepareTask(Fixture), .{ .token = first, .env = env, .epoch_sec = 1704067200 });
    fixture.manager.stop();
    var attempts: usize = 0;
    while (fixture.preparations < 1 and attempts < 100) : (attempts += 1) try loop.dispatch(25);
    try t.expectEqual(@as(usize, 1), fixture.preparations);
    try t.expectEqual(Status.idle, fixture.manager.status());
    try t.expect(!history.present());

    const second = try fixture.manager.begin(.{ .output = output });
    try disk.submit(PrepareTask(Fixture), .{ .token = second, .env = env, .epoch_sec = 1704067201 });
    attempts = 0;
    while (fixture.manager.status() == .starting and attempts < 100) : (attempts += 1) try loop.dispatch(25);
    try t.expectEqual(Status.recording, fixture.manager.status());
    try t.expect(fixture.manager.client != null);
    var delay: c_int = 0;
    try t.expect(fixture.manager.step(fixture.manager.started_ms + 1100, &delay));
    try t.expectEqual(@as(u64, 1), fixture.manager.elapsed_seconds);
    fixture.manager.stop();
    try t.expectEqual(Status.saving, fixture.manager.status());
    attempts = 0;
    while (fixture.manager.status() != .idle and attempts < 100) : (attempts += 1) try loop.dispatch(25);
    try t.expectEqual(Status.idle, fixture.manager.status());
    try t.expectEqual(.recordings, history.kind);
    const saved = try a.dupe(u8, history.path() orelse return error.MissingReceipt);
    defer a.free(saved);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, saved, a, .limited(128));
    defer a.free(bytes);
    try t.expectEqualStrings("fixture", bytes);
    try t.expectEqual(@as(usize, 1), fixture.notifications);
    // A later prepare cannot cross a layout revision change.
    const third = try fixture.manager.begin(.{ .output = output });
    try disk.submit(PrepareTask(Fixture), .{ .token = third, .env = env, .epoch_sec = 1704067202 });
    server.capture_layout_revision += 1;
    attempts = 0;
    while (fixture.preparations < 3 and attempts < 100) : (attempts += 1) try loop.dispatch(25);
    try t.expectEqual(Status.idle, fixture.manager.status());
    try t.expectEqualStrings(saved, history.path().?);
    // No stale path notification on a quick lock/unlock during finalization.
    var new_output = output;
    new_output.layout_revision = server.capture_layout_revision;
    const fourth = try fixture.manager.begin(.{ .output = new_output });
    try disk.submit(PrepareTask(Fixture), .{ .token = fourth, .env = env, .epoch_sec = 1704067203 });
    attempts = 0;
    while (fixture.manager.status() == .starting and attempts < 100) : (attempts += 1) try loop.dispatch(25);
    try t.expectEqual(Status.recording, fixture.manager.status());
    server.locker = &server.guard;
    delay = 0;
    try t.expect(fixture.manager.step(fixture.manager.started_ms, &delay));
    server.locker = null;
    attempts = 0;
    while (fixture.manager.status() != .idle and attempts < 100) : (attempts += 1) try loop.dispatch(25);
    try t.expectEqual(Status.idle, fixture.manager.status());
    try t.expectEqualStrings(saved, history.path().?);
    try t.expectEqual(@as(usize, 1), fixture.notifications);
}

// Run the genuine encoder over an inherited private Wayland socket. This is
// a real protocol/codec test, not a replacement compositor or listener.
test "native recording real private protocol encodes an MP4" {
    const t = std.testing;
    const scene = @import("native_scene");
    const executable = c.getenv("REDIWM_NATIVE_RECORDING_TEST_EXE") orelse return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(home);
    const home_entry = try std.fmt.allocPrintSentinel(a, "HOME={s}", .{home}, 0);
    defer a.free(home_entry);
    const lib_entry = try std.fmt.allocPrintSentinel(a, "LD_LIBRARY_PATH={s}", .{if (c.getenv("LD_LIBRARY_PATH")) |value| std.mem.span(value) else ""}, 0);
    defer a.free(lib_entry);
    const entries = [_:null]?[*:0]const u8{ home_entry.ptr, lib_entry.ptr };
    const env: std.process.Environ = .{ .block = .{ .slice = entries[0..2 :null] } };
    const display = try wl.Server.create();
    defer display.destroy();
    const Fixture = struct {
        var frames: usize = 0;
        var epoch_ms: i64 = 0;
        fn cursor(_: [*c]scene.struct_server, _: c_uint, _: [*c]scene.struct_surface, _: ?*scene.pixman_image_t) callconv(.c) bool {
            return true;
        }
        fn publish(raw: [*c]scene.struct_server) callconv(.c) bool {
            const server: *scene.struct_server = raw;
            const pixels = scene.pixman_image_get_data(server.output);
            @memset(pixels[0 .. 160 * 120], 0xff00ff00);
            const ticket = scene.capture_submit(server, 0);
            if (ticket != 0) {
                const now = @max(0, platform.clock.monotonicMs() - epoch_ms);
                const secs: u64 = @intCast(@divTrunc(now, 1000));
                scene.capture_presented(server, ticket, @intCast(secs >> 32), @truncate(secs), @intCast(@mod(now, 1000) * 1_000_000));
                frames += 1;
            }
            return true;
        }
        fn changed(_: *anyopaque) void {}
        fn report(_: *anyopaque, _: []const u8, _: []const u8) void {}
    };
    Fixture.frames = 0;
    Fixture.epoch_ms = platform.clock.monotonicMs();
    var marker: u64 = 0;
    var history: History = .{};
    var host: scene.struct_desktop_host = .{};
    var backend: scene.struct_native_output = .{ .model = "Private qualification fixture", .description = "Private qualification fixture", .paint_cursor = Fixture.cursor };
    var server: scene.struct_server = .{
        .display = @ptrCast(display),
        .publish = Fixture.publish,
        .desktop_input = &host,
        .backend = &backend,
        .presentation_available = true,
    };
    var seat: scene.struct_seat = .{ .server = &server, .active = true };
    server.seat = &seat;
    scene.wl_array_init(&server.draws);
    scene.wl_array_init(&server.draw_history);
    defer scene.wl_array_release(&server.draw_history);
    defer scene.wl_array_release(&server.draws);
    for ([_]*scene.struct_wl_list{ &server.captures, &server.surfaces, &server.popups, &server.stack, &server.transactions, &server.output_bindings }) |list| scene.wl_list_init(list);
    server.scene = scene.rediwm_scene_create(null, &server) orelse return error.OutOfMemory;
    defer scene.rediwm_scene_destroy(server.scene);
    const mode: scene.struct_output_mode = .{ .width = 160, .height = 120, .refresh_mhz = 60000, .scale = 120 };
    try t.expect(scene.output_layout(&server, &mode, 1));
    defer _ = scene.pixman_image_unref(server.output);
    try t.expect(scene.wl_display_init_shm(server.display) == 0);
    try t.expect(scene.capture_init(&server));
    var manager: Manager = .{ .port = .{
        .server = &server,
        .loop = display.getEventLoop(),
        .io = t.io,
        .env = env,
        .context = &marker,
        .history = &history,
        .changed = Fixture.changed,
        .report = Fixture.report,
        .test_executable = std.mem.span(executable),
    } };
    defer manager.deinit();
    const output: Capture.Output = .{ .head = 0, .width = 160, .height = 120, .layout_revision = server.capture_layout_revision };
    const token = try manager.begin(.{ .region = .{ .output = output, .box = .{ .x = 20, .y = 10, .width = 64, .height = 48 } } });
    const path = try std.fs.path.join(a, &.{ home, "actual.mp4" });
    defer a.free(path);
    manager.prepared(token, path, null);
    try t.expectEqual(Status.recording, manager.status());
    const loop = display.getEventLoop();
    var attempts: usize = 0;
    while (Fixture.frames < 20 and manager.status() == .recording and attempts < 400) : (attempts += 1) {
        try loop.dispatch(25);
        scene.wl_display_flush_clients(server.display);
    }
    try t.expect(Fixture.frames >= 20);
    manager.stop();
    attempts = 0;
    while (manager.status() != .idle and attempts < 400) : (attempts += 1) {
        try loop.dispatch(25);
        scene.wl_display_flush_clients(server.display);
    }
    try t.expectEqual(Status.idle, manager.status());
    const actual = history.path() orelse return error.MissingReceipt;
    const result = try std.process.run(a, t.io, .{ .argv = &.{ "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height", "-of", "csv=p=0", actual }, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try t.expectEqualStrings("64,48", std.mem.trim(u8, result.stdout, " \r\n"));
    const decoded = try std.process.run(a, t.io, .{ .argv = &.{ "ffmpeg", "-v", "error", "-i", actual, "-vf", "scale=1:1", "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-" }, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) });
    defer a.free(decoded.stdout);
    defer a.free(decoded.stderr);
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, decoded.term);
    try t.expect(decoded.stdout.len == 3 and decoded.stdout[1] > 180 and decoded.stdout[0] < 80 and decoded.stdout[2] < 80);
}
