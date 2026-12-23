//! Keyboard-only local unlock for the native desktop's built-in guard.
//! No password bytes enter the desktop model, IME, repeat or clipboard paths.
const std = @import("std");
const c = @import("c");
const gfx = @import("c_gfx");
const ui = @import("ui");
const i18n = @import("i18n");
const native = @import("c_native");
const wl = @import("wayland").server.wl;
const authentication = @import("lock_auth.zig");
const allocator = std.heap.page_allocator;
const Guard = @This();

server: *anyopaque,
loop: *wl.EventLoop,
locale: []const u8,
password: [512:0]u8 = @splat(0),
scratch: [64]u8 = undefined,
compose: ui.compose.Compose = .{},
input: ui.widgets.secret_input.Input = .{ .storage = &.{} },
auth: ?*authentication.Auth = null,
auth_source: ?*wl.EventSource = null,
status: []const u8 = "",
layout_label: @import("../input_sources/labels.zig").Text = .{},
retry_at: i64 = 0,

pub fn create(server: *anyopaque, loop: *wl.EventLoop, locale: []const u8) !*Guard {
    try @import("platform").process.denyDumps();
    const self = try allocator.create(Guard);
    errdefer allocator.destroy(self);
    if (c.mlock(self, @sizeOf(Guard)) != 0) return error.SecretStorageUnavailable;
    self.* = .{ .server = server, .loop = loop, .locale = locale };
    self.input.storage = self.password[0 .. self.password.len - 1];
    return self;
}

pub fn destroy(self: *Guard) void {
    authentication.cancel(self);
    self.clear();
    self.compose.deinit();
    _ = c.munlock(self, @sizeOf(Guard));
    allocator.destroy(self);
}

pub fn clear(self: *Guard) void {
    self.compose.reset();
    std.crypto.secureZero(u8, &self.password);
    std.crypto.secureZero(u8, &self.scratch);
    self.input.len = 0;
    self.input.cursor = 0;
}

pub fn changed(self: *Guard) void {
    native.desktop_guard_changed(self.server);
}

pub fn release(self: *Guard) void {
    self.status = "";
    self.retry_at = 0;
    native.desktop_guard_authenticated(self.server);
}

pub fn key(self: *Guard, state: *gfx.xkb_state, modified: bool, code: u32) void {
    if (self.auth != null or code > std.math.maxInt(u32) - 8) return;
    const sym = gfx.xkb_state_key_get_one_sym(state, code + 8);
    defer std.crypto.secureZero(u8, &self.scratch);
    if (modified) {
        self.compose.reset();
        return;
    }
    if (self.compose.feed(self.locale, sym, &self.scratch)) |text| {
        if (text.len == 0 or !self.input.insert(text)) return;
    } else switch (sym) {
        gfx.XKB_KEY_Escape => self.clear(),
        gfx.XKB_KEY_Return, gfx.XKB_KEY_KP_Enter => return authentication.submit(self, self.loop),
        gfx.XKB_KEY_BackSpace => self.input.backspace(),
        gfx.XKB_KEY_Delete => self.input.delete(),
        gfx.XKB_KEY_Left => self.input.left(),
        gfx.XKB_KEY_Right => self.input.right(),
        gfx.XKB_KEY_Home => self.input.cursor = 0,
        gfx.XKB_KEY_End => self.input.cursor = self.input.len,
        else => {
            const length = gfx.xkb_state_key_get_utf8(state, code + 8, &self.scratch, self.scratch.len);
            if (length <= 0 or length >= self.scratch.len or self.scratch[0] < ' ' or self.scratch[0] == 127) return;
            if (!self.input.insert(self.scratch[0..@intCast(length)])) return;
        },
    }
    self.status = "";
    self.changed();
}

pub fn setLayoutLabel(self: *Guard, label: []const u8) void {
    if (std.mem.eql(u8, self.layout_label.slice(), label)) return;
    self.layout_label.set(label);
    self.compose.reset();
    self.changed();
}

pub fn paint(self: *Guard, pixels: [*]u32, width: i32, height: i32) void {
    var renderer = ui.paint.Renderer.init(pixels[0..@intCast(width * height)], width, height, 1);
    renderer.palette = ui.theme.shellPalette();
    const theme = ui.theme.global;
    var background = theme.lock_bg;
    background[3] = 1;
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    renderer.fillRect(0, 0, w, h, .{ .color = background });
    const field = ui.widgets.field;
    const field_width = @min(360, w - 32);
    const field_height = field.metrics(.lg, renderer.palette.?).height;
    if (field_width < 48 or h < field_height) return;
    if (self.layout_label.len > 0 and h >= field_height + 56) renderer.drawTextCentered(0, (h - field_height) / 2 - 28, w, 24, .{
        .content = self.layout_label.slice(),
        .font_size = theme.app_text_size,
        .color = theme.lock_fg,
    });
    _ = field.paintSecret(&renderer, .{
        .x = (w - field_width) / 2,
        .y = (h - field_height) / 2,
        .w = field_width,
        .h = field_height,
    }, .{ .size = .lg }, .{ .focused = true, .disabled = self.auth != null }, &self.input, i18n.tr("Password"));
    renderer.drawTextCentered(0, (h + field_height) / 2, w, field_height, .{
        .content = if (self.status.len != 0) self.status else i18n.tr("Press Enter to unlock"),
        .font_size = theme.app_text_size,
        .color = theme.lock_fg,
    });
}
