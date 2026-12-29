//! The state of Clint's login screen: what was typed, where the focus is and
//! what rediwm-dm said. The look, the focus order and the meaning of every key
//! or click are the classic screen's (`login_screen_*.zig`), the conversation is
//! `greeter.zig`. All displays show the same screen, with one focus.
const std = @import("std");
const c = @import("c");
const gfx = @import("c_gfx");
const ui = @import("ui");
const i18n = @import("i18n");
const Keysym = @import("xkbcommon").Keysym;
const wl = @import("wayland").server.wl;
const anim = ui.anim;
const text_field = ui.widgets.field;
const screen_paint = @import("login_screen_paint.zig");
const policy = @import("login_screen_focus.zig");
const login_appearance = @import("login_appearance.zig");
const greeter_mod = @import("greeter.zig");
const png = @import("../png.zig");
const Greeter = greeter_mod.Greeter;
const layout = @import("login_screen_layout.zig");
const Geometry = layout.Geometry(text_field.Rect, 0);
const a = std.heap.page_allocator;
const Login = @This();

pub const Options = struct {
    greeter: *Greeter,
    io: std.Io,
    locale: []const u8,
    clock_24h: bool,
    loop: *wl.EventLoop,
    /// Whether the renderer can forget a password that was shown.
    reveal: bool,
    owner: *anyopaque,
    /// The picture is not current any more.
    changed: *const fn (owner: *anyopaque) void,
    /// Another account is shown: ask for `outputs` again, though not now.
    outputs_changed: *const fn (owner: *anyopaque) void,
    /// As `changed`, and `shown` comes once every display has it.
    quiet: *const fn (owner: *anyopaque) void,
    /// Nothing is left to do here.
    leave: *const fn (owner: *anyopaque) void,
};

/// Leaves room for the longest text of one key or Compose sequence.
const scratch_bytes = 64;
const retry_ms = 1500;
/// rediwm-dm let go, but a display never showed the last picture.
const leave_ms = 500;
/// The eye in the field.
const focus_reveal: u8 = 1;

options: Options,
password: [512:0]u8 = @splat(0),
scratch: [scratch_bytes]u8 = undefined,
compose: ui.compose.Compose = .{},
input: ui.widgets.secret_input.Input = .{ .storage = &.{} },
focus: u8 = 0,
reveal: bool = false,
caps: bool = false,
status: []const u8 = "",
retry_at: i64 = 0,
minute: i64 = 0,
key_repeat: ui.key_repeat.KeyRepeat = .{},
repeat_state: ?*gfx.xkb_state = null,
repeat_timer: *wl.EventSource = undefined,
leave_timer: *wl.EventSource = undefined,
/// The displays change for the account itself, so nobody left.
adjusting: bool = false,
default_theme: ui.theme.Theme,
appearance: ?login_appearance.Saved = null,
avatar: ?png.Image = null,
/// rediwm-dm starts the session. Only the wallpaper is left.
leaving: enum { no, painting, shown } = .no,
released: bool = false,
/// A shown password was hidden: the displays draw twice, because each has a
/// second picture with it. That holds for the last picture, too.
scrubbing: bool = false,

pub fn create(options: Options) !*Login {
    const self = try a.create(Login);
    errdefer a.destroy(self);
    if (c.mlock(self, @sizeOf(Login)) != 0) return error.SecretStorageUnavailable;
    self.* = .{ .options = options, .default_theme = ui.theme.global };
    self.input.storage = self.password[0 .. self.password.len - 1];
    self.repeat_timer = try options.loop.addTimer(*Login, repeatDue, self);
    errdefer self.repeat_timer.remove();
    self.leave_timer = try options.loop.addTimer(*Login, leaveDue, self);
    options.greeter.owner = self;
    options.greeter.notify = event;
    self.minute = currentMinute();
    self.showAccount();
    self.status = self.idleStatus();
    return self;
}

pub fn destroy(self: *Login) void {
    self.options.greeter.notify = null;
    self.dropKeys();
    self.repeat_timer.remove();
    self.leave_timer.remove();
    self.clear();
    self.compose.deinit();
    self.dropAccount();
    _ = c.munlock(self, @sizeOf(Login));
    a.destroy(self);
}

