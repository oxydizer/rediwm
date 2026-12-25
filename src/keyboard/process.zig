//! Key processing: the priority pipeline from lock and switcher through panels and bindings to clients, and hardware and switcher key repeat.

const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const xkb = @import("xkbcommon");
const Output = @import("../Output.zig");
const gpa = @import("../main.zig").gpa;
const log = std.log.scoped(.keyboard);
const keybinds = @import("config").keybinds;
const Keyboard = @import("../Keyboard.zig");
const shell_text_input = @import("../input/shell_text_input.zig");
const ShellTarget = Keyboard.ShellTarget;

pub fn processKey(keyboard: *Keyboard, time_msec: u32, event_keycode: u32, state: wl.Keyboard.KeyState) void {
    const server = keyboard.server;
    const pending_start = server.input.start_key;
    server.input.start_key = null;

    // Media owns the complete key gesture, even across modal transitions.
    if (event_keycode < keyboard.media_consumed.len and
        consumeMediaOwned(&keyboard.media_consumed[event_keycode], state))
    {
        if (state == .released) keyboard.mode_consumed[event_keycode] = false;
        return;
    }

    if (event_keycode < keyboard.mode_consumed.len and keyboard.mode_consumed[event_keycode]) {
        if (state == .pressed) return;
        keyboard.mode_consumed[event_keycode] = false;
        if (!keyboard.client_pressed[event_keycode]) {
            keyboard.shortcut_consumed[event_keycode] = false;
            keyboard.switcher_consumed[event_keycode] = false;
            keyboard.hardware_consumed[event_keycode] = false;
            return;
        }
    }
    keyboard.noteShellKey(event_keycode, state);
    if (keyboard.server.locker != null and @import("../input/text_input.zig").isVirtual(keyboard.device)) return;
    @import("../startup.zig").markFirstInput();

    if (keyboard.server.idle) |idle_mgr| {
        if (idle_mgr.interceptWakeKey(event_keycode, state)) {
            return;
        }
        idle_mgr.notifyActivity(.keyboard);
    }

    const wlr_keyboard = keyboard.device.toKeyboard();
    const keycode = event_keycode + 8;

    const xkb_state = wlr_keyboard.xkb_state orelse {
        log.err("processKey: keyboard has no xkb state", .{});
        return;
    };

    if (state == .pressed and isLoneSuper(keyboard, xkb_state.keyGetOneSym(keycode)) and canToggleStart(keyboard)) {
        server.input.start_key = .{ .keyboard = keyboard, .code = event_keycode };
    }
    // Deliver the release to its usual recipient before changing shell input routing.
    defer if (state == .released) {
        if (pending_start) |key| {
            if (key.keyboard == keyboard and key.code == event_keycode and canToggleStart(keyboard)) {
                if (server.input.open_start_menu) |menu| {
                    if (Output.fromWlr(menu.wlr_output)) |output| output.closeStartMenu();
                } else if (server.getDefaultOutput()) |output| {
                    output.openStartMenu();
                }
            }
        }
    };

    if (state == .released and event_keycode < keyboard.polkit_consumed.len and keyboard.polkit_consumed[event_keycode]) {
        keyboard.polkit_consumed[event_keycode] = false;
        return;
    }
    if (keyboard.server.polkit_dialog != null) {
        if (@import("../input/text_input.zig").isVirtual(keyboard.device)) return;
        if (keyboard.server.virtual_input) |virtual_input| if (keyboard.device == &virtual_input.keyboard.wlr_kbd.base) return;
        if (event_keycode < keyboard.polkit_consumed.len) keyboard.polkit_consumed[event_keycode] = state == .pressed;
        keyboard.stopRepeat();
        keyboard.server.input.seat.setKeyboard(wlr_keyboard);
        @import("../input/layouts.zig").activate(keyboard);
        if (state == .pressed) {
            // Before the key: it may be the Return that ends the dialog.
            const repeats = keyboard.shellKeyRepeats(event_keycode, .polkit);
            keyboard.deliverShell(.polkit, event_keycode);
            if (repeats) keyboard.armShellRepeat(event_keycode, .polkit);
        }
        return;
    }
    // Synthetic input retains the lock's existing denial policy. Only the
    // built-in device actions below bypass the ordinary menu/lock routing.
    if (keyboard.server.locker != null) {
        if (keyboard.server.virtual_input) |virtual_input| {
            if (keyboard.device == &virtual_input.keyboard.wlr_kbd.base) return;
        }
    }
    // Route releases to the recipient of the press, even if focus/grab policy
    // changed. Never expose a release to a replacement input-method grab.
    if (state == .released and event_keycode < keyboard.client_pressed.len) {
        const client = keyboard.client_pressed[event_keycode];
        const generation = keyboard.grab_pressed[event_keycode];
        keyboard.client_pressed[event_keycode] = false;
        keyboard.grab_pressed[event_keycode] = 0;
        if (keyboard.server.locker == null) {
            if (client) {
                keyboard.server.input.seat.setKeyboard(wlr_keyboard);
                @import("../input/layouts.zig").activate(keyboard);
                keyboard.server.input.seat.keyboardNotifyKey(time_msec, event_keycode, state);
                return;
            }
            if (generation != 0) {
                if (keyboard.server.text_input) |relay| {
                    if (relay.grab_generation == generation) {
                        if (relay.keyboardGrab(wlr_keyboard, .state)) |grab| grab.sendKey(time_msec, event_keycode, state);
                    }
                }
                return;
            }
        }
    }
    // Capture before hardware actions so editing volume/brightness keys is inert.
    if (keyboard.server.locker == null) {
        if (keyboard.server.input.open_control_center) |cc| {
            if (cc.hasKeyboardFocus() and cc.page == .shortcuts and cc.shortcuts.editing != null and keyboard.server.input.open_start_menu == null) {
                keyboard.stopRepeat();
                if (event_keycode < keyboard.hardware_consumed.len) keyboard.hardware_consumed[event_keycode] = state == .pressed;
                if (state == .pressed) {
                    for (xkb_state.keyGetSyms(keycode)) |sym| cc.shortcuts.capture(cc, event_keycode, sym, wlr_keyboard.getModifiers());
                } else {
                    cc.shortcuts.release(event_keycode);
                }
                return;
            }
        }
    }
    if (event_keycode < keyboard.hardware_consumed.len) {
        if (state == .released and keyboard.hardware_consumed[event_keycode]) {
            keyboard.hardware_consumed[event_keycode] = false;
            if (keyboard.repeat_code == event_keycode) keyboard.stopRepeat();
            return;
        }
        if (state == .pressed) {
            if (keyboard.hardware_consumed[event_keycode]) return;
            if (keyboard.switchVt(xkb_state.keyGetSyms(keycode))) {
                keyboard.stopRepeat();
                keyboard.hardware_consumed[event_keycode] = true;
                return;
            }
            if (keyboard.offerControlCenterText(time_msec, event_keycode)) return;
            for (keyboard.bindingSyms(keycode)) |sym| {
                const action = keyboard.server.config.lookupKeybind(wlr_keyboard.getModifiers(), sym) orelse continue;
                if (!keybinds.isHardwareAction(action) and !(keyboard.server.locker != null and keybinds.worksWhileLocked(action))) continue;
                keyboard.stopRepeat();
                keyboard.hardware_consumed[event_keycode] = true;
                keyboard.server.executeAction(action);
                if (keybinds.repeats(action) and keyboard.server.config.input.key_repeat_rate > 0) {
                    if (keyboard.repeat_timer == null) keyboard.repeat_timer = keyboard.server.wl_server.getEventLoop().addTimer(*Keyboard, repeatHardware, keyboard) catch null;
                    if (keyboard.repeat_timer) |timer| {
                        keyboard.repeat_code = event_keycode;
                        timer.timerUpdate(@intCast(@max(1, keyboard.server.config.input.key_repeat_delay))) catch keyboard.stopRepeat();
                    }
                }
                return;
            }
        }
    }

    // Native media keys are a fallback, not a replacement for configured
    // shortcuts. Lock/authentication and shortcut capture retain ownership.
    if (state == .pressed and event_keycode < keyboard.hardware_consumed.len and
        mediaAllowed(server.locker != null, server.input.shortcuts_inhibit.inhibiting(),
            @import("../input/text_input.zig").isVirtual(keyboard.device), wlr_keyboard.getModifiers()) and
        !keyboard.client_pressed[event_keycode] and keyboard.grab_pressed[event_keycode] == 0)
    {
        const mods = wlr_keyboard.getModifiers();
        const syms = keyboard.bindingSyms(keycode);
        var configured = false;
        for (syms) |sym| {
            if (server.config.lookupKeybind(mods, sym) != null) {
                configured = true;
                break;
            }
        }
        if (mediaCandidate(syms, configured, keyboard.shortcut_consumed[event_keycode] or
            keyboard.menu_consumed[event_keycode] or keyboard.popup_consumed[event_keycode] or
            keyboard.switcher_consumed[event_keycode] or keyboard.screenshot_consumed[event_keycode] or
            keyboard.polkit_consumed[event_keycode])) |action|
        {
            if (server.media_lifecycle) |lifecycle| {
                if (lifecycle.active()) |client| {
                    if (client.command(null, .{ .playback = action }, null, mediaComplete)) |_| {
                        keyboard.stopRepeat();
                        keyboard.media_consumed[event_keycode] = true;
                        return;
                    } else |_| {}
                }
            }
        }
    }

    if (keyboard.server.locker) |lock| {
        if (keyboard.server.virtual_input) |virtual_input| {
            if (keyboard.device == &virtual_input.keyboard.wlr_kbd.base) return;
        }
        keyboard.server.input.seat.setKeyboard(wlr_keyboard);
        @import("../input/layouts.zig").activate(keyboard);
        // An ext-session-lock client reads the password itself.
        if (lock.client) |client| if (client.focused != null) {
            keyboard.server.input.seat.keyboardNotifyKey(time_msec, event_keycode, state);
            return;
        };
        if (state == .pressed) {
            const repeats = keyboard.shellKeyRepeats(event_keycode, .lock);
            keyboard.deliverShell(.lock, event_keycode);
            if (repeats) keyboard.armShellRepeat(event_keycode, .lock);
        }
        return;
    }

    // System Monitor is the session's escape hatch: dispatch its configured
    // binding before overlays and client shortcut inhibitors. Lock/auth and
    // shortcut capture above still own their input. Swallow the release even
    // if a new overlay opens before it arrives.
    if (state == .released and event_keycode < keyboard.shortcut_consumed.len and keyboard.shortcut_consumed[event_keycode]) {
        keyboard.shortcut_consumed[event_keycode] = false;
        return;
    }
    if (state == .pressed) {
        for (keyboard.bindingSyms(keycode)) |sym| {
            const action = keyboard.server.config.lookupKeybind(wlr_keyboard.getModifiers(), sym) orelse continue;
            if (action != .open_system_monitor) continue;
            if (event_keycode < keyboard.shortcut_consumed.len) keyboard.shortcut_consumed[event_keycode] = true;
            keyboard.server.executeAction(action);
            return;
        }
    }

    if (@import("overview.zig").process(keyboard, event_keycode, state)) return;

    if (event_keycode < keyboard.popup_consumed.len and state == .released and keyboard.popup_consumed[event_keycode]) {
        keyboard.popup_consumed[event_keycode] = false;
        return;
    }
    if (event_keycode < keyboard.menu_consumed.len and state == .released and keyboard.menu_consumed[event_keycode]) {
        keyboard.menu_consumed[event_keycode] = false;
        return;
    }
    if (event_keycode < keyboard.screenshot_consumed.len and state == .released and keyboard.screenshot_consumed[event_keycode]) {
        keyboard.screenshot_consumed[event_keycode] = false;
        return;
    }
    if (keyboard.server.screenshot_selector.output != null and state == .pressed) {
        if (event_keycode < keyboard.screenshot_consumed.len) keyboard.screenshot_consumed[event_keycode] = true;
        for (xkb_state.keyGetSyms(keycode)) |sym| {
            if (sym == xkb.Keysym.Escape) keyboard.server.screenshot_selector.escape();
        }
        return;
    }

    if (event_keycode < keyboard.switcher_consumed.len and state == .released and keyboard.switcher_consumed[event_keycode]) {
        keyboard.switcher_consumed[event_keycode] = false;
        if (keyboard.switcher_code == event_keycode) keyboard.stopSwitcherRepeat();
        return;
    }
    // A VM or remote desktop inhibiting shortcuts gets every binding below
    // (shell panels it didn't open still take their keys) except the one
    // that takes them back. Hardware keys and VT switching were handled above.
    const inhibit = &keyboard.server.input.shortcuts_inhibit;
    const inhibited = inhibit.inhibiting();
    if (inhibited and state == .pressed) {
        for (keyboard.bindingSyms(keycode)) |sym| {
            const action = keyboard.server.config.lookupKeybind(wlr_keyboard.getModifiers(), sym) orelse continue;
            if (action != .restore_shortcuts) continue;
            keyboard.stopRepeat();
            if (event_keycode < keyboard.shortcut_consumed.len) keyboard.shortcut_consumed[event_keycode] = true;
            _ = inhibit.revoke();
            return;
        }
    }

    // Ctrl+Tab past the last tab of one application in a tab group goes to
    // the next one's; the client would wrap within its own tabs.
    if (state == .pressed and groupTabCycle(keyboard, wlr_keyboard.getModifiers(), xkb_state.keyGetOneSym(keycode))) {
        if (event_keycode < keyboard.shortcut_consumed.len) keyboard.shortcut_consumed[event_keycode] = true;
        return;
    }
    const client_tab_cycle = state == .pressed and clientWantsTabCycle(keyboard, wlr_keyboard.getModifiers(), xkb_state.keyGetOneSym(keycode));
    if (state == .pressed) {
        const mods = wlr_keyboard.getModifiers();
        for (keyboard.bindingSyms(keycode)) |sym| {
            const action = keyboard.server.config.lookupKeybind(mods, sym);
            const cycle = if (action) |current_action| current_action == .focus_next or current_action == .focus_prev else false;
            // Only a switcher already open keeps cycling under an inhibitor.
            if ((mods.alt or mods.ctrl) and cycle and ((!inhibited and !client_tab_cycle) or keyboard.server.switcher.active())) {
                const input = &keyboard.server.input;
                if (input.cursor_mode == .pan) {
                    input.endPan();
                    input.pan_session = null;
                }
                if (input.cursor_mode != .passthrough or input.active_buttons != 0) return;
                if (keyboard.server.input.open_start_menu) |menu| if (Output.fromWlr(menu.wlr_output)) |out| out.closeStartMenu();
                if (keyboard.server.input.open_power_menu) |menu| if (Output.fromWlr(menu.wlr_output)) |out| out.closePowerMenu();
                keyboard.server.switcher.step(keyboard.server, action.? == .focus_prev, if (mods.alt) .alt else .ctrl);
                if (keyboard.server.switcher.active() and keyboard.server.config.input.key_repeat_rate > 0) {
                    if (keyboard.switcher_timer == null) keyboard.switcher_timer = keyboard.server.wl_server.getEventLoop().addTimer(*Keyboard, repeatSwitcher, keyboard) catch null;
                    if (keyboard.switcher_timer) |timer| {
                        keyboard.switcher_code = event_keycode;
                        timer.timerUpdate(@intCast(@max(1, keyboard.server.config.input.key_repeat_delay))) catch keyboard.stopSwitcherRepeat();
                    }
                }
                if (event_keycode < keyboard.switcher_consumed.len) keyboard.switcher_consumed[event_keycode] = true;
                return;
            }
            if (keyboard.server.switcher.active()) {
                keyboard.stopSwitcherRepeat();
                if (sym == xkb.Keysym.Escape) keyboard.server.switcher.dismiss();
                if (sym == xkb.Keysym.Return) keyboard.server.switcher.accept(keyboard.server);
                // KEY_GRAVE is the key above Tab on every layout.
                if (event_keycode == 41) keyboard.server.switcher.stepWindow(mods.shift);
                if (sym == xkb.Keysym.Up or sym == xkb.Keysym.Down) keyboard.server.switcher.stepWindow(sym == xkb.Keysym.Up);
                if (sym == xkb.Keysym.Left or sym == xkb.Keysym.Right) keyboard.server.switcher.stepRow(keyboard.server, sym == xkb.Keysym.Left);
                if (event_keycode < keyboard.switcher_consumed.len) keyboard.switcher_consumed[event_keycode] = true;
                return;
            }
        }
    }

    // Capture shortcuts work over shell panels without dismissing them or
    // feeding the shortcut into a search field. Consume the matching release.
    if (state == .pressed and !inhibited) {
        for (keyboard.bindingSyms(keycode)) |sym| {
            const action = keyboard.server.config.lookupKeybind(wlr_keyboard.getModifiers(), sym) orelse continue;
            switch (action) {
                .screenshot_region, .screenshot_output, .record_screen => {},
                else => continue,
            }
            if (event_keycode < keyboard.screenshot_consumed.len) keyboard.screenshot_consumed[event_keycode] = true;
            keyboard.server.executeAction(action);
            return;
        }
    }

    // The pointer grab owns Escape even when a shell panel has keyboard focus.
    if (state == .pressed and (keyboard.server.input.dock_drag.reordering() or keyboard.server.input.zone_divider != null)) {
        for (xkb_state.keyGetSyms(keycode)) |sym| {
            if (sym != xkb.Keysym.Escape) continue;
            _ = keyboard.server.input.cancelDrag();
            keyboard.consuming_escape = true;
            return;
        }
    } else if (state == .released and keyboard.consuming_escape) {
        for (xkb_state.keyGetSyms(keycode)) |sym| {
            if (sym != xkb.Keysym.Escape) continue;
            keyboard.consuming_escape = false;
            return;
        }
    }

    if (keyboard.server.input.window_grid.isOpen() and keyboard.server.screenshot_selector.output == null) {
        if (state == .pressed) {
            if (event_keycode < keyboard.menu_consumed.len) keyboard.menu_consumed[event_keycode] = true;
            // The key that opens the grid (Menu, Super+G) closes it again.
            const mods = wlr_keyboard.getModifiers();
            const toggles = for (keyboard.bindingSyms(keycode)) |sym| {
                if (keyboard.server.config.lookupKeybind(mods, sym)) |action| if (action == .open_window_grid) break true;
            } else false;
            if (toggles) {
                keyboard.server.input.window_grid.close();
            } else for (xkb_state.keyGetSyms(keycode)) |sym| keyboard.server.input.window_grid.key(@backingInt(sym));
        }
        return;
    }
    if (keyboard.server.input.window_menu.node != null and keyboard.server.screenshot_selector.output == null) {
        if (state == .pressed) {
            if (event_keycode < keyboard.menu_consumed.len) keyboard.menu_consumed[event_keycode] = true;
            for (xkb_state.keyGetSyms(keycode)) |sym| keyboard.server.input.window_menu.key(@backingInt(sym));
        }
        return;
    }
    if (keyboard.server.tray) |tray| {
        if (tray.menu_item != 0 and state == .pressed and keyboard.server.screenshot_selector.output == null) {
            if (event_keycode < keyboard.menu_consumed.len) keyboard.menu_consumed[event_keycode] = true;
            for (xkb_state.keyGetSyms(keycode)) |sym| tray.key(@backingInt(sym));
            return;
        }
    }
    if (keyboard.server.input.open_volume) |popup| {
        if (state == .pressed) {
            if (event_keycode < keyboard.popup_consumed.len) keyboard.popup_consumed[event_keycode] = true;
            popup.key(xkb_state.keyGetOneSym(keycode), wlr_keyboard.getModifiers().shift);
        }
        return;
    }
    if (keyboard.server.input.open_wifi) |popup| {
        if (state == .pressed) {
            if (event_keycode < keyboard.popup_consumed.len) keyboard.popup_consumed[event_keycode] = true;
            const target: ShellTarget = .{ .wifi = popup };
            const repeats = keyboard.shellKeyRepeats(event_keycode, target);
            keyboard.deliverShell(target, event_keycode);
            if (repeats) keyboard.armShellRepeat(event_keycode, target);
        }
        return;
    }
    if (keyboard.server.input.open_transfers) |popup| {
        if (state == .pressed) {
            if (event_keycode < keyboard.popup_consumed.len) keyboard.popup_consumed[event_keycode] = true;
            for (xkb_state.keyGetSyms(keycode)) |sym| {
                switch (sym) {
                    xkb.Keysym.Escape => {
                        popup.output.closeTransfers();
                        return;
                    },
                    xkb.Keysym.Up, xkb.Keysym.ISO_Left_Tab => popup.navigate(true),
                    xkb.Keysym.Down, xkb.Keysym.Tab => popup.navigate(false),
                    xkb.Keysym.Return, xkb.Keysym.KP_Enter, xkb.Keysym.space => {
                        popup.activate();
                        return;
                    },
                    else => {},
                }
            }
        }
        return;
    }
    if (keyboard.server.input.open_battery) |popup| {
        if (state == .pressed) {
            if (event_keycode < keyboard.popup_consumed.len) keyboard.popup_consumed[event_keycode] = true;
            for (xkb_state.keyGetSyms(keycode)) |sym| {
                switch (sym) {
                    xkb.Keysym.Escape => {
                        popup.output.closeBattery();
                        return;
                    },
                    xkb.Keysym.Up, xkb.Keysym.Left, xkb.Keysym.ISO_Left_Tab => popup.navigate(true),
                    xkb.Keysym.Down, xkb.Keysym.Right, xkb.Keysym.Tab => popup.navigate(false),
                    xkb.Keysym.Return, xkb.Keysym.KP_Enter, xkb.Keysym.space => {
                        popup.activate();
                        return;
                    },
                    else => {},
                }
            }
        }
        return;
    }
    if (keyboard.server.input.open_calendar) |calendar| {
        if (state == .pressed) {
            for (xkb_state.keyGetSyms(keycode)) |sym| {
                switch (sym) {
                    xkb.Keysym.Escape => {
                        calendar.output.closeCalendar();
                        return;
                    },
                    xkb.Keysym.Left => calendar.navigate(-1),
                    xkb.Keysym.Right => calendar.navigate(1),
                    else => {},
                }
            }
        }
        return;
    }

    if (keyboard.server.input.open_power_menu) |menu| {
        if (state == .pressed) {
            for (xkb_state.keyGetSyms(keycode)) |sym| {
                switch (sym) {
                    xkb.Keysym.Escape => if (Output.fromWlr(menu.wlr_output)) |output| output.closePowerMenu(),
                    xkb.Keysym.Left => menu.navigate(false),
                    xkb.Keysym.Right => menu.navigate(true),
                    xkb.Keysym.Return, xkb.Keysym.KP_Enter => menu.activateFocused(),
                    else => {},
                }
            }
        }
        return;
    }

    if (keyboard.server.input.open_control_center) |cc| {
        if (cc.hasKeyboardFocus() and keyboard.server.input.open_start_menu == null) {
            // Focused text editing was offered the press before bindings.
            if (state == .pressed and !inhibited) {
                const mods = wlr_keyboard.getModifiers();
                for (keyboard.bindingSyms(keycode)) |sym| {
                    if (keyboard.server.input.handleKeybind(mods, sym)) {
                        if (event_keycode < keyboard.shortcut_consumed.len) keyboard.shortcut_consumed[event_keycode] = true;
                        return;
                    }
                }
            }
            // Shift, Ctrl+Space and the like: the method's own triggers.
            if (state == .pressed and shell_text_input.offer(keyboard, .{ .control_center = cc }, time_msec, event_keycode)) return;
            if (state == .pressed) {
                const repeats = keyboard.shellKeyRepeats(event_keycode, .{ .control_center = cc });
                keyboard.deliverShell(.{ .control_center = cc }, event_keycode);
                if (repeats) keyboard.armShellRepeat(event_keycode, .{ .control_center = cc });
            }
            return;
        }
    }

    if (keyboard.server.input.open_start_menu) |menu| {
        // Escape abandons an application dragged out of the menu, not the menu.
        if (state == .pressed and keyboard.server.input.dock_drag.active()) for (xkb_state.keyGetSyms(keycode)) |sym| {
            if (sym == xkb.Keysym.Escape) {
                _ = keyboard.server.input.cancelDrag();
                keyboard.consuming_escape = true;
                return;
            }
        };
        if (state == .pressed) for (keyboard.bindingSyms(keycode)) |sym| {
            if (keyboard.server.input.isToggleStartMenu(wlr_keyboard.getModifiers(), sym)) {
                if (event_keycode < keyboard.shortcut_consumed.len) keyboard.shortcut_consumed[event_keycode] = true;
                if (Output.fromWlr(menu.wlr_output)) |output| output.closeStartMenu();
                return;
            }
        };
        // Compositor bindings take precedence over the menu's search field.
        // Otherwise a Super chord can be consumed as text (or navigation)
        // before normal keybind dispatch is reached below.
        if (state == .pressed) {
            const mods = wlr_keyboard.getModifiers();
            for (keyboard.bindingSyms(keycode)) |sym| {
                if (keyboard.server.input.handleKeybind(mods, sym)) {
                    if (event_keycode < keyboard.shortcut_consumed.len) keyboard.shortcut_consumed[event_keycode] = true;
                    return;
                }
            }
        }
        for (xkb_state.keyGetSyms(keycode)) |sym| {
            if (state == .pressed and keyboard.server.input.isToggleStartMenu(wlr_keyboard.getModifiers(), sym)) {
                if (Output.fromWlr(menu.wlr_output)) |output| output.closeStartMenu();
                return;
            }
            break;
        }
        if (state == .pressed and shell_text_input.offer(keyboard, .{ .start_menu = menu }, time_msec, event_keycode)) return;
        const repeats = state == .pressed and keyboard.shellKeyRepeats(event_keycode, .{ .start_menu = menu });
        // Keys the search box doesn't understand (e.g. compositor
        // keybinds like screenshot) fall through to normal dispatch
        // below instead of being silently swallowed by the menu.
        if (keyboard.deliverStartMenu(menu, event_keycode, state)) {
            if (repeats) keyboard.armShellRepeat(event_keycode, .{ .start_menu = menu });
            return;
        }
    }

    // Escape during a drag-and-drop cancels it; during pan it ends the pan and
    // inhibits it until the trigger is released. Either way the release is ours.
    if (state == .pressed) {
        for (xkb_state.keyGetSyms(keycode)) |sym| {
            if (sym == xkb.Keysym.Escape) {
                const input = &keyboard.server.input;
                if (input.cancelDrag()) {
                    keyboard.consuming_escape = true;
                    return;
                }
                if (input.cursor_mode == .pan) {
                    const trig = if (input.pan_session) |session| session.trigger else .super_key;
                    const dev = if (input.pan_session) |session| session.initiating_device else null;
                    input.endPan();
                    input.pan_session = .{
                        .trigger = trig,
                        .initiating_device = dev,
                        .last_x = input.cursor.x,
                        .last_y = input.cursor.y,
                        .button_consumed = false,
                        .inhibited = true,
                    };
                    keyboard.consuming_escape = true;
                    return;
                }
                break;
            }
        }
    } else if (state == .released) {
        if (keyboard.consuming_escape) {
            for (xkb_state.keyGetSyms(keycode)) |sym| {
                if (sym == xkb.Keysym.Escape) {
                    keyboard.consuming_escape = false;
                    return;
                }
            }
        }
    }

    var handled = false;
    if (state == .pressed and !inhibited) {
        const mods = wlr_keyboard.getModifiers();
        for (keyboard.bindingSyms(keycode)) |sym| {
            if (client_tab_cycle) {
                const action = server.config.lookupKeybind(mods, sym) orelse continue;
                if (action == .focus_next or action == .focus_prev) continue;
            }
            if (keyboard.server.input.handleKeybind(mods, sym)) {
                handled = true;
                if (event_keycode < keyboard.shortcut_consumed.len) keyboard.shortcut_consumed[event_keycode] = true;
                const input = &keyboard.server.input;
                if (input.cursor_mode == .pan and input.pan_session != null and input.pan_session.?.trigger == .super_key) {
                    input.endPan();
                    input.pan_session = null;
                }
                break;
            }
        }
    }

    if (!handled) {
        // The compositor-drawn desktop is shell UI: after compositor
        // bindings, ahead of input-method grabs and client delivery.
        if (keyboard.server.desktop) |desktop| if (desktop.keyboard_focused and keyboard.server.locker == null) {
            if (state == .pressed and shell_text_input.offer(keyboard, .desktop, time_msec, event_keycode)) return;
            if (state == .pressed) {
                const repeats = keyboard.shellKeyRepeats(event_keycode, .desktop);
                keyboard.deliverShell(.desktop, event_keycode);
                if (repeats) keyboard.armShellRepeat(event_keycode, .desktop);
            }
            return;
        };
        keyboard.server.input.seat.setKeyboard(wlr_keyboard);
        @import("../input/layouts.zig").activate(keyboard);
        const grab = if (keyboard.server.text_input) |relay| relay.keyboardGrab(wlr_keyboard, .new_input) else null;
        if (grab) |im_grab| {
            im_grab.sendKey(time_msec, event_keycode, state);
            if (state == .pressed and event_keycode < keyboard.grab_pressed.len)
                keyboard.grab_pressed[event_keycode] = keyboard.server.text_input.?.grab_generation;
        } else {
            keyboard.server.input.seat.keyboardNotifyKey(time_msec, event_keycode, state);
            if (state == .pressed and event_keycode < keyboard.client_pressed.len)
                keyboard.client_pressed[event_keycode] = true;
        }
        // A key for a window asked to close answers it (`TabGroup.close`).
        if (state == .pressed) @import("../TabGroup.zig").noteKey(keyboard.server);
    }
}

