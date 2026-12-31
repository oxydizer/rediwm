//! Semantic actions and private adapter permissions.

const std = @import("std");
const protocol = @import("protocol.zig");
const socket = @import("socket.zig");
const a = std.heap.c_allocator;
const Server = @import("native_server.zig");
const Caller = Server.Caller;
const Client = Server.Client;
const test_port = Server.test_port;

test "native read IPC semantic window actions authorize ordinary callers without simulated input" {
    const t = std.testing;
    const Fixture = struct {
        calls: usize = 0,
        lock: bool = false,
        grant: bool = false,
        fn from(ptr: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ptr));
        }
        fn locked(ptr: *anyopaque) bool {
            return from(ptr).lock;
        }
        fn allowed(ptr: *anyopaque, _: socket.SandboxCaller) bool {
            return from(ptr).grant;
        }
        fn action(ptr: *anyopaque, _: std.mem.Allocator, _: protocol.Action) !protocol.Response {
            from(ptr).calls += 1;
            return .{ .ok = .handled };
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
    server.port.context = &fixture;
    server.port.locked = Fixture.locked;
    server.port.allowed = Fixture.allowed;
    server.port.test_motion = null;
    server.port.window_action = Fixture.action;
    server.port.window_zoom_available = null;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const actions = [_]protocol.Action{
        .{ .focus_window = .{ .id = 7 } },              .{ .close_window = .{ .id = 7 } },
        .{ .maximize_window = .{ .id = 7 } },           .{ .minimize_window = .{ .id = 7 } },
        .{ .restore_window = .{ .id = 7 } },            .{ .fullscreen_window = .{ .id = 7 } },
        .{ .switch_workspace = .{ .workspace = 2 } },   .{ .move_to_workspace = .{ .id = 7, .workspace = 2 } },
        .{ .tab_group_join = .{ .id = 7, .into = 8 } }, .{ .tab_group_leave = .{ .id = 7 } },
        .undo,                                          .{ .set_window_zoom = .{ .id = 7, .percent = 70 } },
    };
    for (actions) |action| {
        const request: protocol.Request = .{ .action = action };
        fixture.lock = true;
        try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
        fixture.lock = false;
        client.sandbox = .{};
        try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
        fixture.grant = true;
        try t.expect((try client.answer(t.allocator, null, request)).?.ok == .handled);
        fixture.grant = false;
        try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
        client.sandbox = null;
        try t.expect((try client.answer(t.allocator, null, request)).?.ok == .handled);
    }
    try t.expectEqual(actions.len * 2, fixture.calls);
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, .{ .action = .{ .move_cursor = .{ .x = 1, .y = 2 } } }));
}

