//! Unprivileged sibling of Clint, no public prompt endpoint or test modes.
const std = @import("std");
const wl = @import("wayland").server.wl;
const App = @import("secret_service/provider.zig").App;
const Ticket = @import("secret_service/local_prompt.zig").Ticket;
const link = @import("secret_service/worker_link.zig");
const channel = @import("secret_service/prompt_channel.zig");
const secure = @import("network/secure_allocator.zig").allocator;
const fd = 3;
const LoginAttempt = @import("secret_service/login_unlock_attempt.zig").Attempt;
extern "c" fn rediwm_login_relay_receive(name: [*:0]const u8, buf: [*]u8, cap: usize) c_int;

const Worker = struct {
    app: *App = undefined,
    buffer: []u8,
    stopped: bool = false,
    responding: bool = false,
    login_name: ?[:0]const u8 = null,
    login_attempt: LoginAttempt = .{},

    fn from(raw: *anyopaque) *Worker {
        return @ptrCast(@alignCast(raw));
    }
    fn quiet(raw: *anyopaque) bool {
        return !from(raw).stopped and link.quiet(fd);
    }
    fn show(raw: *anyopaque, ticket: Ticket) bool {
        link.offer(fd, ticket) catch {
            from(raw).stopped = true;
            return false;
        };
        return true;
    }
    fn hide(raw: *anyopaque) void {
        const self = from(raw);
        if (!self.responding) link.command(fd, .closed) catch {
            self.stopped = true;
        };
    }

    fn loginReady(raw: *anyopaque) void {
        const self = from(raw);
        const name = self.login_name orelse return;
        self.login_name = null;
        if (self.stopped or self.app.blocked or !link.quiet(fd)) return;
        const credential = secure.alloc(u8, 1026) catch return;
        defer {
            std.crypto.secureZero(u8, credential);
            secure.free(credential);
        }
        const n = rediwm_login_relay_receive(name.ptr, credential.ptr, credential.len);
        if (n <= 0 or n > 1024) return;
        self.app.loginUnlock(&self.login_attempt, credential[0..@intCast(n)]);
    }

    fn announceVault(self: *Worker) !void {
        try link.command(fd, if (self.app.vaultPresent()) .vault_present else .vault_absent);
    }

    fn handle(self: *Worker, data: []const u8) !void {
        const app = self.app;
        if (data.len == 1) {
            const cmd = std.enums.fromInt(link.Command, data[0]) orelse return error.BadControl;
            switch (cmd) {
                .manual => {
                    app.manual() catch return link.command(fd, .rejected);
                    if (app.ticket == null) try link.command(fd, .lock);
                },
                .rotate => app.manualRotate() catch return link.command(fd, .rejected),
                .lock => app.lock(),
                .block, .unblock => {
                    app.setBlocked(cmd == .block);
                    try link.command(fd, cmd);
                },
                else => return error.BadControl,
            }
            return;
        }
        const frame = try channel.decode(data);
        const ticket = app.ticket orelse return; // crossed timeout or cancellation
        if (!std.meta.eql(frame.ticket, ticket)) return;
        if (frame.action == .cancel) return app.cancelPrompt();
        if (!link.quiet(fd)) return app.cancelPrompt();
        self.responding = true;
        defer self.responding = false;
        app.submitWithOld(frame.password, frame.confirmation, frame.old_password) catch return link.command(fd, .rejected);
        try link.command(fd, .closed);
        try self.announceVault();
    }

    fn input(_: c_int, _: wl.EventMask, self: *Worker) c_int {
        defer std.crypto.secureZero(u8, self.buffer);
        const data = link.receive(fd, self.buffer) catch {
            self.stopped = true;
            return 0;
        };
        if (data) |bytes| self.handle(bytes) catch {
            self.stopped = true;
        };
        return 0;
    }
};

pub fn main(init: std.process.Init) !void {
    if (init.minimal.args.vector.len != 1 or std.c.geteuid() == 0 or std.c.geteuid() != std.c.getuid()) return error.InvalidSession;
    var endpoint = try @import("secret_service/lifecycle_socket.zig").Receiver.claimInherited(fd);
    defer endpoint.close();
    // The verified launcher enqueues this before spawn. No ambient launch.
    var initial: [1]u8 = undefined;
    const hello = try link.receive(fd, &initial) orelse return error.NoOwner;
    if (hello[0] != @backingInt(link.Command.start)) return error.NoOwner;
    const env = init.minimal.environ;
    const runtime = env.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntime;
    const address = env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return error.NoBus;
    const data_root = env.getPosix("XDG_DATA_HOME") orelse "";
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var worker: Worker = .{
        .buffer = try secure.alloc(u8, channel.max_frame),
        .login_name = env.getPosix("REDIWM_VAULT_LOGIN_RENDEZVOUS"),
    };
    defer secure.free(worker.buffer);
    const source = try loop.addFd(*Worker, fd, .{ .readable = true }, Worker.input, &worker);
    defer source.remove();
    const production_path = @import("secret_service/production_path.zig");
    const dir = if (data_root.len != 0)
        try production_path.open(data_root, init.io)
    else
        try production_path.openDefault(env.getPosix("HOME") orelse return error.NoHome, init.io);
    worker.app = App.create(init.io, dir, runtime, address, loop, .{
        .owner = &worker, .open = Worker.show, .close = Worker.hide, .quiet = Worker.quiet, .login_ready = Worker.loginReady,
    }) catch |err| {
        dir.close(init.io);
        return err;
    };
    defer worker.app.destroy();
    var announced = false;
    while (!worker.stopped and !worker.app.retired) {
        try loop.dispatch(-1);
        if (!announced and worker.app.named) {
            try link.command(fd, .ready);
            try worker.announceVault();
            announced = true;
        }
    }
    if (!announced and !worker.stopped) try link.command(fd, .refused);
}
