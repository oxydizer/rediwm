//! Private test input, separate from production IPC. Only a dedicated build
//! launched on the existing simulated KMS seat fixture can accept the action.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const Host = @import("native_desktop.zig").Host;
const launch_policy = @import("session/launch_policy.zig");
const Server = c.struct_server;
const geometry = @import("ipc/motion_geometry.zig");
const Point = geometry.Point;

pub fn fixture(host: *Host) bool {
    return host.preferences != null and host.preferences.?.ipc.automation and simulatedSeat(host);
}

fn simulatedSeat(host: *Host) bool {
    if (!@import("native_options").kms or !host.managed_seat or host.verifiedLogin() or
        !launch_policy.simulatedKmsFixture(host.env)) return false;
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const verified = scene.test_fixture_card orelse return false;
    return verified(scene);
}

/// New IPC routes are exercised only by ipc-suite, whose KMS interposer
/// supplies a real AF_UNIX SOCK_SEQPACKET card receipt. Do not let the
/// older fixture environment flags authorize operating on a physical card.
pub fn isolatedFixture(host: *Host) bool {
    return host.preferences != null and host.preferences.?.ipc.automation and fixtureReads(host);
}

pub fn fixtureReads(context: *anyopaque) bool {
    const host = Host.from(context);
    if (!@import("native_options").kms or !@import("native_options").test_input or !simulatedSeat(host)) return false;
    const scene: *const Server = @ptrCast(@alignCast(host.server));
    return scene.test_sample_presented != null;
}

fn absolute(server: *const Server, args: @FieldType(p.Action, "move_cursor")) !Point {
    if (server.head_count == 0) return error.NoOutput;
    const head = if (args.output) |name| blk: {
        for (server.heads[0..server.head_count]) |*candidate| {
            if (std.mem.eql(u8, name, std.mem.sliceTo(&candidate.mode.name, 0))) break :blk candidate;
        }
        return error.UnknownOutput;
    } else &server.heads[0];
    return geometry.absolute(head.box, args.x, args.y);
}

// Native's actual live layout setter and gap preference. There is no
// compositor-side ordered persistent config writer for these commands yet.
fn temporaryLayout(host: *Host, scene: *Server, action: p.Action) !void {
    switch (action) {
        .set_desktop_mode => |args| if (args.persist or args.mode == .canvas or args.mode == .scrolling) return error.Unsupported,
        .set_window_gap => |args| {
            if (args.persist) return error.Unsupported;
            if (args.gap > 512) return error.InvalidGap;
        },
        else => return error.Unsupported,
    }
    try @import("native_seat_windows.zig").ipcMutationAllowed(scene);
    const reload = &host.config_reload;
    // A saved read or Settings-owned preview must not be overwritten by
    // synthetic test state. No queued file write or persistence is implied.
    if (reload.inflight or reload.dirty or reload.owed or reload.preview.client != null or reload.preview.shown != null) return error.Busy;
    const prefs = if (host.preferences) |*value| value else return error.Unavailable;
    switch (action) {
        .set_desktop_mode => |args| {
            const enabled = switch (args.mode) {
                .classic => false,
                .tiling => true,
                .canvas, .scrolling => return error.Unsupported,
            };
            const previous = scene.automatic_layout;
            const previous_mode = prefs.compositor.desktop_mode;
            // The same real native policy used by Settings and the
            // workspace menu. Numbered native workspaces stay numbered.
            host.setNativeLayout(enabled);
            if (previous != enabled or (enabled and scene.automatic_layout_state == null)) c.desktop_repaint(scene);
            // The real scene pass allocates the split state. If it cannot
            // start, restore the effective mode rather than report success.
            if (scene.failed != 0 or (enabled and scene.automatic_layout_state == null)) {
                host.setNativeLayout(previous);
                if (host.preferences) |*current| current.compositor.desktop_mode = previous_mode;
                if (scene.failed == 0 and previous != enabled) c.desktop_repaint(scene);
                return error.Unavailable;
            }
            if (previous != enabled or previous_mode != args.mode)
                @import("native_settings.zig").changed(host);
        },
        .set_window_gap => |args| {
            const previous = prefs.compositor.window_gap;
            const before = prefs.compositor.windowGap();
            if (previous != null and previous.? == args.gap) return;
            prefs.compositor.window_gap = args.gap;
            if (before != args.gap) c.desktop_repaint(scene);
            if (scene.failed != 0) {
                if (host.preferences) |*current| current.compositor.window_gap = previous;
                return error.Unavailable;
            }
            @import("native_settings.zig").changed(host);
        },
        else => return error.Unsupported,
    }
}