/// Steps into the neighboring member of the focused window's tab group when
/// Ctrl+Tab would leave the selected tab's application; true when it did.
fn groupTabCycle(keyboard: *Keyboard, mods: wlr.Keyboard.ModifierMask, sym: xkb.Keysym) bool {
    if (!clientWantsTabCycle(keyboard, mods, sym)) return false;
    const surface = keyboard.server.input.seat.keyboard_state.focused_surface orelse return false;
    const top = @import("../Toplevel.zig").fromSurface(keyboard.server, surface) orelse return false;
    const forward = sym == xkb.Keysym.Tab and !mods.shift;
    if (!top.tabCycleLeavesSegment(forward)) return false;
    top.stepTab(forward);
    return true;
}

fn clientWantsTabCycle(keyboard: *Keyboard, mods: wlr.Keyboard.ModifierMask, sym: xkb.Keysym) bool {
    if (!mods.ctrl or mods.alt or mods.logo or (sym != xkb.Keysym.Tab and sym != xkb.Keysym.ISO_Left_Tab)) return false;
    const input = &keyboard.server.input;
    if (input.open_start_menu != null or input.open_power_menu != null) return false;
    const surface = input.seat.keyboard_state.focused_surface orelse return false;
    const top = @import("../Toplevel.zig").fromSurface(keyboard.server, surface) orelse return false;
    const tabs = top.titlebar_tabs orelse return false;
    return tabs.cycle_shortcut;
}

