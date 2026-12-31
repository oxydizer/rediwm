//! Session socket, subscriptions and observation deadlines.

const std = @import("std");
const wl = @import("wayland").server.wl;
const protocol = @import("protocol.zig");
const settings = @import("protocol_settings.zig");
const socket = @import("socket.zig");
const c = std.posix.system;
const a = std.heap.c_allocator;
const Server = @import("native_server.zig");
const Caller = Server.Caller;
const create = Server.create;
const Client = Server.Client;
const test_port = Server.test_port;
const Wait = Server.Wait;

test "native settings IPC answers later, refuses while locked and tells subscribers once" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try t.expectEqual(@as(c_int, 0), std.c.chmod(root, 0o700));
    const runtime = try std.fmt.allocPrintSentinel(t.allocator, "XDG_RUNTIME_DIR={s}", .{root}, 0);
    defer t.allocator.free(runtime);
    const values = [_:null]?[*:0]const u8{runtime.ptr};

    const Desktop = struct {
        is_locked: bool = false,
        waiting: ?Caller = null,
        ended: u32 = 0,
        menu: ?bool = null,
        opens: u32 = 0,

        fn from(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn locked(context: *anyopaque) bool {
            return from(context).is_locked;
        }
        fn allowed(_: *anyopaque, _: socket.SandboxCaller) bool {
            return false;
        }
        fn state(_: *anyopaque, _: std.mem.Allocator) anyerror!settings.State {
            return .{ .key_repeat_rate = 31 };
        }
        fn action(context: *anyopaque, caller: Caller, change: settings.Action) anyerror!?void {
            if (change != .query_brightness) return error.Refused;
            from(context).waiting = caller;
            return null;
        }
        fn spawn(_: *anyopaque, _: []const []const u8) anyerror!void {}
        fn openMenu(context: *anyopaque, _: ?u64, launcher: bool) anyerror!void {
            const self = from(context);
            self.menu = launcher;
            self.opens += 1;
        }
        fn gone(context: *anyopaque, _: u64) void {
            from(context).ended += 1;
        }
    };
    var desktop: Desktop = .{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    const server = try create(loop, .{ .block = .{ .slice = &values } }, "native-test", .{
        .context = &desktop,
        .desktop_events = true,
        .locked = Desktop.locked,
        .allowed = Desktop.allowed,
        .state = Desktop.state,
        .query = TestView.query,
        .action = Desktop.action,
        .spawn = Desktop.spawn,
        .open_menu = Desktop.openMenu,
        .gone = Desktop.gone,
    });
    defer server.destroy();
    const Peer = struct {
        fd: c_int,
        loop: *wl.EventLoop,
        buffer: [16 * 1024]u8 = undefined,

        fn ask(self: *@This(), line: []const u8) ![]const u8 {
            _ = c.send(self.fd, line.ptr, line.len, std.posix.MSG.NOSIGNAL);
            return self.hear();
        }
        fn hear(self: *@This()) ![]const u8 {
            for (0..4) |_| try self.loop.dispatch(0);
            const got = c.recv(self.fd, &self.buffer, self.buffer.len, std.posix.MSG.DONTWAIT);
            return if (got <= 0) "" else self.buffer[0..@intCast(got)];
        }
    };
    var peer: Peer = .{ .fd = c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0), .loop = loop };
    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..server.path.len], server.path);
    try t.expectEqual(@as(c_int, 0), std.c.connect(peer.fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un)));

    try t.expect(std.mem.indexOf(u8, try peer.ask("{\"version\":1,\"id\":2,\"command\":\"get_settings_state\"}\n"), "\"key_repeat_rate\":31") != null);
    try t.expect(std.mem.indexOf(u8, try peer.ask("{\"version\":1,\"id\":3,\"command\":\"windows\"}\n"), "sample.app") != null);
    const launcher = "{\"version\":1,\"id\":4,\"command\":\"open_launcher\"}\n";
    const start_menu = "{\"version\":1,\"id\":5,\"command\":\"open_start_menu\"}\n";
    try t.expect(std.mem.indexOf(u8, try peer.ask(launcher), "\"Ok\"") != null);
    try t.expectEqual(@as(?bool, true), desktop.menu);
    try t.expect(std.mem.indexOf(u8, try peer.ask(start_menu), "\"Ok\"") != null);
    try t.expectEqual(@as(?bool, false), desktop.menu);
    desktop.is_locked = true;
    try t.expect(std.mem.indexOf(u8, try peer.ask(launcher), "SessionLocked") != null);
    try t.expectEqual(@as(u32, 2), desktop.opens);
    desktop.is_locked = false;
    // Nobody listens yet: a change costs nothing.
    server.changed();
    try t.expect(server.note == null);
    _ = try peer.ask("{\"version\":1,\"id\":1,\"command\":\"event_stream\",\"params\":{\"events\":[\"settings_changed\"]}}\n");
    for (0..5) |_| server.changed();
    const note = try peer.hear();
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, note, "SettingsChanged"));
    try t.expect(std.mem.indexOf(u8, note, "\"locked\":false") != null);
    var event_peer: Peer = .{ .fd = c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0), .loop = loop };
    defer socket.closeFd(event_peer.fd);
    try t.expectEqual(@as(c_int, 0), std.c.connect(event_peer.fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un)));
    const initial = try event_peer.ask("{\"version\":1,\"command\":\"event_stream\"}\n");
    try t.expect(std.mem.indexOf(u8, initial, "StateSnapshot") != null);
    try t.expectEqual(@as(usize, 2), server.clients.items.len);
    desktop.is_locked = true;
    server.windowsChanged();
    desktop.is_locked = false;
    // Even if lock and unlock both happen before the event idle fires, the
    // subscriber is revoked, while the settings-only peer stays connected.
    for (0..4) |_| try loop.dispatch(0);
    try t.expectEqual(@as(usize, 1), server.clients.items.len);
    try t.expectEqualStrings("", try event_peer.hear());

    const query = "{\"version\":1,\"id\":7,\"command\":\"settings_action\",\"params\":{\"action\":{\"query_brightness\":{}}}}\n";
    try t.expectEqualStrings("", try peer.ask(query));
    server.reply(desktop.waiting.?, error.OutputSaveFailed);
    const late = try peer.hear();
    try t.expect(std.mem.indexOf(u8, late, "OutputSaveFailed") != null and std.mem.indexOf(u8, late, "7") != null);
    desktop.is_locked = true;
    try t.expect(std.mem.indexOf(u8, try peer.ask(query), "SessionLocked") != null);
    server.reply(desktop.waiting.?, {});
    try t.expect(std.mem.indexOf(u8, try peer.hear(), "SessionLocked") != null);
    // An answer for someone who left goes nowhere.
    socket.closeFd(peer.fd);
    for (0..4) |_| try loop.dispatch(0);
    try t.expectEqual(@as(u32, 2), desktop.ended);
    server.reply(desktop.waiting.?, {});
}

