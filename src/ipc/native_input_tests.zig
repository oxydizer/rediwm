//! Client input leases, scene hit queries and screenshot replies.

const std = @import("std");
const wl = @import("wayland").server.wl;
const protocol = @import("protocol.zig");
const socket = @import("socket.zig");
const a = std.heap.c_allocator;
const drag_sequence = @import("native_drag_sequence.zig");
const Server = @import("native_server.zig");
const Caller = Server.Caller;
const Client = Server.Client;
const test_port = Server.test_port;
const Wait = Server.Wait;

test "native read IPC motion is absent by default and authorization precedes dispatch" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        calls: usize = 0,
        fn lock(context: *anyopaque) bool {
            return (@as(*@This(), @ptrCast(@alignCast(context)))).locked;
        }
        fn allowed(_: *anyopaque, _: socket.SandboxCaller) bool {
            return true;
        }
        fn available(_: *anyopaque) bool {
            return true;
        }
        fn gesture(_: *anyopaque, _: u64, _: protocol.Action) !protocol.Response {
            return error.UnexpectedDispatch;
        }
        fn close(_: *anyopaque, _: u64) void {}
        fn pointerButton(context: *anyopaque, caller: u64, args: @FieldType(protocol.Action, "pointer_button")) !protocol.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (caller != 1 or args.button != 0x110) return error.InvalidButton;
            self.calls += 1;
            return .{ .ok = .handled };
        }
        fn click(context: *anyopaque, caller: u64, button: u32) !protocol.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (caller != 1 or button != 0x110) return error.InvalidButton;
            self.calls += 1;
            return .{ .ok = .handled };
        }
        fn motion(context: *anyopaque, _: u64, _: std.mem.Allocator, action: protocol.Action) !protocol.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (action != .move_cursor and action != .move_cursor_relative and action != .focus_window and action != .close_window and action != .key_press and action != .type_text and action != .launch_app and action != .move_window_to and action != .set_window_size and action != .scroll) return error.Unsupported;
            if (action == .scroll and (action.scroll.dx != 3.25 or action.scroll.dy != -5.5 or !action.scroll.finger)) return error.InvalidDelta;
            self.calls += 1;
            return .{ .ok = .handled };
        }
        fn dump(_: *anyopaque, action: protocol.Action) !protocol.Response {
            if (action != .dump_buffer) return error.Unsupported;
            return .{ .ok = .{ .dump_buffer = .{
                .target = action.dump_buffer.target,
                .width = 8,
                .height = 4,
                .stride = 32,
                .format = "argb8888",
                .scale = 1,
                .premultiplied = true,
                .data = null,
            } } };
        }
    };
    var fixture: Fixture = .{};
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
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.test_motion = null;
    server.port.window_action = null;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const request: protocol.Request = .{ .action = .{ .move_cursor = .{ .x = 0, .y = 0 } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
    const focus: protocol.Request = .{ .action = .{ .focus_window = .{ .id = 10 } } };
    const scroll_request: protocol.Request = .{ .action = .{ .scroll = .{ .dx = 3.25, .dy = -5.5, .finger = true } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, scroll_request));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, focus));
    const close: protocol.Request = .{ .action = .{ .close_window = .{ .id = 10 } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, close));
    const move_window: protocol.Request = .{ .action = .{ .move_window_to = .{ .id = 10, .x = 20, .y = 30 } } };
    const size_window: protocol.Request = .{ .action = .{ .set_window_size = .{ .id = 10, .width = 320, .height = 240 } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, move_window));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, size_window));
    const click_request: protocol.Request = .{ .action = .{ .click = .{} } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, click_request));
    const button_request: protocol.Request = .{ .action = .{ .pointer_button = .{ .button = 0x110, .pressed = true } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, button_request));
    const named: protocol.Request = .{ .action = .{ .key_press = .{ .key = "Return" } } };
    const typing: protocol.Request = .{ .action = .{ .type_text = .{ .text = "A!" } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, named));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, typing));
    const launch_app: protocol.Request = .{ .action = .{ .launch_app = .{ .desktop_id = "fixture.desktop" } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, launch_app));
    const gestures = [_]protocol.Request{
        .{ .action = .{ .swipe = .{ .phase = .begin, .fingers = 3 } } },
        .{ .action = .{ .pinch = .{ .phase = .begin } } },
    };
    for (gestures) |gesture| try t.expectError(error.Unsupported, client.answer(t.allocator, null, gesture));
    server.port.allowed = Fixture.allowed;
    server.port.test_gestures = .{ .available = Fixture.available, .dispatch = Fixture.gesture, .close = Fixture.close };
    server.port.test_button = Fixture.pointerButton;
    server.port.test_click = Fixture.click;
    server.port.test_motion = Fixture.motion;
    client.sandbox = .{};
    for (gestures) |gesture| try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, gesture));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, focus));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, scroll_request));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, close));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, move_window));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, size_window));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, click_request));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, button_request));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, named));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, typing));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, launch_app));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, focus));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, scroll_request));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, close));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, move_window));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, size_window));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, click_request));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, button_request));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, named));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, typing));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, launch_app));
    fixture.locked = false;
    try t.expect(fixture.calls == 0);
    try t.expect((try client.answer(t.allocator, null, named)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, typing)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, launch_app)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, request)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, .{ .action = .{ .move_cursor_relative = .{ .dx = 2, .dy = -2 } } })).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, focus)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, scroll_request)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, close)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, click_request)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, button_request)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, move_window)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, size_window)).?.ok == .handled);
    try t.expect(fixture.calls == 12);
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, .{ .action = .{ .key = .{ .keycode = 1, .pressed = true } } }));
    const dump_request: protocol.Request = .{ .action = .{ .dump_buffer = .{ .target = "taskbar" } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, dump_request));
    server.port.test_dump = Fixture.dump;
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, dump_request));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, dump_request));
    fixture.locked = false;
    const dumped = try client.answer(t.allocator, null, dump_request);
    try t.expect(dumped.?.ok == .dump_buffer);
    try t.expect(dumped.?.ok.dump_buffer.data == null);
    try t.expectEqual(@as(u32, 8), dumped.?.ok.dump_buffer.width);
}