/// Everything typed, wherever it is.
fn clear(self: *Login) void {
    self.compose.reset();
    std.crypto.secureZero(u8, &self.password);
    std.crypto.secureZero(u8, &self.scratch);
    self.input.len = 0;
    self.input.cursor = 0;
    self.hide();
}

fn hide(self: *Login) void {
    if (self.reveal) self.scrubbing = true;
    self.reveal = false;
}

/// The keyboard went away. Whoever comes back starts with an empty field, and
/// a sign-in that has not led to a session is given up.
pub fn abandon(self: *Login) void {
    self.dropKeys();
    self.focus = if (self.adjusting) self.focus else 0;
    self.giveUp();
    if (self.leaving == .no) self.changed();
}

fn giveUp(self: *Login) void {
    self.clear();
    if (self.leaving != .no) return;
    switch (self.options.greeter.phase) {
        .prompting, .authenticating => {
            self.options.greeter.abandon();
            self.status = i18n.tr("Sign-in canceled");
        },
        .idle => self.status = self.idleStatus(),
        // Its answer is on the way, or the session is.
        .canceling, .starting, .done => {},
    }
}

fn changed(self: *Login) void {
    (if (self.scrubbing) self.options.quiet else self.options.changed)(self.options.owner);
}

fn busy(self: *const Login) bool {
    return self.options.greeter.busy();
}

fn prompting(self: *const Login) bool {
    return self.options.greeter.phase == .prompting;
}

fn idleStatus(self: *const Login) []const u8 {
    if (self.options.greeter.users.len == 0) return i18n.tr("No user accounts found");
    if (self.options.greeter.sessions.len == 0) return i18n.tr("No sessions installed");
    return i18n.tr("Press Enter to log in");
}

pub fn modifiers(self: *Login, state: *gfx.xkb_state) void {
    const caps = held(state, gfx.XKB_MOD_NAME_CAPS);
    if (self.caps == caps) return;
    self.caps = caps;
    if (self.leaving == .no) self.changed();
}

fn held(state: *gfx.xkb_state, name: [*:0]const u8) bool {
    return gfx.xkb_state_mod_name_is_active(state, name, gfx.XKB_STATE_MODS_EFFECTIVE) > 0;
}

pub fn setRepeat(self: *Login, rate: i32, delay_ms: i32) void {
    self.key_repeat.setInfo(rate, delay_ms);
}

/// No key is held any more, or it means something else now.
pub fn dropKeys(self: *Login) void {
    self.key_repeat.stop();
    if (self.repeat_state) |state| gfx.xkb_state_unref(state);
    self.repeat_state = null;
    self.scheduleRepeat();
}

/// `code` is an XKB keycode, here and below.
pub fn press(self: *Login, state: *gfx.xkb_state, code: u32) void {
    if (self.repeat_state == null) self.repeat_state = gfx.xkb_state_ref(state);
    self.key(state, code);
    const repeats = gfx.xkb_keymap_key_repeats(gfx.xkb_state_get_keymap(state), code) != 0;
    self.key_repeat.press(code, repeats, self.keyRepeats(state, code), ui.key_repeat.nowMs());
    self.scheduleRepeat();
}

pub fn release(self: *Login, code: u32) void {
    self.key_repeat.release(code);
    self.scheduleRepeat();
}

/// By the classic rule: typing, the caret, and stepping through the choices.
fn keyRepeats(self: *Login, state: *gfx.xkb_state, code: u32) bool {
    if (self.leaving != .no) return false;
    const sym = gfx.xkb_state_key_get_one_sym(state, code);
    defer std.crypto.secureZero(u8, &self.scratch);
    const length = gfx.xkb_state_key_get_utf8(state, code, &self.scratch, self.scratch.len);
    const typed: []const u8 = if (length > 0 and length < self.scratch.len) self.scratch[0..@intCast(length)] else "";
    const sideways = sym == gfx.XKB_KEY_Left or sym == gfx.XKB_KEY_Right;
    const editing = ui.key_repeat.editingKey(sideways or sym == gfx.XKB_KEY_BackSpace or sym == gfx.XKB_KEY_Delete, typed);
    return policy.repeats(self.focus, self.busy(), self.focus == 0 and editing, sideways);
}

