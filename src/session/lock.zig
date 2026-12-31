//! Built-in session lock. The opaque per-output guard exists before locking;
//! optional wallpaper/UI allocation never determines desktop confidentiality.
//!
//! Greeter mode (`rediwm --greeter`) is the same lock that never unlocks: it
//! picks an account and session and signs in through rediwm-dm, then exits.
const i18n = @import("i18n");
const std = @import("std");
const platform = @import("platform");
const Child = @import("child.zig");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const col = @import("../color.zig");
const xkb = @import("xkbcommon");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const GuardScene = @import("../capture/prompt_scene.zig");
const gpa = @import("../main.zig").gpa;
const Buffer = @import("../panel_buffer.zig").PanelBuffer;
const ui = @import("ui");
const text = @import("ui").text;
const png = @import("../png.zig");
const anim = @import("ui").anim;
const greeter_mod = @import("greeter.zig");
const ClientLock = @import("client_lock.zig").ClientLock;
const lock_controls = @import("lock_controls.zig");
const power_cmd = @import("power.zig");
const Controls = lock_controls.Controls;
const CaretOverlay = @import("../caret_overlay.zig").CaretOverlay;
const Greeter = greeter_mod.Greeter;
const login_appearance = @import("login_appearance.zig");
const ImageBuffer = @import("../ImageBuffer.zig");
const lock_account = @import("lock_account.zig");
const lock_events = @import("lock_events.zig");
const lock_input = @import("lock_input.zig");
pub const c = @import("c");
const text_field = ui.widgets.field;
const SecretInput = ui.widgets.secret_input.Input;
const authentication = @import("lock_auth.zig");
const Auth = authentication.Auth;
extern fn rediwm_account([*]u8, usize, [*]u8, usize, [*]u8, usize) c_int;
extern fn rediwm_secret_clear([*]u8, usize) void;

pub fn clearKeyScratch(bytes: []u8) void {
    rediwm_secret_clear(bytes.ptr, bytes.len);
}