test "native read IPC private key authority uses caller identity and revokes before destruction" {
    const t = std.testing;
    const Fixture = struct {
        lease: @import("../native_test_key_lease.zig").Lease = .{},
        locked: bool = false,
        fn from(ptr: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ptr));
        }
        fn lock(ptr: *anyopaque) bool {
            return from(ptr).locked;
        }
        fn key(ptr: *anyopaque, client: u64, args: @FieldType(protocol.Action, "key")) !protocol.Response {
            try from(ptr).lease.transition(client, args.keycode, args.pressed);
            return .{ .ok = .handled };
        }
        fn close(ptr: *anyopaque, client: u64) void {
            _ = from(ptr).lease.cancel(client);
        }
    };
    var fixture: Fixture = .{};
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
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.test_key = null;
    server.port.test_click = null;
    server.port.test_button = null;
    server.port.test_key_close = null;
    server.port.test_button_close = null;
    var first: Client = .{ .id = 11, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    var second: Client = .{ .id = 12, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const press: protocol.Request = .{ .action = .{ .key = .{ .keycode = 56, .pressed = true } } };
    try t.expectError(error.Unsupported, first.answer(t.allocator, null, press));
    server.port.test_key = Fixture.key;
    server.port.test_key_close = Fixture.close;
    first.sandbox = .{};
    try t.expectError(error.PermissionDenied, first.answer(t.allocator, null, press));
    first.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, first.answer(t.allocator, null, press));
    fixture.locked = false;
    try t.expect((try first.answer(t.allocator, null, press)).?.ok == .handled);
    try t.expectError(error.Busy, second.answer(t.allocator, null, press));
    second.closePrivateActions();
    try t.expectEqual(@as(?u64, 11), fixture.lease.owner);
    first.closePrivateActions();
    try t.expectEqual(@as(?u64, null), fixture.lease.owner);
    try t.expect((try second.answer(t.allocator, null, press)).?.ok == .handled);
}