fn repeatDue(self: *Login) c_int {
    const state = self.repeat_state orelse return 0;
    if (self.key_repeat.due(ui.key_repeat.nowMs())) |code| {
        // What the key did may have changed what it would do now.
        if (self.keyRepeats(state, code)) self.key(state, code) else self.key_repeat.stop();
    }
    self.scheduleRepeat();
    return 0;
}

fn scheduleRepeat(self: *Login) void {
    // Zero turns the timer off.
    const wait = self.key_repeat.timeoutMs(ui.key_repeat.nowMs());
    self.repeat_timer.timerUpdate(if (wait) |ms| @intCast(@max(1, ms)) else 0) catch {};
}

/// A primary press or tap, in the units of a display of this size.
pub fn click(self: *Login, x: f32, y: f32, width: f32, height: f32) void {
    if (self.leaving != .no) return;
    const geo = Geometry.init(width, height);
    const eye = text_field.arrange(geo.field(), layout.fieldOptions(text_field.Options), ui.theme.shellPalette()).trailing.?;
    const greeter = self.options.greeter;
    if (geo.fieldHit(x, y, if (self.options.reveal) eye.x else std.math.inf(f32))) |target| {
        self.focus = target;
        if (target != 0) self.activate(target);
    }
    if (!self.busy()) {
        if (geo.accountHit(x, y, greeter.users.len)) |delta| {
            self.focus = policy.focus_account;
            self.choose(policy.focus_account, delta);
        }
        if (geo.sessionHit(x, y, greeter.sessions.len)) {
            self.focus = policy.focus_session;
            self.choose(policy.focus_session, 1);
        }
    }
    if (geo.powerHit(x, y)) |target| {
        self.focus = target;
        self.activate(target);
    }
    self.changed();
}

fn key(self: *Login, state: *gfx.xkb_state, code: u32) void {
    if (self.leaving != .no) return;
    const sym = gfx.xkb_state_key_get_one_sym(state, code);
    defer std.crypto.secureZero(u8, &self.scratch);
    const command = held(state, gfx.XKB_MOD_NAME_CTRL) or held(state, gfx.XKB_MOD_NAME_ALT) or held(state, gfx.XKB_MOD_NAME_LOGO);
    var typed: []const u8 = "";
    var composed = false;
    if (command) {
        self.compose.reset();
    } else if (!self.busy()) {
        if (self.compose.feed(self.options.locale, sym, &self.scratch)) |text| {
            if (text.len == 0) return;
            typed = text;
            composed = true;
        }
    }
    if (!composed) {
        const length = gfx.xkb_state_key_get_utf8(state, code, &self.scratch, self.scratch.len);
        if (length > 0 and length < self.scratch.len) typed = self.scratch[0..@intCast(length)];
    }
    const text_allowed = !command and typed.len != 0 and typed[0] >= ' ' and typed[0] != 127;
    // What a sequence made is text, whatever its last key means alone.
    const action: policy.Action = if (composed and !self.busy() and text_allowed)
        .insert
    else
        policy.keyAction(@as(Keysym, @fromBackingInt(@intCast(sym))), self.focus, self.busy(), self.prompting(), held(state, gfx.XKB_MOD_NAME_SHIFT), text_allowed);
    self.apply(action, typed);
    self.changed();
}

fn apply(self: *Login, action: policy.Action, typed: []const u8) void {
    switch (action) {
        .none => {},
        .escape => {
            self.focus = 0;
            // Also while the password is being checked, unlike the classic
            // screen: the answer to it then starts nothing.
            self.giveUp();
        },
        .focus => |backward| {
            var order: [7]u8 = undefined;
            const greeter = self.options.greeter;
            const all = policy.focusOrder(.{ .users = greeter.users.len, .sessions = greeter.sessions.len }, false, &order);
            self.focus = policy.moveFocus(all, self.focus, backward);
            if (self.focus == focus_reveal and !self.options.reveal) self.focus = policy.moveFocus(all, self.focus, backward);
        },
        .choose => |choice| self.choose(choice.target, choice.delta),
        .left => self.input.left(),
        .right => self.input.right(),
        .home => self.input.cursor = 0,
        .end => self.input.cursor = self.input.len,
        .activate => |target| self.activate(target),
        .space => _ = self.input.insert(" "),
        .backspace => self.input.backspace(),
        .delete => self.input.delete(),
        .insert => {
            if (!self.input.insert(typed)) return;
            self.focus = 0;
            if (!self.prompting()) self.status = self.idleStatus();
        },
    }
}

