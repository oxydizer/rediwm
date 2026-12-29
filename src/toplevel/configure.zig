//! Toplevel configure handshake with the client and backend identity.

const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const xscale = @import("../xwayland_scale.zig");
const wlr = @import("wlroots");
const chrome = @import("../chrome.zig");
const window_shape = @import("ui").window_shape;
const theme = @import("ui").theme;
const resize = @import("../resize.zig");
const scene_data = @import("../scene_data.zig");
const xdg = @import("../xdg.zig");
const ConfigureWait = Toplevel.ConfigureWait;
const surface = Toplevel.surface;
const nowMs = Toplevel.nowMs;

pub fn setResizing(toplevel: *Toplevel, resizing: bool) void {
    toplevel.wakeCornerAccents();
    switch (toplevel.backend) {
        .xdg => |*adapter| _ = adapter.xdg_toplevel.setResizing(resizing),
        .xwayland, .placeholder => {},
    }
}

pub fn requestSize(toplevel: *Toplevel, width: i32, height: i32) ConfigureWait {
    return switch (toplevel.backend) {
        .xdg => |*adapter| .{ .xdg_serial = adapter.xdg_toplevel.setSize(width, height) },
        .xwayland => |*adapter| blk: {
            const factor = toplevel.surfaceScale();
            adapter.configure(
                xscale.surfacePosition((toplevel.x + toplevel.clientLeft()), factor),
                xscale.surfacePosition((toplevel.y + toplevel.titlebarHeight()), factor),
                xscale.surfaceLength(width, factor),
                xscale.surfaceLength(height, factor),
            );
            break :blk .x11_commit;
        },
        .placeholder => |*placeholder| {
            placeholder.client_width = width;
            placeholder.client_height = height;
            toplevel.syncChrome(true, nowMs()) catch {};
            return .none;
        },
    };
}

pub fn configureCompleted(toplevel: *const Toplevel, wait: ConfigureWait) bool {
    return switch (wait) {
        .none => true,
        .x11_commit => false,
        .xdg_serial => |serial| switch (toplevel.backend) {
            .xdg => |*adapter| adapter.xdg_toplevel.base.current.configure_serial >= serial,
            .xwayland, .placeholder => false,
        },
    };
}

pub fn scheduledSerial(toplevel: *const Toplevel) u32 {
    return switch (toplevel.backend) {
        .xdg => |*adapter| adapter.xdg_toplevel.base.scheduled_serial,
        .xwayland, .placeholder => 0,
    };
}

pub fn ackSerial(toplevel: *const Toplevel) u32 {
    return switch (toplevel.backend) {
        .xdg => |*adapter| adapter.xdg_toplevel.base.current.configure_serial,
        .xwayland, .placeholder => 0,
    };
}

pub fn backendName(toplevel: *const Toplevel) []const u8 {
    return switch (toplevel.backend) {
        .xdg => "xdg",
        .xwayland => "xwayland",
        .placeholder => "placeholder",
    };
}

pub fn x11Class(toplevel: *const Toplevel) ?[]const u8 {
    return switch (toplevel.backend) {
        .xdg, .placeholder => null,
        .xwayland => |*adapter| if (adapter.xsurface.class) |class| std.mem.span(class) else null,
    };
}

pub fn x11Instance(toplevel: *const Toplevel) ?[]const u8 {
    return switch (toplevel.backend) {
        .xdg, .placeholder => null,
        .xwayland => |*adapter| if (adapter.xsurface.instance) |class| std.mem.span(class) else null,
    };
}

/// Resolve the mapped owner live, for both native and X11 transient windows.
pub fn owner(toplevel: *Toplevel) ?*Toplevel {
    return toplevel.parentWindow();
}

fn frameState(toplevel: *const Toplevel) window_shape.FrameState {
    return window_shape.FrameState.fromFlags(toplevel.isMaximized(), toplevel.isFullscreen());
}