fn isLoneSuper(keyboard: *Keyboard, sym: xkb.Keysym) bool {
    if (sym != xkb.Keysym.Super_L and sym != xkb.Keysym.Super_R) return false;
    const text_input = @import("../input/text_input.zig");
    if (text_input.isVirtual(keyboard.device)) return false;
    const wlr_keyboard = keyboard.device.toKeyboard();
    if (keyboard.server.config.lookupKeybind(wlr_keyboard.getModifiers(), sym) != null) return false;

    // wlroots has registered this press in keycodes, but hasn't updated XKB yet.
    var keyboards = keyboard.server.input.keyboards.iterator(.forward);
    while (keyboards.next()) |other| {
        if (text_input.isVirtual(other.device)) continue;
        const kbd = other.device.toKeyboard();
        const expected: usize = if (other == keyboard) 1 else 0;
        if (kbd.num_keycodes != expected or kbd.modifiers.depressed != 0 or kbd.modifiers.latched != 0) return false;
    }
    return true;
}

fn canToggleStart(keyboard: *Keyboard) bool {
    const server = keyboard.server;
    const input = &server.input;
    if (server.locker != null or server.polkit_dialog != null or input.shortcuts_inhibit.inhibiting()) return false;
    if (server.world.overview.active() or server.switcher.active() or server.screenshot_selector.output != null) return false;
    // Shell surfaces with their own keyboard routing retain ownership.
    // Start itself is deliberately excluded: Super must still toggle it.
    if (input.window_menu.node != null or input.open_power_menu != null or
        input.open_volume != null or input.open_calendar != null or input.open_battery != null or
        input.open_wifi != null or input.open_transfers != null) return false;
    if (input.cursor_mode != .passthrough or input.active_buttons != 0 or input.seat.drag != null or input.dock_drag.active()) return false;
    if (input.open_control_center) |cc| {
        if (cc.hasKeyboardFocus() and cc.page == .shortcuts and cc.shortcuts.editing != null and input.open_start_menu == null) return false;
    }
    return true;
}

