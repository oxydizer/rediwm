//! Toplevel chrome metrics: decoration, titlebar, border and frame boxes.

const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const col = @import("../color.zig");
const chrome = @import("../chrome.zig");
const geometry = @import("../geometry.zig");
const xdg = @import("../xdg.zig");

/// Explicit window rules take precedence. RediWM clients negotiate their
/// own frames even when the user forces a mode for other applications.
pub fn decorationPolicy(toplevel: *const Toplevel) @import("config").window_rules.DecorationMode {
    const explicit = toplevel.live_rules.decorations;
    const policy = toplevel.server.config.compositor.other_app_chrome;
    const rediwm_xdg = explicit == null and policy != .automatic and toplevel.backend == .xdg and std.mem.startsWith(u8, toplevel.appId(), "rediwm-");
    return @import("config").window_rules.decorationPolicy(explicit, policy, rediwm_xdg);
}

/// The client's preference before window rules or the global override.
pub fn requestsServerDecorations(top: *const Toplevel) bool {
    return switch (top.backend) {
        .xdg => if (top.decoration) |decoration|
            decoration.decoration.requested_mode == .server_side
        else if (top.kde_decoration) |decoration|
            decoration.requested == .server
        else
            false,
        .xwayland => |*adapter| blk: {
            const hints = adapter.xsurface.decorations;
            break :blk !(hints.no_title and hints.no_border);
        },
        .placeholder => true,
    };
}

/// Only committed negotiation may change the frame, so the client and
/// compositor switch decorations with the same surface update. A fullscreen
/// window never draws our titlebar/border/footer regardless of the
/// negotiated mode — same as every other compositor, the whole point of
/// fullscreen is an edge-to-edge client surface with no window-manager
/// chrome eating into it.
pub fn hasServerDecorations(toplevel: *const Toplevel) bool {
    return !toplevel.isFullscreen() and toplevel.hasWindowedDecorations();
}

pub fn hasWindowedDecorations(toplevel: *const Toplevel) bool {
    if (toplevel.backend_gone or !windowChromeEnabled(toplevel)) return false;
    return switch (toplevel.backend) {
        .xdg => blk: {
            // KDE defines using both protocols as undefined; prefer XDG
            // and its configure/ack synchronization when available.
            if (toplevel.decoration) |decoration| {
                break :blk @import("config").window_rules.xdgServerDecorations(.auto, decoration.decoration.current.mode == .server_side);
            }
            if (toplevel.kde_decoration) |decoration| break :blk @import("config").window_rules.xdgServerDecorations(.auto, decoration.current == .server);
            // No protocol to negotiate with. Only an explicit override adds a frame.
            break :blk @import("config").window_rules.xdgServerDecorations(toplevel.decorationPolicy(), null);
        },
        .xwayland => |*adapter| adapter.serverDecorations(),
        .placeholder => true,
    };
}

/// A borderless workspace changes frame geometry without renegotiating
/// client-side decorations, which could put another titlebar in the window.
fn windowChromeEnabled(toplevel: *const Toplevel) bool {
    return @import("config").window_rules.workspaceChromeEnabled(toplevel.server.config.compositor.workspace_window_chrome, toplevel.server.world.workspaces.active);
}

pub fn chromeDensity(toplevel: *const Toplevel) f32 {
    return switch (toplevel.backend) {
        .xwayland => 0.75,
        else => 1,
    };
}

/// A frame forced by the global policy only needs its clickable rim when
/// the app already supplies its own header. Explicit server rules and
/// compositor titlebar tabs keep the full frame.
pub fn borderOnlyChrome(top: *const Toplevel) bool {
    return @import("config").window_rules.borderOnlyChrome(chrome.controlBand(), top.live_rules.decorations, top.decorationPolicy(), top.requestsServerDecorations(), top.hasTabStrip());
}

pub fn titlebarHeight(toplevel: *const Toplevel) i32 {
    return if (toplevel.hasServerDecorations()) toplevel.windowedTitleHeight() else 0;
}

pub fn windowedTitleHeight(top: *const Toplevel) i32 {
    if (borderOnlyChrome(top)) return chrome.frameBorder();
    if (verticalControls() and (!top.hasTabStrip() or top.sideTabs())) {
        if (top.server.config.compositor.titlebar_visibility == .always_visible) return rail_widget.header_height;
        return chrome.frameBorder();
    }
    return top.chromeMetrics().titlebarHeight();
}

pub fn chromeMetrics(toplevel: *const Toplevel) chrome.Metrics {
    // Files shares the standard titlebar with the editor and terminal.
    return .{ .density = toplevel.chromeDensity() };
}

pub fn borderWidth(toplevel: *const Toplevel) i32 {
    return if (toplevel.hasServerDecorations()) chrome.frameBorder() else 0;
}

pub fn hasWorkspaceFocusBorder(toplevel: *const Toplevel) bool {
    return toplevel.server.world.workspaces.active and toplevel.server.config.compositor.workspace_window_chrome and
        toplevel.activated and !toplevel.isFullscreen();
}

pub fn borderColor(toplevel: *const Toplevel) col.Premul {
    return chrome.windowBorderColor(toplevel.last_painted_hover, toplevel.hasWorkspaceFocusBorder());
}

