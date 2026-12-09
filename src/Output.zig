const std = @import("std");
const posix = std.posix;

const wl = @import("wayland").server.wl;

const wlr = @import("wlroots");
const sn = @import("node.zig");

const StartMenu = @import("start_menu/panel.zig").StartMenu;
const PowerMenu = @import("power_menu.zig").PowerMenu;
const Server = @import("Server.zig");
const Taskbar = @import("Taskbar.zig");
const anim = @import("ui").anim;
const geometry = @import("geometry.zig");
const events = @import("ipc/events.zig");
const gpa = @import("main.zig").gpa;
const output_modes = @import("output/modes.zig");
const output_layout = @import("output/layout.zig");
const output_panels = @import("output/panels.zig");
const output_wallpaper = @import("output/wallpaper.zig");
const output_frame = @import("output/frame.zig");
const auto_place = @import("output/auto_place.zig");
pub const Head = @import("Head.zig");

const Output = @This();

const log = std.log.scoped(.output);

lock_view: @import("session/lock.zig").View,
server: *Server,
/// The display this monitor is on; it presents the frames.
head: *Head,
/// Head.outputs
head_link: wl.list.Link = undefined,
/// The Head's own, or a proxy when the display is split.
wlr_output: *wlr.Output,
/// Where this monitor starts in its Head's buffer (transformed device pixels).
device_origin: [2]i32 = .{ 0, 0 },
/// The corresponding origin in the logical layout, relative to the Head.
layout_offset: [2]i32 = .{ 0, 0 },
monitor_index: usize = 0,
canvas_grid: @import("world/canvas_grid.zig") = .{},
wallpaper: ?*sn.Buffer = null,
wallpaper_fog: output_wallpaper.Fog = .{},
taskbar: ?*Taskbar = null,
dock: @import("Dock.zig") = .{},
zone_headers: @import("zone_headers.zig") = .{},
/// Where a scrolling strip's view is, while it moves.
strip_indicator: @import("strip_indicator.zig") = .{},
osd: @import("osd.zig") = .{},
start_menu: ?*StartMenu = null,
calendar: ?*@import("calendar.zig").Calendar = null,
volume_popup: ?*@import("volume_popup.zig").Popup = null,
battery_popup: ?*@import("battery_popup.zig").Popup = null,
wifi_popup: ?*@import("network/popup.zig").Popup = null,
transfers_popup: ?*@import("transfers/popup.zig").Popup = null,
power_menu: ?*PowerMenu = null,
laser_gone: bool = false,
cached_box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
/// Set while mapped layer surfaces reserve part of the shell's work area.
layer_work_area: ?wlr.Box = null,
/// server.outputs
link: wl.list.Link = undefined,

workspace_id: u8 = 0,
/// Local workspace to resume if the borrowed workspace on screen goes home.
borrowed_from_workspace: u8 = 0,

/// One monitor of a split display, shown through a proxy output.
pub fn isProxy(self: *const Output) bool {
    return self.wlr_output != self.head.wlr_output;
}

pub fn screenOptions(self: *const Output) @import("config").output_split.ScreenOptions {
    return if (self.isProxy()) self.head.split.options[self.monitor_index] else .{};
}

pub fn dockEnabled(self: *const Output) bool {
    return self.screenOptions().dock orelse self.server.config.compositor.dock_enabled;
}

/// Moves a split display's monitor within its buffer.
pub fn setDeviceOrigin(output: *Output, origin: [2]i32) void {
    if (std.meta.eql(output.device_origin, origin)) return;
    output.device_origin = origin;
    if (output.server.scene_outputs.get(output.wlr_output)) |view| view.setDeviceOrigin(origin[0], origin[1]);
    if (output.isProxy()) @import("virtual_output.zig").setOrigin(output.wlr_output, origin[0], origin[1]);
}

/// The monitor's rectangle in its Head's buffer: all of it unless split. A
/// capture of the monitor reads only this.
pub fn deviceRect(output: *Output) wlr.Box {
    var box: wlr.Box = .{ .x = 0, .y = 0, .width = output.head.wlr_output.width, .height = output.head.wlr_output.height };
    if (output.isProxy()) if (output.server.scene_outputs.get(output.wlr_output)) |view| view.deviceRect(&box);
    return box;
}

