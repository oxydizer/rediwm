//! Clint's private App Secrets editor shares the direct keyboard guard with
//! Polkit. Neither the authentication agent nor a client sees these fields.
const std = @import("std");
const Host = @import("native_desktop.zig").Host;
const native = @import("c_native");
const gfx = @import("c_gfx");
const ui = @import("ui");
const wl = @import("wayland").server.wl;
const Child = @import("session/child.zig");
const Ticket = channel.Ticket;
const link = @import("secret_service/worker_link.zig");
const channel = @import("secret_service/prompt_frame.zig");
const socket = @import("secret_service/lifecycle_socket.zig");
const alloc = std.heap.c_allocator;
extern fn rediwm_secret_supervisor_spawn([*:0]const u8, [*:null]const ?[*:0]const u8, [*:null]const ?[*:0]const u8, c_int, *std.posix.pid_t) c_int;
const Mode = channel.Mode;
const Response = @import("polkit/response.zig");

pub const State = struct {
    ready: bool = false,
    child: ?*Child = null,
    endpoint: socket.Sender = .{ .fd = null },
    source: ?*wl.EventSource = null,
    ticket: ?Ticket = null,
    named: bool = false,
    exists: bool = false,
    editor: ?Response = null,
    first: ?Response = null,
    old: ?Response = null,
    old_entered: bool = false,
    confirming: bool = false,
    retry: bool = false,
    login_attempted: bool = false,
    compose: ui.compose.Compose = .{},

    fn clear(self: *State) void {
        if (self.editor) |*field| field.deinit();
        if (self.first) |*field| field.deinit();
        if (self.old) |*field| field.deinit();
        self.editor = null;
        self.first = null;
        self.old = null;
        self.old_entered = false;
        self.confirming = false;
        self.compose.reset();
    }
};

pub fn configure(self: *Host) void {
    const v = &self.vault;
    if (!v.ready) return;
    if (self.preferences == null or !self.preferences.?.secret_service_enabled) {
        if (self.verifiedLogin() and self.localLogin()) v.login_attempted = true;
        return stop(self);
    }
    if (v.child != null or !self.verifiedLogin() or !self.localLogin()) return;
    const offer_login = !v.login_attempted and !self.session_locked and self.preferences.?.secret_service_login_unlock;
    v.login_attempted = true;
    launch(self, offer_login) catch return;
    if (self.session_locked) control(self, .block);
}