pub const Lock = struct {
    server: *Server,
    generation: u64 = 0,
    installed_at: ?*const Lock = null,
    head_ids: [max_heads]usize = undefined,
    head_count: usize = 0,
    output_watermark: usize = 0,
    guards: ?[]GuardScene = null,
    /// Handles the clock and transient controls deadlines.
    timer: *wl.EventSource,
    user: [256]u8 = @splat(0),
    name: [256]u8 = @splat(0),
    password: [512:0]u8 = @splat(0),
    /// Edits `password`; reach it through `field()`.
    input: SecretInput = .{ .storage = &.{} },
    reveal: bool = false,
    caps: bool = false,
    focus: u8 = 0, // password, reveal, unlock, power, restart, account, session
    auth: ?*Auth = null,
    /// Readable when `auth` has a result; only set while `auth` is.
    auth_source: ?*wl.EventSource = null,
    /// Set in greeter mode: rediwm-dm, not PAM, decides, and success exits.
    greeter: ?*Greeter = null,
    greeter_appearance_root: []const u8 = login_appearance.root,
    greeter_default_theme: ui.theme.Theme = .{},
    greeter_appearance: ?login_appearance.Saved = null,
    greeter_wallpaper: ?*ImageBuffer = null,
    /// Who started the lock. Only a client lock whose client died may be
    /// taken over by a new ext-session-lock client.
    origin: enum { builtin, client } = .builtin,
    /// The ext-session-lock client drawing over this lock, if any.
    client: ?*ClientLock = null,
    status: []const u8 = unlock_hint,
    /// Last key into the lock: restarts the field caret's blink phase.
    caret_edit_ms: i64 = 0,
    retry_at: i64 = 0,
    revision: u64 = 1,
    minute: i64 = -1,
    controls_visible: bool = false,
    controls_hide_at: i64 = 0,
    confirm: ?bool = null, // false = power off, true = reboot
    power_child: ?*Child = null,
    avatar: ?png.Image = null,
    /// Volume and brightness sliders; none in the greeter.
    controls: Controls = .{},
    /// The active keyboard layout's text for the layout button; empty hides
    /// it (one layout, or the greeter). Copied, so painting needs no server.
    layout_label: [24]u8 = undefined,
    layout_label_len: u8 = 0,
    /// Greeter only: the fade to the quiet frame after the session was
    /// accepted (`greeter_leave.zig`).
    leave: @import("greeter_leave.zig").State = .{},

    pub fn start(server: *Server) void {
        server.prompt_capture.lose(.lock);
        if (server.locker != null) return;
        _ = create(server, .builtin) catch |err| std.log.err("Cannot lock: {}", .{err});
    }

    /// Locks now. A client lock still needs its PAM account: the built-in
    /// screen is the fallback if the client dies.
    pub fn create(server: *Server, origin: @FieldType(Lock, "origin")) !*Lock {
        server.prompt_capture.lose(.lock); // Also covers client locks.
        std.debug.assert(server.locker == null);
        const self = try gpa.create(Lock);
        errdefer gpa.destroy(self);
        self.* = .{ .server = server, .timer = undefined, .origin = origin, .status = i18n.tr("Press Enter to unlock") };
        var home: [4096]u8 = @splat(0);
        if (rediwm_account(&self.user, self.user.len, &self.name, self.name.len, &home, home.len) != 0) return error.NoAccount;
        self.timer = try server.wl_server.getEventLoop().addTimer(*Lock, tick, self);
        self.engage();
        self.loadAvatar(std.mem.sliceTo(&home, 0));
        return self;
    }

    /// Covers every output with the greeter until rediwm-dm starts a session.
    pub fn startGreeter(server: *Server) !void {
        std.debug.assert(server.locker == null);
        const greeter = try Greeter.create(server.io, server.wl_server.getEventLoop(), server.environ);
        errdefer greeter.destroy();
        const self = try gpa.create(Lock);
        errdefer gpa.destroy(self);
        self.* = .{ .server = server, .timer = undefined, .greeter = greeter, .greeter_default_theme = server.config.theme };
        self.timer = try server.wl_server.getEventLoop().addTimer(*Lock, tick, self);
        greeter.owner = self;
        greeter.notify = greeterEvent;
        self.engage();
        self.showAccount();
        self.status = self.idleStatus();
        std.log.info("greeter: {d} account(s), {d} session(s), login service {s}", .{
            greeter.users.len,
            greeter.sessions.len,
            if (greeter.client != null) "connected" else "not running (REDIWM_GREETER_FD unset)",
        });
    }

    // Compositor thread only. Never reset on Server reinitialization or wrap.
    var last_generation: u64 = 0;

    fn install(self: *Lock) void {
        const server = self.server;
        server.locker = self;
        server.active_lock_generation = 0;
        // An abandoned client lock can acquire a different client in place.
        // Neither that fallback nor the greeter has a built-in lock identity.
        if (self.origin != .builtin or self.greeter != null or self.generation != 0) return;
        last_generation = std.math.add(u64, last_generation, 1) catch return;
        self.generation = last_generation;
        self.installed_at = self;
        self.output_watermark = server.next_output_id;
        var it = server.outputs.iterator(.forward);
        while (it.next()) |out| {
            if (self.head_count == self.head_ids.len or out.server != server or !out.isAvailable() or
                out.id == 0 or out.id >= self.output_watermark) return;
            for (self.head_ids[0..self.head_count]) |id| if (id == out.id) return;
            self.head_ids[self.head_count] = out.id;
            self.head_count += 1;
        }
        if (self.head_count != 0) server.active_lock_generation = self.generation;
    }

    fn retireIdentity(self: *Lock) void {
        if (self.generation != 0 and self.server.active_lock_generation == self.generation)
            self.server.active_lock_generation = 0;
    }

    /// Identity only. No claims about rendered content, presentation or retirement.
    pub const HeadIdentity = struct {
        generation: u64,
        id: usize,

        pub fn matches(self: HeadIdentity, server: *Server, output: *const Output) bool {
            const live = headIdentity(server, output) orelse return false;
            return self.generation == live.generation and self.id == live.id;
        }
    };

    pub fn headIdentity(server: *Server, output: *const Output) ?HeadIdentity {
        // Check the live generation before following locker. Shutdown may
        // destroy the lock directly without running the unlock sequence.
        if (server.active_lock_generation == 0) return null;
        const lock = server.locker orelse return null;
        if (lock.server != server or lock.installed_at != lock or lock.generation != server.active_lock_generation or
            lock.origin != .builtin or lock.greeter != null or lock.client != null or
            server.next_output_id != lock.output_watermark) return null;
        var it = server.outputs.iterator(.forward);
        var count: usize = 0;
        var found: ?HeadIdentity = null;
        while (it.next()) |out| : (count += 1) {
            if (count >= lock.head_count or out.server != server or out.id != lock.head_ids[count] or
                !out.isAvailable()) {
                lock.retireIdentity();
                return null;
            }
            if (out == output) found = .{ .generation = lock.generation, .id = out.id };
        }
        if (count != lock.head_count) {
            lock.retireIdentity();
            return null;
        }
        return found;
    }

    const max_heads = 64;

    // Match the presentation ledger's 128 MiB ARGB budget. Reserve equal
    // shares, so a later head can never consume another slot's allowance.
    fn guardFits(count: usize, width: i32, height: i32) bool {
        if (count == 0 or count > max_heads or width <= 0 or height <= 0) return false;
        const total_pixels: usize = 128 * 1024 * 1024 / @sizeOf(u32);
        const share: i64 = @intCast(total_pixels / count);
        return @as(i64, width) * height <= @min(share, 4096 * 2160);
    }

    fn guardSlot(self: *Lock, identity: HeadIdentity, output: *const Output) ?usize {
        if (self.head_count == 0 or self.head_count > self.head_ids.len or
            self.installed_at != self or self.server.locker != self or
            !identity.matches(self.server, output)) return null;
        for (self.head_ids[0..self.head_count], 0..) |id, i| {
            if (id == identity.id) return i;
        }
        return null;
    }

    fn guardKey(self: *Lock, identity: HeadIdentity) GuardScene.GuardKey {
        return .{ .owner = self, .generation = identity.generation, .head_id = identity.id };
    }

    // Dormant CPU-only producer. Never import a caller's image or replace a
    // slot during this generation. The returned buffer is borrowed.
    fn buildGuard(self: *Lock, identity: HeadIdentity, output: *const Output) !*wlr.Buffer {
        const i = self.guardSlot(identity, output) orelse return error.InvalidGuard;
        // guardSlot verified the full live roster. Preflight every member
        // before allocating even the slot array, regardless of build order.
        var it = self.server.outputs.iterator(.forward);
        while (it.next()) |out| {
            if (!guardFits(self.head_count, out.wlr_output.width, out.wlr_output.height))
                return error.InvalidHeadBudget;
        }
        if (self.guards == null) {
            const slots = try gpa.alloc(GuardScene, self.head_count);
            for (slots) |*slot| slot.* = .{};
            self.guards = slots;
        }
        const slot = &self.guards.?[i];
        const binding = self.guardKey(identity);
        try slot.constructGuard(binding, output.wlr_output.width, output.wlr_output.height);
        const base = slot.guardBuffer(binding) orelse return error.InvalidGuard;
        return base;
    }

    fn ownsGuard(server: *Server, identity: HeadIdentity, output: *const Output, candidate: *const wlr.Buffer) bool {
        if (server.active_lock_generation == 0 or server.active_lock_generation != identity.generation) return false;
        const self = server.locker orelse return false;
        const i = self.guardSlot(identity, output) orelse return false;
        const slots = self.guards orelse return false;
        const base = slots[i].guardBuffer(self.guardKey(identity)) orelse return false;
        return base == candidate and base.width == output.wlr_output.width and base.height == output.wlr_output.height;
    }

    // No presentation consumer exists. Only trusted teardown drops custody.
    fn releaseGuards(self: *Lock) void {
        const slots = self.guards orelse return;
        self.guards = null;
        for (slots) |*slot| slot.revoke();
        gpa.free(slots);
    }

    pub fn engage(self: *Lock) void {
        const server = self.server;
        // First, so a crash anywhere below still restarts the session locked.
        announce(server, true);
        _ = c.mlock(&self.password, self.password.len);
        platform.process.denyDumps() catch {};
        server.world.overview.cancel(&server.world);
        server.switcher.cancel();
        server.screenshot_selector.cancel();
        self.install();
        // Settings drops what it typed and shows nothing new until unlocked.
        server.settingsChanged();
        @import("../effects/desktop_cube.zig").cancelAll(server);
        @import("../storage/session_owner.zig").configure(server, server.config.automount_removable);
        server.clipboard_history.read.cancel();
        @import("../taskbar/preview.zig").closeAll(server);
        server.recording.stop();
        @import("../world/panorama.zig").close(server);
        server.input.start_key = null;
        if (server.xwayland) |xwayland| xwayland.pointer_queue.reset(xwayland);
        self.refreshLayoutLabel();
        if (server.bluetooth) |bluetooth| bluetooth.closed();
        @import("../extra_protocols.zig").rediwm_protocols_revoke(server.extra_protocols);
        if (server.input.gesture == .compositor_swipe) server.input.handleSwipeEnd(0, true);
        server.world.mini_map.hide();
        if (server.ipc) |ipc| {
            ipc.wait_mgr.failAll("SessionLocked");
            server.shell.client_inspection.failAll("SessionLocked");
        }
        if (server.polkit) |agent| agent.pauseForLock();
        // Clear undo state on lock: restoring spatial state across a screen
        // lock session would be confusing (different user context).
        if (server.input.tiling_grab != null) server.input.finishTilingGrab(false);
        server.undo.clear();
        var keyboards = server.input.keyboards.iterator(.forward);
        while (keyboards.next()) |keyboard| keyboard.cancelHardware();
        server.input.cancelResize();
        server.input.cursor_mode = .passthrough;
        server.input.grabbed_toplevel = null;
        server.input.pan_session = null;
        if (server.desktop) |desktop| desktop.yieldKeyboard();
        server.input.desktop_grab = false;
        server.input.active_buttons = 0;
        server.input.seat.keyboardEndGrab();
        server.input.seat.pointerEndGrab();
        server.input.window_menu.close();
        server.input.seat.keyboardClearFocus();
        server.input.seat.pointerClearFocus();
        server.input.setDefaultCursor();
        ui.input.reset();
        var iterator = server.outputs.iterator(.forward);
        while (iterator.next()) |out| {
            out.closeStartMenu();
            out.closePowerMenu();
            if (out.volume_popup) |popup| popup.close();
            out.closeBattery();
            out.closeWifi();
            out.closeTransfers();
            out.frame_retry.reset();
            out.lock_view.cover(out);
            out.lock_commit_pending = out.isAvailable();
        }
        // The greeter runs no audio and no external tools.
        if (self.greeter == null) {
            server.brightness.query(server);
            _ = self.controls.refresh(server);
        }
        // Opening a credential screen starts the same decorative clock as
        // opening a desktop field. No other effects are enabled under lock.
        server.laser.noteInput(server, ui.anim.nowMs());
        self.changed();
        self.minute = @divTrunc(c.time(null), 60);
        self.scheduleClock();
    }

    /// Wakes for the next clock minute or transient controls timeout.
    pub fn scheduleClock(self: *Lock) void {
        var delay: i64 = (60 - @mod(c.time(null), 60)) * 1000 + 25;
        if (self.controls_visible and self.controls_hide_at > 0) {
            delay = @min(delay, @max(1, self.controls_hide_at - anim.nowMs()));
        }
        self.timer.timerUpdate(@intCast(delay)) catch {};
    }

    /// Everyone outside the compositor who tracks the lock: rediwm-session,
    /// so a crash restarts locked, and logind's LockedHint.
    pub fn announce(server: *Server, locked: bool) void {
        @import("activation.zig").reportLocked(server.environ, locked);
        if (server.power) |power| power.link.lockChanged(locked);
    }

    /// Whether every available output has committed a frame with the lock
    /// covering it (`Output.lock_commit_pending`).
    pub fn covered(self: *const Lock) bool {
        var iterator = self.server.outputs.iterator(.forward);
        while (iterator.next()) |out| {
            if (out.lock_commit_pending and out.isAvailable()) return false;
        }
        return true;
    }

    /// An output committed a covered frame, went dark or went away.
    pub fn outputCovered(self: *Lock) void {
        if (self.client) |client| client.checkLocked();
        if (self.covered()) if (self.server.power) |power| power.link.lockCovered();
    }

    pub const showAccount = lock_account.showAccount;
    pub const applyAccountAppearance = lock_account.applyAccountAppearance;
    pub const clearAccountAppearance = lock_account.clearAccountAppearance;
    pub const idleStatus = lock_account.idleStatus;
    pub const busy = lock_account.busy;
    pub const prompting = lock_account.prompting;
    pub const greeterEvent = lock_account.greeterEvent;
    pub const loadAvatar = lock_account.loadAvatar;
    pub const readAvatar = lock_account.readAvatar;

    /// The password editor, bound to `password` on every access so a moved
    /// `Lock` (tests build them on the stack) never leaves it dangling. The
    /// last byte stays zero: PAM reads `password` as a C string.
    pub fn field(self: *Lock) *SecretInput {
        self.input.storage = self.password[0 .. self.password.len - 1];
        return &self.input;
    }

    pub fn clear(self: *Lock) void {
        rediwm_secret_clear(&self.password, self.password.len);
        self.input.len = 0;
        self.input.cursor = 0;
        self.reveal = false;
    }

    pub fn destroy(self: *Lock) void {
        self.retireIdentity();
        self.releaseGuards();
        if (self.client) |client| client.end();
        self.timer.remove();
        @import("greeter_leave.zig").deinit(self);
        if (self.power_child) |child| child.detach();
        authentication.cancel(self);
        if (self.greeter) |greeter| {
            self.clearAccountAppearance();
            greeter.destroy();
        }
        self.clear();
        _ = c.munlock(&self.password, self.password.len);
        if (self.avatar) |avatar| avatar.deinit(gpa);
        gpa.destroy(self);
    }

    /// Ends the lock after PAM success or the lock client's own unlock.
    pub fn release(self: *Lock) void {
        self.retireIdentity();
        // Greeter mode never starts PAM; only rediwm-dm can end it.
        std.debug.assert(self.greeter == null);
        const server = self.server;
        server.input.seat.keyboardEndGrab();
        server.input.seat.pointerEndGrab();
        server.input.seat.keyboardClearFocus();
        server.input.seat.pointerClearFocus();
        server.locker = null;
        server.settingsChanged();
        @import("../storage/session_owner.zig").configure(server, server.config.automount_removable);
        // Clear undo across the lock boundary.
        server.undo.clear();
        var iterator = server.outputs.iterator(.forward);
        while (iterator.next()) |out| {
            out.lock_view.hide();
            out.lock_commit_pending = false;
        }
        self.destroy();
        if (server.polkit) |agent| agent.resumeAfterLock();
        if (server.world.toplevels.first()) |top| server.world.focus(top);
        server.scheduleFrames();
        announce(server, false);
    }

    /// The lock client died without unlocking: the built-in screen takes over.
    pub fn clientGone(self: *Lock) void {
        self.focus = 0;
        self.status = i18n.tr("Press Enter to unlock");
        self.changed();
    }

    pub const changed = lock_events.changed;
    pub const themeChanged = lock_events.themeChanged;
    pub const inputSourceChanged = lock_events.inputSourceChanged;
    pub const refreshLayoutLabel = lock_events.refreshLayoutLabel;
    pub const controlsChanged = lock_events.controlsChanged;
    pub const showControl = lock_events.showControl;
    pub const showControls = lock_events.showControls;
    pub const controlsAt = lock_events.controlsAt;
    pub const pointerMoved = lock_events.pointerMoved;
    pub const pointerReleased = lock_events.pointerReleased;
    pub const powerExited = lock_events.powerExited;
    pub const tick = lock_events.tick;

    pub const submit = lock_input.submit;
    pub const submitGreeter = lock_input.submitGreeter;
    pub const choose = lock_input.choose;
    pub const focusOrder = lock_input.focusOrder;
    pub const moveFocus = lock_input.moveFocus;
    pub const modifiers = lock_input.modifiers;
    pub const keyRepeats = lock_input.keyRepeats;
    pub const key = lock_input.key;
    pub const activate = lock_input.activate;
    pub const click = lock_input.click;
};