pub fn isLogicallyEnabled(self: *const Output) bool {
    return !self.head.user_disabled;
}

pub fn isAvailable(self: *const Output) bool {
    return self.isLogicallyEnabled() and !self.head.idle_blanked and self.head.wlr_output.enabled;
}

/// A laptop's own panel, by DRM connector type.
pub fn isBuiltinPanel(name: []const u8) bool {
    for ([_][]const u8{ "eDP", "LVDS", "DSI" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

/// Whether a display other than the built-in panel is on.
pub fn otherDisplayOn(server: *Server) bool {
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (!isBuiltinPanel(std.mem.span(output.wlr_output.name)) and output.isLogicallyEnabled()) return true;
    }
    return false;
}

/// A closed lid turns the built-in panel off, but never the last display.
pub fn lidHides(output: *const Output) bool {
    const server = output.server;
    if (!server.input.lid.closed or (if (server.power_policy.enabled()) server.power_policy.lidAction() else server.config.compositor.lid_close) == .ignore) return false;
    return isBuiltinPanel(std.mem.span(output.wlr_output.name)) and otherDisplayOn(server);
}

/// Re-applies the lid policy after the lid, the outputs or the setting change.
pub fn applyLid(server: *Server) void {
    var changed = false;
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (!isBuiltinPanel(std.mem.span(output.wlr_output.name))) continue;
        const lid_blank = server.power_policy.enabled() and server.input.lid.closed and server.power_policy.lidAction() != .ignore and !otherDisplayOn(server);
        const blank_changed = output.head.lid_blanked != lid_blank;
        output.head.lid_blanked = lid_blank;
        const layout_changed = lidHides(output) != output.head.user_disabled;
        if (layout_changed) {
            output.applyConfig();
            changed = true;
        }
        if (blank_changed or layout_changed) {
            const idle_blank = if (server.idle) |idle| idle.isBlanked() else false;
            _ = output.head.setIdleBlanked(idle_blank or output.head.power_off);
        }
    }
    if (changed) syncLayout(server);
    server.power_policy.reconcileLid();
}

// output/modes.zig
pub const configured = output_modes.configured;
pub const configuredTransform = output_modes.configuredTransform;
pub const wlTransform = output_modes.wlTransform;
pub const configuredScale = output_modes.configuredScale;
pub const scaleForMode = output_modes.scaleForMode;
pub const scaleForDimensions = output_modes.scaleForDimensions;
pub const automaticScale = output_modes.automaticScale;
pub const configuredMode = output_modes.configuredMode;
pub const resolveDisplayMode = output_modes.resolveDisplayMode;

// output/layout.zig
pub const applyAndPersist = output_layout.applyAndPersist;
pub const arrange = output_layout.arrange;
pub const refreshConfiguration = output_layout.refreshConfiguration;
pub const setDisplayScale = output_layout.setDisplayScale;
pub const applyConfig = output_layout.applyConfig;
pub const syncLayout = output_layout.syncLayout;
pub const evacuateWindows = output_layout.evacuateWindows;
pub const restoreReconnectedWindows = output_layout.restoreReconnectedWindows;

pub const Placement = struct { output: *Output, x: i32, y: i32 };

/// A monitor on `head`, shown through `wlr_output` (the Head's own, unsplit,
/// or a proxy with a device rectangle and logical offset).
// The wlr.Output should be destroyed by the caller on failure to trigger cleanup.
pub fn create(server: *Server, head: *Head, wlr_output: *wlr.Output, monitor: ?@import("config").output_split.placement.Monitor) !void {
    const output = try gpa.create(Output);
    errdefer gpa.destroy(output); // the Head listens last, so this cannot double-free with its destroy

    output.* = .{
        .server = server,
        .head = head,
        .wlr_output = wlr_output,
        .device_origin = if (monitor) |m| .{ m.device.x, m.device.y } else .{ 0, 0 },
        .layout_offset = if (monitor) |m| .{ m.layout.x, m.layout.y } else .{ 0, 0 },
        .monitor_index = if (monitor) |m| m.index else 0,
        .lock_view = try @import("session/lock.zig").View.create(server.lock_tree),
    };

    errdefer output.lock_view.tree.node.destroy();

    // A returning output takes its old place among the automatic ones; the
    // windows of outputs that move aside for it go along (once it is placed).
    auto_place.note(server, head.wlr_output);
    var carry = auto_place.Carry.begin(server);
    defer carry.deinit();
    // Layout entry and scene output are addons on `wlr_output`. On error the
    // caller destroys that output, which is safer than a second explicit
    // destroy (that would double-free the addon).
    const layout_output = blk: {
        const at = auto_place.configuredPosition(server, head.wlr_output, output.layout_offset) orelse auto_place.provisionalPosition(server);
        break :blk try server.output_layout.add(wlr_output, at[0], at[1]);
    };
    const view = try server.scene_outputs.createOutput(head.scene_target, wlr_output, layout_output);
    view.setDeviceOrigin(output.device_origin[0], output.device_origin[1]);

    server.output_layout.getBox(wlr_output, &output.cached_box);

    if (server.wallpaper) |image| {
        output.wallpaper = server.background_tree.createSceneBuffer(image.buffer) catch |err| blk: {
            log.err("Output.create: could not create wallpaper node: {}", .{err});
            break :blk null;
        };
        if (output.wallpaper) |node| node.setFilterMode(.bilinear);
    }
    output.syncTaskbarPolicy();

    // The Head listens last so a failure above cannot fire its destroy on a
    // half-built Output, and the caller's wlr_output.destroy() will not
    // double-free us.
    wlr_output.data = output;
    head.adopt(output);
    server.outputs.append(output);
    auto_place.arrange(server);
    server.output_layout.getBox(wlr_output, &output.cached_box);
    // Before restoring any window that waited for this output (applyConfig).
    carry.finish(server);
    server.input.refreshOutputScales();

    // Apply the saved enable policy before publishing the added event so
    // observers see the final logical state in one coherent notification.
    output.applyConfig();
    server.reveal.outputCreated(output);

    if (server.locker != null) output.lock_view.cover(output);
    syncLayout(server);
    restoreReconnectedWindows(output);
    syncLayout(server);
    // A display plugged into a closed laptop takes over from its panel.
    applyLid(server);
    output.server.night_light.retargetOutput(head);

    if (server.idle) |idle| idle.recheckInhibitors();

    if (server.ipc) |ipc| {
        events.onOutputAdded(ipc, output);
    }
}

pub fn fromWlr(wlr_output: *wlr.Output) ?*Output {
    const data = wlr_output.data orelse return null;
    const output: *Output = @ptrCast(@alignCast(data));
    if (output.wlr_output != wlr_output) return null;
    return output;
}

pub fn atLayout(server: *Server, lx: f64, ly: f64) ?*Output {
    if (server.output_layout.outputAt(lx, ly)) |wlr_output| {
        if (fromWlr(wlr_output)) |output| if (output.isLogicallyEnabled()) return output;
    }
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (!output.isLogicallyEnabled()) continue;
        const box = output.cached_box;
        const x: i32 = @intFromFloat(lx);
        const y: i32 = @intFromFloat(ly);
        if (x >= box.x and x < box.x + box.width and y >= box.y and y < box.y + box.height) {
            return output;
        }
    }
    return null;
}