pub fn dispatch(context: *anyopaque, caller: u64, allocator: std.mem.Allocator, action: p.Action) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    const epoch = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const seat = scene.seat orelse return error.Unavailable;
    switch (action) {
        .click_widget, .hover_widget, .key_press, .type_text, .launch_app, .move_window_to, .set_window_size, .scroll,
        .minimize_window, .restore_window, .maximize_window, .fullscreen_window,
        .switch_workspace, .move_to_workspace, .set_workspace_layout, .tiling_action, .set_desktop_mode, .set_window_gap, .open_power_menu, .close_panel =>
            if (!isolatedFixture(host)) return error.PermissionDenied,
        else => {},
    }
    if (action == .key_press or action == .type_text) {
        if (!@import("native_options").test_input) return error.Unsupported;
        const text_mode = action == .type_text;
        const bytes = if (text_mode) action.type_text.text else action.key_press.key;
        const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
        return switch (c.direct_input_test_typing(input, caller, bytes.ptr, bytes.len, text_mode)) {
            0 => .{ .ok = .handled },
            -2 => .{ .err = try std.fmt.allocPrint(allocator, "UnknownKey: {s}", .{bytes}) },
            -3 => error.Busy,
            -4 => error.KeyAlreadyHeld,
            -5 => error.KeyNotHeld,
            -6 => .{ .err = "UnsupportedCharacter" },
            -7 => .{ .err = "InvalidRequest: invalid UTF-8 or oversized text" },
            else => error.Unavailable,
        };
    }
    if (action == .launch_app) {
        if (!@import("native_options").test_input) return error.Unsupported;
        const args = action.launch_app;
        const app = if (host.app) |*desktop| desktop else return error.Unavailable;
        const entry = @import("config_runtime/default_apps.zig").find(app.catalog, args.desktop_id) orelse
            return .{ .err = "UnknownDesktopId" };
        // Same real busy-cursor and worker path as Start. The returned
        // acknowledgement means queued, not started or matched to a window.
        try @import("desktop/watcher.zig").Worker.validateCatalogUris(args.uris);
        host.fixture_launches.cancelStale(app.worker, epoch);
        try host.fixture_launches.admit(caller, epoch, entry.id);
        const token = app.beginLaunch();
        try host.fixture_launches.begin(caller, epoch, entry.id, token);
        app.worker.launchCatalog(entry, args.uris, token) catch |err| {
            host.fixture_launches.close(caller);
            app.endLaunch();
            return err;
        };
        if (host.ipc) |ipc| ipc.windowsChanged();
        return .{ .ok = .handled };
    }
    if (action == .set_desktop_mode or action == .set_window_gap) {
        try temporaryLayout(host, scene, action);
        return .{ .ok = .handled };
    }
    if (action == .open_power_menu or action == .close_panel) {
        try @import("native_ipc.zig").shellPanel(context, caller, action);
        return .{ .ok = .handled };
    }
    if (action == .close_window) {
        const id = action.close_window.id;
        const target = @import("native_window.zig").closeTarget(scene, id) catch |err| return switch (err) {
            error.UnknownWindow => .{ .err = try std.fmt.allocPrint(allocator, "UnknownWindow: {d}", .{id.?}) },
            else => err,
        };
        // A close request is not an unmap: the client may ask for
        // confirmation, ignore the request, or terminate later.
        c.window_close(target);
        return .{ .ok = .handled };
    }
    if (action == .focus_window) {
        const id = action.focus_window.id;
        return switch (c.seat_focus_window_id(seat, id)) {
            1 => .{ .ok = .handled },
            -1 => .{ .err = try std.fmt.allocPrint(allocator, "UnknownWindow: {d}", .{id}) },
            else => error.Busy,
        };
    }
    if (action == .click_widget or action == .hover_widget) {
        const inspect = @import("native_ipc_inspect.zig");
        if (host.bar.activeMenu() != .none or host.bar.notices.pointer != null) return error.Busy;
        const path = if (action == .click_widget) action.click_widget.path else action.hover_widget.path;
        const at = if (action == .click_widget) action.click_widget.at else action.hover_widget.at;
        if (!std.math.isFinite(at.x) or !std.math.isFinite(at.y) or at.x < 0 or at.y < 0 or at.x >= 1 or at.y >= 1) return error.InvalidCoordinates;
        // Only explicitly identified real interactive taskbar controls.
        const tree = (try @import("native_widget_tree.zig").query(scene, &host.bar, allocator, "taskbar")).ok.widget_tree;
        const node = for (tree.widgets[1..]) |entry| {
            if (entry.path != null and std.mem.eql(u8, entry.path.?, path)) break entry;
        } else return error.UnknownWidget;
        if (node.is_disabled or !node.visible or !(std.mem.eql(u8, node.role, "button") or std.mem.eql(u8, node.role, "chip"))) return error.Unsupported;
        const box = node.global_box orelse return error.UnknownWidget;
        const x = box.x + @as(i32, @intFromFloat(at.x * @as(f64, @floatFromInt(box.width))));
        const y = box.y + @as(i32, @intFromFloat(at.y * @as(f64, @floatFromInt(box.height))));
        const target = try inspect.taskbarTarget(host, scene, allocator, x, y);
        if (target == null or !std.mem.eql(u8, target.?, path)) return error.WidgetOccluded;
        const owner = scene.direct_input_owner orelse return error.Unavailable;
        const inputs = try @import("native_direct_input.zig").inspectInput(owner, allocator);
        if (inputs.has_active_sequence) return error.Busy;
        const input: *c.struct_direct_input = @ptrCast(owner);
        if (c.direct_input_test_warp(input, caller, @floatFromInt(x), @floatFromInt(y)) != 0) return error.Unavailable;
        _ = try @import("native_ipc.zig").epoch(host);
        const now = try inspect.taskbarTarget(host, scene, allocator, x, y);
        if (!seat.*.panel_hover or seat.*.hover != null or now == null or !std.mem.eql(u8, now.?, path)) return error.WidgetOccluded;
        if (action == .click_widget) {
            const code = action.click_widget.button orelse 0x110;
            if (code != 0x110 and !(code == 0x111 and std.mem.eql(u8, node.role, "chip")) and !(code == 0x112 and std.mem.eql(u8, path, "taskbar/tray/0"))) return error.InvalidButton;
            if (c.direct_input_test_click(input, caller, code) != 0) return error.Unavailable;
        }
        const result = p.WidgetPointResult{ .point = .{ .x = x, .y = y }, .x = x, .y = y };
        return .{ .ok = if (action == .click_widget) .{ .click_widget = result } else .{ .hover_widget = result } };
    }
    if (action == .move_window_to) {
        try @import("native_seat_windows.zig").ipcMutationAllowed(scene);
        const args = action.move_window_to;
        @import("native_window.zig").ipcMove(scene, args.id, args.x, args.y, args.output) catch |err| return switch (err) {
            error.UnknownWindow => .{ .err = try std.fmt.allocPrint(allocator, "UnknownWindow: {d}", .{args.id}) },
            error.UnknownOutput => .{ .err = try std.fmt.allocPrint(allocator, "UnknownOutput: {s}", .{args.output.?}) },
            else => err,
        };
        return .{ .ok = .handled };
    }
    if (action == .set_window_size) {
        try @import("native_seat_windows.zig").ipcMutationAllowed(scene);
        const args = action.set_window_size;
        try @import("native_window.zig").ipcResize(scene, args.id, args.width, args.height);
        return .{ .ok = .handled };
    }
    if (action == .scroll) {
        const args = action.scroll;
        const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
        return switch (c.direct_input_test_scroll(input, caller, args.dx, args.dy, args.finger)) {
            0 => .{ .ok = .handled },
            -2 => error.InvalidDelta,
            -3 => error.Busy,
            else => error.Unavailable,
        };
    }
    const windows = @import("native_seat_windows.zig");
    switch (action) {
        .minimize_window => |args| try windows.ipcWindowAction(scene, args.id, .minimize),
        .restore_window => |args| try windows.ipcWindowAction(scene, args.id, .restore),
        .maximize_window => |args| try windows.ipcWindowAction(scene, args.id, .maximize),
        .fullscreen_window => |args| {
            // Classic currently treats output as advisory and toggles the
            // target on its present output. Retain that command contract.
            try windows.ipcWindowAction(scene, args.id, .fullscreen);
        },
        .switch_workspace => |args| try windows.ipcSwitchWorkspace(scene, args.workspace),
        .move_to_workspace => |args| try windows.ipcMoveWorkspace(scene, args.id, args.workspace),
        .set_workspace_layout => |args| {
            const split = if (args.layout) |layout| switch (layout) {
                .split => true,
                .floating => false,
                .scrolling => return error.Unsupported,
            } else true;
            try windows.ipcSetWorkspaceLayout(scene, args.workspace, split);
        },
        .tiling_action => |args| {
            const code: c_int = switch (args.action) {
                .toggle_floating => c.SHORTCUT_LAYOUT_FLOAT,
                .toggle_workspace_tiling => c.SHORTCUT_LAYOUT_WORKSPACE,
                .toggle_split => c.SHORTCUT_LAYOUT_ROTATE,
                .swap_left => c.SHORTCUT_LAYOUT_SWAP_LEFT,
                .swap_right => c.SHORTCUT_LAYOUT_SWAP_RIGHT,
                .swap_up => c.SHORTCUT_LAYOUT_SWAP_UP,
                .swap_down => c.SHORTCUT_LAYOUT_SWAP_DOWN,
                .resize_split_left => c.SHORTCUT_LAYOUT_RESIZE_LEFT,
                .resize_split_right => c.SHORTCUT_LAYOUT_RESIZE_RIGHT,
                .resize_split_up => c.SHORTCUT_LAYOUT_RESIZE_UP,
                .resize_split_down => c.SHORTCUT_LAYOUT_RESIZE_DOWN,
                .consume_left, .consume_right, .cycle_column_width, .always_float_app, .always_tile_app, .forget_app_floating => return error.Unsupported,
            };
            try windows.ipcTiling(scene, args.id, code);
        },
        else => {},
    }
    switch (action) {
        .minimize_window, .restore_window, .maximize_window, .fullscreen_window, .switch_workspace, .move_to_workspace, .set_workspace_layout, .tiling_action => return .{ .ok = .handled },
        else => {},
    }
    const point: Point = switch (action) {
        .move_cursor => |args| absolute(scene, args) catch |err| return .{ .err = switch (err) {
            error.UnknownOutput => try std.fmt.allocPrint(allocator, "UnknownOutput: {s}", .{args.output.?}),
            error.InvalidCoordinates => "InvalidCoordinates: out of bounds",
            else => @errorName(err),
        } },
        .move_cursor_relative => |args| geometry.relative(.{ .x = c.wl_fixed_to_double(seat.*.x), .y = c.wl_fixed_to_double(seat.*.y) }, args.dx, args.dy),
        else => return error.Unsupported,
    };
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    return switch (c.direct_input_test_warp(input, caller, point.x, point.y)) {
        0 => .{ .ok = .handled },
        -3 => error.Busy,
        else => error.Unavailable,
    };
}