test "native read IPC desktop service queries and mutations require the lock and sandbox gates" {
    const t = std.testing;
    const Fixture = struct {
        count: usize = 0,
        lock: bool = false,
        grant: bool = false,
        fn from(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn locked(context: *anyopaque) bool {
            return from(context).lock;
        }
        fn allowed(context: *anyopaque, _: socket.SandboxCaller) bool {
            return from(context).grant;
        }
        fn query(context: *anyopaque, _: std.mem.Allocator, _: protocol.Request) !protocol.Response {
            from(context).count += 1;
            return .{ .ok = .handled };
        }
        fn action(context: *anyopaque, _: std.mem.Allocator, _: protocol.Action) !protocol.Response {
            from(context).count += 1;
            return .{ .ok = .handled };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port = test_port;
    server.inspection = null;
    server.port.test_gestures = null;
    server.port.test_dump = null;
    server.port.canvas_available = null;
    server.port.context = &fixture;
    server.port.locked = Fixture.locked;
    server.port.allowed = Fixture.allowed;
    server.port.query = Fixture.query;
    server.port.service_query = Fixture.query;
    server.port.service_action = Fixture.action;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const requests = [_]protocol.Request{
        .theme_list,
        .get_touchscreens,
        .get_wallpaper,
        .get_sounds,
        .{ .action = .{ .set_master_volume = .{ .volume = 0.3 } } },
        .{ .action = .toggle_mute },
        .{ .action = .{ .set_app_volume = .{ .index = 1, .volume = 0.3 } } },
        .{ .action = .{ .set_app_mute = .{ .index = 1, .muted = true } } },
        .{ .action = .{ .dismiss_notification = .{ .id = 1 } } },
        .{ .action = .{ .invoke_notification_action = .{ .id = 1, .action_key = "open" } } },
        .{ .action = .{ .set_dnd = .{ .enabled = true } } },
        .{ .action = .clear_notifications },
        .{ .action = .{ .play_sound = .{ .event = "bell" } } },
        .{ .action = .stop_all_capture },
    };
    for (requests, 0..) |request, i| {
        client.snapshot = false;
        fixture.lock = true;
        try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
        fixture.lock = false;
        client.sandbox = .{};
        try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
        fixture.grant = true;
        try t.expect((try client.answer(t.allocator, null, request)).?.ok == .handled);
        try t.expectEqual(i < 4, client.snapshot);
        fixture.grant = false;
        client.sandbox = null;
        try t.expect((try client.answer(t.allocator, null, request)).?.ok == .handled);
    }
    try t.expectEqual(requests.len * 2, fixture.count);
    server.port.service_query = null;
    server.port.service_action = null;
    for (requests) |request| try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
}

test "native read IPC reload config is asynchronous and uses the caller" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Fixture = struct {
        locked: bool = false,
        caller: ?Caller = null,
        fn from(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn lockedFn(context: *anyopaque) bool {
            return from(context).locked;
        }
        fn allowed(_: *anyopaque, _: socket.SandboxCaller) bool {
            return false;
        }
        fn reload(context: *anyopaque, caller: Caller) !void {
            from(context).caller = caller;
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port = test_port;
    server.port = .{
        .context = &fixture,
        .locked = Fixture.lockedFn,
        .allowed = Fixture.allowed,
        .query = undefined,
        .state = undefined,
        .action = undefined,
        .spawn = undefined,
        .open_menu = undefined,
        .gone = undefined,
        .reload_config = Fixture.reload,
    };
    var client: Client = .{ .id = 12, .fd = -1, .source = undefined, .sandbox = null, .server = &server };
    defer client.output.deinit(a);
    const command = "{\"version\":1,\"id\":\"reload\",\"command\":\"reload_config\"}";
    try client.handle(arena.allocator(), command);
    try t.expectEqual(@as(usize, 0), client.output.items.len);
    try t.expectEqual(@as(u64, 12), fixture.caller.?.client);
    try t.expectEqualStrings("reload", fixture.caller.?.request.?.string);
    fixture.caller = null;
    fixture.locked = true;
    try client.handle(arena.allocator(), command);
    try t.expectEqualStrings("{\"id\":\"reload\",\"Err\":\"SessionLocked\"}\n", client.output.items);
    try t.expect(fixture.caller == null);
    fixture.locked = false;
    client.sandbox = .{};
    client.output.clearRetainingCapacity();
    try client.handle(arena.allocator(), command);
    try t.expectEqualStrings("{\"id\":\"reload\",\"Err\":\"PermissionDenied\"}\n", client.output.items);
    try t.expect(fixture.caller == null);
}

test "native read IPC Settings actions require a private adapter before dispatch" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        open: usize = 0,
        close: usize = 0,
        appearance: usize = 0,
        power: usize = 0,
        shell_close: usize = 0,

        fn lock(context: *anyopaque) bool {
            return (@as(*@This(), @ptrCast(@alignCast(context)))).locked;
        }
        fn shell(context: *anyopaque, caller: u64, _: std.mem.Allocator, action: protocol.Action) !protocol.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            try t.expectEqual(@as(u64, 1), caller);
            switch (action) {
                .open_power_menu => self.power += 1,
                .close_panel => |args| {
                    try t.expect(std.mem.eql(u8, args.panel, "start_menu") or std.mem.eql(u8, args.panel, "power_menu"));
                    self.shell_close += 1;
                },
                else => return error.Unsupported,
            }
            return .{ .ok = .handled };
        }
        fn panel(context: *anyopaque, action: protocol.Action) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (action) {
                .open_appearance => self.appearance += 1,
                .open_control_center => |args| {
                    try t.expectEqual(@as(?protocol.SettingsPage, .input), args.page);
                    self.open += 1;
                },
                .close_panel => |args| {
                    try t.expectEqualStrings("control_center", args.panel);
                    self.close += 1;
                },
                else => return error.Unsupported,
            }
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port = test_port;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.shell_action = null;
    server.port.test_settings_panel = null;
    server.port.test_motion = null;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const open: protocol.Request = .{ .action = .{ .open_control_center = .{ .page = .input } } };
    const close: protocol.Request = .{ .action = .{ .close_panel = .{ .panel = "control_center" } } };
    const appearance: protocol.Request = .{ .action = .open_appearance };
    const power: protocol.Request = .{ .action = .open_power_menu };
    const close_start: protocol.Request = .{ .action = .{ .close_panel = .{ .panel = "start_menu" } } };
    const close_power: protocol.Request = .{ .action = .{ .close_panel = .{ .panel = "power_menu" } } };
    for ([_]protocol.Request{ appearance, power, close_start, close_power }) |request|
        try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, open));
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, close));
    server.port.test_settings_panel = Fixture.panel;
    server.port.test_motion = Fixture.shell;
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, open));
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, close));
    for ([_]protocol.Request{ appearance, power, close_start, close_power }) |request|
        try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, open));
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, close));
    for ([_]protocol.Request{ appearance, power, close_start, close_power }) |request|
        try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
    fixture.locked = false;
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, .{ .action = .{ .close_panel = .{ .panel = "unknown" } } }));
    try t.expect(fixture.open == 0 and fixture.close == 0);
    try t.expect((try client.answer(t.allocator, null, open)).?.ok == .handled);
    try t.expect((try client.answer(t.allocator, null, close)).?.ok == .handled);
    try t.expect(fixture.open == 1 and fixture.close == 1);
    try t.expect(fixture.appearance == 0 and fixture.power == 0 and fixture.shell_close == 0);
    for ([_]protocol.Request{ appearance, power, close_start, close_power }) |request|
        try t.expect((try client.answer(t.allocator, null, request)).?.ok == .handled);
    try t.expect(fixture.appearance == 1 and fixture.power == 1 and fixture.shell_close == 2);
}

