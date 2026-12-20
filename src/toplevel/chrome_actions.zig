//! Toplevel chrome clicks, minimize and restore.

const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const Input = @import("../Input.zig");
const chrome = @import("../chrome.zig");
const resize = @import("../resize.zig");
const window_chrome = @import("ui").window_chrome;
const Slot = window_chrome.Slot;
const events = @import("../ipc/events.zig");
const xdg = @import("../xdg.zig");
const fromSurface = Toplevel.fromSurface;

pub fn controlAt(toplevel: *Toplevel, sx: f64, sy: f64) ?chrome.ControlKind {
    if (chrome.border_controls) {
        const bounds = toplevel.border_close.bounds orelse return null;
        return if (bounds.contains(sx, sy)) .close else null;
    }
    if (!toplevel.onTitle(sx, sy)) return null;
    if (toplevel.verticalChrome()) return toplevel.railLayout().action(sx, sy).controlKind();
    const width = toplevel.chrome_width - toplevel.controlInsets().right;
    inline for (.{ chrome.ControlKind.close, .maximize, .minimize }) |kind| {
        if (chrome.controlRectFor(width, kind, toplevel.chromeMetrics()).contains(sx, sy)) return kind;
    }
    return null;
}

/// What a pointer at frame coordinates (`sx`, `sy`) is over. Hover, presses
/// and input picking all classify chrome through this one rule: titlebar
/// controls, tabs and the icon win over the resize grab around them.
pub const ChromeHit = union(enum) {
    control: chrome.ControlKind,
    tab,
    icon,
    resize: resize.Edges,
    /// A segment of the control band (border window controls).
    band: Slot,
    /// Titlebar space that is none of the above.
    title,
    /// The frame's sides and footer, or outside the resize reach.
    frame,
};

pub fn chromeHitAt(toplevel: *Toplevel, sx: f64, sy: f64) ChromeHit {
    if (toplevel.controlAt(sx, sy)) |kind| return .{ .control = kind };
    if (toplevel.tabAt(sx, sy) != .none) return .tab;
    if (toplevel.iconAt(sx, sy)) return .icon;
    const border = chrome.frameBorder();
    const band = chrome.controlBand();
    const resizable = band == 0 or !toplevel.isMaximized();
    // The invisible resize reach must not extend across the gutter and cover
    // a neighboring scrolling tile's visible Border controls.
    const within_resize_reach = if (band > 0 and toplevel.auto_target != null and toplevel.workspace_id != 0 and
        @import("../scroll_tiling.zig").scrolling(toplevel.server, toplevel.workspace_id))
    blk: {
        const strip = &toplevel.server.world.workspaces.tiler.strips[toplevel.workspace_id - 1];
        const gap: f64 = @floatFromInt(strip.inner_gap);
        const width: f64 = @floatFromInt(toplevel.chrome_width);
        const height: f64 = @floatFromInt(toplevel.chrome_height);
        break :blk sx >= -gap and sy >= -gap and sx < width + gap and sy < height + gap;
    } else true;
    if (resizable and within_resize_reach) if (resize.detectResizeEdges(sx, sy, toplevel.chrome_width, toplevel.chrome_height, toplevel.titlebarHeight(), border, border, band > 0)) |edges| {
        return .{ .resize = edges };
    };
    if (band > 0 and toplevel.hasServerDecorations()) {
        // The whole frame border answers, ring included, as the band is drawn.
        if (window_chrome.bandSlotAt(toplevel.chrome_width, toplevel.chrome_height, border, sx, sy)) |slot| {
            if (toplevel.insideFrame(@floatCast(sx + 0.5), @floatCast(sy + 0.5))) return .{ .band = slot };
        }
    }
    if (toplevel.onTitle(sx, sy)) return .title;
    return .frame;
}

fn windowIconRect(toplevel: *Toplevel) ?chrome.Rect {
    if (!toplevel.hasServerDecorations() or toplevel.hasTabStrip() or
        @import("chrome_metrics.zig").borderOnlyChrome(toplevel)) return null;
    if (toplevel.verticalChrome()) return toplevel.railLayout().icon();
    return chrome.iconRect(toplevel.controlInsets().left, toplevel.chromeMetrics());
}