pub const TestView = struct {
    const sample: protocol.WindowData = .{ .id = 42, .app_id = "sample.app", .title = "Sample", .is_focused = true, .is_minimized = false, .is_maximized = false, .x = -10, .y = 0, .width = 20, .height = 15 };

    pub fn query(_: *anyopaque, arena: std.mem.Allocator, request: protocol.Request) anyerror!protocol.Response {
        if (request == .get_runtime_info) return .{ .ok = .{ .runtime_info = .{
            .wlroots_version = "none",
            .backend = "drm",
            .renderer = "gles2",
            .outputs_count = 1,
            .audio_available = false,
            .session_id = "fixture",
        } } };
        if (request == .get_text_input) return .{ .ok = .{ .text_input = .{} } };
        if (request == .get_state) return .{ .ok = .{ .state = .{
            .seq = 1,
            .session_id = "fixture",
            .windows = &.{sample},
            .outputs = &.{},
            .workspaces = &.{},
            .focused_window_id = sample.id,
            .camera = .{ .x = 0, .y = 0, .max_x = 0, .max_y = 0 },
            .shell = .{},
        } } };
        return @import("desktop_queries.zig").answer(TestView{}, arena, request);
    }
    pub fn windows(_: TestView, _: std.mem.Allocator) ![]const protocol.WindowData {
        return &.{sample};
    }
    pub fn focused(_: TestView) !?protocol.WindowData {
        return sample;
    }
    pub fn outputs(_: TestView, _: std.mem.Allocator) ![]const protocol.OutputData {
        return &.{};
    }
    pub fn workspaces(_: TestView, _: std.mem.Allocator) ![]const protocol.WorkspaceData {
        return &.{.{ .id = 1, .is_visible = false }};
    }
};