pub fn handleDestroy(listener: *wl.Listener(*wlr.InputDevice), _: *wlr.InputDevice) void {
    const keyboard: *Keyboard = @fieldParentPtr("destroy", listener);
    if (keyboard.device.isLibinput()) @import("../audio/sounds.zig").emit(keyboard.server, "device-removed");
    if (keyboard.server.input.start_key) |key| {
        if (key.keyboard == keyboard) keyboard.server.input.start_key = null;
    }
    if (keyboard.repeat_timer) |timer| timer.remove();
    if (keyboard.switcher_timer) |timer| timer.remove();
    if (keyboard.shell_timer) |timer| timer.remove();

    keyboard.server.switcher.cancel();
    keyboard.link.remove();
    @import("../input/layouts.zig").removed(keyboard);
    _ = keyboard.server.world.peekTarget();
    keyboard.server.scheduleFrames();

    keyboard.keymap.link.remove();
    keyboard.modifiers.link.remove();
    keyboard.key.link.remove();
    keyboard.destroy.link.remove();

    // A modifier pan ends unless a remaining keyboard still holds the modifier.
    const input = &keyboard.server.input;
    if (input.cursor_mode == .pan and input.pan_session != null and input.pan_session.?.trigger == .super_key) {
        if (!input.isPanModifierHeld()) {
            input.zoom_scroll.reset();
            input.endPan();
            input.pan_session = null;
        }
    }

    keyboard.compose.deinit();
    gpa.destroy(keyboard);
}