/// Whether (`sx`, `sy`) is on the app icon of a titlebar without tabs.
pub fn iconAt(toplevel: *Toplevel, sx: f64, sy: f64) bool {
    const rect = windowIconRect(toplevel) orelse return false;
    return rect.contains(sx, sy);
}

pub fn standaloneAppMenuRect(toplevel: *Toplevel) ?chrome.Rect {
    const published = toplevel.titlebar_tabs orelse return null;
    if (!published.hasStandaloneMenu()) return null;
    return windowIconRect(toplevel);
}

/// Where a press opens the window menu, in frame coordinates: a left or
/// right press on the app icon, or a right press on the leading button of
/// published tabs (its left press belongs to the client, as its app menu).
pub fn windowMenuAt(toplevel: *Toplevel, sx: f64, sy: f64, button: u32) ?chrome.Rect {
    if (!toplevel.onTitle(sx, sy)) return null;
    if (toplevel.hasTabStrip()) {
        if (button != Input.btn_right or toplevel.tabAt(sx, sy) != .leading) return null;
        var storage: [@import("ui").tab_strip.max_tabs]@import("../chrome_tabs.zig").Tab = undefined;
        const strip = toplevel.tabStrip(&storage);
        const layout = @import("../chrome_tabs.zig").geometry(toplevel.chrome_width - toplevel.controlInsets().right, toplevel.chromeDensity(), strip);
        const leading = layout.leading orelse return null;
        return .{
            .x = @intFromFloat(@floor(leading.x)),
            .y = @intFromFloat(@floor(leading.y)),
            .w = @intFromFloat(@ceil(leading.w)),
            .h = @intFromFloat(@ceil(leading.h)),
        };
    }
    if (button != Input.btn_left and button != Input.btn_right) return null;
    if (!toplevel.iconAt(sx, sy)) return null;
    if (toplevel.verticalChrome()) return toplevel.railLayout().icon();
    return chrome.iconRect(toplevel.controlInsets().left, toplevel.chromeMetrics());
}

/// Opens the window menu under `slot` (frame coordinates).
pub fn openWindowMenu(toplevel: *Toplevel, slot: chrome.Rect) void {
    const world = &toplevel.server.world;
    const top_left = toplevel.frameWorld(@floatFromInt(slot.x), @floatFromInt(slot.y));
    const bottom_right = toplevel.frameWorld(@floatFromInt(slot.x + slot.w), @floatFromInt(slot.y + slot.h));
    const first = world.toLayout(top_left.x, top_left.y);
    const last = world.toLayout(bottom_right.x, bottom_right.y);
    const anchor: @import("wlroots").Box = .{
        .x = @intFromFloat(@floor(first.x)),
        .y = @intFromFloat(@floor(first.y)),
        .width = @max(1, @as(i32, @intFromFloat(@ceil(last.x - first.x)))),
        .height = @max(1, @as(i32, @intFromFloat(@ceil(last.y - first.y)))),
    };
    const output = @import("../Output.zig").atLayout(toplevel.server, first.x + 1, first.y + 1) orelse toplevel.currentOutput() orelse return;
    toplevel.server.input.window_menu.openWindow(output, toplevel, anchor);
}

