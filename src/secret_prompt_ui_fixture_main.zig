//! Noninstalled visual fixture for the RediWM vault prompt. The only
//! destination is the synthetic worker's inherited pipe. Not a provider.
const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const c = kit.c;
const cairo = ui.cairo;
const theme = ui.theme;
const local = @import("secret_service/local_prompt.zig");
const transport = @import("secret_service/prompt_channel.zig");
const secure = @import("network/secure_allocator.zig").allocator;
const platform = @import("platform");
const W = ui.layout.Widget;
const geometry = @import("secret_service/prompt_layout.zig");
const field_options: ui.widgets.field.Options = .{ .leading_icon = .lock, .trailing = .reveal, .secret_dots = .{ .diameter = 0.32, .pitch = 0.65 } };

const App = struct {
    mode: local.Mode,
    io: std.Io,
    fd: c_int,
    status_fd: c_int,
    status_reader: transport.StatusReader = .{},
    waiting: bool = false,
    result: ?transport.Status = null,
    deadline: u64,
    generation: u64 = 1,
    managed: bool = false,
    password: local.Input,
    confirmation: local.Input,
    password_cursor: usize = 0,
    confirmation_cursor: usize = 0,
    scratch: *[64]u8,
    w: i32 = geometry.default_width,
    h: i32 = geometry.minHeight(true),
    scale: i32 = 1,
    density: f64 = 1,
    dirty: bool = true,
    closed: bool = false,
    suspended: bool = false,
    focused: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    px: f32 = -1,
    py: f32 = -1,
    second: bool = false,
    reveal: geometry.Reveal = .{},
    error_text: []const u8 = "",
    root: W = .{ .kind = .container },
    buttons: [2]W = undefined,
    initialized: bool = false,
    dispatcher: ui.input.Dispatcher = .{},

    pub fn getTitle(_: *App) [*:0]const u8 {
        return "RediWM App Secrets — test fixture";
    }

    pub fn requestClose(self: *App) void {
        self.reveal.clear();
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        if (self.status_fd >= 0) {
            _ = std.c.close(self.status_fd);
            self.status_fd = -1;
        }
        self.clearInputs();
        std.crypto.secureZero(u8, self.scratch);
        self.closed = true;
    }

    pub fn deinit(self: *App) void {
        self.requestClose();
        self.password.deinit();
        self.confirmation.deinit();
        secure.destroy(self.scratch);
        self.dispatcher.reset();
    }

    pub fn setSuspended(self: *App, suspended: bool) void {
        self.suspended = suspended;
        if (suspended) self.requestClose();
        self.dirty = true;
    }

    pub fn keyboardLeave(self: *App) void {
        self.reveal.clear();
        // Wipe input on focus loss; do not retain hidden credentials.
        self.clearInputs();
        std.crypto.secureZero(u8, self.scratch);
        self.dirty = true;
    }

    pub fn onLoop(self: *App, _: i64) void {
        if (self.result != null) return;
        if (transport.nowMs(self.io) >= self.deadline) {
            self.finish(null);
        }
    }

    pub fn timeoutMs(self: *App, _: i64) ?i64 {
        if (self.closed) return 0;
        if (self.result != null or self.status_fd < 0) return null;
        const now = transport.nowMs(self.io);
        return @intCast(@min(self.deadline -| now, 1000));
    }

    fn finish(self: *App, result: ?transport.Status) void {
        self.reveal.clear();
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        if (self.status_fd >= 0) {
            _ = std.c.close(self.status_fd);
            self.status_fd = -1;
        }
        self.clearInputs();
        std.crypto.secureZero(u8, self.scratch);
        self.waiting = false;
        self.result = result orelse .failed;
        self.error_text = if (result == null)
            "No verified result. Check the test worker."
        else switch (result.?) {
            .success => if (self.mode == .setup) "Test vault created." else "Test vault unlocked.",
            .authentication_failed => "Incorrect test passphrase. Start a new prompt.",
            .invalid_input => "Test passphrases were rejected.",
            .cancelled => "Request cancelled.",
            .expired => "Request expired. Start a new prompt.",
            .failed => "The test worker could not complete the request.",
        };
        if (self.initialized) self.buttons[0].kind.button.label = "Close";
        self.dirty = true;
    }

    pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
        if (self.status_fd < 0 or fds.len == 0) return 0;
        fds[0] = .{ .fd = self.status_fd, .events = c.POLLIN, .revents = 0 };
        return 1;
    }

    pub fn pollReady(self: *App, fds: []const c.struct_pollfd) void {
        if (self.status_fd < 0 or fds.len == 0 or fds[0].fd != self.status_fd) return;
        if (fds[0].revents == 0) return;
        const result = self.status_reader.readReady(self.status_fd, self.generation) catch {
            if (self.managed) return self.requestClose();
            self.finish(null);
            return;
        };
        if (result) |status| self.finish(if (status == .success and !self.waiting) null else status);
    }

    fn ensure(self: *App) void {
        if (self.initialized) return;
        self.initialized = true;
        for (&self.buttons, 0..) |*button, i| {
            button.* = .{ .kind = .{ .button = .{
                .label = if (i == 0) (if (self.result != null) "Close" else "Cancel") else if (self.mode == .setup) "Create vault" else "Unlock",
                .size = .lg,
                .variant = if (i == 0) .secondary else .primary,
                .owner = self,
                .id = i,
                .on_click = clicked,
            } } };
        }
        self.root.children = &self.buttons;
        self.root.linkParents();
        self.layout();
    }

    fn layout(self: *App) void {
        if (!self.initialized) return;
        const width: f32 = @floatFromInt(self.w);
        const height: f32 = @floatFromInt(self.h);
        self.root.computed_width = width;
        self.root.computed_height = height;
        const g = geometry.layout(self.w, self.h, self.mode == .setup);
        const secondary = if (self.waiting or self.result != null) g.close else g.cancel;
        ui.arrange.arrange(&self.buttons[0], secondary.x, secondary.y, secondary.w, secondary.h);
        ui.arrange.arrange(&self.buttons[1], g.confirm.x, g.confirm.y, g.confirm.w, g.confirm.h);
    }

    pub fn resize(self: *App, w: i32, h: i32) void {
        self.reveal.clear();
        self.w = @max(geometry.min_width, w);
        self.h = @max(geometry.minHeight(self.mode == .setup), h);
        self.layout();
        self.dirty = true;
    }

    fn clicked(owner: ?*anyopaque, id: usize) void {
        const self: *App = @ptrCast(@alignCast(owner.?));
        if (id == 0) self.requestClose() else self.submit();
    }

    fn submit(self: *App) void {
        self.reveal.clear();
        if (self.fd < 0 or self.closed or self.waiting or self.result != null) return;
        if (self.password.len == 0 or (self.mode == .setup and
            (self.password.len < local.min_setup_bytes or self.password.len != self.confirmation.len or
                std.crypto.timing_safe.compare(u8, self.password.bytes, self.confirmation.bytes, .little) != .eq)))
        {
            self.error_text = if (self.mode == .setup) "Use matching test passphrases (12+ bytes)." else "Enter the test passphrase.";
            self.clearInputs();
            self.second = false;
            self.dirty = true;
            return;
        }
        const bytes = transport.encode(.{ .mode = self.mode, .generation = self.generation }, .submit, self.password.value(), self.confirmation.value()) catch {
            self.error_text = "Could not prepare the test request.";
            self.clearInputs();
            self.dirty = true;
            return;
        };
        defer transport.free(bytes);
        // The test pipe is inherited from the harness. No stdout, clipboard,
        // ordinary IPC, inspection snapshot or D-Bus secret submission.
        transport.writeAll(self.fd, bytes) catch {
            self.finish(null);
            return;
        };
        _ = std.c.close(self.fd);
        self.fd = -1;
        self.clearInputs();
        std.crypto.secureZero(u8, self.scratch);
        self.waiting = true;
        self.error_text = "Waiting for the test worker…";
        self.dirty = true;
    }

    pub fn cancelDrag(self: *App) void {
        self.reveal.clear();
        self.px = -1;
        self.py = -1;
        if (self.initialized) {
            self.dispatcher.pointerLeave(&self.root);
            self.dispatcher.pressed = null;
            self.dispatcher.hovered = null;
        }
        self.dirty = true;
    }

    fn eyeAt(self: *App, x: f32, y: f32) ?geometry.Reveal.Field {
        if (self.waiting or self.result != null or self.closed) return null;
        const g = geometry.layout(self.w, self.h, self.mode == .setup);
        const palette = theme.shellPalette();
        const first = ui.widgets.field.arrange(.{ .x = g.first.x, .y = g.first.y, .w = g.first.w, .h = g.first.h }, field_options, palette).trailing.?;
        if ((geometry.Rect{ .x = first.x, .y = first.y, .w = first.w, .h = first.h }).contains(x, y)) return .first;
        if (self.mode == .setup) {
            const second = ui.widgets.field.arrange(.{ .x = g.second.x, .y = g.second.y, .w = g.second.w, .h = g.second.h }, field_options, palette).trailing.?;
            if ((geometry.Rect{ .x = second.x, .y = second.y, .w = second.w, .h = second.h }).contains(x, y)) return .second;
        }
        return null;
    }

    pub fn cursorName(self: *App) [*:0]const u8 {
        return if (self.dispatcher.hovered != null or self.eyeAt(self.px, self.py) != null) "pointer" else "default";
    }

    pub fn handleMotion(self: *App, x: f64, y: f64) void {
        self.ensure();
        self.px = @floatCast(x);
        self.py = @floatCast(y);
        self.reveal.move(self.eyeAt(self.px, self.py));
        self.dispatcher.pointerMotion(&self.root, self.px, self.py);
        self.dirty = true;
    }

    pub fn handleButton(self: *App, code: u32, pressed: bool) void {
        self.ensure();
        if (code != 0x110) return;
        if (!pressed and self.reveal.held != null) {
            self.reveal.clear();
            self.dirty = true;
            return;
        }
        if (pressed) {
            self.reveal.clear();
            if (self.eyeAt(self.px, self.py)) |which| {
                self.second = which == .second;
                self.reveal.press(which, self.focused);
                self.dispatcher.pressed = null;
                self.dirty = true;
                return;
            }
            const g = geometry.layout(self.w, self.h, self.mode == .setup);
            if (!self.waiting and self.result == null) {
                if (g.first.contains(self.px, self.py)) self.second = false;
                if (self.mode == .setup and g.second.contains(self.px, self.py)) self.second = true;
            }
            self.dispatcher.pointerButtonDown(&self.root, self.px, self.py);
        } else self.dispatcher.pointerButtonUp(&self.root, self.px, self.py);
        self.dirty = true;
    }

    fn clearInputs(self: *App) void {
        self.password.clear();
        self.confirmation.clear();
        self.password_cursor = 0;
        self.confirmation_cursor = 0;
    }

    fn activeInput(self: *App) *local.Input {
        return if (self.second) &self.confirmation else &self.password;
    }

    fn activeCursor(self: *App) *usize {
        return if (self.second) &self.confirmation_cursor else &self.password_cursor;
    }

    // Only the destructive editing keys may repeat. No text extraction,
    // compose, clipboard, Enter or other shortcut is repeated here.
    pub fn privateKeyRepeats(self: *App, state: *c.xkb_state, keycode: u32) bool {
        if (!self.focused or self.waiting or self.closed or self.result != null or self.ctrl or self.alt) return false;
        const sym = c.xkb_state_key_get_one_sym(state, keycode);
        return switch (sym) {
            c.XKB_KEY_BackSpace => self.activeCursor().* > 0,
            c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => self.activeCursor().* < self.activeInput().len,
            else => false,
        };
    }

    // The app-kit host bypasses its ordinary stack UTF-8 buffers and compose
    // pipeline for this optional hook. Direct XKB input only in this fixture.
    pub fn privateKey(self: *App, state: *c.xkb_state, keycode: u32) void {
        self.reveal.clear();
        const sym = c.xkb_state_key_get_one_sym(state, keycode);
        self.dirty = true;
        if (sym == c.XKB_KEY_Escape) return self.requestClose();
        if (self.result != null) {
            if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) self.requestClose();
            return;
        }
        if (self.waiting) return;
        if (self.ctrl or self.alt) return;
        if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
            if (self.mode == .setup) self.second = !self.second;
            return;
        }
        if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) {
            if (self.mode == .setup and !self.second) {
                self.second = true;
                return;
            }
            return self.submit();
        }
        const input = self.activeInput();
        const cursor = self.activeCursor();
        var borrowed: ui.widgets.secret_input.Input = .{
            .storage = input.bytes[0..],
            .len = input.len,
            .cursor = cursor.*,
        };
        switch (sym) {
            c.XKB_KEY_BackSpace => borrowed.backspace(),
            c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => borrowed.delete(),
            c.XKB_KEY_Left, c.XKB_KEY_KP_Left => borrowed.left(),
            c.XKB_KEY_Right, c.XKB_KEY_KP_Right => borrowed.right(),
            c.XKB_KEY_Home, c.XKB_KEY_KP_Home => borrowed.cursor = 0,
            c.XKB_KEY_End, c.XKB_KEY_KP_End => borrowed.cursor = borrowed.len,
            else => {
                defer std.crypto.secureZero(u8, self.scratch);
                const n = c.xkb_state_key_get_utf8(state, keycode, self.scratch, self.scratch.len);
                if (n <= 0 or n >= self.scratch.len) return;
                const bytes = self.scratch[0..@intCast(n)];
                for (bytes) |byte| if (byte < 32 or byte == 127) return;
                if (!borrowed.insert(bytes)) {
                    self.error_text = "Test passphrase is too long or invalid.";
                    return;
                }
            },
        }
        input.len = borrowed.len;
        cursor.* = borrowed.cursor;
        self.error_text = "";
    }

    pub fn handleKey(_: *App, _: u32, _: []const u8) void {}
    pub fn keyRepeats(_: *App, _: u32, _: []const u8) bool {
        return false;
    }

    fn field(self: *App, renderer: *ui.paint.Renderer, label_box: geometry.Rect, box: geometry.Rect, label: []const u8, input: *local.Input, which: geometry.Reveal.Field, selected: bool) void {
        const palette = renderer.palette orelse theme.shellPalette();
        renderer.drawText(label_box.x, label_box.y, label_box.w, label_box.h, .{
            .content = label,
            .font_size = palette.font_size,
            .weight = 600,
            .color = palette.fg,
        });
        // Borrow locked input. The shared secret field uses circles when
        // hidden and its uncached sensitive-text renderer when revealed.
        // The input never enters a generic widget value or text cache.
        const borrowed: ui.widgets.secret_input.Input = .{
            .storage = input.bytes[0..],
            .len = input.len,
            .cursor = if (which == .first) self.password_cursor else self.confirmation_cursor,
        };
        _ = ui.widgets.field.paintSecret(renderer, .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h }, field_options, .{
            .focused = selected and self.focused,
            .invalid = self.error_text.len > 0,
            .revealed = self.focused and self.reveal.visible(which),
        }, &borrowed, "Enter disposable passphrase");
    }

    pub fn render(self: *App, cr: *c.cairo_t) void {
        self.ensure();
        self.layout();
        const palette = theme.shellPalette();
        cairo.setSource(cr, palette.window_bg);
        c.cairo_paint(cr);
        const g = geometry.layout(self.w, self.h, self.mode == .setup);
        self.root.children = if (self.waiting or self.result != null) self.buttons[0..1] else &self.buttons;
        ui.input.active_dispatcher = &self.dispatcher;
        defer ui.input.active_dispatcher = null;
        if (cairo.Layer.begin(cr, .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) })) |value| {
            var layer = value;
            const renderer = &layer.renderer;
            renderer.palette = palette;
            renderer.keyboard_focus_active = self.focused;
            const title = if (self.result) |status|
                (if (status == .success) "Vault ready" else "Request ended")
            else if (self.mode == .setup) "Set up App Secrets" else "Unlock App Secrets";
            ui.widgets.dialog.paintHeader(renderer, g.header.x, g.header.y, g.header.w, .{
                .icon = if (self.result == .success) .checkmark else .lock,
                .title = title,
                .subtitle = if (self.waiting) "Waiting for the vault worker" else "Private vault • RediWM",
                .compact = false,
            });
            renderer.fillRect(g.notice.x, g.notice.y, g.notice.w, g.notice.h, .{
                .color = palette.app_item,
                .radius = palette.field_radius,
                .border_width = 1,
                .border_color = palette.app_item_border,
            });
            renderer.drawText(g.notice.x + 10, g.notice.y, g.notice.w - 20, g.notice.h, .{
                .content = "Test vault only. Never enter a real password.",
                .font_size = palette.font_size,
                .color = palette.dim,
            });
            if (!self.waiting and self.result == null) {
                self.field(renderer, g.first_label, g.first, "Passphrase", &self.password, .first, !self.second);
                if (self.mode == .setup) self.field(renderer, g.second_label, g.second, "Confirm passphrase", &self.confirmation, .second, self.second);
                renderer.drawText(g.feedback.x, g.feedback.y, g.feedback.w, g.feedback.h, .{
                    .content = if (self.error_text.len != 0) self.error_text else if (self.mode == .setup) "At least 12 bytes; both entries must match." else "Enter unlocks the vault. Esc cancels.",
                    .font_size = palette.font_size,
                    .color = if (self.error_text.len != 0) palette.danger else palette.dim,
                });
            } else {
                renderer.fillRect(g.result_card.x, g.result_card.y, g.result_card.w, g.result_card.h, .{
                    .color = palette.app_item,
                    .radius = palette.field_radius,
                    .border_width = 1,
                    .border_color = palette.app_item_border,
                });
                renderer.drawText(g.result_card.x + 16, g.result_card.y + 8, g.result_card.w - 32, g.result_card.h - 16, .{
                    .content = self.error_text,
                    .font_size = palette.font_size,
                    .color = if (self.result == .success or self.waiting) palette.fg else palette.danger,
                });
            }
            ui.paint.paint(&self.root, renderer);
            if (self.reveal.held != null and self.focused) layer.finishSensitive() else layer.finish();
        }
    }
};

