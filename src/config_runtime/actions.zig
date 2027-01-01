// Dispatch for config keybind actions.
const std = @import("std");
const wlr = @import("wlroots");

const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Toplevel = @import("../Toplevel.zig");
const undo = @import("../undo.zig");
const keybinds = @import("config").keybinds;
const app_scope = @import("../session/app_scope.zig");
pub const Action = keybinds.Action;

const log = std.log.scoped(.config);
const gpa = @import("../main.zig").gpa;

pub fn executeAction(server: *Server, action: Action) void {
    if (server.locker != null and !keybinds.isHardwareAction(action)) {
        if (keybinds.worksWhileLocked(action)) if (server.input_sources) |sources| sources.cycleLayouts();
        return;
    }
    if (action != .toggle_overview and !keybinds.isHardwareAction(action)) server.world.overview.cancel(&server.world);
    const panorama = @import("../world/panorama.zig");
    if (server.world.panorama.output != null) switch (action) {
        .pan_left, .focus_left, .workspace_prev => return panorama.activate(server, .left),
        .pan_right, .focus_right, .workspace_next => return panorama.activate(server, .right),
        .pan_up, .pan_down, .camera_zoom_in, .camera_zoom_out, .camera_zoom_reset => return,
        else => {},
    };
    switch (action) {
        .camera_zoom_in, .camera_zoom_out, .camera_zoom_reset, .pan_left, .pan_right, .pan_up, .pan_down => if (@import("../hybrid_zones.zig").cameraAction(server, action)) return,
        else => {},
    }
    if (server.world.workspaces.mode != .canvas) switch (action) {
        .set_depth, .zoom_in, .zoom_out, .zoom_reset, .camera_zoom_in, .camera_zoom_out, .camera_zoom_reset, .pan_left, .pan_right, .pan_up, .pan_down => return,
        else => {},
    };
    const routes = keybinds.routes;
    switch (routes.resolve(action)) {
        .tiling => |tiling| @import("../auto_tiling.zig").execute(server, focusedToplevel(server), tiling),
        .noop => {},
        .workspace => |id| server.world.workspaces.switchTo(server, id),
        .move_to_workspace => |id| if (focusedToplevel(server)) |top| server.world.workspaces.moveTo(top, id),
        .workspace_cycle => |cycle| server.world.workspaces.cycle(server, cycle == .next),
        .desktop_mode => @import("workspace_controls.zig").toggleMode(server),
        .shell => |shell| switch (shell) {
            .power => if (server.getDefaultOutput()) |output| {
                if (output.power_menu != null) output.closePowerMenu() else output.openPowerMenu();
            },
            .launcher => toggleStartMenu(server, .launcher),
            .clipboard => toggleStartMenu(server, .clipboard),
            .emoji => toggleStartMenu(server, .emoji),
            .overview => {
                panorama.close(server);
                server.world.overview.toggle(&server.world);
            },
            .panorama => panorama.toggle(server),
            .desktop => @import("../show_desktop.zig").toggle(server) catch {},
        },
        .hardware => |hardware| @import("../hardware_keys.zig").execute(server, hardware),
        .power_profile => if (server.power_profiles) |power_profiles| power_profiles.cycle(),
        .input_source => |cycle| if (server.input_sources) |sources| sources.cycle(cycle == .next),
        .launch => |launch| switch (launch) {
            .spawn => |cmd| launchPreferred(server, cmd),
            .custom => |id| if (server.config.shortcut_commands.get(id)) |command| {
                var arena = std.heap.ArenaAllocator.init(gpa);
                defer arena.deinit();
                const args = customCommandArgs(server, arena.allocator(), command) catch |err| {
                    log.warn("invalid custom shortcut command '{s}': {}", .{ id, err });
                    return;
                };
                spawnArgv(server, args);
            },
            .monitor => openSystemMonitor(server),
        },
        .window => |window| switch (window) {
            .close => if (focusedToplevel(server)) |toplevel| toplevel.closeWindow(),
            .grid => openWindowGrid(server),
            .fullscreen => if (focusedToplevel(server)) |toplevel| toplevel.toggleFullscreen(),
            .maximize => if (focusedToplevel(server)) |toplevel| toplevel.toggleMaximize(),
            .tile => |dir| tileFocused(server, routes.namedEnum(snap.Direction, dir)),
            .focus => |focus| switch (focus) {
                .cycle => |cycle| if (cycle == .next) server.world.cycleFocus() else server.world.cycleFocusPrev(),
                .direction => |dir| focusDirection(server, routes.namedEnum(Dir, dir)),
            },
            .depth => |band| setFocusedDepth(server, band),
            .zoom => |zoom| switch (zoom) {
                .inward => zoomFocused(server, -1),
                .outward => zoomFocused(server, 1),
                .reset => setFocusedZoom(server, 0),
            },
        },
        .camera => |camera| switch (camera) {
            .zoom => |zoom| switch (zoom) {
                .inward => cameraZoom(server, -1),
                .outward => cameraZoom(server, 1),
                .reset => cameraZoomReset(server),
            },
            .pan => |dir| switch (dir) {
                .left => panScreen(server, -1, 0),
                .right => panScreen(server, 1, 0),
                .up => panScreen(server, 0, -1),
                .down => panScreen(server, 0, 1),
            },
        },
        .session => |session| switch (session) {
            .lock => @import("../session/lock.zig").Lock.start(server),
            .logout => @import("../session/logout.zig").request(server),
            .poweroff => if (server.power) |manager| manager.requestPowerOff(),
            .reboot => if (server.power) |manager| manager.requestReboot(),
            .suspend_normal => if (server.power) |manager| manager.requestSuspend(),
            .poweroff_auto => if (server.power) |manager| manager.requestPowerOffAuto(),
            .reboot_auto => if (server.power) |manager| manager.requestRebootAuto(),
            .suspend_auto => if (server.power) |manager| manager.requestSuspendAuto(),
            .restart_shell => restartShell(server),
        },
        .capture => |capture| switch (capture) {
            .region => screenshot(server, true),
            .output => screenshot(server, false),
            .record => @import("../capture/recording.zig").toggle(server),
        },
        .layout_snapshot => |snapshot| switch (snapshot) {
            .save => |name| saveLayout(server, name),
            .restore => |name| restoreLayout(server, name),
        },
        .undo => undoLast(server),
        .restore_shortcuts => _ = server.input.shortcuts_inhibit.revoke(),
    }
}

