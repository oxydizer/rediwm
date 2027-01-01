//! Native seat adapter for the same authority, helper and locked editor as
//! Classic. The prompt borrows the private guard scene, never the PAM guard.
const std = @import("std");
const ui = @import("ui");
const gfx = @import("c_gfx");
const native = @import("c_native");
const i18n = @import("i18n");
const Host = @import("native_desktop.zig").Host;
const Agent = @import("polkit/agent.zig").Agent;
const Response = @import("polkit/response.zig");

pub const State = struct {
    agent: ?*Agent = null,
    response: ?Response = null,
    compose: ui.compose.Compose = .{},
    label: [256]u8 = @splat(0),
    notice: [256]u8 = @splat(0),

    fn clear(self: *State) void {
        if (self.response) |*response| response.deinit();
        self.response = null;
        self.compose.reset();
        self.label[0] = 0;
        self.notice[0] = 0;
    }
};

pub fn start(self: *Host) void {
    if (self.env.getPosix("REDIWM_FORCE_POLKIT") != null) return;
    if (!self.localLogin() or self.polkit.agent != null) return;
    const prefs = if (self.preferences) |*p| p.polkit else @import("config").loader.PolkitConfig{};
    if (!prefs.enable) return;
    const agent = (Agent.create(std.heap.c_allocator, self.loop, self.env, self, registration) catch |err| {
        std.log.warn("native polkit unavailable: {t}", .{err});
        return;
    }) orelse return;
    self.polkit.agent = agent;
    agent.conversation = .{ .owner = self, .opened = opened, .event = event };
    agent.configure(true, prefs.helper_socket) catch return stop(self);
    if (self.session_locked) agent.pauseForLock();
}

fn registration(_: ?*anyopaque, state: Agent.State) void {
    if (state == .unavailable) std.log.warn("native polkit registration unavailable", .{});
}

pub fn stop(self: *Host) void {
    const agent = self.polkit.agent orelse return;
    agent.conversation = null;
    agent.destroy();
    self.polkit.agent = null;
    self.polkit.clear();
    self.polkit.compose.deinit();
}

fn opened(raw: ?*anyopaque, agent: *Agent, _: []const u8, _: []const u8) void {
    const self = Host.from(raw);
    const p = &self.polkit;
    const retry = p.response != null;
    p.clear();
    p.response = Response.init() catch {
        if (retry) native.desktop_polkit_end(self.server);
        return agent.cancel();
    };
    if (!retry) {
        if (!native.desktop_polkit_begin(self.server)) {
            p.clear();
            return agent.cancel();
        }
        @import("native_desktop_session.zig").retirePrivate(self);
    }
    if (agent.active.?.attempt > 1) set(&p.notice, i18n.tr("Authentication failed. Please try again."));
    native.desktop_guard_changed(self.server);
}

fn event(raw: ?*anyopaque, agent: *Agent, happened: @import("polkit/helper.zig").Event) void {
    const self = Host.from(raw);
    const p = &self.polkit;
    if (p.response) |*response| response.transition(agent.restart, happened) else return;
    switch (happened) {
        .success, .failure, .transport_error, .canceled => {
            p.clear();
            native.desktop_polkit_end(self.server);
            return;
        },
        .prompt_hidden, .prompt_visible => |label| {
            p.compose.reset();
            set(&p.label, label);
        },
        .info, .error_message => |message| set(&p.notice, message),
    }
    native.desktop_guard_changed(self.server);
}

pub fn cancel(raw: ?*anyopaque) callconv(.c) void {
    @import("native_vault.zig").control(Host.from(raw), .lock);
    if (Host.from(raw).polkit.agent) |agent| agent.cancelAll();
}

fn set(out: []u8, text: []const u8) void {
    @memset(out, 0);
    if (!std.unicode.utf8ValidateSlice(text)) return;
    var n = @min(out.len - 1, text.len);
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(out[0..n], text[0..n]);
    for (out[0..n]) |*byte| if (byte.* < 32 or byte.* == 127) {
        byte.* = ' ';
    };
}