/// The same mapped window identity the seat reaches, including an XDG
/// popup's owning toplevel. Never expose a layer, IME or lock surface ID.
fn windowId(candidate: [*c]c.struct_surface) ?u64 {
    var surface: *c.struct_surface = candidate orelse return null;
    for (0..32) |_| {
        const root: *c.struct_surface = surface.root orelse return null;
        if (root.lock_role or root.layer != null or root.ime_role or root.x_unmanaged or root.base == null) return null;
        if (@import("native_surface_role.zig").isWindow(root)) {
            return if (root.map_id != 0 and !root.minimized and @import("native_workspace.zig").visible(root)) root.map_id else null;
        }
        surface = root.popup.parent orelse return null;
    }
    return null;
}

fn resizeEdgeName(edges: u32) ?[]const u8 {
    return switch (edges) {
        c.XDG_TOPLEVEL_RESIZE_EDGE_TOP => "n-resize",
        c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM => "s-resize",
        c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT => "w-resize",
        c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT => "e-resize",
        c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT => "nw-resize",
        c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_RIGHT => "ne-resize",
        c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_LEFT => "sw-resize",
        c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT => "se-resize",
        else => null,
    };
}

fn shapeName(allocator: std.mem.Allocator, shape: u32) !?[]const u8 {
    const wp = @import("app_kit").wayland.server.wp;
    const tag = std.enums.fromInt(wp.CursorShapeDeviceV1.Shape, shape) orelse return null;
    const name = try allocator.dupe(u8, @tagName(tag));
    for (name) |*byte| if (byte.* == '_') {
        byte.* = '-';
    };
    return name;
}

