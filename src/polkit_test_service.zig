//! Noninstalled runner: isolated registration/fixture tests, or an explicit
//! --terminal for manual authentication. Production has no simulated answers.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Agent = @import("polkit/agent.zig").Agent;
const helper = @import("polkit/helper.zig");
const Terminal = @import("polkit_test_terminal.zig").Terminal;
var clint: @import("native_polkit.zig") = .{};
var stop = false;
var hold_prompt = false;
var terminal_mode = false;
var input_agent: ?*Agent = null;
var next_socket: []const u8 = "";

// Fixed fixture lives only in this noninstalled binary. The production agent
// has no environment/IPC path that can supply passwords or automatic answers.
fn simulated(_: ?*anyopaque, agent: *Agent, event: helper.Event) void {
    const line: []const u8 = switch (event) {
        .prompt_hidden, .prompt_visible => blk: {
            if (!hold_prompt) agent.respond("test-response") catch agent.cancel();
            break :blk "prompt\n";
        },
        .info => "info\n",
        .error_message => "error-message\n",
        .success => "success\n",
        .failure => "failure\n",
        .transport_error => "transport-error\n",
        .canceled => "canceled\n",
    };
    _ = std.posix.system.write(1, line.ptr, line.len);
}

fn input(_: c_int, _: wl.EventMask, _: *bool) c_int {
    var byte: [1]u8 = undefined;
    const n = std.posix.system.read(0, &byte, byte.len);
    if (n == 1) if (clint.agent) |agent| {
        switch (byte[0]) {
            'p' => clint.suspendForLoss(),
            'r' => clint.resumeAfterLoss(),
            's' => {},
            else => {
                stop = true;
                return 0;
            },
        }
        const line: []const u8 = if (clint.response != null or agent.active != null or agent.queue.items.len != 0 or agent.helper != null)
            "unexpected-work\n"
        else if (agent.suspended and agent.conversation == null)
            "paused\n"
        else if (agent.registered and !agent.suspended and agent.conversation != null and
            agent.conversation.?.owner == @as(*anyopaque, @ptrCast(&clint)))
            "bound\n"
        else
            "unbound\n";
        _ = std.posix.system.write(1, line.ptr, line.len);
        return 0;
    };
    if (n == 1 and byte[0] == 'l') {
        input_agent.?.setLocale("de_DE.UTF-8") catch {
            stop = true;
            return 0;
        };
        _ = std.posix.system.write(1, "locale\n", 7);
        return 0;
    }
    if (n == 1 and hold_prompt) {
        const agent = input_agent.?;
        switch (byte[0]) {
            'd' => agent.conn.close(),
            't', 'x', 'e' => {
                agent.configure(byte[0] != 'x', if (next_socket.len > 0) next_socket else agent.helper_socket) catch {
                    stop = true;
                    return 0;
                };
                _ = std.posix.system.write(1, "configured\n", 11);
            },
            'p' => {
                agent.pauseForLock();
                _ = std.posix.system.write(1, "paused\n", 7);
            },
            'r' => {
                agent.resumeAfterLock();
                _ = std.posix.system.write(1, "resumed\n", 8);
            },
            'a' => agent.respond("test-response") catch agent.cancel(),
            's' => {
                var buf: [80]u8 = undefined;
                const line = std.fmt.bufPrint(&buf, "state {d} {d} {d}\n", .{ agent.queue.items.len, if (agent.active) |active| active.attempt else @as(u8, 0), @intFromBool(agent.suspended) }) catch unreachable;
                _ = std.posix.system.write(1, line.ptr, line.len);
            },
            else => {
                stop = true;
            },
        }
        return 0;
    }
    stop = true;
    return 0;
}
fn state(_: ?*anyopaque, value: Agent.State) void {
    clint.registrationChanged();
    if (terminal_mode and value == .unavailable) stop = true;
    const line = switch (value) {
        .registered => "registered\n",
        .unavailable => "unavailable\n",
    };
    _ = std.posix.system.write(1, line.ptr, line.len);
}
fn interrupted(_: std.posix.SIG) callconv(.c) void {
    stop = true;
}
// Nonsecret stand-ins only. Check the entire borrowed range, including
// bytes beyond the logical editor length, before releasing the page.
fn checkResponse() !void {
    var response = try @import("polkit/response.zig").init();
    defer response.deinit();
    response.transition(false, .{ .prompt_hidden = "" });
    if (!response.hidden or response.waiting or !response.input.insert("abc")) return error.BadPrompt;
    response.transition(true, .{ .info = "" });
    if (!response.waiting or response.input.len != 0 or response.input.cursor != 0 or
        !std.mem.allEqual(u8, response.input.storage, 0)) return error.BadRestart;
    response.transition(false, .{ .prompt_visible = "" });
    if (response.hidden or response.waiting or !response.input.insert("xyz")) return error.BadRetry;
    response.transition(false, .failure);
    if (!response.ended or !response.waiting or response.revealed or
        !std.mem.allEqual(u8, response.input.storage, 0)) return error.BadFailure;
}

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    const native_fixture = args.len > 1 and std.mem.eql(u8, std.mem.span(args[1]), "--clint-host");
    if (native_fixture) {
        // Refuse before opening the bus. Never use the default helper path.
        const env = init.minimal.environ;
        const system = env.getPosix("DBUS_SYSTEM_BUS_ADDRESS") orelse return error.NotPrivate;
        const session = env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return error.NotPrivate;
        const path = env.getPosix("REDIWM_POLKIT_HELPER_SOCKET") orelse return error.NotPrivate;
        if (args.len != 2 or !std.mem.startsWith(u8, system, "unix:") or
            !std.mem.eql(u8, env.getPosix("REDIWM_FORCE_POLKIT") orelse "", "1") or
            !std.mem.eql(u8, system, session) or path.len == 0 or
            std.mem.eql(u8, path, helper.default_socket) or
            !std.mem.eql(u8, env.getPosix("XDG_SESSION_ID") orelse "", "test-session")) return error.NotPrivate;
        try checkResponse();
    }
    const display = try wl.Server.create();
    defer display.destroy();
    const agent = try Agent.create(std.heap.c_allocator, display.getEventLoop(), init.minimal.environ, null, state) orelse return;
    defer agent.destroy();
    input_agent = agent;
    // Only this fixture honors an environment override; the compositor takes
    // the socket from `[polkit] helper_socket`.
    if (init.minimal.environ.getPosix("REDIWM_POLKIT_HELPER_SOCKET")) |path| agent.helper_socket = path;
    next_socket = init.minimal.environ.getPosix("REDIWM_TEST_NEXT_HELPER_SOCKET") orelse "";
    var terminal: ?*Terminal = null;
    defer if (terminal) |tty| tty.destroy();
    defer clint.detach();
    if (native_fixture) {
        try clint.attach(agent);
    } else if (args.len > 1) {
        const mode = std.mem.span(args[1]);
        terminal_mode = std.mem.eql(u8, mode, "--terminal");
        if (terminal_mode) {
            terminal = try Terminal.create(display.getEventLoop(), agent, &stop);
            const action: std.posix.Sigaction = .{ .handler = .{ .handler = interrupted }, .mask = std.posix.sigemptyset(), .flags = 0 };
            std.posix.sigaction(.INT, &action, null);
            std.posix.sigaction(.TERM, &action, null);
        } else {
            if (!std.mem.eql(u8, mode, "--simulate") and !std.mem.eql(u8, mode, "--hold")) return error.InvalidMode;
            // Never send a fixture password to a real bus/helper by mistake.
            const system = init.minimal.environ.getPosix("DBUS_SYSTEM_BUS_ADDRESS") orelse return error.NotPrivate;
            const session = init.minimal.environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return error.NotPrivate;
            if (!std.mem.eql(u8, system, session) or std.mem.eql(u8, agent.helper_socket, helper.default_socket)) return error.NotPrivate;
            hold_prompt = std.mem.eql(u8, mode, "--hold");
            agent.conversation = .{ .event = simulated };
        }
    }
    const source = if (!terminal_mode) try display.getEventLoop().addFd(*bool, 0, .{ .readable = true }, input, &stop) else null;
    defer if (source) |s| s.remove();
    while (!stop) display.getEventLoop().dispatch(-1) catch |err| {
        if (!stop) return err;
    };
}