test "native read IPC desktop envelopes, access checks and queued lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var server: Server = undefined;
    server.port = test_port;
    server.inspection = null;
    server.port.test_gestures = null;
    server.port.test_dump = null;
    server.port.canvas_available = null;
    server.port.shell_action = null;
    server.port.test_capture = null;
    server.port.test_sample = null;
    server.port.test_capture_close = null;
    server.port.test_key_close = null;
    server.port.test_button_close = null;
    server.port.test_key = null;
    server.port.test_click = null;
    server.port.test_button = null;
    server.note = null;
    var locked = false;
    server.port.context = &locked;
    server.port.locked = struct {
        fn check(ptr: *anyopaque) bool {
            return @as(*bool, @ptrCast(ptr)).*;
        }
    }.check;
    server.port.allowed = struct {
        fn check(_: *anyopaque, _: socket.SandboxCaller) bool {
            return false;
        }
    }.check;
    server.port.query = TestView.query;
    server.port.desktop_events = false;
    var client: Client = .{ .id = 1, .server = &server, .fd = -1, .source = undefined, .sandbox = null };
    defer client.output.deinit(a);
    const request = "{\"version\":1,\"id\":3,\"command\":\"windows\"}";
    try client.handle(arena.allocator(), "{\"version\":1,\"id\":\"a\",\"command\":\"outputs\"}");
    try std.testing.expectEqualStrings("{\"id\":\"a\",\"Ok\":{\"Outputs\":[]}}\n", client.output.items);
    client.output.clearRetainingCapacity();
    try client.handle(arena.allocator(), "{\"version\":1,\"id\":4,\"command\":\"get_runtime_info\"}");
    try std.testing.expect(std.mem.indexOf(u8, client.output.items, "\"RuntimeInfo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, client.output.items, "\"renderer\":\"gles2\"") != null);
    client.output.clearRetainingCapacity();
    client.sandbox = .{};
    try std.testing.expectError(error.PermissionDenied, client.answer(arena.allocator(), null, .get_runtime_info));
    client.sandbox = null;
    locked = true;
    try std.testing.expectError(error.SessionLocked, client.answer(arena.allocator(), null, .get_runtime_info));
    locked = false;
    try std.testing.expectError(error.Unsupported, client.answer(arena.allocator(), null, .event_stream));
    const tree: protocol.Request = .{ .get_client_tree = .{ .id = 42 } };
    try std.testing.expectError(error.Unsupported, client.answer(arena.allocator(), null, tree));
    client.sandbox = .{};
    try std.testing.expectError(error.PermissionDenied, client.answer(arena.allocator(), null, tree));
    try client.handle(arena.allocator(), request);
    try std.testing.expectEqualStrings("{\"id\":3,\"Err\":\"PermissionDenied\"}\n", client.output.items);
    try std.testing.expectError(error.PermissionDenied, client.answer(arena.allocator(), null, .get_text_input));
    client.sandbox = null;
    try client.handle(arena.allocator(), request);
    try std.testing.expect(std.mem.indexOf(u8, client.output.items, "sample.app") != null);
    // A queued snapshot cannot drain after the peer loses its IPC grant.
    client.sandbox = .{};
    try std.testing.expectError(error.Closed, client.flush());
    client.sandbox = null;
    try client.handle(arena.allocator(), "{\"version\":1,\"command\":\"get_text_input\"}");
    try std.testing.expect(std.mem.indexOf(u8, client.output.items, "TextInput") != null and client.snapshot);
    locked = true;
    try std.testing.expectError(error.Closed, client.flush());
    try std.testing.expectError(error.SessionLocked, client.answer(arena.allocator(), null, tree));
    try std.testing.expectError(error.SessionLocked, client.answer(arena.allocator(), null, .focused_window));
    try std.testing.expectError(error.SessionLocked, client.answer(arena.allocator(), null, .get_text_input));
    var peers = [_]*Client{&client};
    server.clients = .empty;
    server.clients.items = &peers;
    server.clients.capacity = peers.len;
    server.changed();
    locked = false;
    try std.testing.expectError(error.Closed, client.flush());
}

