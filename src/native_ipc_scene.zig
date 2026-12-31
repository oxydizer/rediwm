//! Read the applied layer, window and hit-test geometry.

const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const A = std.mem.Allocator;
const Desktop = @import("native_ipc.zig");
const headName = Desktop.headName;

pub fn layerSurfaces(self: Desktop, a: A) !p.Response {
    var rows: std.ArrayList(p.LayerSurfaceData) = .empty;
    var it = @import("native_resource.zig").Surfaces.init(&self.scene.surfaces);
    while (it.next()) |surface| {
        if (surface.layer == null or surface.tree == null) continue;
        const layer: *c.struct_layer = surface.layer;
        const tree: *c.struct_rediwm_tree = surface.tree;
        // The initial level is part of the role request. After its first
        // commit, never expose pending state as applied geometry or policy.
        const state = layer.current;
        const level = if (state.initialized) state.level else layer.initial_level;
        const name: []const u8 = switch (level) {
            c.ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND => "background",
            c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM => "bottom",
            c.ZWLR_LAYER_SHELL_V1_LAYER_TOP => "top",
            c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY => "overlay",
            else => return error.InvalidLayerState,
        };
        const live_head: ?*c.struct_output_head = for (self.scene.heads[0..self.scene.head_count]) |*head| {
            if (layer.head == @as([*c]c.struct_output_head, head)) break head;
        } else null;
        const output: []const u8 = if (live_head) |head| std.mem.sliceTo(&head.mode.name, 0) else "none";
        const buffer = surface.visual.buffer;
        const has_image = buffer != null and buffer.*.image != null;
        var width: i32 = 0;
        var height: i32 = 0;
        if (has_image) c.rediwm_buffer_size(buffer, &width, &height);
        const namespace: []const u8 = if (layer.namespace_len == 0) "" else if (layer.namespace_name != null)
            layer.namespace_name[0..layer.namespace_len]
        else
            return error.InvalidLayerState;
        try rows.append(a, .{
            .namespace = namespace,
            .output = output,
            .layer = name,
            .exclusive_zone = state.request.zone,
            .keyboard_interactive = state.keyboard != c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE,
            .mapped = has_image and state.initialized and live_head != null and tree.node.enabled,
            // Configured box is a proposal; only the actual scene position
            // and committed buffer's logical destination describe content.
            .box = .{ .x = tree.node.x, .y = tree.node.y, .width = width, .height = height },
        });
    }
    return .{ .ok = .{ .layer_surfaces = .{ .surfaces = rows.items } } };
}