pub fn stopRepeat(keyboard: *Keyboard) void {
    keyboard.repeat_code = null;
    if (keyboard.repeat_timer) |timer| timer.timerUpdate(0) catch {};
}

pub fn cancelHardware(keyboard: *Keyboard) void {
    keyboard.stopRepeat();
    keyboard.stopShellRepeat();
    @memset(&keyboard.hardware_consumed, false);
}

pub fn capsActive(keyboard: *wlr.Keyboard) bool {
    const state = keyboard.xkb_state orelse return false;
    return state.ledNameIsActive("Caps Lock") == 1;
}

pub fn repeatHardware(keyboard: *Keyboard) c_int {
    const code = keyboard.repeat_code orelse return 0;
    if (keyboard.server.locker != null and keyboard.server.virtual_input != null and keyboard.device == &keyboard.server.virtual_input.?.keyboard.wlr_kbd.base) {
        keyboard.stopRepeat();
        return 0;
    }
    const device_keyboard = keyboard.device.toKeyboard();
    _ = device_keyboard.xkb_state orelse return 0;
    const rate = keyboard.server.config.input.key_repeat_rate;
    if (rate > 0) for (keyboard.bindingSyms(code + 8)) |sym| {
        const action = keyboard.server.config.lookupKeybind(device_keyboard.getModifiers(), sym) orelse continue;
        if (!keybinds.repeats(action)) continue;
        keyboard.server.executeAction(action);
        keyboard.repeat_timer.?.timerUpdate(@intCast(@max(1, 1000 / rate))) catch keyboard.stopRepeat();
        return 0;
    };
    keyboard.stopRepeat();
    return 0;
}