/// Reverts the last recorded window change and says what came back.
pub fn undoLast(server: *Server) void {
    const restored = executeUndo(server);
    @import("../osd.zig").show(server, .{ .kind = .undo, .undo_change = restored });
}

pub fn focusedToplevel(server: *Server) ?*Toplevel {
    if (server.world.workspaces.active) return @import("../ipc/handlers.zig").findFocusedToplevel(server);
    if (@import("../ipc/handlers.zig").findFocusedToplevel(server)) |top| return top;
    const top = server.world.toplevels.first() orelse return null;
    // No key acts on a window that Show Desktop has hidden.
    return if (top.desktop_hidden) null else top;
}

fn openSystemMonitor(server: *Server) void {
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null) return;
    // Remove transient input owners before focusing either the existing app
    // or the one about to map. Releasing Alt must not accept an old switcher.
    var keyboards = server.input.keyboards.iterator(.forward);
    while (keyboards.next()) |keyboard| {
        keyboard.stopRepeat();
        keyboard.stopShellRepeat();
        keyboard.stopSwitcherRepeat();
    }
    _ = server.input.shortcuts_inhibit.revoke();
    _ = server.input.cancelDrag();
    server.input.clearGrab();
    server.input.pan_session = null;
    server.screenshot_selector.cancel();
    server.switcher.cancel();
    server.input.window_menu.close();
    if (server.tray) |tray| tray.closeMenu();
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        output.closeStartMenu();
        output.closePowerMenu();
        output.closeWifi();
        output.closeTransfers();
        if (output.volume_popup) |popup| popup.close();
        output.closeBattery();
        output.closeCalendar();
    }
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |top| {
        if (!top.in_world or !std.mem.eql(u8, top.appId(), "rediwm-monitor")) continue;
        top.restore();
        server.world.focus(top);
        if (server.getDefaultOutput()) |output| server.world.navigateTo(top, output);
        return;
    }
    if (server.launch_feedback.pendingDesktop("rediwm-monitor.desktop")) return;
    // Sibling executable also works from a build tree whose bin isn't on PATH.
    const dir = std.process.executableDirPathAlloc(server.io, gpa) catch return;
    defer gpa.free(dir);
    const executable = std.fs.path.join(gpa, &.{ dir, "rediwm-monitor" }) catch return;
    defer gpa.free(executable);
    if (spawnTracked(server, "rediwm-monitor", false, &.{executable})) |pid| {
        server.launch_feedback.begin(.{ .pid = pid, .desktop_id = "rediwm-monitor.desktop" });
    }
}