test "native read IPC window and readiness waits own envelopes, timeout, revoke and disconnect" {
    const t = std.testing;
    const Fixture = struct {
        mapped: bool = false,
        catalog: bool = false,
        menu: bool = false,
        power: bool = false,
        launched: bool = false,
        locked: bool = false,
        generation: u64 = 1,
        ended: bool = false,

        fn motion(_: *anyopaque, _: u64, _: std.mem.Allocator, _: protocol.Action) !protocol.Response {
            return error.Unsupported;
        }
        fn launchToken(ptr: *anyopaque, caller: u64, id: ?[]const u8) !u64 {
            _ = ptr;
            if (caller != 9 or !std.mem.eql(u8, id orelse "", "sample.desktop")) return error.NoLaunch;
            return 10;
        }
        fn launchStarted(ptr: *anyopaque, caller: u64, token: u64) !bool {
            if (caller != 9 or token != 10) return error.Unavailable;
            return from(ptr).launched;
        }
        fn from(ptr: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ptr));
        }
        fn lock(ptr: *anyopaque) bool {
            return from(ptr).locked;
        }
        fn epoch(ptr: *anyopaque) !u64 {
            return from(ptr).generation;
        }
        fn matches(ptr: *anyopaque, condition: protocol.WaitCondition) bool {
            const self = from(ptr);
            return switch (condition) {
                .catalog_published => self.catalog,
                .menu_opened => self.menu,
                .menu_closed => !self.menu,
                .power_menu_opened => self.power,
                .power_menu_closed => !self.power,
                .window_mapped => self.mapped and std.mem.eql(u8, condition.window_mapped.app_id.?, "sample.app"),
                else => false,
            };
        }
        fn gone(ptr: *anyopaque, _: u64) void {
            from(ptr).ended = true;
        }
    };
    var fixture = Fixture{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = undefined;
    server.port = test_port;
    server.inspection = null;
    server.port.test_gestures = null;
    server.port.test_dump = null;
    server.port.canvas_available = null;
    server.port.shell_action = null;
    server.port.test_capture = null;
    server.port.test_sample = null;
    server.port.test_capture_close = null;
    server.port.test_key_close = null;
    server.port.test_button_close = null;
    server.port.test_key = null;
    server.port.test_click = null;
    server.port.test_button = null;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.pending = 0;
    server.frame_pending = 0;
    server.frame_ticket = 0;
    server.seq = 1;
    server.wait_note = null;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.gone = Fixture.gone;
    server.port.observer = null;
    server.port.test_motion = null;
    var pipes: [2]c_int = undefined;
    try t.expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true, .NONBLOCK = true }) == 0);
    defer socket.closeFd(pipes[1]);
    const client = try a.create(Client);
    client.* = .{ .server = &server, .id = 9, .fd = pipes[0], .sandbox = null, .source = undefined };
    client.source = try loop.addFd(*Client, client.fd, .{ .readable = true }, Client.ready, client);
    try server.clients.append(a, client);
    defer if (!fixture.ended) client.destroy();
    const params: protocol.WaitForParams = .{ .condition = .{ .window_mapped = .{ .app_id = "sample.app" } } };
    try t.expectError(error.Unsupported, Wait.begin(client, null, params));
    server.port.observer = .{ .epoch = Fixture.epoch, .matches = Fixture.matches };
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, params));
    client.sandbox = null;
    try t.expectError(error.Unsupported, Wait.begin(client, null, .{ .condition = .{ .output_frame = .{} } }));
    const catalog: protocol.WaitForParams = .{ .condition = .catalog_published };
    const opened: protocol.WaitForParams = .{ .condition = .menu_opened };
    const closed: protocol.WaitForParams = .{ .condition = .menu_closed };
    const power_opened: protocol.WaitForParams = .{ .condition = .power_menu_opened };
    const power_closed: protocol.WaitForParams = .{ .condition = .power_menu_closed };
    try t.expectError(error.Unsupported, Wait.begin(client, null, catalog));
    try t.expectError(error.Unsupported, Wait.begin(client, null, opened));
    try t.expectError(error.Unsupported, Wait.begin(client, null, power_opened));
    try t.expectError(error.Unsupported, Wait.begin(client, null, power_closed));
    server.port.test_motion = Fixture.motion;
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, catalog));
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, power_opened));
    client.sandbox = null;
    try t.expect((try Wait.begin(client, null, closed)).?.ok.wait_for.elapsed_ms == 0);
    try t.expect(try Wait.begin(client, null, catalog) == null);
    try t.expect(try Wait.begin(client, null, opened) == null);
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 2 and client.output.items.len == 0);
    fixture.catalog = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 1);
    try t.expect(std.mem.indexOf(u8, client.output.items, "catalog_published") != null);
    fixture.menu = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "menu_opened") != null);
    client.output.clearRetainingCapacity();
    try t.expect(try Wait.begin(client, null, closed) == null);
    fixture.menu = false;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "menu_closed") != null);
    client.output.clearRetainingCapacity();
    const launch: protocol.WaitForParams = .{ .condition = .{ .launch_started = .{ .desktop_id = "sample.desktop" } } };
    try t.expectError(error.Unsupported, Wait.begin(client, null, launch));
    server.port.test_motion = Fixture.motion;
    server.port.observer.?.launch_token = Fixture.launchToken;
    server.port.observer.?.launch_started = Fixture.launchStarted;
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, launch));
    client.sandbox = null;
    try t.expectError(error.NoLaunch, Wait.begin(client, null, .{ .condition = .{ .launch_started = .{ .desktop_id = "other.desktop" } } }));
    try t.expectError(error.Unsupported, Wait.begin(client, null, .{ .condition = .{ .launch_matched = .{ .desktop_id = "sample.desktop" } } }));
    try t.expect(try Wait.begin(client, null, launch) == null);
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 1 and client.output.items.len == 0);
    fixture.launched = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "launch_started") != null);
    client.output.clearRetainingCapacity();
    try t.expect((try Wait.begin(client, null, power_closed)).?.ok.wait_for.elapsed_ms == 0);
    try t.expect(try Wait.begin(client, null, power_opened) == null);
    fixture.power = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "power_menu_opened") != null);
    client.output.clearRetainingCapacity();
    try t.expect(try Wait.begin(client, null, power_closed) == null);
    fixture.power = false;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "power_menu_closed") != null);
    client.output.clearRetainingCapacity();
    // Expiry of an unmatched menu must reply, not enter the window-only
    // timeout formatter's unreachable branch.
    try t.expect(try Wait.begin(client, null, power_opened) == null);
    try client.waits[0].?.timeout();
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "Timeout: power menu not open") != null);
    client.output.clearRetainingCapacity();
    server.windowsChanged();
    try t.expect(server.wait_note == null);
    {
        var request = std.heap.ArenaAllocator.init(t.allocator);
        defer request.deinit();
        try client.handle(request.allocator(), "{\"version\":1,\"id\":\"first\",\"command\":\"wait_for\",\"params\":{\"condition\":{\"window_mapped\":{\"app_id\":\"sample.app\"}}}}");
    }
    try t.expect(client.output.items.len == 0 and server.pending == 1);
    try t.expect(try Wait.begin(client, .{ .integer = 2 }, params) == null);
    fixture.mapped = true;
    server.windowsChanged();
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0 and server.wait_note == null);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, client.output.items, "\"WaitFor\""));
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"id\":\"first\"") != null);
    try t.expect((try Wait.begin(client, null, params)).?.ok.wait_for.elapsed_ms == 0);
    client.output.clearRetainingCapacity();
    fixture.mapped = false;
    try t.expect(try Wait.begin(client, null, .{ .condition = params.condition, .timeout_ms = 5 }) == null);
    for (0..3) |_| {
        if (server.pending == 0) break;
        try loop.dispatch(100);
    }
    try t.expectEqualStrings("{\"Err\":\"Timeout: window not mapped\"}\n", client.output.items);
    client.output.clearRetainingCapacity();
    try t.expect(try Wait.begin(client, null, params) == null);
    fixture.locked = true;
    server.windowsChanged();
    fixture.locked = false;
    try t.expect(client.revoked);
    fixture.mapped = true;
    try loop.dispatch(0);
    try t.expectEqualStrings("{\"Err\":\"SessionLocked\"}\n", client.output.items);
    client.output.clearRetainingCapacity();
    fixture.mapped = false;
    try t.expect(try Wait.begin(client, null, params) == null);
    fixture.generation += 1;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expectEqualStrings("{\"Err\":\"Unavailable\"}\n", client.output.items);
    client.output.clearRetainingCapacity();
    for (0..16) |_| try t.expect(try Wait.begin(client, null, params) == null);
    try t.expect(std.mem.startsWith(u8, (try Wait.begin(client, null, params)).?.err, "Busy"));
    server.windowsChanged();
    client.destroy();
    try loop.dispatch(0);
    try t.expect(fixture.ended and server.pending == 0 and server.clients.items.len == 0 and server.wait_note == null);
}