pub fn stopSwitcherRepeat(keyboard: *Keyboard) void {
    keyboard.switcher_code = null;
    if (keyboard.switcher_timer) |timer| timer.timerUpdate(0) catch {};
}

pub fn repeatSwitcher(keyboard: *Keyboard) c_int {
    const code = keyboard.switcher_code orelse return 0;
    const device_keyboard = keyboard.device.toKeyboard();
    const mods = device_keyboard.getModifiers();
    const rate = keyboard.server.config.input.key_repeat_rate;
    if (keyboard.server.switcher.active() and keyboard.server.locker == null and keyboard.server.switcher.triggerHeld(keyboard.server) and rate > 0) {
        if (device_keyboard.xkb_state != null) for (keyboard.bindingSyms(code + 8)) |sym| {
            const action = keyboard.server.config.lookupKeybind(mods, sym) orelse continue;
            if (action != .focus_next and action != .focus_prev) continue;
            keyboard.server.switcher.step(keyboard.server, action == .focus_prev, keyboard.server.switcher.trigger);
            keyboard.switcher_timer.?.timerUpdate(@intCast(@max(1, 1000 / rate))) catch keyboard.stopSwitcherRepeat();
            return 0;
        };
    }
    keyboard.stopSwitcherRepeat();
    return 0;
}