/// The output without the taskbar's reserved strip (the bar and its gap; a
/// short bar leaves the strip beside it whole). The dock sits in this box and
/// the taskbar's popups open against it: neither is placed around the dock.
pub fn dockAreaBox(output: *Output) wlr.Box {
    var box: wlr.Box = if (output.head.idle_blanked) output.cached_box else blk: {
        var bounds: wlr.Box = undefined;
        output.server.output_layout.getBox(output.wlr_output, &bounds);
        break :blk bounds;
    };
    if (output.taskbar) |bar| {
        // An auto-hiding bar floats over the strip: windows (and the dock) use the whole edge.
        if (!output.server.config.compositor.taskbar_auto_hide) {
            switch (output.server.config.compositor.taskbar_position) {
                .left => box.x += bar.reserved,
                .top => box.y += bar.reserved,
                .right, .bottom => {},
            }
            if (output.server.config.compositor.taskbar_position.vertical()) {
                box.width = @max(1, box.width - bar.reserved);
            } else {
                box.height = @max(1, box.height - bar.reserved);
            }
        }
    }
    return box;
}

/// Side popups open past the bar's resting edge, including during auto-hide.
pub fn taskbarPopupBounds(output: *Output) wlr.Box {
    var bounds = output.dockAreaBox();
    const bar = output.taskbar orelse return bounds;
    if (!bar.position.vertical() or !output.server.config.compositor.taskbar_auto_hide) return bounds;
    if (bar.position == .left) bounds.x += bar.reserved;
    bounds.width = @max(1, bounds.width - bar.reserved);
    return bounds;
}

