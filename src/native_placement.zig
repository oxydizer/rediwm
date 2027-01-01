//! Where a new native window opens, by Classic's rules in
//! `toplevel/placement.zig`: a rule's position, else beside or centered on
//! its owner, else the cascade. The arithmetic is shared; this adapter picks
//! the output, reads the live frames and moves the scene node.
const std = @import("std");
const c = @import("native_scene");
const model = @import("desktop_model");
const policy = model.initial_placement;
const usableArea = @import("native_output_geometry.zig").usableArea;
const isWindow = @import("native_surface_role.zig").isWindow;
const wl = @import("native_resource.zig");
const Surface = c.struct_surface;
const Server = c.struct_server;
const Head = c.struct_output_head;

/// What a window that opens maximized or fullscreen without a size rule
/// returns to, as in Classic.
const default_restore: policy.Size = .{ .width = 640, .height = 480 };
/// Clients choose their sizes and positions; keep sums of them in range.
const coordinate_limit = 1 << 29;

/// Placement and tiling use the same outer rim as fixed configures.
pub fn frameInsets(surface: *Surface) model.frame_placement.Insets {
    const band = @import("native_band.zig");
    const rim = band.snapshot(surface);
    return insets(band.depth(rim), rim.header);
}

fn insets(depth: i32, header: i32) model.frame_placement.Insets {
    return .{ .horizontal = 2 * depth, .title = depth + header, .footer = depth };
}

fn bounded(value: i32) i32 {
    return std.math.clamp(value, -coordinate_limit, coordinate_limit);
}

/// The size with its frame, no larger than any window can be.
fn framed(frame: model.frame_placement.Insets, width: i32, height: i32) policy.PlacementSizes {
    return policy.placementSizes(.{
        .width = @min(width, c.MAX_SIDE),
        .height = @min(height, c.MAX_SIDE),
    }, frame);
}

/// The output a rule names, else the one under the pointer, else the first.
fn targetHead(server: *Server, rules: *const c.struct_window_open_rules) *Head {
    const heads = server.heads[0..server.head_count];
    const name = std.mem.sliceTo(&rules.output, 0);
    if (name.len != 0) for (heads) |*head| {
        if (std.mem.eql(u8, std.mem.sliceTo(&head.mode.name, 0), name)) return head;
    };
    // The headless scene has no seat.
    if (@hasDecl(c, "seat_init")) if (server.seat) |seat| {
        const x = c.wl_fixed_to_double(seat.*.x);
        const y = c.wl_fixed_to_double(seat.*.y);
        for (heads) |*head| if (c.rediwm_snap_contains(head.box, x, y)) return head;
    };
    return &heads[0];
}

/// First commit: fix the open-time rules, before the first configure carries
/// the state and size they ask for.
pub fn open(surface: *Surface) void {
    const rules = &surface.open_rules;
    rules.* = .{};
    const server: *Server = surface.server;
    const host = server.desktop_input orelse return;
    if (host.*.window_open_rules) |resolve|
        resolve(host.*.context, surface.app_id, surface.title, surface.owner != null, rules);
    if (rules.fullscreen != 0) surface.fullscreen = rules.fullscreen > 0;
    if (rules.maximized != 0) surface.maximized = rules.maximized > 0 and !surface.fullscreen;
    if (server.head_count != 0) {
        const head = targetHead(server, rules);
        surface.visual.primary = @intCast((@intFromPtr(head) - @intFromPtr(&server.heads)) / @sizeOf(Head));
        if (surface.fullscreen and rules.output[0] != 0) surface.fullscreen_head = head;
    }
    // Only the size: `place` gives the position once the client has drawn.
    if (!surface.fullscreen and !surface.maximized)
        surface.restore = .{ .width = @intCast(@min(rules.width, c.MAX_SIDE)), .height = @intCast(@min(rules.height, c.MAX_SIDE)) };
}

fn cascadeCount(new: *const Surface) usize {
    var count: usize = 0;
    var surfaces = wl.Surfaces.init(&new.server.*.surfaces);
    while (surfaces.next()) |surface| {
        if (surface != new and surface.map_id != 0 and isWindow(surface)) count += 1;
    }
    return count;
}