/// The theme's radius is the content's; the border round it adds its depth, so
/// both curves have one center. Clint uses the same rule.
pub fn cornerRadius(toplevel: *const Toplevel) f32 {
    const inner = frameState(toplevel).cornerRadius(chrome.frameRadius(), toplevel.chromeDensity());
    const depth = chrome.frameBorder();
    // Before the first layout there is no size to limit the curve.
    if (toplevel.chrome_width <= 0 or toplevel.chrome_height <= 0) return if (inner > 0) inner + @as(f32, @floatFromInt(depth)) else 0;
    return @import("ui").control_band_raster.concentricRadius(toplevel.chrome_width - 2 * depth, toplevel.chrome_height - 2 * depth, depth, inner);
}

/// Classic and native presenters share the frame policy and outline cache.
/// The actual polygon renderer capability remains a presenter decision.
pub fn shapePolygon(toplevel: *const Toplevel, width: i32, height: i32) ?window_shape.Resolved {
    return shape_cache.frame(frameState(toplevel), chrome.polygons, theme.global.window_shape, width, height, toplevel.chromeDensity());
}

var shape_cache: window_shape.FrameOutlineCache = .{};

/// What the window's polygon depends on beyond its size, for memos: the outline's
/// text and the density its px coordinates scale with. 0 without a polygon.
pub fn shapeKey(toplevel: *const Toplevel) u64 {
    return window_shape.frameOutlineKey(theme.global.window_shape, toplevel.chromeDensity());
}

/// How far the titlebar's icon and controls keep in from the left and right of a
/// polygon outline's slanted or cut ends (zero for the rounded rectangle), over the
/// rows they occupy. The titlebar raster, the control hit tests and the tab strip
/// all lay out against the frame less these.
pub fn controlInsets(toplevel: *const Toplevel) window_shape.Insets {
    const polygon = toplevel.shapePolygon(toplevel.chrome_width, toplevel.chrome_height) orelse return .{};
    const metrics = toplevel.chromeMetrics();
    const bar: f64 = @floatFromInt(toplevel.titlebarHeight());
    const band: f64 = @floatFromInt(metrics.length(34));
    var insets = window_shape.rowInsets(polygon, @floatFromInt(toplevel.chrome_width), @max(0, (bar - band) / 2), @min(bar, (bar + band) / 2));
    if (theme.global.chrome_control_offset_y == 0) return insets;
    // The icon stays centered while controls may sit lower under a cut corner.
    const control = chrome.controlRectFor(toplevel.chrome_width, .close, metrics);
    insets.right = window_shape.rowInsets(polygon, @floatFromInt(toplevel.chrome_width), @floatFromInt(control.y), @floatFromInt(control.y + control.h)).right;
    return insets;
}

pub fn ownsSurface(toplevel: *const Toplevel, candidate: *wlr.Surface) bool {
    const owned = surface(toplevel) orelse return false;
    if (owned == candidate) return true;
    return candidate.getRootSurface() == owned;
}

pub fn attachSceneData(toplevel: *Toplevel) void {
    toplevel.frame_data = .{ .role = .{ .toplevel = toplevel } };
    toplevel.chrome_data = .{ .role = .{ .chrome = toplevel } };
    scene_data.SceneData.attach(&toplevel.frame_data, &toplevel.frame_tree.node);
    scene_data.SceneData.attach(&toplevel.chrome_data, &toplevel.shadow_tree.node);
    scene_data.SceneData.attach(&toplevel.chrome_data, &toplevel.shadow_node.node);
    scene_data.SceneData.attach(&toplevel.chrome_data, &toplevel.resize_grab.node);
    scene_data.SceneData.attach(&toplevel.chrome_data, &toplevel.titlebar_buffer.node);
    for (toplevel.frame_fills) |rect| {
        scene_data.SceneData.attach(&toplevel.chrome_data, &rect.node);
    }
    for (toplevel.border_rects) |rect| {
        scene_data.SceneData.attach(&toplevel.chrome_data, &rect.node);
    }
}