/// At the pointer, for the window under it, else the focused one (the grid
/// names its window): always where a flick starts. Closes an open grid.
fn openWindowGrid(server: *Server) void {
    const input = &server.input;
    if (input.window_grid.isOpen()) return input.window_grid.close();
    const under: ?*Toplevel = switch (@import("../scene_data.zig").hitTest(server, input.cursor.x, input.cursor.y)) {
        .surface => |hit| hit.toplevel,
        .chrome => |hit| hit.toplevel,
        else => null,
    };
    const toplevel = under orelse focusedToplevel(server) orelse return;
    input.window_grid.open(server, toplevel, input.cursor.x, input.cursor.y);
}

fn tileFocused(server: *Server, dir: snap.Direction) void {
    const toplevel = focusedToplevel(server) orelse return;
    @import("../window_commands.zig").setLayout(server, toplevel, snap.step(toplevel.layout(), dir));
}

pub fn spawnProcess(server: *Server, cmd: []const u8) void {
    _ = spawnTracked(server, cmd, false, &.{ "/bin/sh", "-c", cmd });
}

/// Runs one of our own programs in its own app scope; its pid, or null.
pub fn spawnApp(server: *Server, app_id: []const u8, argv: []const []const u8) ?i32 {
    return spawnTracked(server, app_id, false, argv);
}

/// Runs `argv` directly, no shell, as `spawnProcess` would a command line.
pub fn spawnArgv(server: *Server, argv: []const []const u8) void {
    _ = spawnTracked(server, argv[0], false, argv);
}

pub fn customCommandArgs(server: *Server, a: std.mem.Allocator, command: []const u8) ![]const []const u8 {
    var env = try server.environ.createMap(a);
    defer env.deinit();
    try server.applyChildEnv(&env);
    return @import("config").shortcut_command.parse(a, command, &env);
}

pub fn spawnHelper(server: *Server, cmd: []const u8) void {
    if (server.services) |manager| {
        if (manager.helperRunning(cmd)) return;
    }
    _ = spawnTracked(server, cmd, true, &.{ "/bin/sh", "-c", cmd });
}

fn spawnTracked(server: *Server, cmd: []const u8, helper: bool, argv: []const []const u8) ?i32 {
    var env_map = server.environ.createMap(gpa) catch |err| {
        log.warn("autostart/spawn env: {}", .{err});
        return null;
    };
    defer env_map.deinit();
    server.applyChildEnv(&env_map) catch |err| {
        log.warn("autostart/spawn env: {}", .{err});
        return null;
    };
    const child = std.process.spawn(server.io, .{
        .argv = argv,
        .environ_map = &env_map,
        .pgid = if (helper) 0 else null,
    }) catch |err| {
        log.warn("spawn failed for '{s}': {}", .{ cmd, err });
        return null;
    };
    if (child.id) |pid| {
        app_scope.place(server, pid, app_scope.commandId(cmd));
        if (server.services) |services| {
            if (helper) services.trackHelper(pid, cmd) catch |err| {
                log.err("could not supervise helper '{s}': {}", .{ cmd, err });
                std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
            } else services.trackChild(pid) catch {};
        }
    }
    return child.id;
}

pub fn spawnAutostartCommand(server: *Server, cmd: []const u8) void {
    switch (@import("../session/autostart_policy.zig").decide(cmd, server.config.notifications.daemon, @import("config").loader.isDesktopClient(cmd))) {
        .notification_daemon => return,
        .legacy_dunst => log.warn("ignoring legacy dunst autostart; use [notifications] daemon to select an external daemon", .{}),
        .retired_desktop => log.warn("ignoring rediwm-desktop autostart: the compositor draws the desktop; use [desktop] enabled", .{}),
        .launch => spawnHelper(server, cmd),
    }
}