fn activate(self: *Login, target: u8) void {
    switch (target) {
        0, 2 => self.submit(),
        focus_reveal => if (self.reveal) self.hide() else {
            self.reveal = self.options.reveal;
        },
        // Nothing is started from here yet, not even the power commands.
        3, 4 => self.status = i18n.tr("Power service unavailable"),
        policy.focus_account, policy.focus_session => self.choose(target, 1),
        else => {},
    }
}

fn choose(self: *Login, target: u8, delta: isize) void {
    const greeter = self.options.greeter;
    if (greeter.phase != .idle) return;
    if (target == policy.focus_account) {
        if (greeter.users.len < 2) return;
        greeter.cycleUser(delta);
        self.clear();
        self.showAccount();
        self.options.outputs_changed(self.options.owner);
    } else if (target == policy.focus_session) greeter.cycleSession(delta);
    self.status = self.idleStatus();
}

fn submit(self: *Login) void {
    if (anim.nowMs() < self.retry_at) return;
    const greeter = self.options.greeter;
    if (greeter.phase == .prompting) {
        greeter.answer(self.input.value()) catch {
            self.status = i18n.tr("Lost contact with login service. Try again.");
        };
        if (greeter.phase == .authenticating) self.status = i18n.tr("Checking…");
        self.clear();
        return;
    }
    if (greeter.busy() or self.input.len == 0) return;
    self.status = greeter.begin(self.input.value()) catch |err| switch (err) {
        error.NoService => i18n.tr("No login service"),
        error.NoAccount => i18n.tr("No user accounts found"),
        error.NoSession => i18n.tr("No sessions installed"),
        else => i18n.tr("Cannot reach login service. Try again."),
    };
    self.clear();
}

fn event(owner: ?*anyopaque, what: greeter_mod.Event) void {
    const self: *Login = @ptrCast(@alignCast(owner.?));
    switch (what) {
        .status => |message| self.status = message,
        .prompt => |prompt| {
            self.clear();
            self.status = prompt.text;
            self.reveal = prompt.visible and self.options.reveal;
            self.focus = 0;
        },
        .rejected => {
            self.status = i18n.tr("Incorrect password. Try again.");
            self.retry_at = anim.nowMs() + retry_ms;
        },
        .failed => |message| {
            self.status = message;
            self.retry_at = anim.nowMs() + retry_ms;
        },
        .canceled => {}, // The status says why; the fields look usable again.
        .started => {
            self.clear();
            self.leaving = .painting;
            return self.options.quiet(self.options.owner);
        },
        .released => {
            self.released = true;
            self.leave_timer.timerUpdate(leave_ms) catch {};
            return self.finish();
        },
        // The connection is inherited and never reopened: rediwm-dm starts a
        // fresh screen.
        .disconnected => {
            self.clear();
            return self.options.leave(self.options.owner);
        },
    }
    self.changed();
}

/// Every display shows the picture that `quiet` asked for.
pub fn shown(self: *Login) void {
    if (self.scrubbing) {
        self.scrubbing = false;
        return if (self.leaving == .painting) self.options.quiet(self.options.owner) else self.changed();
    }
    if (self.leaving != .painting) return;
    self.leaving = .shown;
    self.options.greeter.reportQuiet();
    self.finish();
}

fn finish(self: *Login) void {
    if (self.leaving == .shown and self.released) self.options.leave(self.options.owner);
}

fn leaveDue(self: *Login) c_int {
    self.options.leave(self.options.owner);
    return 0;
}

fn currentMinute() i64 {
    return @divTrunc(c.time(null), 60);
}

/// Milliseconds until the clock shows something else.
pub fn tick(self: *Login) c_int {
    if (self.leaving != .no) return 0;
    const minute = currentMinute();
    if (minute != self.minute) {
        self.minute = minute;
        self.changed();
    }
    return @intCast((60 - @mod(c.time(null), 60)) * 1000 + 25);
}

