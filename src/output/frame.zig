//! A monitor's part of its Head's frame (`head/frame.zig` `runFrame`): the
//! panels, effects and overlays drawn on it advance, in the order the frame
//! needs. Each returns whether it is still animating.

const Output = @import("../Output.zig");
const stats = @import("../ipc/stats.zig");

/// Before anything animates: pending screenshots and shell window sizes.
pub fn flush(output: *Output) void {
    output.server.screenshot_selector.flush(output);
    // Shell windows apply sizes synchronously. Flush before painting their
    // content so the body and chrome reach this frame at the same size.
    output.server.input.flushResizeConfigure(output);
}

/// The switcher, dock and taskbar.
pub fn tickBar(output: *Output, now_ms: i64, observing: bool) bool {
    const switcher_animating = output.server.switcher.tick(output, now_ms);
    const dock_animating = output.dock.tick(output, now_ms);
    const taskbar_started = if (observing) stats.nowNs() else 0;
    var bar_animating = false;
    if (output.taskbar) |bar| bar_animating = bar.tick(now_ms);
    if (observing) stats.global_stats.taskbar_cpu.record(stats.nowNs() -% taskbar_started);
    const edge_panning = output.server.world.edge_pan.tick(output, now_ms);
    return edge_panning or switcher_animating or dock_animating or bar_animating;
}

/// Settings, menus, taskbar popups, notifications and the desktop.
pub fn tickPanels(output: *Output, now_ms: i64) bool {
    var cc_animating = false;
    if (output.server.input.open_control_center) |cc| {
        // A resize may be paced by another output after the window is moved.
        if (cc.wlr_output == output.wlr_output or !cc.wlr_output.enabled or cc.layout_pending) cc_animating = cc.tick(now_ms);
    }

    var sm_animating = false;
    if (output.start_menu) |start_menu| {
        sm_animating = start_menu.tick(now_ms);
        if (start_menu.finishedClosing(now_ms)) {
            start_menu.destroy();
            output.start_menu = null;
            if (output.server.ipc) |ipc| ipc.wait_mgr.checkAll();
        }
    }

    var pm_animating = false;
    if (output.power_menu) |power_menu| {
        pm_animating = power_menu.tick(now_ms);
        if (power_menu.finishedClosing(now_ms)) {
            power_menu.destroy();
            output.power_menu = null;
            if (output.server.ipc) |ipc| ipc.wait_mgr.checkAll();
        }
    }

    var taskbar_popup_animating = false;
    if (output.wifi_popup) |popup| taskbar_popup_animating = popup.tick(now_ms);
    if (output.volume_popup) |popup| taskbar_popup_animating = popup.tick(now_ms) or taskbar_popup_animating;
    if (output.battery_popup) |popup| taskbar_popup_animating = popup.tick(now_ms) or taskbar_popup_animating;
    if (output.transfers_popup) |popup| taskbar_popup_animating = popup.tick(now_ms) or taskbar_popup_animating;
    if (output.calendar) |calendar| taskbar_popup_animating = calendar.tick(now_ms) or taskbar_popup_animating;
    if (@import("../taskbar/preview.zig").tick(output, now_ms)) taskbar_popup_animating = true;
    if (@import("../effects/laser_scene.zig").tick(output, now_ms)) taskbar_popup_animating = true;

    var notif_animating = false;
    if (output.server.notifications) |mgr| {
        notif_animating = mgr.tick(output, now_ms);
    }

    const desktop_animating = if (output.server.desktop) |desktop| desktop.frame(output) else false;
    const tray_animating = if (output.server.tray) |tray| tray.tickMenu(output.wlr_output, now_ms) else false;
    return tray_animating or cc_animating or sm_animating or pm_animating or taskbar_popup_animating or notif_animating or desktop_animating;
}

/// The startup reveal and window effects, before the world resolves.
pub fn tickEffects(output: *Output, now_ms: i64) bool {
    const reveal_animating = output.server.reveal.tick(output, now_ms);
    const ribbons_animating = if (output.server.window_ribbons) |ribbons| ribbons.tick(output, now_ms) else false;
    const minimize_animating = @import("../effects/window_minimize.zig").tick(output, now_ms);
    return reveal_animating or ribbons_animating or minimize_animating;
}

/// The mini map and strip indicator, which follow the resolved world.
pub fn tickOverlays(output: *Output, now_ms: i64) bool {
    const mini_map_animating = output.server.world.mini_map.tick(output, now_ms);
    const indicator_animating = output.strip_indicator.tick(output, now_ms);
    return mini_map_animating or indicator_animating;
}

/// The lock view and a polkit dialog shown on this monitor.
pub fn syncLock(output: *Output, now_ms: i64) bool {
    const lock_animating = output.lock_view.sync(output);
    const polkit_animating = if (output.server.polkit_dialog) |dialog|
        dialog.output == output.wlr_output and dialog.frame(now_ms)
    else
        false;
    return lock_animating or polkit_animating;
}