/// Only the simulated test-seat fixture installs this query. Held key/button
/// values identify this requesting connection's accepted leases, as in Classic;
/// not a raw dump of the physical keyboard, the client text or a foreign chord.
pub fn inputState(context: *anyopaque, caller: u64, allocator: std.mem.Allocator) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!@import("native_options").test_input or !fixture(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const seat: *c.struct_seat = scene.seat orelse return error.Unavailable;
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    var codes: [@import("native_test_key_lease.zig").Lease.Codes.bit_length]u32 = undefined;
    var button_code: u32 = 0;
    const count = c.direct_input_test_held(input, caller, &codes, codes.len, &button_code);
    if (count < 0 or count > codes.len) return error.Unavailable;
    const held_keys = try allocator.dupe(u32, codes[0..@intCast(count)]);
    const held_buttons: []const u32 = if (button_code == 0) &.{} else try allocator.dupe(u32, &.{button_code});
    // The host's XKB state is already updated by the real seat modifier
    // callback. Reading it neither changes a keymap nor synthesizes input.
    var mods: p.ModifiersData = .{};
    if (host.keys.xkb_state) |state| {
        const gfx = @import("c_gfx");
        mods = .{
            .ctrl = gfx.xkb_state_mod_name_is_active(state, "Control", gfx.XKB_STATE_MODS_EFFECTIVE) > 0,
            .alt = gfx.xkb_state_mod_name_is_active(state, "Mod1", gfx.XKB_STATE_MODS_EFFECTIVE) > 0,
            .shift = gfx.xkb_state_mod_name_is_active(state, "Shift", gfx.XKB_STATE_MODS_EFFECTIVE) > 0,
            .super = gfx.xkb_state_mod_name_is_active(state, "Mod4", gfx.XKB_STATE_MODS_EFFECTIVE) > 0,
            .caps_lock = gfx.xkb_state_mod_name_is_active(state, "Lock", gfx.XKB_STATE_MODS_EFFECTIVE) > 0,
        };
    } else if (seat.capabilities & c.WL_SEAT_CAPABILITY_KEYBOARD != 0) return error.Unavailable;
    const cursor = &seat.cursor;
    const hidden = !cursor.inside or cursor.hidden;
    const default_shape = c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT;
    const theme = @import("native_cursor_theme.zig").shown(host);
    const grabbing = seat.grab.target != null;
    const resizing = grabbing and seat.grab.edges != 0;
    return .{ .ok = .{ .input_state = .{
        .pointer_x = c.wl_fixed_to_double(seat.x),
        .pointer_y = c.wl_fixed_to_double(seat.y),
        .pointer_focused_window_id = windowId(seat.hover),
        .keyboard_focused_window_id = windowId(seat.focus),
        .modifiers = mods,
        .held_buttons = held_buttons,
        .held_keys = held_keys,
        .cursor_mode = if (resizing) "resize" else if (grabbing) "move" else "passthrough",
        .cursor_source = if (hidden) "hidden" else if (cursor.image != null) "surface" else if (cursor.shape == default_shape) "default" else "theme",
        .cursor_name = if (hidden or cursor.image != null) null else try shapeName(allocator, cursor.shape),
        .cursor_theme = theme.name,
        .cursor_size = theme.size,
        // Clint currently renders Xcursor, not a Hyprcursor theme. Nor does
        // this simulated-seat adapter implement Classic's virtual sequences.
        .hyprcursor_theme = "",
        .hyprcursor_failed = false,
        .hyprcursor_visible = false,
        .grabbed_window_id = windowId(seat.grab.target),
        .resize_edges = if (resizing) resizeEdgeName(seat.grab.edges) else null,
        .has_active_sequence = @as(*@import("native_direct_input.zig").Input, @ptrCast(@alignCast(input))).navigation != null,
    } } };
}