pub fn bindingSyms(keyboard: *Keyboard, key: xkb.Keycode) []const xkb.Keysym {
    const device_keyboard = keyboard.device.toKeyboard();
    const state = device_keyboard.xkb_state orelse return &.{};
    return @import("config").keymap.bindingSyms(&keyboard.server.config, state, key, device_keyboard.getModifiers());
}

fn mediaAction(sym: xkb.Keysym) ?@import("media").Action {
    // XF86 keysyms are not named enum members in the local XKB binding.
    return switch (@intFromEnum(sym)) {
        0x1008ff14 => .play_pause,
        0x1008ff31 => .pause,
        0x1008ff15 => .stop,
        0x1008ff17 => .next,
        0x1008ff16 => .previous,
        else => null,
    };
}

fn mediaComplete(_: ?*anyopaque, _: @import("media").Client.CommandResult) void {
    // No keyboard or server pointer survives asynchronous submission.
}

fn mediaAllowed(locked: bool, inhibited: bool, virtual: bool, mods: wlr.Keyboard.ModifierMask) bool {
    return !locked and !inhibited and !virtual and !mods.shift and !mods.ctrl and !mods.alt and !mods.logo;
}

test "native media key mapping excludes unrelated hardware keys" {
    const cases = .{
        .{ 0x1008ff14, @import("media").Action.play_pause },
        .{ 0x1008ff31, @import("media").Action.pause },
        .{ 0x1008ff15, @import("media").Action.stop },
        .{ 0x1008ff17, @import("media").Action.next },
        .{ 0x1008ff16, @import("media").Action.previous },
    };
    inline for (cases) |entry| {
        try std.testing.expectEqual(@as(?@import("media").Action, entry[1]), mediaAction(@enumFromInt(entry[0])));
    }
    for ([_]u32{ 0x1008ff11, 0x1008ff12, 0x1008ff13, 0xff1b, 0x61 }) |sym| {
        try std.testing.expect(mediaAction(@enumFromInt(sym)) == null);
    }
}

