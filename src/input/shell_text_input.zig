//! Shell text fields as targets of the input method: which field has the
//! keyboard now, handing the method to it and back, and applying what the
//! method commits. The relay itself is `text_input.zig`.
//!
//! Ownership is derived, never signaled: `sync` compares the field that would
//! take a key now with the one the relay serves. Panels are freed and their
//! trees rebuilt at any time, so a stored `Field` is only ever compared.

const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const xkb = @import("xkbcommon");
const ui = @import("ui");
const Keyboard = @import("../Keyboard.zig");
const Output = @import("../Output.zig");
const Server = @import("../Server.zig");
const Toplevel = @import("../Toplevel.zig");
const Relay = @import("text_input.zig");
const keyboard_shell = @import("../keyboard/shell.zig");
const Widget = ui.layout.Widget;

pub const Field = struct {
    target: keyboard_shell.ShellTarget,
    /// Which of the panel's fields: stable across a rebuild of its tree.
    id: u64,

    pub fn eql(first: Field, second: Field) bool {
        return first.id == second.id and first.target.eql(second.target);
    }

    /// For IPC, which never says more about the field than its panel.
    pub fn panelName(field: Field) []const u8 {
        return @tagName(field.target);
    }
};

/// The plain text field that a key press would edit now. Secrets, number
/// editors and shortcut recording never count.
pub fn current(server: *Server) ?Field {
    if (server.greeter_mode or server.world.overview.active() or server.input.window_grid.isOpen()) return null;
    const target = keyboard_shell.panelTarget(server) orelse return null;
    if (target == .desktop) {
        const app = &server.desktop.?.app;
        const field = app.focusedTextField() orelse return null;
        var hash = std.hash.Wyhash.init(@backingInt(field));
        std.hash.autoHash(&hash, app.textFieldItem(field));
        return .{ .target = target, .id = hash.final() };
    }
    const widget = focusedWidget(target) orelse return null;
    return .{ .target = target, .id = switch (target) {
        .start_menu => |menu| @backingInt(menu.mode),
        else => widgetId(widget),
    } };
}

fn focusedWidget(target: keyboard_shell.ShellTarget) ?*Widget {
    const widget = switch (target) {
        .start_menu => |menu| blk: {
            // Until its search is in use, letters are the picker's commands.
            if (menu.mode == .clipboard and !menu.clipboard_picker.searching) return null;
            if (menu.mode == .emoji and menu.emoji_picker.navigating) return null;
            break :blk menu.dispatcher.focused orelse return null;
        },
        // A number is typed directly, never composed.
        .control_center => |cc| blk: {
            if (@import("../control_center/number.zig").focused(ui.input.current.focused) != null) return null;
            break :blk cc.focusedTextField() orelse return null;
        },
        else => return null,
    };
    return if (widget.kind == .text_input) widget else null;
}

fn widgetId(widget: *const Widget) u64 {
    const data = widget.kind.text_input;
    var hash = std.hash.Wyhash.init(0);
    hash.update(widget.name orelse "");
    std.hash.autoHash(&hash, @intFromPtr(data.owner));
    std.hash.autoHash(&hash, data.id);
    return hash.final();
}

/// Gives the method to the field that has the keyboard now, or back to the
/// client behind it. Runs before each press and each output frame. A field
/// whose composition a press ended is handed over afresh, which resets the
/// method.
pub fn sync(relay: *Relay) void {
    const method = relay.method orelse return;
    const wanted = if (relay.blocked()) null else current(relay.server);
    if (relay.active) |active| if (active == .shell) {
        if (wanted) |field| if (field.eql(active.shell) and !interrupted(relay.server, field)) return;
        relay.deactivate();
        // The client under the panel stayed entered and enabled.
        if (wanted == null) relay.syncFocus();
    };
    const field = wanted orelse return;
    if (relay.active) |active| {
        active.clearPreedit();
        relay.deactivate();
    }
    relay.active = .{ .shell = field };
    method.sendActivate();
    relay.done();
}

/// Offers the method a press meant for `target`. True when its grab took the
/// key: it comes back as text, or through the method's own keyboard.
pub fn offer(keyboard: *Keyboard, target: keyboard_shell.ShellTarget, time_msec: u32, keycode: u32) bool {
    const server = keyboard.server;
    const relay = server.text_input orelse return false;
    if (keycode >= keyboard.grab_pressed.len) return false;
    const wlr_keyboard = keyboard.device.toKeyboard();
    // Super belongs to the compositor, alone or in a chord.
    if (wlr_keyboard.getModifiers().logo) return false;
    const xkb_state = wlr_keyboard.xkb_state orelse return false;
    const sym = xkb_state.keyGetOneSym(keycode + 8);
    if (sym == xkb.Keysym.Super_L or sym == xkb.Keysym.Super_R) return false;
    sync(relay);
    const active = relay.active orelse return false;
    if (active != .shell or !active.shell.target.eql(target)) return false;
    server.input.seat.setKeyboard(wlr_keyboard);
    @import("layouts.zig").activate(keyboard);
    const grab = relay.keyboardGrab(wlr_keyboard, .state) orelse return false;
    grab.sendKey(time_msec, keycode, .pressed);
    keyboard.grab_pressed[keycode] = relay.grab_generation;
    return true;
}