fn launch(self: *Host, offer_login: bool) !void {
    const v = &self.vault;
    const dir = try std.process.executableDirPathAlloc(self.io, alloc);
    defer alloc.free(dir);
    const path = try std.fs.path.joinZ(alloc, &.{ dir, "rediwm-secret-service" });
    defer alloc.free(path);
    const args = [_:null]?[*:0]const u8{path.ptr};
    var env: [5:null]?[*:0]const u8 = @splat(null);
    var storage: [5][4200]u8 = undefined;
    var count: usize = 0;
    inline for (.{ "HOME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "XDG_DATA_HOME" }, 0..) |name, i| {
        if (self.env.getPosix(name)) |value| {
            const entry = try std.fmt.bufPrint(storage[i][0 .. storage[i].len - 1], name ++ "={s}", .{value});
            storage[i][entry.len] = 0;
            env[count] = storage[i][0..entry.len :0].ptr;
            count += 1;
        } else if (i != 3) return error.MissingSession;
    }
    if (offer_login) {
        if (self.env.getPosix("REDIWM_VAULT_LOGIN_RENDEZVOUS")) |name| {
            if (std.fmt.bufPrint(storage[4][0 .. storage[4].len - 1], "REDIWM_VAULT_LOGIN_RENDEZVOUS={s}", .{name})) |entry| {
                storage[4][entry.len] = 0;
                env[count] = storage[4][0..entry.len :0].ptr;
            } else |_| {}
        }
    }
    var pair = try socket.Pair.create();
    defer pair.close();
    const fd = pair.sender.fd.?;
    try link.command(fd, .start);
    const source = try self.loop.addFd(*Host, fd, .{ .readable = true }, input, self);
    errdefer source.remove();
    var pid: std.posix.pid_t = undefined;
    if (rediwm_secret_supervisor_spawn(path.ptr, &args, &env, pair.receiver.fd.?, &pid) != 0) return error.SpawnFailed;
    pair.receiver.close();
    v.child = Child.watch(alloc, self.loop, pid, self, exited) catch |err| {
        @import("platform").child.killAndReap(pid);
        return err;
    };
    v.source = source;
    v.endpoint = pair.sender;
    pair.sender.fd = null;
}

fn exited(raw: ?*anyopaque, _: *Child, _: ?u32) void {
    const self = Host.from(raw);
    self.vault.child = null;
    stop(self);
}

pub fn stop(self: *Host) void {
    const v = &self.vault;
    const was_named = v.named;
    v.named = false;
    v.exists = false;
    if (v.source) |source| source.remove();
    v.source = null;
    v.endpoint.close(); // EOF retires the worker. Keep the child watch for reaping.
    if (v.child) |child| child.detach();
    v.child = null;
    close(self);
    v.compose.deinit();
    v.compose = .{};
    v.retry = false;
    if (was_named and v.ready) @import("native_settings.zig").changed(self);
}

/// True only after the owned worker announces that an initialized vault exists.
pub fn rotationAvailable(self: *const Host) bool {
    return self.vault.ready and self.vault.named and self.vault.exists and !self.session_locked;
}

/// Called after Settings' focused-client input serial has been consumed.
pub fn requestRotation(self: *Host) !void {
    if (!rotationAvailable(self)) return error.Unavailable;
    if (self.vault.editor != null or self.vault.ticket != null or self.polkit.response != null) return error.Busy;
    const fd = self.vault.endpoint.fd orelse return error.Unavailable;
    link.command(fd, .rotate) catch |err| {
        stop(self);
        return err;
    };
}

pub fn control(self: *Host, cmd: link.Command) void {
    if (cmd == .lock or cmd == .block) self.vault.login_attempted = true;
    const fd = self.vault.endpoint.fd orelse return;
    if (cmd == .lock or cmd == .block) close(self);
    link.command(fd, cmd) catch stop(self);
}

fn input(fd: c_int, _: wl.EventMask, self: *Host) c_int {
    var buf: [10]u8 = undefined;
    const data = link.receive(fd, &buf) catch {
        stop(self);
        return 0;
    };
    if (data) |bytes| handle(self, bytes) catch stop(self);
    return 0;
}

fn handle(self: *Host, bytes: []const u8) !void {
    const v = &self.vault;
    if (bytes.len == 1) {
        const cmd = std.enums.fromInt(link.Command, bytes[0]) orelse return error.InvalidReply;
        switch (cmd) {
            .ready => v.named = true,
            .vault_present, .vault_absent => {
                if (!v.named) return error.InvalidReply;
                v.exists = cmd == .vault_present;
                @import("native_settings.zig").changed(self);
            },
            .block, .unblock => {},
            .refused => stop(self),
            .lock, .closed, .rejected => {
                v.retry = cmd == .rejected;
                close(self);
            },
            else => return error.InvalidReply,
        }
        return;
    }
    const ticket = try link.ticketOf(bytes);
    if (!v.named or v.ticket != null) return error.InvalidOffer;
    v.ticket = ticket;
    if (!open(self, ticket.mode)) cancel(self);
}

pub fn cancel(self: *Host) void {
    if (self.vault.editor) |*field| if (field.waiting) return control(self, .lock);
    respond(self, .cancel, "", "", "");
    close(self);
}

fn respond(self: *Host, action: channel.Action, password: []const u8, confirmation: []const u8, old_password: []const u8) void {
    const v = &self.vault;
    const ticket = v.ticket orelse return;
    const bytes = channel.encodeWithOld(ticket, action, password, confirmation, old_password) catch return stop(self);
    defer channel.free(bytes);
    link.send(v.endpoint.fd orelse return stop(self), bytes) catch stop(self);
}

fn open(raw: *anyopaque, mode: Mode) bool {
    const self = Host.from(raw);
    const v = &self.vault;
    if (self.session_locked or self.polkit.response != null or v.editor != null) return false;
    v.editor = Response.init() catch return false;
    v.editor.?.waiting = false;
    if (mode != .unlock) {
        v.first = Response.init() catch {
            v.clear();
            return false;
        };
        v.first.?.waiting = false;
    }
    if (mode == .rotate) {
        v.old = Response.init() catch {
            v.clear();
            return false;
        };
        v.old.?.waiting = false;
    }
    if (!native.desktop_polkit_begin(self.server)) {
        v.clear();
        return false;
    }
    @import("native_desktop_session.zig").retirePrivate(self);
    native.desktop_guard_changed(self.server);
    return true;
}

fn close(raw: *anyopaque) void {
    const self = Host.from(raw);
    self.vault.ticket = null;
    if (self.vault.editor == null) return;
    self.vault.clear();
    if (self.vault.ready) native.desktop_polkit_end(self.server);
}

// Called only for a registered direct keyboard's genuine KEY_U/KEY_P edge.
pub fn shortcut(raw: ?*anyopaque, keyboard: ?*anyopaque, code: u32) callconv(.c) bool {
    const self = Host.from(raw);
    if (!self.vault.named or self.session_locked) return false;
    const state: *gfx.xkb_state = @ptrCast(@alignCast(keyboard orelse return false));
    for ([_][*:0]const u8{ "Control", "Mod1", "Shift" }) |name| {
        if (gfx.xkb_state_mod_name_is_active(state, name, gfx.XKB_STATE_MODS_DEPRESSED) <= 0) return false;
    }
    control(self, switch (code) { 22 => .manual, 25 => .rotate, else => return false });
    return true;
}

pub fn current(v: *State) *Response {
    if (v.old != null and !v.old_entered) return &v.old.?;
    if (v.first != null and !v.confirming) return &v.first.?;
    return &v.editor.?;
}

pub fn enter(self: *Host) void {
    const v = &self.vault;
    if (v.old != null and !v.old_entered) {
        v.old_entered = true;
        v.compose.reset();
        return native.desktop_guard_changed(self.server);
    }
    if (v.first != null and !v.confirming) {
        v.confirming = true;
        v.compose.reset();
        return native.desktop_guard_changed(self.server);
    }
    const answer = v.editor.?.input.value();
    const password = if (v.first) |*first| first.input.value() else answer;
    const old_password = if (v.old) |*old| old.input.value() else "";
    respond(self, .submit, password, if (v.confirming) answer else "", old_password);
    // Never keep input while awaiting Argon2 or disk I/O.
    if (v.editor) |*field| {
        field.input.clear();
        field.waiting = true;
        if (v.first) |*first| first.input.clear();
        if (v.old) |*old| old.input.clear();
        v.compose.reset();
        native.desktop_guard_changed(self.server);
    }
}