pub fn key(raw: ?*anyopaque, keyboard: ?*anyopaque, code: u32) callconv(.c) void {
    const self = Host.from(raw);
    const p = &self.polkit;
    const v = &self.vault;
    const vault = v.editor != null;
    const compose = if (vault) &v.compose else &p.compose;
    const response = if (vault) @import("native_vault.zig").current(v) else if (p.response) |*r| r else return;
    const state: *gfx.xkb_state = @ptrCast(@alignCast(keyboard orelse return));
    if (code >= 0x300) return;
    const sym = gfx.xkb_state_key_get_one_sym(state, code + 8);
    if (sym == gfx.XKB_KEY_Escape) {
        if (vault) return @import("native_vault.zig").cancel(self);
        return p.agent.?.cancel();
    }
    if (response.waiting) return;
    for ([_][*:0]const u8{ "Control", "Mod1", "Mod4" }) |name| {
        if (gfx.xkb_state_mod_name_is_active(state, name, gfx.XKB_STATE_MODS_EFFECTIVE) > 0) {
            compose.reset();
            return;
        }
    }
    var scratch: [64]u8 = undefined;
    defer std.crypto.secureZero(u8, &scratch);
    if (compose.feed(ui.compose.localeFromEnviron(self.env), sym, &scratch)) |text| {
        if (text.len == 0 or !response.input.insert(text)) return;
    } else switch (sym) {
        gfx.XKB_KEY_Return, gfx.XKB_KEY_KP_Enter => {
            if (vault) return @import("native_vault.zig").enter(self);
            const agent = p.agent.?;
            p.notice[0] = 0;
            response.submit(agent) catch return agent.cancel();
        },
        gfx.XKB_KEY_BackSpace => response.input.backspace(),
        gfx.XKB_KEY_Delete => response.input.delete(),
        gfx.XKB_KEY_Left => response.input.left(),
        gfx.XKB_KEY_Right => response.input.right(),
        gfx.XKB_KEY_Home => response.input.cursor = 0,
        gfx.XKB_KEY_End => response.input.cursor = response.input.len,
        else => {
            const n = gfx.xkb_state_key_get_utf8(state, code + 8, &scratch, scratch.len);
            if (n <= 0 or n >= scratch.len or !response.input.insert(scratch[0..@intCast(n)])) return;
        },
    }
    native.desktop_guard_changed(self.server);
}

pub fn paint(self: *Host, pixels: [*]u32, width: i32, height: i32) bool {
    const p = &self.polkit;
    const v = &self.vault;
    const vault = v.editor != null;
    const response = if (vault) @import("native_vault.zig").current(v) else if (p.response) |*r| r else return false;
    if (width < 240 or height < 240) return false;
    var renderer = ui.paint.Renderer.init(pixels[0..@intCast(width * height)], width, height, 1);
    renderer.palette = ui.theme.shellPalette();
    const theme = ui.theme.global;
    var bg = theme.lock_bg;
    bg[3] = 1;
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    renderer.fillRect(0, 0, w, h, .{ .color = bg });
    const field = ui.widgets.field;
    const fw = @min(480, w - 32);
    const fh = field.metrics(.lg, renderer.palette.?).height;
    const y = (h - fh) / 2;
    var message: [512]u8 = undefined;
    var action: [512]u8 = undefined;
    var lines: [4][]const u8 = undefined;
    if (vault) {
        lines = if (v.old != null) .{ "RediWM App Secrets", "Change vault passphrase",
            if (!v.old_entered) "Verify your current passphrase" else "Choose a new passphrase of at least 12 bytes",
            if (!v.old_entered) "Current vault passphrase" else if (v.confirming) "Repeat new passphrase" else "New vault passphrase" }
        else .{ "RediWM App Secrets", if (v.first == null) "Unlock your vault" else "Create your vault",
            if (v.first == null) "Use your vault passphrase" else "Choose a passphrase of at least 12 bytes",
            if (v.confirming) "Repeat the passphrase" else "Vault passphrase" };
    } else {
        const agent = p.agent orelse return false;
        const request = if (agent.active) |*a| a else return false;
        set(&message, request.message);
        set(&action, request.action);
        lines = .{ std.mem.sliceTo(&message, 0), std.mem.sliceTo(&action, 0), request.account.username(), std.mem.sliceTo(&p.label, 0) };
    }
    for (lines, 0..) |line, i| renderer.drawTextCentered(16, y - 96 + @as(f32, @floatFromInt(i)) * 24, w - 32, 24, .{
        .content = line, .font_size = theme.app_text_size, .color = theme.lock_fg,
    });
    // Always mask responses, even for echo-on challenges.
    _ = field.paintSecret(&renderer, .{ .x = (w - fw) / 2, .y = y, .w = fw, .h = fh },
        .{ .size = .lg }, .{ .focused = true, .disabled = response.waiting }, &response.input, i18n.tr("Password"));
    renderer.drawTextCentered(16, y + fh + 8, w - 32, 24, .{
        .content = if (!vault) std.mem.sliceTo(&p.notice, 0) else if (v.retry) "Previous attempt failed" else "", .font_size = theme.app_text_size, .color = theme.lock_fg,
    });
    renderer.drawTextCentered(16, y + fh + 36, w - 32, 24, .{
        .content = if (response.waiting) i18n.tr("Waiting…") else if (vault) "Enter  ·  Continue     Esc  ·  Cancel" else "Enter  ·  Authenticate     Esc  ·  Cancel",
        .font_size = theme.app_text_size, .color = theme.lock_fg,
    });
    return true;
}