/// Place a popup inward of a side taskbar, centered on its trigger.
pub fn sideTaskbarPopup(output: *Output, trigger_y: i32, width: i32, height: i32, gap: i32) ?wlr.Box {
    const position = output.server.config.compositor.taskbar_position;
    if (!position.vertical()) return null;
    const bounds = output.taskbarPopupBounds();
    return .{
        .x = if (position == .left) bounds.x + @min(gap, @max(0, bounds.width - width)) else @max(bounds.x, bounds.x + bounds.width - width - gap),
        .y = std.math.clamp(trigger_y - @divTrunc(height, 2), bounds.y, @max(bounds.y, bounds.y + bounds.height - height)),
        .width = width,
        .height = height,
    };
}

pub const shellUsableBox = output_layout.shellUsableBox;
pub const usableBox = output_layout.usableBox;
pub const hasFullscreenWindow = output_layout.hasFullscreenWindow;

/// Place a taskbar popup on the inward side of the selected edge.
pub fn taskbarPopupY(output: *Output, height: i32, gap: i32) i32 {
    const box = output.dockAreaBox();
    return if (output.server.config.compositor.taskbar_position == .top)
        box.y + gap
    else
        @max(box.y, box.y + box.height - height - gap);
}

// output/panels.zig
pub const toggleStartMenu = output_panels.toggleStartMenu;
pub const openStartMenu = output_panels.openStartMenu;
pub const toggleAppLauncher = output_panels.toggleAppLauncher;
pub const openMenu = output_panels.openMenu;
pub const closeStartMenu = output_panels.closeStartMenu;
pub const syncStartMenu = output_panels.syncStartMenu;
pub const toggleControlCenter = output_panels.toggleControlCenter;
pub const openNetworkSettings = output_panels.openNetworkSettings;
pub const openInputSettings = output_panels.openInputSettings;
pub const closeControlCenter = output_panels.closeControlCenter;
pub const openPowerMenu = output_panels.openPowerMenu;
pub const closePowerMenu = output_panels.closePowerMenu;
pub const syncPowerMenu = output_panels.syncPowerMenu;
pub const closeCalendar = output_panels.closeCalendar;
pub const toggleCalendar = output_panels.toggleCalendar;
pub const closeBattery = output_panels.closeBattery;
pub const toggleBattery = output_panels.toggleBattery;
pub const closeWifi = output_panels.closeWifi;
pub const toggleWifi = output_panels.toggleWifi;
pub const closeTransfers = output_panels.closeTransfers;
pub const toggleTransfers = output_panels.toggleTransfers;

pub fn syncTaskbar(output: *Output) void {
    if (output.calendar) |calendar| calendar.refresh();
    const bar = output.taskbar orelse return;
    var box: wlr.Box = undefined;
    output.server.output_layout.getBox(output.wlr_output, &box);
    if (box.width <= 0 or box.height <= 0) return;
    bar.relayout(box);
}

pub fn syncTaskbarPolicy(output: *Output) void {
    if (output.screenOptions().taskbar orelse true) {
        if (output.taskbar == null) output.taskbar = Taskbar.create(output.server, output.wlr_output) catch |err| blk: {
            log.warn("could not create taskbar: {}", .{err});
            break :blk null;
        };
    } else if (output.taskbar) |bar| {
        output.taskbar = null;
        if (output.server.taskbar_preview) |preview| if (preview.output == output) preview.destroy();
        if (output.volume_popup) |popup| popup.close();
        output.closeTransfers();
        output.closeCalendar();
        output.closeBattery();
        output.closeWifi();
        output.closeStartMenu();
        output.closePowerMenu();
        bar.destroy();
    }
}

