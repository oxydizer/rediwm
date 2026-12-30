const std = @import("std");

const wl = @import("wayland").server.wl;

const wlr = @import("wlroots");
const xkb = @import("xkbcommon");

const Output = @import("Output.zig");
const Server = @import("Server.zig");
const gpa = @import("main.zig").gpa;

const Keyboard = @This();

const log = std.log.scoped(.keyboard);

const keybinds = @import("config").keybinds;
const StartMenu = @import("start_menu/panel.zig").StartMenu;
const ui_compose = @import("ui").compose;

server: *Server,
link: wl.list.Link = undefined,
device: *wlr.InputDevice,
synthetic: bool = false,
layout_idx: ?u32 = null,

consuming_escape: bool = false,
polkit_consumed: [768]bool = @splat(false),
/// Presses the window menu or a tray menu took; their releases stop there too.
menu_consumed: [768]bool = @splat(false),
/// The same for the Wi-Fi, Transfers and Battery popups.
popup_consumed: [768]bool = @splat(false),
screenshot_consumed: [768]bool = @splat(false),
switcher_consumed: [768]bool = @splat(false),
switcher_timer: ?*wl.EventSource = null,
switcher_code: ?u32 = null,
shortcut_consumed: [768]bool = @splat(false),
hardware_consumed: [768]bool = @splat(false),
media_consumed: [768]bool = @splat(false),
mode_consumed: [768]bool = @splat(false),
repeat_timer: ?*wl.EventSource = null,
repeat_code: ?u32 = null,
/// Key repeat for compositor-drawn UI, which has no client to repeat keys
/// itself: the held key and the shell target that took its press.
shell_timer: ?*wl.EventSource = null,
shell_repeat: ?ShellRepeat = null,
/// Dead keys and Compose sequences for compositor-drawn fields (clients
/// compose their own), and the shell target a half-typed one belongs to.
compose: ui_compose.Compose = .{},
compose_target: ?ShellTarget = null,
caps: bool = false,
client_pressed: [768]bool = @splat(false),
grab_pressed: [768]u64 = @splat(0),

keymap: wl.Listener(*wlr.Keyboard) = .init(handleKeymap),
modifiers: wl.Listener(*wlr.Keyboard) = .init(handleModifiers),
key: wl.Listener(*wlr.Keyboard.event.Key) = .init(handleKey),
destroy: wl.Listener(*wlr.InputDevice) = .init(handleDestroy),

pub fn create(server: *Server, device: *wlr.InputDevice) !void {
    return createInternal(server, device, false);
}

pub fn createSynthetic(server: *Server, device: *wlr.InputDevice) !void {
    return createInternal(server, device, true);
}

fn createInternal(server: *Server, device: *wlr.InputDevice, synthetic: bool) !void {
    server.prompt_capture.invalidateLease();
    const keyboard = try gpa.create(Keyboard);
    errdefer gpa.destroy(keyboard);

    keyboard.* = .{
        .server = server,
        .device = device,
        .synthetic = synthetic,
    };

    const wlr_keyboard = device.toKeyboard();
    const virtual = @import("input/text_input.zig").isVirtual(device);
    if (!virtual and wlr_keyboard.keymap == null) {
        const keymap = server.config.keyboard_keymap orelse return error.KeyboardInitFailed;
        if (!wlr_keyboard.setKeymap(keymap)) return error.KeyboardInitFailed;
    }
    const repeat = server.config.input;
    wlr_keyboard.setRepeatInfo(@intCast(repeat.key_repeat_rate), @intCast(repeat.key_repeat_delay));
    keyboard.caps = capsActive(wlr_keyboard);

    wlr_keyboard.events.keymap.add(&keyboard.keymap);
    wlr_keyboard.events.modifiers.add(&keyboard.modifiers);
    wlr_keyboard.events.key.add(&keyboard.key);
    device.events.destroy.add(&keyboard.destroy);

    if (!virtual) server.input.seat.setKeyboard(wlr_keyboard);
    server.input.keyboards.append(keyboard);
    keyboard.registerPromptDevice();
    if (!virtual) @import("input/layouts.zig").activate(keyboard);
}

// Only device creation and native seat reacquisition visit this path.
// The wlroots accessor checks the backend before returning a native handle.
fn registerPromptDevice(keyboard: *Keyboard) void {
    if (@import("builtin").os.tag != .linux) return;
    const c = @import("c_libinput");
    const server = keyboard.server;
    const device = keyboard.device;
    const session = server.session orelse return;
    if (server.greeter_mode or server.prompt_capture.roster.seat == null) return;
    const handle: ?*c.libinput_device = if (session.active and !server.shutting_down and
        !keyboard.synthetic and device.getVirtualKeyboard() == null)
        if (device.getLibinputDevice()) |raw| @ptrCast(raw) else null
    else
        null;
    server.prompt_capture.keyboardAdded(c, server.input.seat, device, handle);
}