/// Coordinates use the selected output's logical origin, just like Classic.
pub fn hitTest(self: Desktop, a: A, args: @FieldType(p.Request, "hit_test")) !p.Response {
    const scene = self.scene;
    if (scene.head_count == 0) return .{ .err = "NoOutput" };
    const index: c_uint = if (args.output) |name| blk: {
        for (0..scene.head_count) |i| {
            if (std.mem.eql(u8, name, headName(scene, @intCast(i)).?)) break :blk @intCast(i);
        }
        return .{ .err = try std.fmt.allocPrint(a, "UnknownOutput: {s}", .{name}) };
    } else blk: {
        // Classic chooses the output under the current pointer first.
        if (scene.seat != null and scene.seat.*.inside) {
            const px = c.wl_fixed_to_double(scene.seat.*.x);
            const py = c.wl_fixed_to_double(scene.seat.*.y);
            for (0..scene.head_count) |i| {
                if (c.rediwm_snap_contains(scene.heads[i].box, px, py)) break :blk @intCast(i);
            }
        }
        break :blk 0;
    };
    const head = scene.heads[index].box;
    // Addition happens before conversion so hostile i32 offsets cannot wrap.
    const lx: f64 = @floatFromInt(@as(i64, head.x) + args.x);
    const ly: f64 = @floatFromInt(@as(i64, head.y) + args.y);
    var result: p.HitTestResult = .{
        .target_type = "none",
        .layout_x = lx,
        .layout_y = ly,
        .local_x = 0,
        .local_y = 0,
        .output = headName(scene, index).?,
    };
    if (!c.output_contains(scene, lx, ly)) return .{ .ok = .{ .hit_test = result } };
    const limit = @as(f64, @floatFromInt(std.math.maxInt(c.wl_fixed_t))) / 256;
    if (lx < -limit - 1.0 / 256.0 or ly < -limit - 1.0 / 256.0 or lx > limit or ly > limit) return error.InvalidCoordinates;
    if (scene.seat != null and (scene.seat.*.switcher.count != 0 or scene.seat.*.switcher_pointer_grab)) return error.UnsupportedHitTarget;

    var sx: c.wl_fixed_t = 0;
    var sy: c.wl_fixed_t = 0;
    // The seat and this query share scene_view_at, including exact applied
    // stacking, input regions, workspaces and noninteractive overlays.
    const view: *c.struct_scene_view = c.scene_view_at(scene, c.wl_fixed_from_double(lx), c.wl_fixed_from_double(ly), &sx, &sy) orelse return .{ .ok = .{ .hit_test = result } };
    const bar = &self.host.bar;
    if (view.surface) |surface| {
        const root: *c.struct_surface = surface.*.root orelse return error.Unavailable;
        if (root.lock_role or root.lock_head != null) return error.SessionLocked;
        // Panel input consumes the full desktop during a modal shell menu;
        // do not report the client below it as an interactive hit. The
        // focused input-method popup is the same explicit seat exception.
        if (bar.menuOpen() and bar.menuVisible() and (bar.visible or bar.picker.open or bar.window_menu.xdg) and
            !(root.ime_role and scene.seat != null and scene.seat.*.text.shell_token != 0)) return error.UnsupportedHitTarget;
        result.local_x = c.wl_fixed_to_double(sx);
        result.local_y = c.wl_fixed_to_double(sy);
        if (root.ime_role) {
            result.target_type = "input_popup";
        } else if (root.layer != null) {
            result.target_type = "layer";
        } else if (root.x_unmanaged) {
            result.target_type = "xwayland_unmanaged";
        } else if (@import("native_surface_role.zig").isWindow(root) and root.map_id != 0) {
            result.target_type = "window";
            result.window_id = root.map_id;
        } else return error.UnsupportedHitTarget;
    } else {
        result.local_x = lx - @as(f64, @floatFromInt(view.box.x));
        result.local_y = ly - @as(f64, @floatFromInt(view.box.y));
        switch (c.desktop_scene_hit_kind(scene, view)) {
            c.DESKTOP_HIT_BACKGROUND => {
                if (bar.menuOpen() and bar.menuVisible() and (bar.visible or bar.picker.open or bar.window_menu.xdg)) return error.UnsupportedHitTarget;
                result.target_type = "desktop";
            },
            c.DESKTOP_HIT_PANEL => {
                // The scene and retained model must agree, otherwise the
                // newly arranged control may not be in the applied buffer.
                if (bar.picker.open or (bar.window_menu.open and bar.window_menu.xdg)) return error.UnsupportedHitTarget;
                if (!bar.visible or bar.dirty or !appliedBox(view.box, scene.heads[0].box, bar.box)) return error.Busy;
                result.target_type = "taskbar";
                const x = result.local_x + @as(f64, @floatFromInt(bar.box.x));
                const y = result.local_y + @as(f64, @floatFromInt(bar.box.y));
                result.widget = if (!bar.tray.open() and bar.tray.targetAt(x, y, bar.box) != null)
                    "app_tray"
                else
                    barWidget(@import("taskbar/native_bar_input.zig").targetAt(bar, x, y));
            },
            c.DESKTOP_HIT_MENU => {
                const box = bar.menuBox();
                // In this base ordinary panels are on the primary head.
                // Secondary capture/XDG menus have no Classic inspection
                // counterpart and should not expose stale model geometry.
                if (bar.dirty or !bar.menuVisible() or !appliedBox(view.box, scene.heads[0].box, box)) return error.Busy;
                result.target_type = switch (bar.activeMenu()) {
                    .start => "start_menu",
                    .calendar => "calendar",
                    .power_menu => "power_menu",
                    .volume => "volume_popup",
                    .battery => "battery_popup",
                    .network => if (bar.network.mode == .wired) return error.UnsupportedHitTarget else "wifi_popup",
                    .transfers => "transfers_popup",
                    .notices => "notification_center",
                    .none => "toast",
                    else => return error.UnsupportedHitTarget,
                };
                // Child controls need their own painted identity receipts.
                // Do not guess a widget or notification ID from broad boxes.
            },
            else => return error.UnsupportedHitTarget,
        }
    }
    return .{ .ok = .{ .hit_test = result } };
}

pub fn appliedBox(view: c.struct_rediwm_snap, head: c.struct_rediwm_snap, box: @import("taskbar/native.zig").Box) bool {
    return view.x == @as(i64, head.x) + box.x and view.y == @as(i64, head.y) + box.y and
        view.width == box.width and view.height == box.height;
}