// output/wallpaper.zig
pub const replaceWallpaper = output_wallpaper.replaceWallpaper;
pub const syncWallpaper = output_wallpaper.syncWallpaper;

// output/frame.zig
pub const flushFrame = output_frame.flush;
pub const tickBar = output_frame.tickBar;
pub const tickPanels = output_frame.tickPanels;
pub const tickEffects = output_frame.tickEffects;
pub const tickOverlays = output_frame.tickOverlays;
pub const syncLock = output_frame.syncLock;

pub const CursorState = Head.CursorState;
pub const OutputColor = Head.OutputColor;
pub const ColorKey = Head.ColorKey;
pub const ColorStatus = Head.ColorStatus;
pub const wlr_color_transform_init_lut_3x1d = Head.wlr_color_transform_init_lut_3x1d;
pub const wlr_color_transform_unref = Head.wlr_color_transform_unref;

/// Takes the monitor away, from its Head's destroy.
pub fn destroy(output: *Output) void {
    if (output.server.screenshot_selector.output == output) output.server.screenshot_selector.cancel();
    if (output.server.screenshot_mgr) |mgr| mgr.cancelForOutput(output);
    const server = output.server;
    // Exclude the dying connector from fallback selection before removing its
    // layout entry. The saved logical box remains available in each snapshot.
    evacuateWindows(output);

    // Exclude the dying output before any scene mutation (including input
    // cleanup). Otherwise uncovering a surface can send it an output-enter
    // and attach a bind listener which misses the in-progress destroy signal,
    // causing wlr_output_finish() to assert. The scene output removes its
    // addons when explicitly destroyed, so wlroots won't destroy it twice.
    if (server.scene_outputs.get(output.wlr_output)) |scene_output| {
        scene_output.destroy();
    }
    // Remove the layout entry now so remaining automatic positions have
    // settled before we cache their boxes and rebuild output-local UI.
    server.output_layout.remove(output.wlr_output);
    {
        // Automatic outputs right of it close the gap, windows and all.
        var carry = auto_place.Carry.begin(server);
        defer carry.deinit();
        auto_place.arrange(server);
        carry.finish(server);
    }

    // Pre-empt capture teardown explicitly rather than rely on wlroots' own
    // source (see docs/screen-sharing.md's failure contract: "Output
    // unplug/disable or window destruction/minimize -> End the selected
    // source's session"). This must run after the scene exclusion above: it
    // can disconnect a client that also owns mapped surfaces on this output,
    // and destroying those surfaces' scene nodes while `dying`'s scene
    // output link still existed is exactly the hazard that exclusion avoids
    // (confirmed by output_destroy_hook.c's assertion during test-writing).
    if (server.capture_mgr) |capture_mgr| capture_mgr.stopForOutput(output.wlr_output, @import("capture/manager.zig").failure_output_destroyed);

    var tops = server.world.toplevels.iterator(.forward);
    while (tops.next()) |toplevel| {
        if (toplevel.wlr_foreign) |handle| handle.forgetOutput(output.wlr_output);
    }
    output.head.lock_commit_pending = false;
    if (server.locker) |lock| {
        if (lock.client) |client| client.forgetOutput(output);
        lock.outputCovered();
    }

    const name_slice = std.mem.span(output.wlr_output.name);
    if (server.ipc) |ipc| {
        events.onOutputRemoved(ipc, name_slice);
    }

    server.input.detachOutput(output);
    if (output.server.switcher.output == output) output.server.switcher.cancel();
    if (server.world.edge_pan.output == output) server.world.edge_pan.stop();
    server.world.mini_map.outputRemoved(output);
    if (server.input.zone_divider == output) server.input.zone_divider = null;
    output.canvas_grid.deinit();
    output.zone_headers.deinit();
    output.strip_indicator.deinit();
    output.osd.deinit();
    output.lock_view.tree.node.destroy();

    output_wallpaper.stopFog(output);
    if (output.wallpaper) |node| node.node.destroy();
    output.dock.deinit();
    if (output.server.taskbar_preview) |preview| if (preview.output == output) preview.destroy();
    if (output.taskbar) |bar| {
        // Destruction and subsequent shell-window closes can synchronously
        // refresh taskbars while this output is still in the server list.
        output.taskbar = null;
        bar.destroy();
    }
    output.closeCalendar();
    if (output.volume_popup) |popup| popup.close();
    output.closeBattery();
    output.closeWifi();
    output.closeTransfers();
    if (output.server.polkit_dialog) |dialog| {
        if (dialog.output == output.wlr_output) dialog.cancel();
    }
    if (output.server.input.open_control_center) |cc| if (!output.head.rebuilding_split and cc.wlr_output == output.wlr_output) {
        // The window stays; only its frame clock and default display move.
        var others = output.server.outputs.iterator(.forward);
        const next = while (others.next()) |other| {
            if (other != output and other.wlr_output.enabled) break other;
        } else null;
        if (next) |other| cc.adoptOutput(other.wlr_output) else cc.close();
    };
    if (output.start_menu) |start_menu| start_menu.destroy();
    if (output.power_menu) |power_menu| power_menu.destroy();
    @import("effects/laser_scene.zig").outputGone(output);
    output.link.remove();
    output.head_link.remove();

    // The destroy signal runs before wlroots tears down the layout addon, so
    // outputAt() can still return this wlr_output. Clear userdata first so
    // fromWlr/atLayout cannot hand out a freed Output.
    output.wlr_output.data = null;
    if (server.desktop) |desktop| desktop.outputRemoved(output);
    if (server.world.panorama.output == output) @import("world/panorama.zig").close(server);
    server.world.workspaces.forgetOutput(output);
    gpa.destroy(output);
    server.input.refreshOutputScales();
    syncLayout(server);
    // Unplugging the last external display brings back a closed laptop's panel.
    applyLid(server);
    if (server.idle) |idle| idle.recheckInhibitors();
}