test "native input state query requires a private observer and reports only requesting caller" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        generation: u64 = 1,
        calls: usize = 0,
        fn self(context: *anyopaque) *@This() {
            return @ptrCast(@alignCast(context));
        }
        fn lock(context: *anyopaque) bool {
            return self(context).locked;
        }
        fn epoch(context: *anyopaque) !u64 {
            return self(context).generation;
        }
        fn layout(_: *anyopaque) !u64 {
            return 91;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
        fn read(context: *anyopaque, caller: u64, _: std.mem.Allocator) !protocol.Response {
            self(context).calls += 1;
            return .{ .ok = .{ .input_state = .{
                .pointer_x = -10.25,
                .pointer_y = 20.5,
                .held_buttons = if (caller == 7) &.{0x110} else &.{},
                .held_keys = if (caller == 7) &.{30} else &.{},
                .cursor_mode = "passthrough",
            } } };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port = test_port;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.observer = null;
    server.port.test_input_state = null;
    var first: Client = .{ .id = 7, .server = &server, .fd = -1, .source = undefined, .sandbox = null };
    var second: Client = .{ .id = 8, .server = &server, .fd = -1, .source = undefined, .sandbox = null };
    try t.expectError(error.Unsupported, first.answer(t.allocator, null, .get_input_state));
    server.port.test_input_state = Fixture.read;
    try t.expectError(error.Unsupported, first.answer(t.allocator, null, .get_input_state));
    server.port.observer = .{ .epoch = Fixture.epoch, .matches = Fixture.matches, .frame_layout = Fixture.layout };
    first.sandbox = .{};
    try t.expectError(error.PermissionDenied, first.answer(t.allocator, null, .get_input_state));
    first.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, first.answer(t.allocator, null, .get_input_state));
    fixture.locked = false;
    try t.expectEqual(@as(usize, 0), fixture.calls);
    const own = (try first.answer(t.allocator, null, .get_input_state)).?.ok.input_state;
    try t.expectEqual(@as(f64, -10.25), own.pointer_x);
    try t.expectEqualSlices(u32, &.{30}, own.held_keys);
    try t.expectEqualSlices(u32, &.{0x110}, own.held_buttons);
    const other = (try second.answer(t.allocator, null, .get_input_state)).?.ok.input_state;
    try t.expect(other.held_keys.len == 0 and other.held_buttons.len == 0);
    try t.expectEqual(@as(usize, 2), fixture.calls);
    fixture.generation += 1;
    try t.expectError(error.Unavailable, first.answer(t.allocator, null, .get_input_state));
    try t.expectEqual(@as(usize, 2), fixture.calls);
}