/// Applies one commit of the method to `field`. Only committed text edits it,
/// replacing the selection; a composition is shown in place of the selection
/// and leaves no trace when it is canceled.
pub fn deliver(relay: *Relay, field: Field, state: *const wlr.InputMethodV2.State) void {
    const server = relay.server;
    if (!isCurrent(server, field)) return;
    // Composed for where the caret was, not for where a press has put it.
    if (interrupted(server, field)) return sync(relay);
    const composing: []const u8 = if (state.preedit.text) |text| std.mem.span(text) else "";
    if (state.commit_text) |text| {
        const committed = std.mem.span(text);
        if (typable(committed)) edit(server, field, .{ .char = committed });
    }
    // The edit may have rebuilt the tree, moved focus or closed the panel.
    if (!isCurrent(server, field)) return;
    setPreedit(server, field, composing, state.preedit.cursor_end);
}

/// Drops the composition shown in `field`, if its panel still exists.
pub fn clearPreedit(server: *Server, field: Field) void {
    const alive = switch (field.target) {
        .start_menu => |menu| server.input.open_start_menu == menu,
        .control_center => |cc| server.input.open_control_center == cc,
        .desktop => server.desktop != null,
        else => false,
    };
    if (alive) setPreedit(server, field, "", 0);
}

fn interrupted(server: *Server, field: Field) bool {
    return switch (field.target) {
        .start_menu => |menu| menu.dispatcher.preedit.interrupted,
        .control_center => ui.input.current.preedit.interrupted,
        .desktop => if (server.desktop) |desktop| desktop.app.preedit.interrupted else false,
        else => false,
    };
}

/// Commit trusted shell-generated text into the same field that was
/// selected, without reading or replacing the clipboard.
pub fn insertText(server: *Server, field: Field, text: []const u8) bool {
    if (server.locker != null or server.polkit_dialog != null or !isCurrent(server, field) or !typable(text)) return false;
    edit(server, field, .{ .char = text });
    return true;
}

fn isCurrent(server: *Server, field: Field) bool {
    return field.eql(current(server) orelse return false);
}

/// One line of printable text: the shell's fields have no line breaks.
fn typable(text: []const u8) bool {
    if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < 32 or byte == 127) return false;
    return true;
}

fn edit(server: *Server, field: Field, key: ui.input.Key) void {
    switch (field.target) {
        .start_menu => |menu| _ = menu.editKey(key, .{}),
        .control_center => |cc| _ = cc.selectKey(key, false),
        .desktop => if (server.desktop) |desktop| {
            desktop.app.insertComposed(key.char);
            desktop.schedule();
        },
        else => {},
    }
}

fn setPreedit(server: *Server, field: Field, text: []const u8, cursor: i32) void {
    switch (field.target) {
        .start_menu => |menu| {
            if (!menu.dispatcher.setPreedit(text, cursor)) return;
            menu.requestWidgetRepaint();
        },
        .control_center => |cc| {
            if (!ui.input.current.setPreedit(text, cursor)) return;
            cc.requestWidgetRepaint();
        },
        .desktop => if (server.desktop) |desktop| {
            if (desktop.app.setPreedit(text, cursor)) desktop.schedule();
        },
        else => {},
    }
}

/// Where the candidate window goes: the caret of the field as last painted.
pub const Anchor = struct {
    x: f64,
    y: f64,
    rect: wlr.Box,
    /// The window holding the field, null for output-local panels.
    toplevel: ?*Toplevel,
    output: ?*Output,
};

pub fn anchor(server: *Server, field: Field) ?Anchor {
    switch (field.target) {
        .start_menu => |menu| return .{
            .x = @floatFromInt(menu.panel_box.x),
            .y = @floatFromInt(menu.panel_box.y),
            .rect = caretBox(&menu.dispatcher.caret) orelse return null,
            .toplevel = null,
            .output = Output.fromWlr(menu.wlr_output),
        },
        .control_center => |cc| {
            var x: i32 = 0;
            var y: i32 = 0;
            _ = cc.buffer_node.node.coords(&x, &y);
            return .{
                .x = @floatFromInt(x),
                .y = @floatFromInt(y),
                .rect = caretBox(&ui.input.current.caret) orelse return null,
                .toplevel = cc.toplevel,
                .output = null,
            };
        },
        .desktop => {
            const desktop = server.desktop orelse return null;
            const caret = desktop.app.textFieldCaret() orelse return null;
            const top = desktop.layoutPoint(caret.x, caret.y);
            const bottom = desktop.layoutPoint(caret.x, caret.y + caret.h);
            return .{
                .x = top.x,
                .y = top.y,
                .rect = .{ .x = 0, .y = 0, .width = 1, .height = @intFromFloat(@ceil(@max(1, bottom.y - top.y))) },
                .toplevel = null,
                .output = Output.atLayout(server, top.x, top.y),
            };
        },
        else => return null,
    }
}

fn caretBox(caret: *const ui.input.Caret) ?wlr.Box {
    const place = caret.place orelse return null;
    return .{
        .x = @intFromFloat(@round(place.x)),
        .y = @intFromFloat(@round(place.y)),
        .width = 1,
        .height = @intFromFloat(@ceil(place.h)),
    };
}

test "only one line of printable text is committed" {
    try std.testing.expect(typable("微信"));
    try std.testing.expect(typable("a b"));
    for ([_][]const u8{ "", "a\nb", "\x1b[0m", "\x7f", "\xff" }) |text| try std.testing.expect(!typable(text));
}