// Logical pixels to device pixels, never rounding down to nothing.
pub fn scaled(value: i32, scale: f32) i32 {
    return geometry.devicePixels(value, scale);
}

/// Recompute camera bounds from the union of all output layout boxes.
pub fn recomputeWorldBounds(server: *Server) void {
    var min_x: i32 = 0;
    var min_y: i32 = 0;
    var max_x: i32 = 0;
    var max_y: i32 = 0;
    var first = true;

    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (!output.isLogicallyEnabled()) continue;
        const box = if (output.head.idle_blanked) output.cached_box else blk: {
            var bounds: wlr.Box = undefined;
            server.output_layout.getBox(output.wlr_output, &bounds);
            break :blk bounds;
        };
        if (box.width <= 0 or box.height <= 0) continue;
        if (first) {
            min_x = box.x;
            min_y = box.y;
            max_x = box.x + box.width;
            max_y = box.y + box.height;
            first = false;
        } else {
            if (box.x < min_x) min_x = box.x;
            if (box.y < min_y) min_y = box.y;
            if (box.x + box.width > max_x) max_x = box.x + box.width;
            if (box.y + box.height > max_y) max_y = box.y + box.height;
        }
    }

    const w = max_x - min_x;
    const h = max_y - min_y;
    server.world.initBounds(min_x, min_y, w, h);

    if (first) {
        // No remaining outputs: drop an in-progress pan rather than rebase it
        // against an empty layout.
        if (server.input.cursor_mode == .pan) {
            server.input.endPan();
            server.input.pan_session = null;
        }
        server.world.snapCamera();
    } else {
        // Resize/hotplug must not kill a live Super or middle-button pan — the
        // nested backend sends request_state whenever the host window resizes,
        // and cancelling here left middle-button held with no press to restart.
        server.input.rebasePan();
        if (server.world.panning) {
            server.world.rebindPan();
        } else {
            server.world.snapCamera();
            server.world.camera.clamp(server.world.bounds);
        }
    }
    server.world.applyCamera();
}

pub fn timestamp() posix.timespec {
    var timespec: posix.timespec = undefined;
    switch (posix.errno(posix.system.clock_gettime(posix.CLOCK.MONOTONIC, &timespec))) {
        .SUCCESS => return timespec,
        else => {
            // Safer than panicking: presentation timestamps of zero skip
            // a frame's feedback rather than taking down the compositor.
            log.err("timestamp: CLOCK_MONOTONIC not available", .{});
            return .{ .sec = 0, .nsec = 0 };
        },
    }
}
