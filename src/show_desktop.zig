//! Show Desktop in this session: the peek from the taskbar and the toggle, by
//! the rules of `desktop_model/show_desktop.zig`.
const std = @import("std");
const wl = @import("wayland").server.wl;
const model = @import("desktop_model").show_desktop;
const anim = @import("ui").anim;
const Server = @import("Server.zig");
const Output = @import("Output.zig");
const Top = @import("Toplevel.zig");
const events = @import("ipc/events.zig");
const handlers = @import("ipc/handlers.zig");
const visibility = @import("window_visibility.zig");
const workspaces = @import("workspaces.zig");

pub const State = struct {
    peek: model.Peek = .{},
    /// How far the windows have gone for the peek. They fade out and are back
    /// at once, so nobody clicks a window that is not to be seen.
    gone: anim.Anim = .{ .property = .opacity },
    timer: ?*wl.EventSource = null,

    pub fn deinit(self: *State) void {
        if (self.timer) |timer| timer.remove();
        self.timer = null;
    }
};

/// What is left of a window's opacity during a peek.
pub fn opacity(server: *const Server, now_ms: i64) f32 {
    return 1 - std.math.clamp(server.show_desktop.gone.value(now_ms), 0, 1);
}

/// Nothing holds the pointer or the screen.
fn free(server: *Server) bool {
    const input = &server.input;
    return server.locker == null and server.polkit_dialog == null and server.screenshot_selector.output == null and
        !server.switcher.active() and input.cursor_mode == .passthrough and input.grabbed_toplevel == null and
        input.resize_session == null and input.tiling_grab == null and input.taskbar_drag == null and input.rail_drag == null and
        !input.desktop_grab and input.seat.drag == null and !input.dock_drag.active();
}

fn peekable(server: *Server) bool {
    const input = &server.input;
    const bar = input.hovered_taskbar orelse return false;
    if (bar.hover_target != .show_desktop or bar.parked or bar.fullscreen_hidden or !free(server)) return false;
    if (input.active_buttons != 0 or input.window_menu.node != null or input.window_grid.isOpen() or
        input.seat.pointerHasGrab() or input.seat.keyboardHasGrab() or
        server.world.overview.active() or server.world.panorama.output != null) return false;
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| if (output.start_menu != null or output.power_menu != null) return false;
    return input.open_power_menu == null and input.open_volume == null and input.open_calendar == null and
        input.open_battery == null and input.open_wifi == null and input.open_transfers == null;
}

/// Asked at every frame and whenever the pointer enters or leaves the control.
/// True while the windows still fade.
pub fn sync(server: *Server) bool {
    const self = &server.show_desktop;
    const now = anim.nowMs();
    if (self.peek.update(peekable(server), now)) shown(server, now);
    if (self.peek.wait(now)) |ms| {
        if (self.timer == null) self.timer = server.wl_server.getEventLoop().addTimer(*Server, due, server) catch null;
        if (self.timer) |timer| timer.timerUpdate(@intCast(ms)) catch {};
    }
    _ = self.gone.sampleChanged(now, anim.quantum_alpha);
    return !self.gone.settled(now);
}

fn due(server: *Server) c_int {
    _ = sync(server);
    return 0;
}

/// A click, a key or a touch: the windows are back before it is dealt with.
pub fn endPeek(server: *Server) void {
    if (server.show_desktop.peek.end()) shown(server, anim.nowMs());
}

fn shown(server: *Server, now: i64) void {
    const self = &server.show_desktop;
    if (self.peek.on) self.gone.retargetTo(now, 1, anim.curveFor(.window_peek)) else {
        self.gone.cancel(0);
        var tops = server.world.toplevels.iterator(.forward);
        while (tops.next()) |top| if (top.in_world) top.applyOpacity(now);
    }
    server.scheduleFrames();
}

/// A window of its own on a workspace in view. Dialogs go with their owner,
/// and a tab behind its group's front is not in view.
fn candidate(top: *Top) bool {
    return top.in_world and !top.closing and !top.minimized and top.parentWindow() == null and workspaces.visible(top);
}

pub fn active(server: *Server) bool {
    var tops = server.world.toplevels.iterator(.forward);
    while (tops.next()) |top| if (top.desktop_hidden and candidate(top)) return true;
    return false;
}

pub fn toggle(server: *Server) error{Busy}!void {
    endPeek(server);
    if (!free(server)) return error.Busy;
    server.world.overview.cancel(&server.world);
    @import("world/panorama.zig").close(server);
    var any_shown = false;
    var any_hidden = false;
    var tops = server.world.toplevels.iterator(.forward);
    while (tops.next()) |top| if (candidate(top)) if (top.desktop_hidden) {
        any_hidden = true;
    } else {
        any_shown = true;
    };
    switch (model.toggle(any_shown, any_hidden)) {
        .nothing => {},
        .hide => hide(server),
        .show => show(server),
    }
}

fn hide(server: *Server) void {
    const focused = handlers.findFocusedToplevel(server);
    var tops = server.world.toplevels.iterator(.forward);
    while (tops.next()) |top| {
        if (workspaces.visible(top)) top.desktop_focus = top == focused;
        if (!candidate(top)) continue;
        top.desktop_hidden = true;
        server.input.detachToplevel(top);
    }
    visibility.refresh(server);
    if (focused) |top| if (!visibility.visible(top)) workspaces.clearFocus(server);
    changed(server);
}

/// Everything back in its place, and the keyboard with the window that had it.
fn show(server: *Server) void {
    var focus: ?*Top = null;
    var tops = server.world.toplevels.iterator(.forward);
    while (tops.next()) |top| if (workspaces.visible(top)) {
        if (candidate(top)) top.desktop_hidden = false;
        if (top.desktop_focus) focus = top;
        top.desktop_focus = false;
    };
    visibility.refresh(server);
    if (focus) |top| if (visibility.visible(top)) {
        // Not a step of the user's to undo.
        const applying = server.undo.applying;
        server.undo.applying = true;
        defer server.undo.applying = applying;
        server.world.focus(top);
    };
    changed(server);
}

/// `top` has taken the place of a hidden window, as the next tab of its group.
pub fn keepHidden(top: *Top) void {
    top.desktop_hidden = true;
    if (handlers.findFocusedToplevel(top.server) == top) workspaces.clearFocus(top.server);
    visibility.refresh(top.server);
    changed(top.server);
}

fn changed(server: *Server) void {
    server.updateTaskbarFullscreenVisibility();
    server.refreshTaskbars();
    var tops = server.world.toplevels.iterator(.forward);
    while (tops.next()) |top| {
        if (!top.in_world) continue;
        top.syncForeign();
        if (server.ipc) |ipc| events.onWindowChanged(ipc, top);
    }
    if (server.ipc) |ipc| ipc.wait_mgr.checkAll();
    if (server.idle) |idle| idle.recheckInhibitors();
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| if (output.taskbar) |bar| {
        bar.lip_dirty = true;
        bar.markDirty(0);
    };
    server.scheduleFrames();
}