test "native read IPC private hit query denies default, sandbox, lock and stale queued layout" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        enabled: bool = true,
        generation: u64 = 1,
        calls: usize = 0,
        fn from(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn lock(context: *anyopaque) bool {
            return from(context).locked;
        }
        fn readEpoch(context: *anyopaque) !u64 {
            if (!from(context).enabled) return error.AutomationDisabled;
            return 1;
        }
        fn layout(context: *anyopaque) !u64 {
            return from(context).generation;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
        fn query(context: *anyopaque, _: std.mem.Allocator, req: protocol.Request) !protocol.Response {
            try t.expect(req == .hit_test or req == .get_widget_tree);
            from(context).calls += 1;
            if (req == .get_widget_tree) return .{ .ok = .{ .widget_tree = .{ .panel = req.get_widget_tree.panel, .widgets = &.{} } } };
            return .{ .ok = .{ .hit_test = .{ .target_type = "desktop", .local_x = 0, .local_y = 0, .layout_x = 0, .layout_y = 0 } } };
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port = test_port;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.query = Fixture.query;
    server.port.observer = null;
    var client: Client = .{ .id = 1, .server = &server, .fd = -1, .source = undefined, .sandbox = null };
    defer client.output.deinit(a);
    const request: protocol.Request = .{ .hit_test = .{ .x = 0, .y = 0 } };
    const widgets: protocol.Request = .{ .get_widget_tree = .{ .panel = "start_menu" } };
    try t.expectError(error.Unsupported, client.answer(mem, null, request));
    try t.expectError(error.Unsupported, client.answer(mem, null, widgets));
    server.port.observer = .{ .epoch = Fixture.readEpoch, .frame_layout = Fixture.layout, .matches = Fixture.matches };
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(mem, null, request));
    try t.expectError(error.PermissionDenied, client.answer(mem, null, widgets));
    client.sandbox = null;
    fixture.enabled = false;
    try t.expectError(error.AutomationDisabled, client.answer(mem, null, request));
    try t.expectError(error.AutomationDisabled, client.answer(mem, null, widgets));
    fixture.enabled = true;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(mem, null, request));
    try t.expectError(error.SessionLocked, client.answer(mem, null, widgets));
    fixture.locked = false;
    try t.expectEqual(@as(usize, 0), fixture.calls);
    try client.handle(mem, "{\"version\":1,\"command\":\"get_widget_tree\",\"params\":{\"panel\":\"start_menu\"}}");
    try t.expect(std.mem.indexOf(u8, client.output.items, "WidgetTree") != null);
    try client.handle(mem, "{\"version\":1,\"command\":\"hit_test\",\"params\":{\"x\":0,\"y\":0}}");
    try t.expect(std.mem.indexOf(u8, client.output.items, "HitTest") != null);
    fixture.generation += 1;
    try t.expectError(error.Closed, client.flush());
    try t.expectError(error.Unavailable, client.answer(mem, null, request));
    try t.expect(client.revoked);
    try t.expectEqual(@as(usize, 2), fixture.calls);
}

test "native read IPC screenshot replies fence the captured epoch and layout" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        epoch: u64 = 1,
        layout: u64 = 2,
        fn from(ptr: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ptr));
        }
        fn lock(ptr: *anyopaque) bool {
            return from(ptr).locked;
        }
        fn readEpoch(ptr: *anyopaque) !u64 {
            return from(ptr).epoch;
        }
        fn readLayout(ptr: *anyopaque) !u64 {
            return from(ptr).layout;
        }
        fn exists(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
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
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.observer = .{
        .epoch = Fixture.readEpoch,
        .matches = Fixture.matches,
        .frame_layout = Fixture.readLayout,
        .output_exists = Fixture.exists,
    };
    var pipes: [2]c_int = undefined;
    try t.expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true, .NONBLOCK = true }) == 0);
    defer socket.closeFd(pipes[0]);
    defer socket.closeFd(pipes[1]);
    var client: Client = .{ .id = 5, .server = &server, .fd = pipes[0], .sandbox = null, .source = undefined };
    client.source = try loop.addFd(*Client, client.fd, .{ .readable = true }, Client.ready, &client);
    defer client.source.remove();
    defer client.output.deinit(a);
    try server.clients.append(a, &client);
    const caller: Caller = .{ .client = 5, .request = .{ .integer = 43 } };
    const image: protocol.Response = .{ .ok = .{ .screenshot = .{
        .width = 1,
        .height = 1,
        .output_name = "A",
        .capture_mode = "output",
        .frame_seq = 9,
        .data = "AAAA",
    } } };
    server.replyCapture(caller, 1, 2, image);
    try t.expect(client.snapshot and client.wait_epoch == 1 and client.wait_layout == 2);
    try t.expect(std.mem.indexOf(u8, client.output.items, "AAAA") != null);
    fixture.layout = 3;
    try t.expect(!client.validReply()); // queued pixels cannot drain after topology changes
    client.output.clearRetainingCapacity();
    client.snapshot = false;
    client.wait_epoch = null;
    client.wait_layout = null;
    server.replyCapture(caller, 1, 2, image);
    try t.expect(std.mem.indexOf(u8, client.output.items, "CaptureUnavailable") != null);
    try t.expect(std.mem.indexOf(u8, client.output.items, "AAAA") == null);
    client.output.clearRetainingCapacity();
    fixture.locked = true;
    server.replyCapture(caller, 1, 3, image);
    try t.expect(std.mem.indexOf(u8, client.output.items, "SessionLocked") != null);
    client.output.clearRetainingCapacity();
    fixture.locked = false;
    const sample: protocol.Response = .{ .ok = .{ .sample_pixels = .{
        .output = "A",
        .x = 0,
        .y = 0,
        .width = 1,
        .height = 1,
        .pixels = &.{0xff123456},
        .gpu_readback = false,
    } } };
    server.replyCapture(caller, 1, 3, sample);
    try t.expect(client.snapshot and client.wait_epoch == 1 and client.wait_layout == 3);
    try t.expect(std.mem.indexOf(u8, client.output.items, "SamplePixels") != null);
    fixture.epoch += 1;
    try t.expect(!client.validReply());
    client.output.clearRetainingCapacity();
    client.snapshot = false;
    client.wait_epoch = null;
    client.wait_layout = null;
    server.replyCapture(caller, 1, 3, sample);
    try t.expect(std.mem.indexOf(u8, client.output.items, "CaptureUnavailable") != null);
    try t.expect(std.mem.indexOf(u8, client.output.items, "SamplePixels") == null);
}