test "native pixel sampling is absent by default and private replies are epoch scoped" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        generation: u64 = 1,
        calls: usize = 0,
        fn from(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn lock(raw: *anyopaque) bool {
            return from(raw).locked;
        }
        fn epoch(raw: *anyopaque) !u64 {
            return from(raw).generation;
        }
        fn layout(_: *anyopaque) !u64 {
            return 2;
        }
        fn matches(_: *anyopaque, _: protocol.WaitCondition) bool {
            return false;
        }
        fn sample(raw: *anyopaque, _: std.mem.Allocator, args: protocol.SamplePixelsParams) !protocol.Response {
            from(raw).calls += 1;
            return .{ .ok = .{ .sample_pixels = .{
                .output = "NATIVE-1",
                .x = args.x,
                .y = args.y,
                .width = 1,
                .height = 1,
                .pixels = &.{0xff123456},
                .gpu_readback = false,
            } } };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port = test_port;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.observer = null;
    server.port.test_sample = null;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const request: protocol.Request = .{ .action = .{ .sample_pixels = .{ .x = 1, .y = 2 } } };
    try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
    server.port.test_sample = Fixture.sample;
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    server.port.observer = .{ .epoch = Fixture.epoch, .frame_layout = Fixture.layout, .matches = Fixture.matches };
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
    fixture.locked = false;
    try t.expectEqual(@as(usize, 0), fixture.calls);
    const response = (try client.answer(t.allocator, null, request)).?;
    try t.expectEqual(@as(u32, 0xff123456), response.ok.sample_pixels.pixels[0]);
    try t.expect(!response.ok.sample_pixels.gpu_readback);
    try t.expect(client.validReply());
    fixture.generation += 1;
    try t.expect(!client.validReply());
    try t.expectError(error.Unavailable, client.answer(t.allocator, null, request));
    try t.expectEqual(@as(usize, 1), fixture.calls);
}

test "native notification observation uses private route before querying model" {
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
        fn epoch(context: *anyopaque) !u64 {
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
            try t.expect(req == .get_notifications);
            from(context).calls += 1;
            return .{ .ok = .{ .notifications = .{} } };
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
    try t.expectError(error.Unsupported, client.answer(mem, null, .get_notifications));
    server.port.observer = .{ .epoch = Fixture.epoch, .frame_layout = Fixture.layout, .matches = Fixture.matches };
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(mem, null, .get_notifications));
    client.sandbox = null;
    fixture.enabled = false;
    try t.expectError(error.AutomationDisabled, client.answer(mem, null, .get_notifications));
    fixture.enabled = true;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(mem, null, .get_notifications));
    fixture.locked = false;
    try t.expectEqual(@as(usize, 0), fixture.calls);
    try client.handle(mem, "{\"version\":1,\"command\":\"get_notifications\",\"params\":{}}");
    try t.expect(std.mem.indexOf(u8, client.output.items, "Notifications") != null);
    fixture.generation += 1;
    try t.expectError(error.Closed, client.flush());
    try t.expectEqual(@as(usize, 1), fixture.calls);
}