pub fn key(context: *anyopaque, caller: u64, args: @FieldType(p.Action, "key")) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    return switch (c.direct_input_test_key(input, caller, args.keycode, args.pressed)) {
        0 => .{ .ok = .handled },
        -2 => error.InvalidKey,
        -3 => error.Busy,
        -4 => error.KeyAlreadyHeld,
        -5 => error.KeyNotHeld,
        else => error.Unavailable,
    };
}

pub fn click(context: *anyopaque, caller: u64, code: u32) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    return switch (c.direct_input_test_click(input, caller, code)) {
        0 => .{ .ok = .handled },
        -2 => error.InvalidButton,
        -3 => error.Busy,
        else => error.Unavailable,
    };
}

pub fn button(context: *anyopaque, caller: u64, args: @FieldType(p.Action, "pointer_button")) !p.Response {
    if (!@import("native_options").kms) return error.Unsupported;
    const host = Host.from(context);
    if (!fixture(host)) return error.PermissionDenied;
    _ = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    return switch (c.direct_input_test_button(input, caller, args.button, args.pressed)) {
        0 => .{ .ok = .handled },
        -2 => error.InvalidButton,
        -3 => error.Busy,
        -4 => error.ButtonAlreadyHeld,
        -5 => error.ButtonNotHeld,
        else => error.Unavailable,
    };
}