// Only a real login restores background apps. Each sibling reads its
// own state and exits immediately when nothing is armed.
fn restoreApp(server: *Server, name: []const u8, option: []const u8) void {
    if (server.greeter_mode or server.session == null) return;
    const dir = std.process.executableDirPathAlloc(server.io, gpa) catch return;
    defer gpa.free(dir);
    const executable = std.fs.path.join(gpa, &.{ dir, name }) catch return;
    defer gpa.free(executable);
    _ = spawnTracked(server, name, true, &.{ executable, option });
}

pub fn spawnAutostart(server: *Server) void {
    const activation = @import("../session/activation.zig");
    for (@import("../session/autostart_policy.zig").restorations) |app| {
        if (app.kind == .restore_flows and (activation.sessionFd(server.environ) == null or
            !activation.shouldPublish(activation.viewFromEnviron(server.environ)))) continue;
        restoreApp(server, app.program, app.option);
    }
    for (server.config.autostart) |cmd| spawnAutostartCommand(server, cmd);
}

fn toggleStartMenu(server: *Server, mode: @import("../start_menu/StartMenu.zig").Mode) void {
    if (mode == .clipboard or mode == .emoji) {
        if (server.greeter_mode or server.polkit_dialog != null or server.input.seat.drag != null) return;
        if (mode == .clipboard and !server.config.compositor.clipboard_history) return;
        if (mode == .emoji and (server.input.seat.keyboardHasGrab() or server.input.shortcuts_inhibit.inhibiting())) return;
        if (server.input.open_start_menu) |menu| if (menu.mode == mode) {
            if (Output.fromWlr(menu.wlr_output)) |owner| owner.closeStartMenu();
            return;
        };
    }
    const output = Output.atLayout(server, server.input.cursor.x, server.input.cursor.y) orelse blk: {
        var top_it = server.world.toplevels.iterator(.forward);
        if (top_it.next()) |toplevel| {
            const cx = @as(f64, @floatFromInt(toplevel.x)) + @as(f64, @floatFromInt(toplevel.chrome_width)) / 2.0;
            const cy = @as(f64, @floatFromInt(toplevel.y)) + @as(f64, @floatFromInt(toplevel.chrome_height)) / 2.0;
            if (Output.atLayout(server, cx, cy)) |out| break :blk out;
        }
        var out_it = server.outputs.iterator(.forward);
        break :blk out_it.next();
    };
    if (output) |out| if (mode == .clipboard or mode == .emoji) out.openMenu(mode) else out.toggleAppLauncher();
}

fn setFocusedDepth(server: *Server, band: u8) void {
    const toplevel = focusedToplevel(server) orelse return;
    if (!server.input.canZoom()) return;
    const max_index = camera_mod.zoom_levels.len - 1;
    const index: usize = @min(@as(usize, band), max_index);
    toplevel.setZoomAnimated(index, server.input.cursor.x, server.input.cursor.y);
}

fn zoomFocused(server: *Server, delta: i32) void {
    const toplevel = focusedToplevel(server) orelse return;
    if (!server.input.canZoom()) return;
    const max_index: i32 = @intCast(camera_mod.zoom_levels.len - 1);
    const current: i32 = @intCast(toplevel.zoom_index);
    const next: usize = @intCast(std.math.clamp(current + delta, 0, max_index));
    if (next != toplevel.zoom_index) {
        toplevel.setZoomAnimated(next, server.input.cursor.x, server.input.cursor.y);
    }
}

fn setFocusedZoom(server: *Server, index: usize) void {
    const toplevel = focusedToplevel(server) orelse return;
    if (!server.input.canZoom()) return;
    toplevel.setZoomAnimated(index, server.input.cursor.x, server.input.cursor.y);
}

/// Pan one viewport along the requested axis.
fn panScreen(server: *Server, dx: i32, dy: i32) void {
    if (!server.input.canZoom()) return;
    if (server.input.cursor_mode == .pan) {
        server.input.endPan();
        server.input.pan_session = null;
    }
    const world = &server.world;
    const zoom = world.camera.zoom();
    // Queue consecutive presses from the previous destination, not a mid-frame sample.
    const x: f64 = if (world.pan_x.active()) world.pan_x.to else world.camera.offset_x;
    const y: f64 = if (world.pan_y.active()) world.pan_y.to else world.camera.offset_y;
    world.springPan(
        x + @as(f64, @floatFromInt(dx)) * world.bounds.width / zoom,
        y + @as(f64, @floatFromInt(dy)) * world.bounds.height / zoom,
        .camera_desktop,
    );
}