pub const ControlsAt = struct { hit: lock_controls.Hit, left: f32, span: f32 };

/// What the volume/brightness block of a `w` x `h` output has at an
/// output-local point: the control, and its track's left edge and width in
/// the same pixels.
pub fn controlsPick(controls: *const Controls, w: f32, h: f32, px: f32, py: f32) ?ControlsAt {
    if (controls.rows() == 0) return null;
    const geo = Geometry.init(w, h);
    const box = geo.controlsBox(controls.height());
    const origin_x: f32 = @floatFromInt(box.x);
    const origin_y: f32 = @floatFromInt(box.y);
    const hit = controls.pick((px - origin_x) / geo.s, (py - origin_y) / geo.s) orelse return null;
    return .{ .hit = hit, .left = origin_x + lock_controls.track_x * geo.s, .span = lock_controls.track_w * geo.s };
}

pub const unlock_hint = "Press Enter to unlock";
pub const login_hint = "Press Enter to log in";
pub const focus_account: u8 = 5;
pub const focus_session: u8 = 6;
/// The keyboard layout button (`lock_view.layoutButtonShown`).
pub const focus_layout: u8 = 7;

const lock_view = @import("lock_view.zig");
pub const Geometry = lock_view.Geometry;
pub const field_options = lock_view.field_options;
pub const View = lock_view.View;
pub const ControlsKey = lock_view.ControlsKey;
pub const lockBackground = lock_view.lockBackground;
pub const label = lock_view.label;
pub const Painted = lock_view.Painted;
pub const paint = lock_view.paint;
pub const paintChoices = lock_view.paintChoices;