test "native private drag runs separated event-loop steps and retires its owner on lock" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        held: bool = false,
        count: usize = 0,
        cancels: usize = 0,
        ended: bool = false,
        fn from(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn lock(raw: *anyopaque) bool {
            return from(raw).locked;
        }
        fn prepare(raw: *anyopaque, caller: u64, args: @FieldType(protocol.Action, "drag")) !drag_sequence.Plan {
            if (caller != 7 or from(raw).held) return error.Busy;
            if (args.from_x < 0) return error.InvalidCoordinates;
            return .{ .start = .{ .x = 0, .y = 0 }, .end = .{ .x = 25, .y = 13 }, .button = args.button, .epoch = 1, .layout = 1 };
        }
        fn step(raw: *anyopaque, caller: u64, plan: drag_sequence.Plan, index: u8) !void {
            const self = from(raw);
            try t.expectEqual(@as(u64, 7), caller);
            try t.expectEqual(@as(u32, 0x110), plan.button);
            if (index == 0) {
                try t.expect(!self.held);
                self.held = true;
                self.count = 0;
            }
            try t.expect(self.held);
            try t.expectEqual(self.count, @as(usize, index));
            self.count += 1;
            if (index == drag_sequence.release) self.held = false;
        }
        fn cancel(raw: *anyopaque, caller: u64) void {
            const self = from(raw);
            if (caller == 7) {
                self.held = false;
                self.cancels += 1;
            }
        }
        fn gone(raw: *anyopaque, _: u64) void {
            from(raw).ended = true;
        }
    };
    var fixture: Fixture = .{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = undefined;
    server.port = test_port;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.pending = 0;
    server.frame_pending = 0;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.gone = Fixture.gone;
    server.port.test_drag = null;
    server.port.test_capture_close = null;
    server.port.test_button_close = null;
    server.port.test_key_close = null;
    var pipes: [2]c_int = undefined;
    try t.expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true, .NONBLOCK = true }) == 0);
    defer socket.closeFd(pipes[1]);
    const client = try a.create(Client);
    client.* = .{ .id = 7, .server = &server, .fd = pipes[0], .sandbox = null, .source = undefined };
    client.source = try loop.addFd(*Client, client.fd, .{ .readable = true }, Client.ready, client);
    try server.clients.append(a, client);
    defer if (!fixture.ended) client.destroy();

    const request: protocol.Request = .{ .action = .{ .drag = .{ .from_x = 0, .from_y = 0, .to_x = 25, .to_y = 13 } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
    server.port.test_drag = .{ .prepare = Fixture.prepare, .step = Fixture.step, .cancel = Fixture.cancel };
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
    fixture.locked = false;
    var invalid = request;
    invalid.action.drag.from_x = -1;
    try t.expectError(error.InvalidCoordinates, client.answer(t.allocator, null, invalid));
    try t.expect(fixture.count == 0 and !fixture.held);
    try t.expect(try client.answer(t.allocator, .{ .integer = 8 }, request) == null);
    try t.expect(fixture.count == 1 and fixture.held and client.output.items.len == 0);
    try t.expectError(error.Busy, client.answer(t.allocator, null, request));
    // Each actual Wayland event-loop timeout advances at most one move.
    for (0..20) |_| {
        if (client.drag == null) break;
        const previous = fixture.count;
        try loop.dispatch(100);
        try t.expect(fixture.count <= previous + 1);
    }
    try t.expect(client.drag == null and fixture.count == 12 and !fixture.held and fixture.cancels == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "\"id\":8") != null);
    client.output.clearRetainingCapacity();
    try t.expect(try client.answer(t.allocator, null, request) == null);
    fixture.locked = true;
    try loop.dispatch(100);
    try t.expect(client.drag == null and !fixture.held and fixture.cancels == 1);
    try t.expect(std.mem.indexOf(u8, client.output.items, "SessionLocked") != null);
    fixture.locked = false;
    client.output.clearRetainingCapacity();
    try t.expect(try client.answer(t.allocator, null, request) == null);
    client.destroy();
    try t.expect(fixture.ended and !fixture.held and fixture.cancels == 2);
    try loop.dispatch(0);
}