pub fn handleChromeClick(toplevel: *Toplevel, sx: f64, sy: f64, button: u32) void {
    if (!toplevel.onTitle(sx, sy)) return;
    if (button == Input.btn_left) {
        if (standaloneAppMenuRect(toplevel)) |slot| {
            if (slot.contains(sx, sy)) {
                toplevel.titlebar_tabs.?.sendLeadingActivated(
                    @floatFromInt(slot.x),
                    @floatFromInt(slot.y),
                    @floatFromInt(slot.w),
                    @floatFromInt(slot.h),
                    toplevel.clientLeft(),
                    toplevel.titlebarHeight(),
                );
                return;
            }
        }
    }
    if (toplevel.windowMenuAt(sx, sy, button)) |slot| return toplevel.openWindowMenu(slot);

    // Tabs the client published: it owns them, so a click is a request. (A
    // left press on a tab itself is tracked from the button handler, so it can
    // become a reorder; this is the fallback and the other buttons.)
    const hit = toplevel.tabAt(sx, sy);
    if (hit != .none) if (toplevel.titlebar_tabs) |published| {
        if (button == Input.btn_middle) {
            if (hit == .tab) toplevel.closeTab(hit.tab);
            return;
        }
        if (button != Input.btn_left) return;
        switch (hit) {
            .tab => |id| toplevel.selectTab(id),
            .close => |id| toplevel.closeTab(id),
            .plus => published.sendNewTab(),
            .previous, .next => revealTab(toplevel, hit == .next),
            .leading => toplevel.activateLeading(),
            .none => {},
        }
        return;
    };
    if (toplevel.verticalChrome() and button != Input.btn_left) return;
    if (toplevel.controlAt(sx, sy)) |kind| switch (kind) {
        .close => toplevel.closeWindow(),
        .maximize => toplevel.toggleMaximize(),
        .minimize => toplevel.minimize(),
    } else if (button == Input.btn_left) {
        toplevel.beginMove();
    }
}

// Horizontal arrows cycle the selection. The rail only offers an arrow
// where there are hidden tabs, so reveal the first one beyond that edge.
fn revealTab(toplevel: *Toplevel, forward: bool) void {
    if (!toplevel.sideTabs()) return toplevel.stepTab(forward);
    if (!toplevel.hasTabStrip()) return;
    var storage: [@import("ui").tab_strip.max_tabs]@import("../chrome_tabs.zig").Tab = undefined;
    const strip = toplevel.tabStrip(&storage);
    const layout = strip.rail.?.geometry(strip);
    const index = if (forward) layout.first + layout.count else layout.first -| 1;
    if (index < strip.tabs.len) toplevel.selectTab(strip.tabs[index].id);
}

// The client stays mapped while minimized. xdg-shell v6 reports suspended
// so native clients can stop background work until restore. Dialogs are not
// minimized with their owner but hidden with it (`window_visibility.visible`), and
// show again when it is restored.
pub fn minimize(toplevel: *Toplevel) void {
    // A modal dialog goes with the owner it holds: minimized alone, it would
    // leave behind an owner that ignores input.
    var owner = toplevel;
    for (0..8) |_| {
        if (!owner.isModal()) break;
        owner = owner.owner() orelse break;
    }
    if (owner != toplevel and !owner.isModal()) return owner.minimize();
    // X11 clients can ask for this while withdrawn; the stack reorder below
    // needs the window to be in it.
    if (toplevel.minimized or !toplevel.in_world) return;
    // The flame snapshots the shown window, and a minimized window's frame is
    // hidden by the visual sync in detachInput (window_visibility.visible), so with
    // the flame on the flag is set after the snapshot. Off, it is set first, as
    // it always was.
    // Going behind another tab of its group is a tab switch, not a minimize.
    const crt = @import("../effects/crt.zig").shutdown(toplevel);
    const flame = !crt and !@import("../TabGroup.zig").hidden(toplevel) and @import("../effects/window_minimize.zig").wanted(toplevel.server);
    if (!flame) toplevel.minimized = true;
    toplevel.detachInput();
    toplevel.finishSwitch();
    if (flame) {
        @import("../effects/window_minimize.zig").start(toplevel);
        toplevel.minimized = true;
    }
    toplevel.frame_tree.node.setEnabled(false);

    const server = toplevel.server;
    // One of its dialogs may hold the focus; it is hidden with the owner.
    const front = server.world.toplevels.first();
    const held_focus = if (front) |front_window| front_window.activated and (front_window == toplevel or isDialogOf(front_window, toplevel)) else false;
    if (server.input.seat.keyboard_state.focused_surface) |focused| {
        if (fromSurface(server, focused)) |holder| {
            if (holder == toplevel or isDialogOf(holder, toplevel)) server.input.seat.keyboardNotifyClearFocus();
        }
    }
    toplevel.setActivated(false);
    if (held_focus and front.? != toplevel) front.?.setActivated(false);
    switch (toplevel.backend) {
        .xwayland => |*adapter| {
            adapter.xsurface.setMinimized(true);
            adapter.xsurface.restack(null, .below);
        },
        .xdg => |*adapter| setXdgSuspended(adapter, true),
        .placeholder, .shell => {},
    }

    // Move to the back of the stack so the taskbar's active-window mark and
    // the F1 cycle both skip past minimized windows.
    toplevel.link.remove();
    server.world.toplevels.append(toplevel);

    server.refreshTaskbars();
    toplevel.syncForeign();
    if (toplevel.server.ipc) |ipc| {
        events.onWindowChanged(ipc, toplevel);
        ipc.wait_mgr.checkAll();
    }
    if (toplevel.server.idle) |idle| {
        idle.recheckInhibitors();
    }

    if (hasDialogs(toplevel)) @import("../window_visibility.zig").refresh(server);
    if (server.world.workspaces.active) {
        @import("../workspaces.zig").focusFallback(server, toplevel.workspace_id);
    } else if (held_focus) {
        @import("../workspaces.zig").focusFallback(server, null);
    }
    // Must run last: content_tree stays alive and rendering-ready while
    // minimized (only the frame is hidden), so a window-capture source
    // over it wouldn't otherwise notice — unlike a real close, nothing
    // here destroys the scene node to trigger WindowCaptureSource's
    // graceful stop. The failure contract's "minimize: End the selected
    // source's session" row needs this explicit hard-disconnect fallback
    // instead — and since the capturing client can be this same toplevel's
    // own client (self-capture), disconnecting it can free `toplevel`
    // itself; nothing above this point may run afterward.
    if (server.capture_mgr) |capture_mgr| {
        capture_mgr.stopForWindow(toplevel.id, @import("../capture/manager.zig").failure_window_closed);
    }
}