/// Validate both endpoint coordinates in the selected output before any
/// synthetic event. The same private fixture/epoch guards are rechecked by
/// each subsequent step; a lost button lease is never fabricated again.
pub fn dragPrepare(context: *anyopaque, _: u64, args: @FieldType(p.Action, "drag")) !@import("ipc/native_drag_sequence.zig").Plan {
    if (!@import("native_options").kms or !@import("native_options").test_input) return error.Unsupported;
    const host = Host.from(context);
    if (!isolatedFixture(host)) return error.PermissionDenied;
    const current = try @import("native_ipc.zig").epoch(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    if (scene.direct_input_owner == null or scene.seat == null) return error.Unavailable;
    if (scene.cancel_test_buttons != null or scene.seat.*.buttons != 0 or scene.seat.*.grab.target != null) return error.Busy;
    if (args.button < 0x110 or args.button > 0x117) return error.InvalidButton;
    return .{
        .start = try absolute(scene, .{ .x = args.from_x, .y = args.from_y, .output = args.output }),
        .end = try absolute(scene, .{ .x = args.to_x, .y = args.to_y, .output = args.output }),
        .button = args.button,
        .epoch = current,
        .layout = scene.capture_layout_revision,
    };
}

pub fn dragStep(context: *anyopaque, caller: u64, plan: @import("ipc/native_drag_sequence.zig").Plan, step: u8) !void {
    if (!@import("native_options").kms or !@import("native_options").test_input) return error.Unsupported;
    const host = Host.from(context);
    if (!isolatedFixture(host)) return error.PermissionDenied;
    if (try @import("native_ipc.zig").epoch(host) != plan.epoch) return error.Unavailable;
    const scene: *Server = @ptrCast(@alignCast(host.server));
    if (scene.capture_layout_revision != plan.layout) return error.Unavailable;
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return error.Unavailable);
    const sequence = @import("ipc/native_drag_sequence.zig");
    if (step > sequence.release) return error.InvalidRequest;
    if (step == 0) {
        // Warp and acquire in one dispatch. No other IPC caller can steal
        // the initial location before the press begins its real lease.
        if (scene.cancel_test_buttons != null) return error.Busy;
        if (c.direct_input_test_warp(input, caller, plan.start.x, plan.start.y) != 0) return error.Unavailable;
        return switch (c.direct_input_test_button(input, caller, plan.button, true)) {
            0 => {},
            -3, -4 => error.Busy,
            else => error.Unavailable,
        };
    }
    // Physical input, lock, focus/grab retirement or another reset may
    // end the exact lease. Stop instead of moving with a released button.
    if (scene.cancel_test_buttons == null) return error.Unavailable;
    if (step == sequence.release) {
        return switch (c.direct_input_test_button(input, caller, plan.button, false)) {
            0 => {},
            -3 => error.Busy,
            else => error.Unavailable,
        };
    }
    const point = plan.point(step);
    return switch (c.direct_input_test_warp(input, caller, point.x, point.y)) {
        0 => {},
        -3 => error.Busy,
        else => error.Unavailable,
    };
}