// Only the disposable headless fixture installs these listeners. Keep the
// lock and both outputs alive until the listeners have been removed.
const GuardReplay = if (@import("builtin").is_test) struct {
    const Self = @This();
    const Presentation = @import("../capture/prompt_presentation.zig");
    extern fn rediwm_prompt_output_isolated(output: *wlr.Output) bool;

    output: *Output,
    identity: Lock.HeadIdentity,
    image: *wlr.Buffer,
    seq: u32 = 0,
    phase: Presentation.Phase = .pending,
    accepted: bool = false,
    failed: bool = false,
    consumed: bool = false,
    commit: wl.Listener(*wlr.Output.event.Commit) = .init(onCommit),
    present: wl.Listener(*wlr.Output.event.Present) = .init(onPresent),

    fn attach(self: *Self) void {
        self.output.wlr_output.events.commit.add(&self.commit);
        self.output.wlr_output.events.present.add(&self.present);
    }

    fn detach(self: *Self) void {
        self.present.link.remove();
        self.commit.link.remove();
    }

    fn live(self: *Self) bool {
        const out = self.output;
        return !self.failed and rediwm_prompt_output_isolated(out.wlr_output) and
            Lock.ownsGuard(out.server, self.identity, out, self.image);
    }

    fn submit(self: *Self) !void {
        errdefer self.failed = true;
        const raw = self.output.wlr_output;
        if (self.seq != 0 or !self.live() or raw.commit_seq == 0xffffffff) return error.InvalidGuard;
        if (raw.frame_pending) return error.GuardFramePending;
        const previous = raw.commit_seq;
        var state = wlr.Output.State.init();
        defer state.finish();
        state.setBuffer(self.image);
        if (!raw.testState(&state) or !self.live() or raw.commit_seq != previous or
            !Presentation.matchesCpuState(&state, self.image, raw.width, raw.height, false))
            return error.InvalidGuard;
        self.seq = previous + 1;
        if (!raw.commitState(&state) or !self.live() or self.phase == .pending or raw.commit_seq != self.seq)
            return error.GuardCommitFailed;
        self.accepted = true;
    }

    fn exact(self: *Self, raw: *wlr.Output, seq: u32) bool {
        return self.seq != 0 and self.seq == seq and raw == self.output.wlr_output and
            raw.commit_seq == seq and self.live();
    }

    fn onCommit(listener: *wl.Listener(*wlr.Output.event.Commit), event: *wlr.Output.event.Commit) void {
        const self: *Self = @fieldParentPtr("commit", listener);
        const raw = self.output.wlr_output;
        if (event.output != raw or !self.exact(raw, raw.commit_seq) or
            !self.phase.acceptsCpu(self.image, event.state.buffer) or
            !Presentation.matchesCpuState(event.state, self.image, raw.width, raw.height, true)) {
            self.failed = true;
            return;
        }
        self.phase = .committed;
    }

    fn onPresent(listener: *wl.Listener(*wlr.Output.event.Present), event: *wlr.Output.event.Present) void {
        const self: *Self = @fieldParentPtr("present", listener);
        const raw = self.output.wlr_output;
        if (event.output != raw or !self.exact(raw, event.commit_seq) or !self.phase.acceptsPresent(event.presented)) {
            self.failed = true;
            return;
        }
        self.phase = .presented;
    }

    fn take(self: *Self) bool {
        if (self.consumed or !self.accepted or self.phase != .presented or
            !self.exact(self.output.wlr_output, self.seq)) return false;
        self.consumed = true;
        return true;
    }
} else void;

