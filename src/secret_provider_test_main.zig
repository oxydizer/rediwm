//! Noninstalled user-bus harness. Only fixed synthetic inputs, no real UI.
//! The provider, discovery, name claim, controller and routes are production.
const std = @import("std");
const wl = @import("wayland").server.wl;
const App = @import("secret_service/provider.zig").App;
const Mode = @import("secret_service/local_prompt.zig").Mode;
const sample = "synthetic provider test passphrase";

fn show(_: *anyopaque, _: Mode) bool {
    return true;
}
fn hide(_: *anyopaque) void {}

const Runner = struct {
    app: *App = undefined,
    done: bool = false,

    fn command(self: *Runner, cmd: u8) !void {
        const app = self.app;
        if (cmd == 'l') return app.setBlocked(true);
        if (cmd == 'r') return app.setBlocked(false);
        if (cmd == 'q') {
            self.done = true;
            return;
        }
        if (!app.state.isLocked()) return error.ExpectedLocked;
        try app.manual();
        const mode = (app.ticket orelse return error.NoPrompt).mode;
        switch (cmd) {
            'c' => app.cancelPrompt(),
            's' => {
                if (mode != .setup) return error.ExpectedSetup;
                try app.submit(sample, sample);
            },
            'u' => {
                if (mode != .unlock) return error.ExpectedUnlock;
                try app.submit(sample, "");
            },
            'w' => {
                if (mode != .unlock) return error.ExpectedUnlock;
                if (app.submit("synthetic wrong", "")) |_| return error.AcceptedWrong else |err| {
                    if (err != error.AuthenticationFailed) return err;
                }
            },
            else => return error.InvalidCommand,
        }
        if (app.ticket != null or app.controller.password.len != 0 or app.controller.confirmation.len != 0 or
            app.state.isLocked() != (cmd == 'w' or cmd == 'c')) return error.BadResult;
    }

    fn input(fd: c_int, _: wl.EventMask, self: *Runner) c_int {
        var byte: [1]u8 = undefined;
        if (std.posix.system.read(fd, &byte, 1) != 1) {
            self.done = true;
            return 0;
        }
        self.command(byte[0]) catch @panic("private provider regression");
        _ = std.posix.system.write(1, "ok\n", 3);
        return 0;
    }
};

pub fn main(init: std.process.Init) !void {
    const env = init.minimal.environ;
    const runtime = env.getPosix("XDG_RUNTIME_DIR") orelse return error.PrivateBusRequired;
    if (!std.fs.path.isAbsolute(runtime) or !std.mem.startsWith(u8, std.fs.path.basename(runtime), "rediwm-provider-test-") or
        !std.mem.eql(u8, runtime, env.getPosix("HOME") orelse "")) return error.PrivateBusRequired;
    const address = env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return error.PrivateBusRequired;
    const root = try std.Io.Dir.openDirAbsolute(init.io, runtime, .{ .iterate = true, .follow_symlinks = false });
    defer root.close(init.io);
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var runner: Runner = .{};
    const dir = try @import("secret_service/production_path.zig").openAtDataRoot(root, init.io);
    runner.app = App.create(init.io, dir, runtime, address, loop, .{ .owner = &runner, .open = show, .close = hide }) catch |err| {
        dir.close(init.io);
        return err;
    };
    defer runner.app.destroy();
    while (!runner.app.named and !runner.app.retired) try loop.dispatch(-1);
    if (!runner.app.named) {
        _ = std.posix.system.write(1, "refused\n", 8);
        return;
    }
    const source = try loop.addFd(*Runner, 0, .{ .readable = true }, Runner.input, &runner);
    defer source.remove();
    _ = std.posix.system.write(1, "ready\n", 6);
    while (!runner.done and runner.app.named) try loop.dispatch(-1);
}