pub fn buttonClose(context: *anyopaque, caller: u64) void {
    if (!@import("native_options").kms) return;
    const host = Host.from(context);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return);
    c.direct_input_test_button_close(input, caller);
}

pub fn revokeInvalid(host: *Host) void {
    if (@import("native_options").kms) @import("native_test_gesture.zig").revokeInvalid(host);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    if (!fixture(host)) {
        if (scene.cancel_test_buttons) |cancel| cancel(scene.direct_input_owner, false);
        if (scene.cancel_test_keys) |cancel| cancel(scene.direct_input_owner, false);
    }
    if (!isolatedFixture(host)) if (scene.cancel_test_scroll) |cancel| cancel(scene.direct_input_owner, false);
}

pub fn keyClose(context: *anyopaque, caller: u64) void {
    if (!@import("native_options").kms) return;
    const host = Host.from(context);
    const scene: *Server = @ptrCast(@alignCast(host.server));
    const input: *c.struct_direct_input = @ptrCast(scene.direct_input_owner orelse return);
    c.direct_input_test_key_close(input, caller);
    // The IPC teardown invokes this per caller, including a scroll-only peer.
    c.direct_input_test_scroll_close(input, caller);
}

test {
    _ = @import("native_test_key_lease.zig");
    _ = @import("native_test_button_lease.zig");
    _ = @import("native_test_scroll_lease.zig");
}

test "native read IPC private motion resolves output-local coordinates without narrowing" {
    const t = std.testing;
    var scene: Server = .{};
    try t.expectError(error.NoOutput, absolute(&scene, .{ .x = 0, .y = 0 }));
    scene.head_count = 2;
    scene.heads[0].box = .{ .x = -800, .y = 10, .width = 800, .height = 400 };
    scene.heads[1].box = .{ .x = 0, .y = -100, .width = 600, .height = 500 };
    @memcpy(scene.heads[0].mode.name[0..1], "A");
    @memcpy(scene.heads[1].mode.name[0..1], "B");
    const primary = try absolute(&scene, .{ .x = 10, .y = 25 });
    try t.expectEqual(Point{ .x = -790, .y = 35 }, primary);
    const secondary = try absolute(&scene, .{ .x = 599, .y = 499, .output = "B" });
    try t.expectEqual(Point{ .x = 599, .y = 399 }, secondary);
    try t.expectError(error.InvalidCoordinates, absolute(&scene, .{ .x = 600, .y = 0, .output = "B" }));
    try t.expectError(error.InvalidCoordinates, absolute(&scene, .{ .x = -1, .y = 0, .output = "A" }));
    try t.expectError(error.UnknownOutput, absolute(&scene, .{ .x = 0, .y = 0, .output = "C" }));
}

test "native fixture input window identity uses a mapped owning toplevel, not layer or popup IDs" {
    const t = std.testing;
    var window: c.struct_surface = .{ .map_id = 17, .base = @ptrFromInt(0x1000), .top = @ptrFromInt(0x2000) };
    window.root = &window;
    var child: c.struct_surface = .{ .root = &window };
    var popup: c.struct_surface = .{ .base = @ptrFromInt(0x3000), .map_id = 98 };
    popup.root = &popup;
    popup.popup.parent = &window;
    try t.expectEqual(@as(?u64, 17), windowId(&child));
    try t.expectEqual(@as(?u64, 17), windowId(&popup));
    try t.expect(windowId(null) == null);
    window.minimized = true;
    try t.expect(windowId(&child) == null);
    window.minimized = false;
    window.map_id = 0;
    try t.expect(windowId(&popup) == null);
    popup.layer = @ptrFromInt(0x4000);
    window.map_id = 17;
    try t.expect(windowId(&popup) == null);
    try t.expectEqualStrings("nw-resize", resizeEdgeName(c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT).?);
    try t.expect(resizeEdgeName(c.XDG_TOPLEVEL_RESIZE_EDGE_NONE) == null);
}