pub fn main(init: std.process.Init) !void {
    try platform.process.denyDumps();
    platform.process.ignoreBrokenPipes();
    if (std.c.geteuid() == 0) return error.RunAsDesktopUser;
    const args = init.minimal.args.vector;
    if ((args.len != 6 and args.len != 8) or !std.mem.eql(u8, std.mem.span(args[1]), "--synthetic-prompt-pipe")) return error.ExplicitFixtureRequired;
    const fd = try std.fmt.parseInt(c_int, std.mem.span(args[2]), 10);
    if (fd <= 2) return error.ExplicitFixtureRequired;
    const stat = platform.fs.statFd(fd) orelse return error.ExplicitFixtureRequired;
    if (stat.mode & std.posix.S.IFMT != std.posix.S.IFIFO or stat.uid != std.c.geteuid()) return error.ExplicitFixtureRequired;
    const flags_raw = std.c.fcntl(fd, std.posix.F.GETFL);
    if (flags_raw < 0) return error.ExplicitFixtureRequired;
    const flags: std.posix.O = @bitCast(@as(u32, @intCast(flags_raw)));
    if (flags.ACCMODE != .WRONLY or !flags.NONBLOCK) return error.ExplicitFixtureRequired;
    const mode_arg = std.mem.span(args[3]);
    const mode: local.Mode = if (std.mem.eql(u8, mode_arg, "--setup")) .setup else if (std.mem.eql(u8, mode_arg, "--unlock")) .unlock else return error.ExplicitFixtureRequired;
    if (!std.mem.eql(u8, std.mem.span(args[4]), "--status-fd")) return error.ExplicitFixtureRequired;
    const status_fd = try std.fmt.parseInt(c_int, std.mem.span(args[5]), 10);
    if (status_fd <= 2 or status_fd == fd) return error.ExplicitFixtureRequired;
    const status_stat = platform.fs.statFd(status_fd) orelse return error.ExplicitFixtureRequired;
    if (status_stat.mode & std.posix.S.IFMT != std.posix.S.IFIFO or status_stat.uid != std.c.geteuid()) return error.ExplicitFixtureRequired;
    const status_flags_raw = std.c.fcntl(status_fd, std.posix.F.GETFL);
    if (status_flags_raw < 0) return error.ExplicitFixtureRequired;
    const status_flags: std.posix.O = @bitCast(@as(u32, @intCast(status_flags_raw)));
    if (status_flags.ACCMODE != .RDONLY or !status_flags.NONBLOCK) return error.ExplicitFixtureRequired;
    var app = try createApp(init.io, fd, status_fd, mode);
    defer app.deinit();
    if (args.len == 8) {
        if (!std.mem.eql(u8, std.mem.span(args[6]), "--managed-generation") or mode != .unlock)
            return error.ExplicitFixtureRequired;
        app.generation = try std.fmt.parseInt(u64, std.mem.span(args[7]), 10);
        if (app.generation == 0) return error.ExplicitFixtureRequired;
        app.managed = true;
    }
    app.h = geometry.minHeight(mode == .setup);
    try kit.window.run(App, &app, init, .{ .app_id = "rediwm-secret-prompt-ui-fixture", .default_width = geometry.default_width, .default_height = app.h, .min_width = geometry.min_width, .min_height = app.h });
}

fn createApp(io: std.Io, fd: c_int, status_fd: c_int, mode: local.Mode) !App {
    var password = try local.Input.init();
    errdefer password.deinit();
    var confirmation = try local.Input.init();
    errdefer confirmation.deinit();
    const scratch = try secure.create([64]u8);
    @memset(scratch, 0);
    return .{ .mode = mode, .io = io, .fd = fd, .status_fd = status_fd, .deadline = transport.nowMs(io) + local.lifetime_ms, .password = password, .confirmation = confirmation, .scratch = scratch };
}