fn cameraZoom(server: *Server, delta: i32) void {
    if (!server.input.canZoom()) return;
    server.world.stepZoom(delta, server.input.cursor.x, server.input.cursor.y);
}

fn cameraZoomReset(server: *Server) void {
    if (!server.input.canZoom()) return;
    server.world.setZoom(0, server.input.cursor.x, server.input.cursor.y);
}

const Dir = @import("../snap_model.zig").Direction;

fn directionalCenter(top: *Toplevel) struct { x: i32, y: i32 } {
    const x = top.x + @divTrunc(top.chrome_width, 2);
    const y = top.y + @divTrunc(top.chrome_height, 2);
    const zones = @import("../hybrid_zones.zig");
    if (zones.forWindow(top)) |zone| {
        const point = zone.display(zones.f(x), zones.f(y));
        return .{ .x = zones.round(point.x), .y = zones.round(point.y) };
    }
    return .{ .x = x, .y = y };
}
fn focusDirection(server: *Server, dir: Dir) void {
    const scroll_tiling = @import("../scroll_tiling.zig");
    const arrow: scroll_tiling.Arrow = switch (dir) {
        .left => .left,
        .right => .right,
        .up => .up,
        .down => .down,
    };
    const current = focusedToplevel(server);
    // A strip is navigated in its own order; culled columns have no place on screen.
    if (scroll_tiling.focus(server, current, arrow)) return;
    const focused = current orelse return;
    const origin = directionalCenter(focused);
    const fx = origin.x;
    const fy = origin.y;
    var best: ?*Toplevel = null;
    var best_score: u128 = std.math.maxInt(u128);
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |toplevel| {
        if (!@import("../workspaces.zig").visible(toplevel) or toplevel == focused or toplevel.minimized) continue;
        const center = directionalCenter(toplevel);
        const tx = center.x;
        const ty = center.y;
        const dx = @as(i64, tx) - fx;
        const dy = @as(i64, ty) - fy;
        const score = @import("../snap_model.zig").directionalScore(dx, dy, dir) orelse continue;
        if (score < best_score) {
            best_score = score;
            best = toplevel;
        }
    }
    if (best) |toplevel| {
        server.world.focus(toplevel);
        if (server.getDefaultOutput()) |output| {
            server.world.navigateTo(toplevel, output);
        }
    }
}

// Let main clean up clients, sockets and the backend before replacing the process.
fn restartShell(server: *Server) void {
    server.restart_requested = true;
    // Consume the outstanding supervisor reply before reusing the inherited
    // readiness fd; otherwise the new process could accept the old ack.
    if (server.session_startup.server != null and !server.session_startup.acknowledged) return;
    server.wl_server.terminate();
}

fn screenshot(server: *Server, region: bool) void {
    const selector = @import("../screenshot/selector.zig");
    if (region) {
        server.screenshot_selector.open(server) catch |err| selector.report(server, "Screenshot failed", @errorName(err));
    } else if (server.getDefaultOutput()) |output| {
        server.screenshot_selector.cancel();
        selector.save(server, output, null);
    }
}

fn saveLayout(server: *Server, name: []const u8) void {
    const worker = server.layout_jobs orelse return;
    worker.submit(.save, name) catch |err|
        log.warn("save_layout '{s}': {}", .{ name, err });
}

fn restoreLayout(server: *Server, name: []const u8) void {
    const worker = server.layout_jobs orelse return;
    worker.submit(.restore, name) catch |err|
        log.warn("restore_layout '{s}': {}", .{ name, err });
}

/// Capture on the compositor thread. Only owned bytes reach the disk worker.
pub fn captureSavedLayout(server: *Server, allocator: std.mem.Allocator) ![]const u8 {
    if (server.world.workspaces.active) return @import("../workspace_persistence.zig").snapshot(server, allocator);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |toplevel| {
        const app_id = toplevel.appId();
        try buf.print(allocator, "[[window]]\napp_id = \"{s}\"\nx = {d}\ny = {d}\nwidth = {d}\nheight = {d}\nzoom_index = {d}\n\n", .{
            app_id, toplevel.x, toplevel.y, toplevel.chrome_width, toplevel.chrome_height, toplevel.zoom_index,
        });
    }
    // The worker leaves previous files alone when no Canvas windows exist.
    return buf.toOwnedSlice(allocator);
}