pub fn refreshPromptSeat(server: *Server) void {
    server.prompt_capture.leaveSeat(false);
    if (@import("builtin").os.tag != .linux or server.shutting_down or server.greeter_mode) return;
    const session = server.session orelse return;
    if (!session.active) return;
    server.prompt_capture.enterSeat(server.input.seat, std.mem.sliceTo(&session.seat, 0));
    var keyboards = server.input.keyboards.iterator(.forward);
    while (keyboards.next()) |keyboard| keyboard.registerPromptDevice();
}

fn handleKeymap(listener: *wl.Listener(*wlr.Keyboard), _: *wlr.Keyboard) void {
    const keyboard: *Keyboard = @fieldParentPtr("keymap", listener);
    if (keyboard.server.input.start_key) |key| {
        if (key.owner == keyboard) keyboard.server.input.start_key = null;
    }
    @import("input/layouts.zig").changed(keyboard, true);
}

/// Check a live roster entry synchronously. Never retain the libinput handle.
pub fn promptCandidate(keyboard: *Keyboard, context: *anyopaque, login_seat: []const u8) bool {
    const c = @import("c_libinput");
    if (keyboard.synthetic or keyboard.device.getVirtualKeyboard() != null) return false;
    const session = keyboard.server.session orelse return false;
    if (!session.active) return false;
    const handle: *c.struct_libinput_device = @ptrCast(keyboard.device.getLibinputDevice() orelse return false);
    return keyboard.server.prompt_capture.candidate(c, context, keyboard.device, handle, std.mem.sliceTo(&session.seat, 0), login_seat);
}

fn handleModifiers(listener: *wl.Listener(*wlr.Keyboard), wlr_keyboard: *wlr.Keyboard) void {
    const keyboard: *Keyboard = @fieldParentPtr("modifiers", listener);
    if (keyboard.server.prompt_capture.blocked) return;
    if (keyboard.server.locker != null and @import("input/text_input.zig").isVirtual(keyboard.device)) return;
    if (keyboard.server.polkit_dialog != null) return;
    _ = keyboard.server.world.peekTarget();
    keyboard.server.scheduleFrames();
    const mods = wlr_keyboard.getModifiers();
    if (mods.shift or mods.ctrl or mods.alt or mods.logo) keyboard.stopRepeat();
    const caps = capsActive(wlr_keyboard);
    if (keyboard.caps != caps) {
        keyboard.caps = caps;
        const synthetic_locked = keyboard.server.locker != null and keyboard.server.virtual_input != null and keyboard.device == &keyboard.server.virtual_input.?.keyboard.wlr_kbd.base;
        if (!synthetic_locked) @import("osd.zig").show(keyboard.server, .{ .kind = .caps_lock, .active = caps });
    }
    const seat = keyboard.server.input.seat;
    seat.setKeyboard(wlr_keyboard);
    @import("input/drag.zig").updateDragAction(seat, mods.ctrl);
    if (keyboard.server.desktop) |desktop| desktop.dragModifiers(mods.ctrl);
    // Compositor-owned desktop targets have no client data offer.
    // Refresh their negotiated action even while the pointer is stationary.
    if (seat.drag != null and keyboard.server.locker == null) {
        const input = &keyboard.server.input;
        switch (@import("scene_data.zig").hitTest(keyboard.server, input.cursor.x, input.cursor.y)) {
            .desktop => |res| res.desktop.dragHover(),
            else => {},
        }
    }
    // wlroots' DnD keyboard grab does not forward modifier events.
    // Keep the focused source client synchronized while the drag is active.
    if (seat.drag != null) seat.keyboardSendModifiers(&wlr_keyboard.modifiers);
    @import("input/layouts.zig").activate(keyboard);
    if (keyboard.server.locker) |lock| {
        lock.modifiers(wlr_keyboard.getModifiers());
        if (lock.client) |client| if (client.focused != null) keyboard.server.input.seat.keyboardNotifyModifiers(&wlr_keyboard.modifiers);
        return;
    }
    const grab = if (keyboard.server.text_input) |relay| relay.keyboardGrab(wlr_keyboard, .state) else null;
    if (grab) |im_grab| im_grab.sendModifiers(&wlr_keyboard.modifiers) else keyboard.server.input.seat.keyboardNotifyModifiers(&wlr_keyboard.modifiers);

    // Accept only when the modifier that opened the carousel is released.
    const input = &keyboard.server.input;
    if (keyboard.server.switcher.active() and !keyboard.server.switcher.triggerHeld(keyboard.server)) {
        keyboard.stopSwitcherRepeat();
        keyboard.server.switcher.accept(keyboard.server);
    }
    // If neither Alt key remains held, drop the Alt+wheel zoom gesture.
    if (!input.isAltHeld()) {
        input.zoom_scroll.reset();
    }
    // Once the pan modifier is no longer fully held, end any modifier pan and
    // clear inhibit.
    if (!input.isPanModifierHeld()) {
        if (input.cursor_mode == .pan) {
            if (input.pan_session) |sess| {
                if (sess.trigger == .super_key) {
                    input.endPan();
                    input.pan_session = null;
                }
            }
        } else if (input.pan_session) |sess| {
            if (sess.trigger == .super_key) {
                input.pan_session = null;
            }
        }
    }
}