/// The frame's top left corner for a window of `size`, frame included.
fn pick(surface: *Surface, size: policy.Size) policy.Point {
    const server: *Server = surface.server;
    const rules = &surface.open_rules;
    const usable = usableArea(server, targetHead(server, rules));
    if (policy.explicit(usable, size, rules.center, if (rules.has_x) bounded(rules.x) else null, if (rules.has_y) bounded(rules.y) else null)) |at| return at;
    if (surface.owner) |owner| {
        const client = c.window_bounds(owner);
        const frame = frameInsets(owner);
        const corner: policy.Point = .{ .x = bounded(client.x) - @divTrunc(frame.horizontal, 2), .y = bounded(client.y) - frame.title };
        if (!surface.modal) return policy.child(corner);
        const area = c.output_area(owner, false);
        const low = .{ .x = float(area.x), .y = float(area.y) };
        const high = .{ .x = float(area.x) + float(area.width), .y = float(area.y) + float(area.height) };
        return policy.modal(corner, framed(frame, client.width, client.height).outer, size, low, high);
    }
    return policy.cascade(.{ .x = usable.x, .y = usable.y }, cascadeCount(surface));
}

/// First map. A window that opens covered keeps its cover, and returns to
/// where it would have opened.
pub fn place(surface: *Surface) void {
    const server: *Server = surface.server;
    if (server.head_count == 0 or surface.tile != 0) return;
    if (surface.xwindow != null) return placeX11(surface);
    if (surface.owner == null and server.desktop_input == null) return;
    const covered = surface.maximized or surface.fullscreen;
    const rules = &surface.open_rules;
    // A cover's live bounds and fullscreen decoration suppression do not
    // describe the eventual floating client. Only pick takes an outer size.
    const frame = if (covered) blk: {
        const extent = @import("native_band.zig").restoreExtent(surface);
        break :blk insets(extent.depth, extent.header);
    } else frameInsets(surface);
    const client = c.window_bounds(surface);
    const size: policy.Size = if (covered) .{
        .width = if (rules.width != 0) @intCast(@min(rules.width, c.MAX_SIDE)) else default_restore.width,
        .height = if (rules.height != 0) @intCast(@min(rules.height, c.MAX_SIDE)) else default_restore.height,
    } else .{ .width = client.width, .height = client.height };
    const sizes = framed(frame, size.width, size.height);
    const corner = pick(surface, sizes.outer);
    const x = corner.x + @divTrunc(frame.horizontal, 2);
    const y = corner.y + frame.title;
    if (covered) {
        surface.restore = .{ .x = x, .y = y, .width = sizes.client.width, .height = sizes.client.height };
        return;
    }
    surface.restore = .{};
    c.rediwm_node_set_position(&surface.tree.*.node, c.rediwm_node_coordinate(@as(i64, x) - surface.window.geometry.x), c.rediwm_node_coordinate(@as(i64, y) - surface.window.geometry.y));
}

/// An X11 window opens in the place its client has already. With a frame that
/// place is the frame's, as in Classic, and all of it is kept on the display;
/// a window that asked for none is placed like any other. One without a frame
/// is left alone.
fn placeX11(surface: *Surface) void {
    if (comptime !@hasDecl(c, "xwm_move")) return;
    if (!isWindow(surface) or surface.maximized or surface.fullscreen or surface.automatic_box.width != 0) return;
    const frame = frameInsets(surface);
    if (frame.title == 0) return;
    const client = c.window_bounds(surface);
    const outer = framed(frame, client.width, client.height).outer;
    var corner: policy.Point = undefined;
    if (c.xwm_position_asked(surface)) {
        const usable = usableArea(surface.server, &surface.server.*.heads[@min(surface.visual.primary, surface.server.*.head_count - 1)]);
        corner = .{
            .x = std.math.clamp(client.x, usable.x, usable.x + @max(0, usable.width - outer.width)),
            .y = std.math.clamp(client.y, usable.y, usable.y + @max(0, usable.height - outer.height)),
        };
    } else {
        surface.open_rules = .{};
        corner = pick(surface, outer);
    }
    c.window_put(surface, corner.x + @divTrunc(frame.horizontal, 2), corner.y + frame.title);
}

fn float(value: i32) f64 {
    return @floatFromInt(value);
}