pub fn footerHeight(toplevel: *const Toplevel) i32 {
    if (!toplevel.hasServerDecorations()) return 0;
    return chrome.frameBorder();
}

pub fn frameLocal(toplevel: *const Toplevel, lx: f64, ly: f64) geometry.Vec2 {
    const point = @import("../world/panorama.zig").worldFor(toplevel, lx, ly);
    const lift = toplevel.dragLiftOffset();
    if (toplevel.motion_fx.applied) {
        const frame = &toplevel.frame_tree.node;
        var local = geometry.toLocal(point.x, point.y, frame.x, frame.y);
        const scale = toplevel.worldScale() * toplevel.drag_lift_value;
        local.x /= scale;
        local.y /= scale;
        @import("../projection.zig").motionPoint(frame, &local.x, &local.y, true);
        return local;
    }
    const local = geometry.toLocal(point.x, point.y, toplevel.x + toplevel.rail.dx - lift.x, toplevel.y + toplevel.rail.dy - lift.y);
    const scale = toplevel.worldScale() * toplevel.drag_lift_value;
    return .{ .x = local.x / scale, .y = local.y / scale };
}

pub fn frameWorld(toplevel: *const Toplevel, x: f64, y: f64) geometry.Vec2 {
    const lift = toplevel.dragLiftOffset();
    const scale = toplevel.worldScale() * toplevel.drag_lift_value;
    if (toplevel.motion_fx.applied) {
        const frame = &toplevel.frame_tree.node;
        var point = geometry.Vec2{ .x = x, .y = y };
        @import("../projection.zig").motionPoint(frame, &point.x, &point.y, false);
        return .{
            .x = @as(f64, @floatFromInt(frame.x)) + point.x * scale,
            .y = @as(f64, @floatFromInt(frame.y)) + point.y * scale,
        };
    }
    return .{
        .x = @as(f64, @floatFromInt(toplevel.x + toplevel.rail.dx - lift.x)) + x * scale,
        .y = @as(f64, @floatFromInt(toplevel.y + toplevel.rail.dy - lift.y)) + y * scale,
    };
}

const rail_widget = @import("ui").widgets.title_rail;
const theme = @import("ui").theme;

pub fn verticalChrome(top: *const Toplevel) bool {
    return verticalControls() and top.hasServerDecorations() and !borderOnlyChrome(top);
}

fn verticalControls() bool {
    return !std.mem.eql(u8, theme.global.chrome_position, "top");
}

pub fn sideTabs(top: *const Toplevel) bool {
    const position = theme.global.tab_position;
    return top.hasTabStrip() and (std.mem.eql(u8, position, "side") or
        (verticalControls() and std.mem.eql(u8, position, "follow")));
}

pub fn hasRail(top: *const Toplevel) bool {
    return (verticalControls() or top.sideTabs()) and top.hasServerDecorations() and !borderOnlyChrome(top);
}

pub fn railWidth(top: *const Toplevel) i32 {
    if (borderOnlyChrome(top) or (!verticalControls() and !top.sideTabs())) return 0;
    // The outer frame ring occupies the outside edge of the painted rail.
    const band: i32 = @intFromFloat(@round(rail_widget.compact_width * top.chromeDensity()));
    return @max(1, band - chrome.frameBorder()) + (if (top.sideTabs()) top.rail.extra else 0);
}

pub fn frameInsets(top: *const Toplevel) @import("ui").window_chrome.FrameInsets {
    if (!top.hasServerDecorations()) return .{};
    return @import("ui").window_chrome.FrameInsets.classic(chrome.frameBorder(), top.titlebarHeight(), top.footerHeight(), top.railWidth(), top.verticalChrome() and std.mem.eql(u8, theme.global.chrome_position, "left"));
}

pub fn horizontalFrame(top: *const Toplevel) i32 {
    return frameInsets(top).horizontal();
}

pub fn clientLeft(top: *const Toplevel) i32 {
    return frameInsets(top).left;
}

pub fn railLayout(top: *const Toplevel) rail_widget.Layout {
    const left = std.mem.eql(u8, theme.global.chrome_position, "left");
    const width = @min(top.chrome_width, top.railWidth() + chrome.frameBorder());
    return .{
        .x = if (left) 0 else top.chrome_width - width,
        .y = if (top.verticalChrome()) 0 else top.titlebarHeight(),
        .width = width,
        .height = top.chrome_height,
        .density = top.chromeDensity(),
        .left = left,
        .stack_left = theme.global.stackLeft(),
        .parked = top.rail.parked,
        .separate = !top.verticalChrome(),
        .side_tabs = top.sideTabs(),
        .wide = top.sideTabs() and top.rail.extra >= @as(i32, @intFromFloat(rail_widget.label_threshold * top.chromeDensity())),
        .controls = !chrome.border_controls,
    };
}

pub fn onTitle(top: *const Toplevel, x: f64, y: f64) bool {
    if (!top.hasServerDecorations() or borderOnlyChrome(top)) return false;
    if (top.hasRail() and (top.railLayout().bounds().contains(x, y) or top.rail.flyHit(x, y) != null or top.rail.header.contains(x, y))) return true;
    return y < @as(f64, @floatFromInt(top.titlebarHeight()));
}