fn dropAccount(self: *Login) void {
    ui.theme.global = self.default_theme;
    useFonts(); // Before the names of the old ones go.
    if (self.appearance) |*saved| saved.deinit(a);
    self.appearance = null;
    if (self.avatar) |image| image.deinit(a);
    self.avatar = null;
}

/// The selected account's colors, wallpaper and picture. One without a saved
/// look must not inherit the look of the account before it.
fn showAccount(self: *Login) void {
    self.dropAccount();
    if (self.options.greeter.selectedUser()) |user| {
        if (login_appearance.load(a, login_appearance.root, user.uid)) |saved| {
            self.appearance = saved;
            ui.theme.global = saved.tokens;
        } else |_| {}
        // Not from the home: only what the system keeps for a login screen.
        self.avatar = @import("login_avatar.zig").load(a, self.options.io, user.name, "");
    }
    useFonts();
}

/// What the shown account's session last had on its displays. Null: nothing.
pub fn outputs(self: *const Login) ?[]const login_appearance.LoginOutput {
    return if (self.appearance) |saved| saved.outputs else null;
}

/// They do not work here. False: there were none.
pub fn dropOutputs(self: *Login) bool {
    if (self.outputs() == null) return false;
    self.appearance.?.outputs = null;
    return true;
}

fn useFonts() void {
    ui.text.setFontPreferences(ui.theme.global.font, ui.theme.global.mono_font, ui.theme.global.font_rendering);
}

fn borrowed(source: ?png.Image) ?ui.paint.Image {
    const picture = source orelse return null;
    return .{ .pixels = picture.pixels, .width = picture.width, .height = picture.height };
}

pub fn paint(self: *Login, pixels: []u32, width: i32, height: i32, scale: f32) void {
    // Or it might not differ from the next picture, which would not be drawn.
    defer if (self.scrubbing) {
        pixels[0] ^= 1;
    };
    var background = screen_paint.lockBackground();
    var renderer = ui.paint.Renderer.init(pixels, width, height, scale);
    const w = @as(f32, @floatFromInt(width)) / scale;
    const h = @as(f32, @floatFromInt(height)) / scale;
    @memset(pixels, 0xff000000);
    renderer.fillRect(0, 0, w, h, .{ .color = background });
    if (borrowed(if (self.appearance) |saved| saved.wallpaper else null)) |wallpaper| {
        renderer.drawImageCover(0, 0, w, h, 0, wallpaper);
        // The wallpaper alone is as strong as on the desktop.
        background[3] = 1 - ui.theme.global.lock_wallpaper_opacity;
        if (self.leaving == .no) renderer.fillRect(0, 0, w, h, .{ .color = background });
    }
    if (self.leaving != .no) return;
    const greeter = self.options.greeter;
    const clock = @import("login_clock.zig").Clock.now(self.options.clock_24h);
    const user = greeter.selectedUser();
    const session = greeter.selectedSession();
    const painted = screen_paint.paint(&renderer, .{
        .time = clock.time(),
        .period = clock.period(),
        .date = clock.date(),
        .name = if (user) |shown_user| shown_user.real else "",
        .user = if (user) |shown_user| shown_user.name else "",
        .avatar_image = borrowed(self.avatar),
        .focus = self.focus,
        .busy = self.busy(),
        .prompting = self.prompting(),
        .reveal = self.reveal,
        .can_reveal = self.options.reveal,
        .status = if (self.caps and std.mem.eql(u8, self.status, self.idleStatus())) i18n.tr("Caps Lock is on") else self.status,
        .layout_label = "",
        .choices = .{
            .users = greeter.users.len,
            .sessions = greeter.sessions.len,
            .idle = greeter.phase == .idle,
            .session_name = if (session) |chosen| chosen.name else null,
        },
    }, &self.input, Geometry.init(w, h));
    // The classic caret blinks and glides above the picture; this one stands.
    if (painted.caret) |place| {
        var zoomed = renderer.zoomed(painted.factor);
        zoomed.fillRect(place.origin_x + place.offset, place.y, place.w, place.h, .{ .color = ui.theme.shellPalette().caretColor() });
    }
}