test "native media routing respects lock inhibitor virtual input and modifiers" {
    try std.testing.expect(mediaAllowed(false, false, false, .{}));
    try std.testing.expect(!mediaAllowed(true, false, false, .{}));
    try std.testing.expect(!mediaAllowed(false, true, false, .{}));
    try std.testing.expect(!mediaAllowed(false, false, true, .{}));
    try std.testing.expect(!mediaAllowed(false, false, false, .{ .shift = true }));
    try std.testing.expect(!mediaAllowed(false, false, false, .{ .ctrl = true }));
    try std.testing.expect(!mediaAllowed(false, false, false, .{ .alt = true }));
    try std.testing.expect(!mediaAllowed(false, false, false, .{ .logo = true }));
}

fn consumeMediaOwned(owned: *bool, state: wl.Keyboard.KeyState) bool {
    if (!owned.*) return false;
    if (state == .released) owned.* = false;
    return true;
}

fn mediaCandidate(syms: []const xkb.Keysym, configured: bool, other_owner: bool) ?@import("media").Action {
    if (configured or other_owner) return null;
    for (syms) |sym| {
        if (mediaAction(sym)) |action| return action;
    }
    return null;
}

test "media ownership survives repeat and release across routing changes" {
    var owned = false;
    try std.testing.expect(!consumeMediaOwned(&owned, .pressed));
    // Successful submission takes ownership.
    owned = true;
    try std.testing.expect(consumeMediaOwned(&owned, .pressed));
    try std.testing.expect(consumeMediaOwned(&owned, .pressed));
    try std.testing.expect(owned);
    try std.testing.expect(consumeMediaOwned(&owned, .released));
    try std.testing.expect(!owned);
    try std.testing.expect(!consumeMediaOwned(&owned, .pressed));
    // Failed submission never takes ownership.
    try std.testing.expect(!consumeMediaOwned(&owned, .released));
}

test "media candidate yields to configured shortcut and existing input owner" {
    const syms = [_]xkb.Keysym{ @enumFromInt(0x61), @enumFromInt(0x1008ff14) };
    try std.testing.expectEqual(@as(?@import("media").Action, .play_pause), mediaCandidate(&syms, false, false));
    try std.testing.expect(mediaCandidate(&syms, true, false) == null);
    try std.testing.expect(mediaCandidate(&syms, false, true) == null);
    try std.testing.expect(mediaCandidate(&syms, true, true) == null);
    try std.testing.expect(mediaCandidate(syms[0..1], false, false) == null);
}