pub fn applyLayoutBytes(server: *Server, bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const trimmed = std.mem.trimStart(u8, bytes, " \t\r\n");
    const applying = server.undo.applying;
    server.undo.applying = true;
    defer server.undo.applying = applying;
    if (std.mem.startsWith(u8, trimmed, "{")) {
        if (server.world.workspaces.active) {
            var restore = try @import("../workspace_persistence.zig").Restore.fromBytes(bytes);
            defer restore.deinit();
            var iterator = server.world.toplevels.iterator(.reverse);
            while (iterator.next()) |top| restore.apply(server, top);
            iterator = server.world.toplevels.iterator(.reverse);
            while (iterator.next()) |top| restore.finish(server, top);
            if (server.layout_autosave) |autosave| for (restore.parsed.value.workspaces) |workspace| autosave.touch(&.{workspace.id});
        } else {
            const saved = try @import("config").workspace_layout.parse(a, bytes);
            var used: std.AutoHashMapUnmanaged(u64, void) = .empty;
            for (saved.value.windows) |window| {
                const top = matchSavedWindow(server, window.app_id, &used, a) orelse continue;
                const canvas = window.canvas orelse continue;
                top.restoreGeometryNow(.{ .x = canvas.geometry.x, .y = canvas.geometry.y, .width = canvas.geometry.width, .height = canvas.geometry.height });
                top.setZoomOrigin(@min(canvas.zoom_index, camera_mod.zoom_levels.len - 1));
                @import("../workspaces.zig").keepClassicWindowVisible(top);
            }
        }
        return;
    }
    const rows = try @import("config").workspace_layout.parseLegacy(a, bytes);
    var used: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (rows) |row| {
        const top = matchSavedWindow(server, row.app_id, &used, a) orelse continue;
        const zoom_index = @min(row.zoom_index, camera_mod.zoom_levels.len - 1);
        if (server.world.workspaces.active) {
            // Older canvas saves update the return-to-canvas state, never the
            // fixed workspace camera or the current automatic rectangles.
            var canvas = top.canvas_state orelse @import("../workspaces.zig").CanvasWindow{
                .geometry = top.rememberGeometry(),
                .zoom_index = 0,
                .layout = .floating,
                .fullscreen = false,
                .maximize_restore = null,
                .tile_restore = null,
                .fullscreen_restore = null,
            };
            canvas.geometry.x = row.x;
            canvas.geometry.y = row.y;
            canvas.zoom_index = zoom_index;
            top.canvas_state = canvas;
        } else {
            top.setPosition(row.x, row.y);
            top.setZoom(zoom_index, server.input.cursor.x, server.input.cursor.y);
            @import("../workspaces.zig").keepClassicWindowVisible(top);
        }
    }
}
/// The startup restore of a flat (non-workspace) desktop, kept across the
/// several delayed attempts (session/layout_autosave.zig).
///
/// It works from one snapshot of the saved layout, not from the file: the
/// periodic autosave rewrites the file with the *current* layout every 10 s,
/// so re-reading it at each attempt put windows back wherever they had been up
/// to 10 s earlier (and moved a full-screen window to its old origin). Each
/// saved row is claimed by at most one window and each window is placed at most
/// once, so a window the user has moved since is never touched again.
pub const FlatRestore = struct {
    arena: std.heap.ArenaAllocator,
    layout: @import("config").workspace_layout.Flat,
    placed: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn load(server: *Server, path: []const u8) !FlatRestore {
        const bytes = try IoDir.cwd().readFileAlloc(server.io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const layout = try @import("config").workspace_layout.Flat.fromBytes(arena.allocator(), bytes);
        return .{ .arena = arena, .layout = layout };
    }

    pub fn deinit(self: *FlatRestore) void {
        self.arena.deinit();
    }

    /// Whether some saved row has not found its window yet.
    pub fn pending(self: *const FlatRestore) bool {
        return self.layout.pending();
    }

    pub fn apply(self: *FlatRestore, server: *Server) void {
        const applying = server.undo.applying;
        server.undo.applying = true;
        defer server.undo.applying = applying;
        var iterator = server.world.toplevels.iterator(.reverse);
        while (iterator.next()) |top| {
            if (self.placed.contains(top.id)) continue;
            const row = self.layout.claim(top.appId()) orelse continue;
            self.placed.put(self.arena.allocator(), top.id, {}) catch continue;
            // Claimed even when skipped, so a later attempt cannot move it. A
            // window that is already full-screen or maximized keeps its own geometry.
            if (top.isFullscreen() or top.isMaximized()) continue;
            if (row.geometry) |geometry| {
                top.restoreGeometryNow(.{ .x = geometry.x, .y = geometry.y, .width = geometry.width, .height = geometry.height });
                top.setZoomOrigin(@min(row.zoom_index, camera_mod.zoom_levels.len - 1));
            } else {
                top.setPosition(row.x, row.y);
                top.setZoom(@min(row.zoom_index, camera_mod.zoom_levels.len - 1), server.input.cursor.x, server.input.cursor.y);
            }
            @import("../workspaces.zig").keepClassicWindowVisible(top);
        }
    }
};

fn matchSavedWindow(server: *Server, app_id: []const u8, used: *std.AutoHashMapUnmanaged(u64, void), a: std.mem.Allocator) ?*Toplevel {
    var iterator = server.world.toplevels.iterator(.reverse);
    while (iterator.next()) |top| {
        if (used.contains(top.id) or !std.mem.eql(u8, top.appId(), app_id)) continue;
        used.put(a, top.id, {}) catch return null;
        return top;
    }
    return null;
}

fn executeUndo(server: *Server) ?undo.Kind {
    if (server.input.tiling_grab != null) server.input.finishTilingGrab(true);
    const resizing = if (server.input.resize_session) |session| @as(?@import("../layout_undo.zig").Resize, .{
        .id = session.toplevel.id,
        .width = session.latest_desired_size.width,
        .height = session.latest_desired_size.height,
    }) else null;
    _ = @import("../layout_undo.zig").commitGesture(server, resizing);
    const now_ms = Server.undoNowMs();
    // Commit any in-flight gesture so a late event cannot clobber the restored state.
    if (server.undo.pending) |pending| {
        const live: undo.Live = switch (pending.kind) {
            .move, .resize, .window_zoom => if (pending.window) |w| blk: {
                if (server.findToplevelById(w.id)) |toplevel| {
                    const geom = toplevel.clientGeometry();
                    break :blk .{ .window = .{
                        .id = toplevel.id,
                        .x = toplevel.x,
                        .y = toplevel.y,
                        .width = geom.width,
                        .height = geom.height,
                        .zoom_index = toplevel.zoom_index,
                        .panorama_workspace = if (pending.kind == .move) @import("../world/panorama.zig").stackingWorkspace(toplevel) else null,
                    } };
                }
                break :blk .none;
            } else .none,
            .pan, .camera_zoom => .{ .camera = .{
                .offset_x = server.world.camera.offset_x,
                .offset_y = server.world.camera.offset_y,
                .zoom_index = server.world.camera.zoom_index,
                .focus_zoom = server.world.camera.focus_zoom,
            } },
            .focus, .workspace_layout => .none,
        };
        server.undo.commit(now_ms, live);
    }

    if (server.world.workspaces.active) {
        const applying = server.undo.applying;
        server.undo.applying = true;
        @import("../workspaces.zig").cancelGestures(server);
        server.undo.applying = applying;
    }

    const change = server.undo.slot orelse return null;
    server.undo.slot = null;
    defer change.deinit();

    // Guard: setters in setPosition / setZoom / focusSurface must not record
    // while we are applying an undo.
    server.undo.applying = true;
    defer server.undo.applying = false;

    if (change.snapshot) |snapshot| {
        return if (@import("../layout_undo.zig").apply(server, snapshot)) change.kind else null;
    }

    var restored: ?undo.Kind = null;
    // 1. Camera
    if (change.camera) |cam| {
        server.world.panning = false;
        server.world.pinching = false;
        server.world.pan_x.cancel(@floatCast(cam.offset_x));
        server.world.pan_y.cancel(@floatCast(cam.offset_y));
        if (change.kind == .camera_zoom) {
            const anchor: camera_mod.Vec = .{
                .x = server.input.cursor.x,
                .y = server.input.cursor.y,
            };
            server.world.camera.setZoom(server.world.bounds, cam.zoom_index, anchor);
            server.world.camera.focus_zoom = cam.focus_zoom;
            server.world.snapCamera();
        }
        server.world.camera.offset_x = cam.offset_x;
        server.world.camera.offset_y = cam.offset_y;
        server.world.applyCamera();
        restored = change.kind;
    }

    // A newly docked peer owns its original floating geometry until untiled.
    if (change.docked_peer) |id| {
        if (server.findToplevelById(id)) |peer| {
            if (peer.in_world and peer.isMapped() and peer.tile != null) peer.untile();
        }
    }

    // 2. Window
    if (change.window) |win| {
        if (server.findToplevelById(win.id)) |toplevel| {
            toplevel.finishZoomAnimation();
            toplevel.finishMoveAnimation();
            if (win.panorama_workspace) |id| @import("../world/panorama.zig").setStackingWorkspace(toplevel, id);
            if (change.kind == .window_zoom) {
                toplevel.setZoom(win.zoom_index, server.input.cursor.x, server.input.cursor.y);
                toplevel.setPosition(win.x, win.y);
            } else if (!toplevel.layout().eql(win.layout)) {
                switch (win.layout) {
                    .floating => {
                        toplevel.leaveLayout();
                        toplevel.restoreGeometry(.{ .x = win.x, .y = win.y, .width = win.width, .height = win.height });
                    },
                    .maximized, .tiled, .automatic => toplevel.applyLayout(win.layout),
                }
            } else if (change.docked_peer != null and win.layout == .tiled) {
                toplevel.setTiled(win.layout.tiled);
            } else if (change.kind == .resize) {
                toplevel.restoreGeometry(.{ .x = win.x, .y = win.y, .width = win.width, .height = win.height });
            } else {
                // .move
                toplevel.setPosition(win.x, win.y);
            }
            if (win.panorama_workspace != null) {
                if (win.layout == .maximized) toplevel.maximize_restore = win.maximize_restore;
                if (server.world.panorama.output != null) server.world.focus(toplevel);
            }
            restored = change.kind;
        }
    }

    // 3. Focus
    if (change.focus) |focus_id| {
        if (server.findToplevelById(focus_id)) |toplevel| {
            const ipc = @import("../ipc/handlers.zig");
            const previous = ipc.findFocusedToplevel(server);
            // A member behind its tab group's front is brought forward, so
            // undoing a tab switch switches back instead of focusing a
            // window that is not shown.
            if (@import("../TabGroup.zig").hidden(toplevel)) toplevel.restore() else server.world.focus(toplevel);
            if (restored == null and previous != ipc.findFocusedToplevel(server)) restored = .focus;
        }
    }
    return restored;
}

const camera_mod = @import("../camera.zig");
const snap = @import("../snap.zig");
const IoDir = std.Io.Dir;

// Preserve existing generated shortcuts while allowing explicit default actions.
fn launchPreferred(server: *Server, cmd: []const u8) void {
    const defaults = @import("default_apps.zig");
    const file_manager = std.mem.eql(u8, cmd, "rediwm-files") or std.mem.eql(u8, cmd, "default-file-manager");
    const id = if (file_manager)
        server.config.compositor.default_file_manager
    else if (std.mem.eql(u8, cmd, "foot") or std.mem.eql(u8, cmd, "default-terminal"))
        server.config.compositor.default_terminal
    else
        return spawnProcess(server, cmd);
    if (id.len > 0) {
        const snapshot = server.start_menu_catalog.retainSnapshot();
        defer snapshot.release();
        if (defaults.find(snapshot.entries, id)) |entry| {
            @import("../start_menu/launch.zig").launch(gpa, server, entry) catch |err| {
                log.warn("could not launch preferred application '{s}': {}", .{ id, err });
            };
            return;
        }
        log.warn("preferred application '{s}' is no longer installed; using fallback", .{id});
    }
    if (file_manager) return spawnProcess(server, "rediwm-files");
    const command = defaults.terminalOverride(server.environ) orelse {
        var buf: [@import("platform").exe.max_path]u8 = undefined;
        return spawnArgv(server, &.{defaults.builtinTerminal(&buf)});
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const args = @import("../start_menu/launch.zig").parseExec(arena.allocator(), command, null) catch return;
    if (args.len == 0) return;
    const themed = @import("config").terminal_theme.wrap(arena.allocator(), server.io, args, server.config.theme, server.config.compositor.terminal_opacity) catch return;
    if (themed.ptr == args.ptr) return spawnProcess(server, command);
    _ = spawnTracked(server, command, false, themed);
}
