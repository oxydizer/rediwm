//! Authentication and input: PAM results, submitting, account and session choices, focus order, keys and clicks.

const i18n = @import("i18n");
const std = @import("std");
const Child = @import("child.zig");
const wlr = @import("wlroots");
const xkb = @import("xkbcommon");
const Output = @import("../Output.zig");
const gpa = @import("../main.zig").gpa;
const ui = @import("ui");
const anim = @import("ui").anim;
const greeter_mod = @import("greeter.zig");
const lock_controls = @import("lock_controls.zig");
const power_cmd = @import("power.zig");
const Greeter = greeter_mod.Greeter;
const text_field = ui.widgets.field;
const lock_mod = @import("lock.zig");
const Lock = lock_mod.Lock;
const focus_policy = @import("login_screen_focus.zig");
const focus_account = lock_mod.focus_account;
const focus_session = lock_mod.focus_session;
const Geometry = lock_mod.Geometry;
const lock_view = @import("lock_view.zig");
const field_options = lock_mod.field_options;
const powerExited = Lock.powerExited;

pub fn submit(self: *Lock) void {
    if (self.greeter) |greeter| return self.submitGreeter(greeter);
    @import("lock_auth.zig").submit(self, self.server.wl_server.getEventLoop());
}

pub fn submitGreeter(self: *Lock, greeter: *Greeter) void {
    if (anim.nowMs() < self.retry_at) return;
    defer self.changed();
    if (greeter.phase == .prompting) {
        greeter.answer(self.field().value()) catch {
            self.status = i18n.tr("Lost contact with login service. Try again.");
        };
        if (greeter.phase == .authenticating) self.status = i18n.tr("Checking…");
        self.clear();
        return;
    }
    if (greeter.busy() or self.input.len == 0) return;
    self.status = greeter.begin(self.field().value()) catch |err| switch (err) {
        error.NoService => i18n.tr("No login service"),
        error.NoAccount => i18n.tr("No user accounts found"),
        error.NoSession => i18n.tr("No sessions installed"),
        else => i18n.tr("Cannot reach login service. Try again."),
    };
    self.clear();
}

/// Greeter: account or session choice changed.
pub fn choose(self: *Lock, target: u8, delta: isize) void {
    const greeter = self.greeter orelse return;
    if (greeter.phase != .idle) return;
    if (target == focus_account) {
        if (greeter.users.len < 2) return;
        greeter.cycleUser(delta);
        self.clear();
        self.showAccount();
    } else if (target == focus_session) {
        greeter.cycleSession(delta);
    }
    self.status = self.idleStatus();
}

/// Tab order; greeter mode adds the account and session choosers.
pub fn focusOrder(self: *const Lock, buf: *[7]u8) []const u8 {
    const choices: ?focus_policy.Choices = if (self.greeter) |g| .{ .users = g.users.len, .sessions = g.sessions.len } else null;
    return focus_policy.focusOrder(choices, lock_view.layoutButtonShown(self), buf);
}

pub fn moveFocus(self: *Lock, backward: bool) void {
    var buf: [7]u8 = undefined;
    self.focus = focus_policy.moveFocus(self.focusOrder(&buf), self.focus, backward);
}

pub fn modifiers(self: *Lock, mods: wlr.Keyboard.ModifierMask) void {
    if (self.caps == mods.caps) return;
    self.caps = mods.caps;
    self.changed();
}

/// Which held keys `Keyboard` repeats: typing and caret keys in the
/// field, and stepping through the greeter's account and session
/// choices. Buttons, Return and Escape fire once.
pub fn keyRepeats(self: *const Lock, sym: xkb.Keysym, utf8: []const u8) bool {
    return focus_policy.repeats(self.focus, self.busy(), self.focus == 0 and @import("../input/repeat_keys.zig").editing(sym, utf8), sym == xkb.Keysym.Left or sym == xkb.Keysym.Right);
}