test "native read IPC frame waits match a new presented ticket and exact output" {
    const t = std.testing;
    const Fixture = struct {
        generation: u64 = 2,
        layout: u64 = 3,
        locked: bool = false,
        wallpaper: bool = false,
        fn from(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn lock(raw: *anyopaque) bool {
            return from(raw).locked;
        }
        fn epoch(raw: *anyopaque) !u64 {
            return from(raw).generation;
        }
        fn layoutEpoch(raw: *anyopaque) !u64 {
            return from(raw).layout;
        }
        fn exists(_: *anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "A") or std.mem.eql(u8, name, "B");
        }
        fn matches(raw: *anyopaque, condition: protocol.WaitCondition) bool {
            if (condition == .wallpaper_presented) return from(raw).wallpaper;
            // A scene query must never satisfy a presentation predicate.
            return true;
        }
        fn gone(_: *anyopaque, _: u64) void {}
    };
    var fixture: Fixture = .{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = undefined;
    server.port = test_port;
    server.inspection = null;
    server.port.test_gestures = null;
    server.port.test_dump = null;
    server.port.canvas_available = null;
    server.port.shell_action = null;
    server.port.test_capture = null;
    server.port.test_sample = null;
    server.port.test_capture_close = null;
    server.port.test_key_close = null;
    server.port.test_button_close = null;
    server.port.test_key = null;
    server.port.test_click = null;
    server.port.test_button = null;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.pending = 0;
    server.frame_pending = 0;
    server.frame_ticket = 0;
    server.seq = 1;
    server.wait_note = null;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.gone = Fixture.gone;
    server.port.observer = .{ .epoch = Fixture.epoch, .matches = Fixture.matches, .frame_layout = Fixture.layoutEpoch, .output_exists = Fixture.exists };
    var pipes: [2]c_int = undefined;
    try t.expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true, .NONBLOCK = true }) == 0);
    defer socket.closeFd(pipes[1]);
    const client = try a.create(Client);
    client.* = .{ .server = &server, .id = 5, .fd = pipes[0], .sandbox = null, .source = undefined };
    client.source = try loop.addFd(*Client, client.fd, .{ .readable = true }, Client.ready, client);
    try server.clients.append(a, client);
    defer client.destroy();

    try t.expect(server.frameSubmitted() == 0);
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, Wait.beginFrame(client, null, .{}));
    client.sandbox = null;
    try t.expectError(error.UnknownOutput, Wait.beginFrame(client, null, .{ .output = "absent" }));
    try t.expect(try Wait.beginFrame(client, .{ .integer = 1 }, .{ .output = "A" }) == null);
    const old = server.frameSubmitted();
    try t.expect(old != 0);
    try t.expect(try Wait.beginFrame(client, .{ .integer = 2 }, .{ .output = "A" }) == null);
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(client.output.items.len == 0 and server.frame_pending == 2);
    server.framePresented(old, "B");
    try t.expect(client.output.items.len == 0);
    server.framePresented(old, "A"); // the newer wait must not see an old submission
    try t.expect(server.frame_pending == 1);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"id\":1") != null);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"id\":2") == null);
    const fresh = server.frameSubmitted();
    try t.expect(fresh > old);
    server.framePresented(fresh, "A");
    try t.expect(server.frame_pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"id\":2") != null);
    try t.expect(std.mem.count(u8, client.output.items, "\"WaitForFrame\"") == 2);

    // A queued successful reply must not leak after a layout replacement.
    fixture.layout += 1;
    try t.expectError(error.Closed, client.flush());
    client.output.clearRetainingCapacity();
    client.wait_epoch = null;
    client.wait_layout = null;
    try t.expect(try Wait.begin(client, null, .{ .condition = .{ .output_frame = .{} } }) == null);
    const stale = server.frameSubmitted();
    fixture.layout += 1;
    server.framePresented(stale, "A");
    try t.expectEqualStrings("{\"Err\":\"Unavailable\"}\n", client.output.items);
    client.output.clearRetainingCapacity();
    try t.expect(try Wait.beginFrame(client, null, .{ .timeout_ms = 5 }) == null);
    _ = server.frameSubmitted(); // a discarded submission has no presented receipt
    for (0..3) |_| {
        if (server.pending == 0) break;
        try loop.dispatch(100);
    }
    try t.expectEqualStrings("{\"Err\":\"Timeout: frame presentation not received\"}\n", client.output.items);
    client.output.clearRetainingCapacity();
    try t.expect(try Wait.begin(client, null, .{ .condition = .{ .output_frame = .{} } }) == null);
    server.framePresented(server.frameSubmitted(), "B");
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"condition\":\"output_frame\"") != null);
    try t.expect(server.frame_pending == 0 and server.pending == 0);
    client.output.clearRetainingCapacity();
    client.wait_epoch = null;
    client.wait_layout = null;

    const wallpaper: protocol.WaitForParams = .{ .condition = .wallpaper_presented };
    try t.expect(try Wait.begin(client, null, wallpaper) == null);
    try t.expect(server.frame_pending == 0 and server.frameSubmitted() == 0);
    const image_ticket = server.observationTicket(true);
    try t.expect(image_ticket != 0);
    server.framePresented(image_ticket, "A");
    try t.expect(server.pending == 1 and client.output.items.len == 0);
    fixture.wallpaper = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"condition\":\"wallpaper_presented\"") != null);
    fixture.layout += 1;
    try t.expectError(error.Closed, client.flush());
    client.output.clearRetainingCapacity();
    client.wait_epoch = null;
    client.wait_layout = null;
    fixture.wallpaper = false;
    try t.expect(try Wait.begin(client, null, .{ .condition = .wallpaper_presented, .timeout_ms = 5 }) == null);
    for (0..3) |_| {
        if (server.pending == 0) break;
        try loop.dispatch(100);
    }
    try t.expectEqualStrings("{\"Err\":\"Timeout: wallpaper not presented\"}\n", client.output.items);
}