/// xdg_toplevel's suspended state exists from v6 on. wlroots checks the
/// global's version, not the client's, so for an older client it still sends
/// a configure that changes nothing visible. Wine (v2) takes any configure to
/// a window it minimized itself as the compositor restoring it: a fullscreen
/// game that minimizes on focus loss would come straight back, windowed and
/// shown as foreground to nobody, while it still looks minimized here.
fn setXdgSuspended(adapter: *xdg, suspended: bool) void {
    if (adapter.xdg_toplevel.resource.getVersion() < 6) return;
    _ = adapter.xdg_toplevel.setSuspended(suspended);
}

/// Whether `candidate` is a dialog of `owner`, directly or through other dialogs.
fn isDialogOf(candidate: *Toplevel, owner: *Toplevel) bool {
    var current = candidate;
    for (0..32) |_| {
        current = current.owner() orelse return false;
        if (current == owner) return true;
    }
    return false;
}

fn hasDialogs(owner: *Toplevel) bool {
    var iterator = owner.server.world.toplevels.iterator(.forward);
    while (iterator.next()) |candidate| {
        if (candidate != owner and candidate.in_world and candidate.owner() == owner) return true;
    }
    return false;
}

/// Restoring an owner shows its dialogs again, and focusing it passes the
/// keyboard to a modal one (`World.focusSurface`).
pub fn restore(toplevel: *Toplevel) void {
    defer if (hasDialogs(toplevel)) @import("../window_visibility.zig").refresh(toplevel.server);
    if (!toplevel.minimized or !toplevel.in_world) return;
    // A window behind the front of its tab group is shown in the front's place.
    if (@import("../TabGroup.zig").hidden(toplevel)) return @import("../TabGroup.zig").bringToFront(toplevel);
    @import("../effects/window_minimize.zig").cancelFor(toplevel.server, toplevel.id);
    toplevel.minimized = false;
    toplevel.frame_tree.node.setEnabled(@import("../window_visibility.zig").visible(toplevel));
    switch (toplevel.backend) {
        .xwayland => |*adapter| adapter.xsurface.setMinimized(false),
        .xdg => |*adapter| setXdgSuspended(adapter, false),
        .placeholder, .shell => {},
    }
    toplevel.server.world.focus(toplevel);
    @import("../effects/crt.zig").powerOn(toplevel);
    toplevel.syncForeign();
    if (toplevel.server.ipc) |ipc| {
        events.onWindowChanged(ipc, toplevel);
        ipc.wait_mgr.checkAll();
    }
    if (toplevel.server.idle) |idle| {
        idle.recheckInhibitors();
    }
}