/// Ctrl+Alt+F<n>. Works while locked and in the greeter, like a text console.
pub fn switchVt(keyboard: *Keyboard, syms: []const xkb.Keysym) bool {
    const session = keyboard.server.session orelse return false;
    const vt = @import("input/console_key.zig").wanted(@ptrCast(syms)) orelse return false;
    session.changeVt(vt) catch log.warn("could not switch to VT {d}", .{vt});
    return true;
}

pub fn handleKey(listener: *wl.Listener(*wlr.Keyboard.event.Key), event: *wlr.Keyboard.event.Key) void {
    const keyboard: *Keyboard = @fieldParentPtr("key", listener);
    keyboard.processKey(event.time_msec, event.keycode, event.state);
}

/// Focus enters must contain only keys delivered to clients. A raw hardware
/// snapshot also includes shell shortcuts (e.g. Tab still held when Alt is
/// released); their swallowed releases would leave them stuck in Xwayland.
pub fn enter(server: *Server, surface: *wlr.Surface) void {
    if (server.prompt_capture.blocked) {
        server.prompt_capture.lose(.focus);
        return;
    }
    const seat = server.input.seat;
    const wlr_keyboard = seatKeyboard(server) orelse return;
    var owner: ?*Keyboard = null;
    var keyboards = server.input.keyboards.iterator(.forward);
    while (keyboards.next()) |keyboard| {
        if (keyboard.device == &wlr_keyboard.base) {
            owner = keyboard;
            break;
        }
    }
    var keys: [32]u32 = undefined;
    var count: usize = 0;
    for (wlr_keyboard.keycodes[0..wlr_keyboard.num_keycodes]) |code| {
        if (owner) |keyboard| {
            if (code < keyboard.client_pressed.len and
                (!keyboard.client_pressed[code] or keyboard.polkit_consumed[code])) continue;
        }
        if (count < keys.len) {
            keys[count] = code;
            count += 1;
        }
    }
    seat.keyboardNotifyEnter(surface, keys[0..count], &wlr_keyboard.modifiers);
}

/// The seat keyboard wlroots clears when its device was destroyed — an input
/// method tears its own virtual keyboard down on deactivate (Fcitx5 does), so
/// a focus change before any other key event would otherwise be dropped.
/// Any surviving keyboard keeps focus changes deliverable: physical devices
/// first, then other virtual keyboards, and the IM's echo keyboards last —
/// they only reflect state the compositor forwarded (#339).
fn seatKeyboard(server: *Server) ?*wlr.Keyboard {
    const seat = server.input.seat;
    if (seat.getKeyboard()) |keyboard| return keyboard;
    var echo: ?*wlr.Keyboard = null;
    var keyboards = server.input.keyboards.iterator(.forward);
    while (keyboards.next()) |keyboard| {
        if (@import("input/text_input.zig").isVirtual(keyboard.device)) continue;
        seat.setKeyboard(keyboard.device.toKeyboard());
        return keyboard.device.toKeyboard();
    }
    keyboards = server.input.keyboards.iterator(.forward);
    while (keyboards.next()) |keyboard| {
        const wlr_keyboard = keyboard.device.toKeyboard();
        if (server.text_input) |relay| {
            if (relay.isMethodEcho(keyboard.device)) {
                if (echo == null) echo = wlr_keyboard;
                continue;
            }
        }
        seat.setKeyboard(wlr_keyboard);
        return wlr_keyboard;
    }
    if (echo) |keyboard| {
        seat.setKeyboard(keyboard);
        return keyboard;
    }
    return null;
}

const keyboard_process = @import("keyboard/process.zig");
pub const processKey = keyboard_process.processKey;
const handleDestroy = keyboard_process.handleDestroy;
pub const stopRepeat = keyboard_process.stopRepeat;
pub const cancelHardware = keyboard_process.cancelHardware;
const capsActive = keyboard_process.capsActive;
pub const stopSwitcherRepeat = keyboard_process.stopSwitcherRepeat;
pub const bindingSyms = keyboard_process.bindingSyms;

const keyboard_shell = @import("keyboard/shell.zig");
pub const ShellTarget = keyboard_shell.ShellTarget;
pub const composeShell = keyboard_shell.composeShell;
const ShellRepeat = keyboard_shell.ShellRepeat;
pub const currentShellTarget = keyboard_shell.currentShellTarget;
pub const shellKeyRepeats = keyboard_shell.shellKeyRepeats;
pub const deliverShell = keyboard_shell.deliverShell;
pub const deliverStartMenu = keyboard_shell.deliverStartMenu;
pub const armShellRepeat = keyboard_shell.armShellRepeat;
pub const forgetShellTarget = keyboard_shell.forgetShellTarget;
pub const stopShellRepeat = keyboard_shell.stopShellRepeat;
pub const noteShellKey = keyboard_shell.noteShellKey;
pub const cancelModeRepeats = keyboard_shell.cancelModeRepeats;
