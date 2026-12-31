//! Clint's private App Secrets editor shares the direct keyboard guard with
//! Polkit. Neither the authentication agent nor a client sees these fields.
const std = @import("std");
const Host = @import("native_desktop.zig").Host;
const native = @import("c_native");
const gfx = @import("c_gfx");
const ui = @import("ui");
const Provider = @import("secret_service/provider.zig").App;
const Mode = @import("secret_service/local_prompt.zig").Mode;
const Response = @import("polkit/response.zig");

pub const State = struct {
    ready: bool = false,
    app: ?*Provider = null,
    editor: ?Response = null,
    first: ?Response = null,
    confirming: bool = false,
    retry: bool = false,
    compose: ui.compose.Compose = .{},

    fn clear(self: *State) void {
        if (self.editor) |*field| field.deinit();
        if (self.first) |*field| field.deinit();
        self.editor = null;
        self.first = null;
        self.confirming = false;
        self.compose.reset();
    }
};

pub fn configure(self: *Host) void {
    const v = &self.vault;
    if (!v.ready) return;
    if (self.preferences == null or !self.preferences.?.secret_service_enabled) return stop(self);
    if (v.app != null or !self.verifiedLogin() or !self.localLogin()) return;
    const runtime = self.env.getPosix("XDG_RUNTIME_DIR") orelse return;
    const address = self.env.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return;
    var path: [4096]u8 = undefined;
    const root = self.env.getPosix("XDG_DATA_HOME") orelse
        (std.fmt.bufPrintZ(&path, "{s}/.local/share", .{self.env.getPosix("HOME") orelse return}) catch return);
    const dir = @import("secret_service/production_path.zig").open(root, self.io) catch return;
    v.app = Provider.create(self.io, dir, runtime, address, self.loop, .{ .owner = self, .open = open, .close = close }) catch {
        dir.close(self.io);
        return;
    };
    v.app.?.setBlocked(self.session_locked);
}

pub fn stop(self: *Host) void {
    const v = &self.vault;
    if (v.app) |app| app.destroy();
    v.app = null;
    v.compose.deinit();
    v.compose = .{};
    v.retry = false;
}

fn open(raw: *anyopaque, mode: Mode) bool {
    const self = Host.from(raw);
    const v = &self.vault;
    if (self.session_locked or self.polkit.response != null or v.editor != null) return false;
    v.editor = Response.init() catch return false;
    v.editor.?.waiting = false;
    if (mode == .setup) {
        v.first = Response.init() catch {
            v.clear();
            return false;
        };
        v.first.?.waiting = false;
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
    self.vault.clear();
    if (self.vault.ready) native.desktop_polkit_end(self.server);
}

// Called only for a registered libinput keyboard's genuine KEY_U edge.
pub fn shortcut(raw: ?*anyopaque, keyboard: ?*anyopaque) callconv(.c) bool {
    const self = Host.from(raw);
    const app = self.vault.app orelse return false;
    if (!app.named or app.blocked) return false;
    const state: *gfx.xkb_state = @ptrCast(@alignCast(keyboard orelse return false));
    for ([_][*:0]const u8{ "Control", "Mod1", "Shift" }) |name| {
        if (gfx.xkb_state_mod_name_is_active(state, name, gfx.XKB_STATE_MODS_DEPRESSED) <= 0) return false;
    }
    app.manual() catch return true;
    return true;
}

pub fn current(v: *State) *Response {
    if (v.first != null and !v.confirming) return &v.first.?;
    return &v.editor.?;
}

pub fn enter(self: *Host) void {
    const v = &self.vault;
    if (v.first != null and !v.confirming) {
        v.confirming = true;
        v.compose.reset();
        return native.desktop_guard_changed(self.server);
    }
    const answer = v.editor.?.input.value();
    const password = if (v.first) |*first| first.input.value() else answer;
    // submit synchronously retires both pages, including on rejection.
    v.retry = false;
    v.app.?.submit(password, if (v.confirming) answer else "") catch {
        v.retry = true;
    };
}