test "private window and workspace actions are gated before native WM dispatch" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        calls: usize = 0,
        fn lock(raw: *anyopaque) bool {
            return (@as(*@This(), @ptrCast(@alignCast(raw)))).locked;
        }
        fn motion(raw: *anyopaque, _: u64, _: std.mem.Allocator, action: protocol.Action) !protocol.Response {
            switch (action) {
                .minimize_window, .restore_window, .maximize_window, .fullscreen_window, .switch_workspace, .move_to_workspace, .set_workspace_layout, .tiling_action, .set_desktop_mode, .set_window_gap => {},
                else => return error.Unsupported,
            }
            (@as(*@This(), @ptrCast(@alignCast(raw)))).calls += 1;
            return .{ .ok = .handled };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port = test_port;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.test_motion = null;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    const requests = [_]protocol.Request{
        .{ .action = .{ .minimize_window = .{ .id = 1 } } },
        .{ .action = .{ .restore_window = .{ .id = 1 } } },
        .{ .action = .{ .maximize_window = .{ .id = 1 } } },
        .{ .action = .{ .fullscreen_window = .{ .id = 1 } } },
        .{ .action = .{ .switch_workspace = .{ .workspace = 2 } } },
        .{ .action = .{ .move_to_workspace = .{ .id = 1, .workspace = 2 } } },
        .{ .action = .{ .set_workspace_layout = .{ .workspace = 2, .layout = .floating } } },
        .{ .action = .{ .tiling_action = .{ .id = 1, .action = .toggle_floating } } },
        .{ .action = .{ .set_desktop_mode = .{ .mode = .tiling, .persist = false } } },
        .{ .action = .{ .set_window_gap = .{ .gap = 12, .persist = false } } },
    };
    for (requests) |request| try t.expectError(error.Unsupported, client.answer(t.allocator, null, request));
    server.port.test_motion = Fixture.motion;
    client.sandbox = .{};
    for (requests) |request| try t.expectError(error.PermissionDenied, client.answer(t.allocator, null, request));
    client.sandbox = null;
    fixture.locked = true;
    for (requests) |request| try t.expectError(error.SessionLocked, client.answer(t.allocator, null, request));
    fixture.locked = false;
    try t.expectEqual(@as(usize, 0), fixture.calls);
    for (requests) |request| try t.expect((try client.answer(t.allocator, null, request)).?.ok == .handled);
    try t.expectEqual(@as(usize, requests.len), fixture.calls);
}

test "native read IPC audio state uses shared reply and fences queued metadata" {
    const t = std.testing;
    const Fixture = struct {
        locked: bool = false,
        available: bool = false,
        calls: usize = 0,
        fn lock(context: *anyopaque) bool {
            return (@as(*@This(), @ptrCast(@alignCast(context)))).locked;
        }
        fn allowed(_: *anyopaque, _: socket.SandboxCaller) bool {
            return false;
        }
        fn query(context: *anyopaque, _: std.mem.Allocator, request: protocol.Request) !protocol.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            try t.expect(request == .action and request.action == .get_audio_state);
            self.calls += 1;
            if (!self.available) return error.Unsupported;
            return .{ .ok = .{ .audio_state = .{
                .master_volume = 0.5,
                .master_muted = true,
                .default_sink = "fixture",
                .streams = &.{},
            } } };
        }
    };
    var fixture: Fixture = .{};
    var server: Server = undefined;
    server.port = test_port;
    server.port.context = &fixture;
    server.port.locked = Fixture.lock;
    server.port.allowed = Fixture.allowed;
    server.port.query = Fixture.query;
    var client: Client = .{ .id = 1, .server = &server, .source = undefined, .fd = -1, .sandbox = null };
    defer client.output.deinit(a);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const request: protocol.Request = .{ .action = .get_audio_state };
    try t.expectError(error.Unsupported, client.answer(arena.allocator(), null, request));
    fixture.available = true;
    try client.handle(arena.allocator(), "{\"version\":1,\"id\":5,\"command\":\"get_audio_state\"}");
    try t.expectEqualStrings("{\"id\":5,\"Ok\":{\"AudioState\":{\"master_volume\":0.5,\"master_muted\":true,\"default_sink\":\"fixture\",\"streams\":[]}}}\n", client.output.items);
    try t.expect(client.snapshot);
    client.sandbox = .{};
    try t.expectError(error.PermissionDenied, client.answer(arena.allocator(), null, request));
    client.sandbox = null;
    fixture.locked = true;
    try t.expectError(error.SessionLocked, client.answer(arena.allocator(), null, request));
    try t.expectError(error.Closed, client.flush());
    try t.expectEqual(@as(usize, 2), fixture.calls);
}