test "lock guard budget rejects oversized frozen rosters before allocation" {
    try std.testing.expect(!Lock.guardFits(0, 1, 1));
    try std.testing.expect(!Lock.guardFits(65, 1, 1));
    try std.testing.expect(!Lock.guardFits(1, 0, 1));
    try std.testing.expect(!Lock.guardFits(1, 1, -1));
    try std.testing.expect(!Lock.guardFits(1, 4096, 2161));
    try std.testing.expect(Lock.guardFits(1, 4096, 2160));
    try std.testing.expect(!Lock.guardFits(4, 4096, 2160));
    try std.testing.expect(Lock.guardFits(64, 1024, 512));
    try std.testing.expect(!Lock.guardFits(64, 1024, 513));
}

test "lock head identity expires on replacement, address reuse and destruction" {
    const display = try wl.Server.create();
    defer display.destroy();
    const backend = try wlr.Backend.createHeadless(display.getEventLoop());
    defer backend.destroy();
    var scene = try sn.TestScene.create();
    defer scene.destroy();
    var server: Server = undefined;
    server.locker = null;
    server.active_lock_generation = 0;
    server.next_output_id = 3;
    server.outputs.init();
    var outputs: [2]Output = undefined;
    for (&outputs, 1..) |*out, id| {
        const raw = try backend.headlessAddOutput(1280, 720);
        var state = wlr.Output.State.init();
        defer state.finish();
        state.setEnabled(true);
        try std.testing.expect(raw.commitState(&state));
        out.* = .{ .server = &server, .id = id, .wlr_output = raw, .lock_view = try View.create(&scene.nodes.tree) };
        server.outputs.append(out);
    }
    // The previous identity-only fixture did not start the backend. A real
    // commit/present proof requires ordinary headless frame delivery, not a
    // fabricated frame_pending reset. Wait for each enabled output to idle.
    try backend.start();
    for (0..20) |_| {
        if (!outputs[0].wlr_output.frame_pending and !outputs[1].wlr_output.frame_pending) break;
        try display.getEventLoop().dispatch(50);
    }
    try std.testing.expect(!outputs[0].wlr_output.frame_pending and !outputs[1].wlr_output.frame_pending);
    const head = &outputs[0];
    try std.testing.expect(Lock.headIdentity(&server, head) == null);

    // Exercise the installation boundary without account lookup or input.
    const lock = try gpa.create(Lock);
    const timer = display.getEventLoop().addTimer(*Lock, Lock.tick, lock) catch |err| {
        gpa.destroy(lock);
        return err;
    };
    lock.* = .{ .server = &server, .timer = timer };
    var alive = true;
    defer if (alive) lock.destroy();
    lock.install();
    const first = Lock.headIdentity(&server, head) orelse return error.MissingLockIdentity;
    try std.testing.expect(first.matches(&server, head));
    try std.testing.expect(!first.matches(&server, &outputs[1]));
    outputs[1].id = head.id;
    try std.testing.expect(!first.matches(&server, head));
    outputs[1].id = 2;
    try std.testing.expect(!first.matches(&server, head));

    lock.retireIdentity();
    server.locker = null;
    // A client lock remains ineligible even while its client is absent.
    lock.* = .{ .server = &server, .timer = timer, .origin = .client };
    lock.install();
    try std.testing.expect(Lock.headIdentity(&server, head) == null);
    server.locker = null;
    lock.* = .{ .server = &server, .timer = timer };
    lock.install();
    const second = Lock.headIdentity(&server, head) orelse return error.MissingLockIdentity;
    try std.testing.expect(second.generation > first.generation and !first.matches(&server, head));
    try std.testing.expect(second.matches(&server, head));
    const other = Lock.headIdentity(&server, &outputs[1]) orelse return error.MissingLockIdentity;
    const black = try lock.buildGuard(second, head);
    const peer = try lock.buildGuard(other, &outputs[1]);
    try std.testing.expect(Lock.ownsGuard(&server, second, head, black));
    try std.testing.expect(!Lock.ownsGuard(&server, second, head, peer));
    try std.testing.expect(!Lock.ownsGuard(&server, other, head, black));
    try std.testing.expectError(error.InvalidGuard, lock.buildGuard(second, head));
    // Even a separate, byte-identical allocation with the same key is foreign.
    var foreign: GuardScene = .{};
    defer foreign.revoke();
    const key = lock.guardKey(second);
    try foreign.constructGuard(key, black.width, black.height);
    try std.testing.expect(!Lock.ownsGuard(&server, second, head, foreign.guardBuffer(key).?));
    {
        var left: GuardReplay = .{ .output = head, .identity = second, .image = black };
        var right: GuardReplay = .{ .output = &outputs[1], .identity = other, .image = peer };
        var wrong: GuardReplay = .{ .output = head, .identity = second, .image = peer };
        try std.testing.expectError(error.InvalidGuard, wrong.submit());
        left.attach();
        defer left.detach();
        right.attach();
        defer right.detach();
        try std.testing.expect(!left.take() and !right.take());
        try std.testing.expect(!left.phase.acceptsPresent(true));
        const committed: GuardReplay.Presentation.Phase = .committed;
        try std.testing.expect(!committed.acceptsPresent(false) and !committed.acceptsCpu(black, black));
        try left.submit();
        try std.testing.expect(!right.take());
        try right.submit();
        // Let wlroots deliver any deferred headless presentation. Do not
        // create a presentation event or assume a successful commit suffices.
        try display.getEventLoop().dispatch(0);
        try std.testing.expect(!left.exact(head.wlr_output, left.seq - 1));
        try std.testing.expect(!left.exact(outputs[1].wlr_output, left.seq));
        try std.testing.expect(left.take() and !left.take());
        try std.testing.expect(right.accepted and right.phase == .presented and right.live());
        try std.testing.expect(!right.phase.acceptsPresent(true));
        // Exercise the tiled disable path, then simulate a rejected commit
        // restoring the head. No identity query observes the disabled interval.
        server.world.workspaces.active = true;
        outputs[1].evacuateWindows();
        try std.testing.expect(outputs[1].user_disabled);
        outputs[1].user_disabled = false;
        try std.testing.expect(outputs[1].isAvailable());
        try std.testing.expect(!second.matches(&server, head));
        try std.testing.expect(!Lock.ownsGuard(&server, second, head, black) and !black.dropped);
        try std.testing.expect(!right.take());
    }
    const retained = black.lock();
    defer retained.unlock();
    lock.releaseGuards();
    try std.testing.expect(retained.dropped);
    server.locker = null;
    lock.* = .{ .server = &server, .timer = timer };
    lock.install();
    const third = Lock.headIdentity(&server, head) orelse return error.MissingLockIdentity;
    const fresh = try lock.buildGuard(third, head);
    try std.testing.expect(!Lock.ownsGuard(&server, third, head, retained));
    try std.testing.expect(!Lock.ownsGuard(&server, second, head, fresh));
    var watch: GuardScene.Retirement = .{};
    try std.testing.expect(watch.arm(&lock.guards.?[0]));
    defer watch.disarm();
    const held = fresh.lock();
    var holding = true;
    defer if (holding) held.unlock();
    server.next_output_id += 1; // Even a transient new head changed the roster.
    try std.testing.expect(!third.matches(&server, head));
    lock.destroy();
    alive = false;
    try std.testing.expect(!Lock.ownsGuard(&server, third, head, held));
    try std.testing.expect(held.dropped and !watch.destroyed);
    holding = false;
    held.unlock();
    try std.testing.expect(watch.destroyed);
    try std.testing.expect(server.active_lock_generation == 0);
    try std.testing.expect(!third.matches(&server, head));
    server.locker = null;
}

test {
    _ = @import("lock_tests.zig");
}