pub fn barWidget(id: u64) []const u8 {
    const Bar = @import("taskbar/native.zig");
    return switch (id) {
        0 => "none",
        Bar.start_id => "start_button",
        Bar.clock_id => "clock",
        Bar.battery_id => "battery",
        Bar.capture_id => "capture_indicator",
        Bar.capture_folder_id => "capture_folder",
        Bar.capture_dismiss_id => "capture_dismiss",
        Bar.wifi_id, Bar.wired_id, Bar.power_id, Bar.volume_id, Bar.notice_id, Bar.transfer_id, Bar.source_id => "tray",
        Bar.workspace_id => "workspace",
        else => "chip",
    };
}

pub fn rect(box: c.struct_rediwm_snap) p.RectData {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

pub fn surfaceColor(surface: *const c.struct_surface, root: bool) p.WindowDebugResult.SurfaceColor {
    const image = surface.visual.buffer.*.image;
    const color = surface.color;
    return .{
        .root = root,
        .buffer_width = if (image != null) c.pixman_image_get_width(image) else 0,
        .buffer_height = if (image != null) c.pixman_image_get_height(image) else 0,
        .transfer = if (!color.tagged) null else switch (color.transfer) {
            c.TRANSFER_SRGB => "srgb",
            c.TRANSFER_PQ => "st2084_pq",
            c.TRANSFER_LINEAR => "ext_linear",
            c.TRANSFER_GAMMA22 => "gamma22",
            else => null,
        },
        .primaries = if (!color.tagged) null else if (color.wide) "bt2020" else "srgb",
    };
}

pub fn windowDebug(self: Desktop, a: A, id: u64) !p.Response {
    var it = @import("native_resource.zig").Surfaces.init(&self.scene.surfaces);
    while (it.next()) |s| {
        if (s.map_id != id) continue;
        const row_data = self.row(s) orelse break;
        const node = s.visual.buffer;
        const image = node.*.image orelse break;
        const client_box = rect(c.window_bounds(s));
        const crop = node.*.src_box;
        var names: std.ArrayList([]const u8) = .empty;
        for (0..self.scene.head_count) |i| {
            if (s.visual.outputs & (@as(u32, 1) << @intCast(i)) != 0)
                try names.append(a, headName(self.scene, @intCast(i)).?);
        }
        var colors: std.ArrayList(p.WindowDebugResult.SurfaceColor) = .empty;
        try colors.append(a, surfaceColor(s, true));
        var child_it = @import("native_resource.zig").Surfaces.init(&self.scene.surfaces);
        while (child_it.next()) |child| {
            if (child != s and child.root == s and child.subsurface != null and child.visual.buffer != null and child.visual.buffer.*.image != null)
                try colors.append(a, surfaceColor(child, false));
        }
        const seat = self.scene.seat;
        // The native control band is a separate applied scene attachment.
        // Report actual painted geometry, including its entire occupied rim,
        // rather than guessing from the current theme or pending configure.
        const frame = @import("native_band.zig").displayedFrame(s);
        const frame_depth = if (frame) |f| f.depth else 0;
        return .{ .ok = .{ .window_debug = .{
            .id = id,
            .title = row_data.title,
            .app_id = row_data.app_id,
            .pid = row_data.pid,
            .client_box = client_box,
            .chrome_box = if (frame) |f| rect(f.box) else client_box,
            .titlebar_height = frame_depth,
            .footer_height = frame_depth,
            .frame_border = frame_depth,
            .frame_radius = 0,
            .decoration_mode = if (frame != null) "server" else "client",
            .minimized = s.minimized,
            .maximized = s.maximized,
            .fullscreen = s.fullscreen,
            .is_resizing = seat != null and (seat.*.grab.target == s or seat.*.grab.peer == s) and seat.*.grab.edges != 0,
            .zoom_percent = row_data.zoom_percent,
            .source_box = .{ .x = crop.x, .y = crop.y, .width = crop.width, .height = crop.height },
            .buffer_width = c.pixman_image_get_width(image),
            .buffer_height = c.pixman_image_get_height(image),
            .buffer_scale = @floatFromInt(s.committed_buffer_scale),
            .buffer_transform = @tagName(std.enums.fromInt(@import("config").output_transform.Transform, node.*.transform) orelse return error.InvalidTransform),
            .configure_serial = s.debug_configure_serial,
            .ack_serial = s.debug_applied_ack_serial,
            .outputs = names.items,
            .edge_sample = "none",
            .surface_colors = colors.items,
        } } };
    }
    return .{ .err = try std.fmt.allocPrint(a, "UnknownWindow: {d}", .{id}) };
}