test "private widget wait owns its request and does not fake readiness" {
    const t = std.testing;
    const Fixture = struct {
        ready: bool = false,
        layout: u64 = 1,
        ended: bool = false,
        fn from(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn lock(_: *anyopaque) bool {
            return false;
        }
        fn epoch(_: *anyopaque) !u64 {
            return 3;
        }
        fn generation(raw: *anyopaque) !u64 {
            return from(raw).layout;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
        fn motion(_: *anyopaque, _: u64, _: std.mem.Allocator, _: protocol.Action) !protocol.Response {
            return error.Unsupported;
        }
        fn widget(raw: *anyopaque, condition: protocol.WaitCondition) !bool {
            if (condition != .widget_state) return error.Unsupported;
            const args = condition.widget_state;
            if (!std.mem.eql(u8, args.path, "start_menu/item")) return error.Unsupported;
            try t.expectEqualStrings("label", args.field);
            try t.expectEqualStrings("ready", args.equals.string);
            return from(raw).ready;
        }
        fn gone(raw: *anyopaque, _: u64) void {
            from(raw).ended = true;
        }
    };
    var fixture: Fixture = .{};
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var server: Server = undefined;
    server.port = test_port;
    server.loop = loop;
    server.clients = .empty;
    defer server.clients.deinit(a);
    server.pending = 0;
    server.frame_pending = 0;
    server.wait_note = null;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.gone = Fixture.gone;
    server.port.test_motion = null;
    server.port.test_capture_close = null;
    server.port.test_button_close = null;
    server.port.test_key_close = null;
    server.port.observer = .{ .epoch = Fixture.epoch, .frame_layout = Fixture.generation, .matches = Fixture.matches, .widget_wait = Fixture.widget };
    var pipes: [2]c_int = undefined;
    try t.expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true, .NONBLOCK = true }) == 0);
    defer socket.closeFd(pipes[1]);
    const client = try a.create(Client);
    client.* = .{ .server = &server, .id = 7, .fd = pipes[0], .sandbox = null, .source = undefined };
    client.source = try loop.addFd(*Client, client.fd, .{ .readable = true }, Client.ready, client);
    try server.clients.append(a, client);
    defer if (!fixture.ended) client.destroy();

    var path = "start_menu/item".*;
    var field = "label".*;
    var equals = "ready".*;
    const params: protocol.WaitForParams = .{ .condition = .{ .widget_state = .{ .path = &path, .field = &field, .equals = .{ .string = &equals } } } };
    try t.expectError(error.Unsupported, Wait.begin(client, null, params));
    server.port.test_motion = Fixture.motion;
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, Wait.begin(client, null, params));
    client.sandbox = null;
    try t.expectError(error.Unsupported, Wait.begin(client, null, .{ .condition = .{ .widget_present = .{ .path = "window/5" } } }));
    try t.expect(try Wait.begin(client, .{ .integer = 9 }, params) == null);
    try t.expectError(error.Busy, Wait.begin(client, null, params));
    @memset(&path, 'x');
    @memset(&field, 'x');
    @memset(&equals, 'x');
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 1 and client.output.items.len == 0);
    fixture.ready = true;
    server.windowsChanged();
    try loop.dispatch(0);
    try t.expect(server.pending == 0);
    try t.expect(std.mem.indexOf(u8, client.output.items, "widget_state") != null);
    // A changed output layout revokes even an already queued response.
    fixture.layout += 1;
    try t.expect(!client.validReply());
}