pub fn key(self: *Lock, sym: xkb.Keysym, utf8: []const u8, mods: wlr.Keyboard.ModifierMask) void {
    // On the way out (the greeter's, or a session's logout) the screen
    // shows no UI to answer: nothing may unlock or change it.
    if (self.leave.active) return;
    self.caps = mods.caps;
    self.caret_edit_ms = anim.nowMs();
    defer self.changed();
    const text_allowed = !mods.ctrl and !mods.alt and !mods.logo and utf8.len != 0 and utf8[0] >= 32 and utf8[0] != 127;
    switch (focus_policy.keyAction(sym, self.focus, self.busy(), self.prompting(), mods.shift, text_allowed)) {
        .none => {},
        .escape => {
            self.clear();
            self.confirm = null;
            self.focus = 0;
            if (self.prompting()) {
                self.greeter.?.cancel();
                self.status = i18n.tr("Sign-in canceled");
            } else if (!self.busy()) self.status = self.idleStatus();
        },
        .focus => |backward| self.moveFocus(backward),
        .choose => |choice| self.choose(choice.target, choice.delta),
        .left => self.field().left(),
        .right => self.field().right(),
        .home => self.input.cursor = 0,
        .end => self.input.cursor = self.input.len,
        .activate => |target| self.activate(target),
        .space => _ = self.field().insert(" "),
        .backspace => self.field().backspace(),
        .delete => self.field().delete(),
        .insert => {
            if (!self.field().insert(utf8)) return;
            self.focus = 0;
            self.confirm = null;
            if (!self.prompting()) self.status = self.idleStatus();
        },
    }
}

pub fn activate(self: *Lock, focus: u8) void {
    switch (focus) {
        0, 2 => self.submit(),
        1 => self.reveal = !self.reveal,
        lock_mod.focus_layout => if (self.server.input_sources) |sources| sources.cycleLayouts(),
        3, 4 => {
            if (self.power_child != null) return;
            const reboot = focus == 4;
            if (self.confirm == null or self.confirm.? != reboot) {
                self.clear();
                self.confirm = reboot;
                self.status = if (reboot) i18n.tr("Restart? Activate Restart again to confirm.") else i18n.tr("Power off? Activate Power again to confirm.");
                return;
            }
            self.confirm = null;
            // systemctl/loginctl delegate to logind/polkit; no privileged
            // syscall or shell interpolation. Never request an interactive
            // auth agent behind the locked screen.
            var argv: [4][]const u8 = undefined;
            const command = power_cmd.commandArgv(&argv, if (reboot) .reboot else .poweroff, false, true) orelse {
                self.status = i18n.tr("Power service unavailable");
                return;
            };
            var child = std.process.spawn(self.server.io, .{ .argv = command }) catch {
                self.status = i18n.tr("Power service unavailable");
                return;
            };
            self.power_child = Child.watch(gpa, self.server.wl_server.getEventLoop(), child.id.?, self, powerExited) catch {
                child.kill(self.server.io);
                self.status = i18n.tr("Power service unavailable");
                return;
            };
            self.status = i18n.tr("Requesting power action…");
        },
        focus_account, focus_session => self.choose(focus, 1),
        else => {},
    }
}

pub fn click(self: *Lock, x: f64, y: f64) void {
    if (self.leave.active) return;
    if (self.controlsAt(x, y)) |at| {
        self.showControls(at.hit.kind);
        switch (at.hit.part) {
            .icon => if (at.hit.kind == .volume) lock_controls.toggleMute(self.server),
            .track => self.controls.beginDrag(self.server, at.hit.kind, at.left, at.span, @floatCast(x)),
        }
        self.server.scheduleFrames();
        return;
    }
    const out = Output.atLayout(self.server, x, y) orelse return;
    const cached = out.cached_box;
    const geo = Geometry.init(@floatFromInt(cached.width), @floatFromInt(cached.height));
    const px: f32 = @floatCast(x - @as(f64, @floatFromInt(cached.x)));
    const py: f32 = @floatCast(y - @as(f64, @floatFromInt(cached.y)));
    const eye = text_field.arrange(geo.field(), field_options, ui.theme.shellPalette()).trailing.?;
    if (geo.fieldHit(px, py, eye.x)) |target| {
        self.focus = target;
        if (target != 0) self.activate(target);
    }
    if (self.greeter) |greeter| if (!self.busy()) {
        if (geo.accountHit(px, py, greeter.users.len)) |delta| {
            self.focus = focus_account;
            self.choose(focus_account, delta);
        }
        if (geo.sessionHit(px, py, greeter.sessions.len)) {
            self.focus = focus_session;
            self.choose(focus_session, 1);
        }
    };
    if (lock_view.layoutButtonShown(self) and geo.layoutHit(px, py)) {
        self.focus = lock_mod.focus_layout;
        self.activate(lock_mod.focus_layout);
    }
    if (geo.powerHit(px, py)) |target| {
        self.focus = target;
        self.activate(target);
    }
    self.changed();
}
