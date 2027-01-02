//! Input hover state: border glow, taskbar and toast hover.

const std = @import("std");
const Input = @import("../Input.zig");
const Taskbar = @import("../Taskbar.zig");
const Toplevel = @import("../Toplevel.zig");
const chrome = @import("../chrome.zig");
const resize = @import("../resize.zig");
const scene_data = @import("../scene_data.zig");
const BandSlot = @import("ui").window_chrome.Slot;

/// The picked Border control owns the glow even when another window has
/// keyboard focus. Away from the control band, keep the usual focus glow.
pub fn updateBorderGlow(input: *Input, hit: scene_data.Hit) void {
    const picked_top: ?*Toplevel = switch (hit) {
        .chrome => |picked| picked.toplevel,
        .surface => |picked| picked.toplevel,
        else => null,
    };
    if (picked_top) |top| {
        if (trySeamGlow(input, top)) return;
    }
    if (chrome.border_controls and hit == .chrome) {
        const picked = hit.chrome;
        const chrome_hit = picked.toplevel.chromeHitAt(picked.sx, picked.sy);
        if (chrome_hit == .band) {
            input.setBorderGlowTarget(picked.toplevel);
            return;
        }
    }
    var target: ?*Toplevel = null;
    if (@import("../config_runtime/actions.zig").focusedToplevel(input.server)) |top| {
        const clear = switch (hit) {
            .none, .layer, .desktop => true,
            .chrome => |h| h.toplevel == top,
            .surface => |h| h.toplevel == top,
            else => false,
        };
        if (clear) target = top;
    }
    input.setBorderGlowTarget(target);
}

/// A compositor grab owns the pointer even outside the window's current box.
/// Refresh again when chrome applies a size: client replies can follow motion.
pub fn updateGrabBorderGlow(input: *Input) void {
    if (input.cursor_mode != .move and input.cursor_mode != .resize) return;
    if (input.tiling_grab) |grab| {
        if (grab.isSeam()) if (input.grabbed_toplevel) |top| {
            if (trySeamGlow(input, top)) return;
        };
    }
    input.setBorderGlowTarget(input.grabbed_toplevel);
}

fn trySeamGlow(input: *Input, top: *Toplevel) bool {
    const tokens = @import("ui").theme.global;
    const scrolling = @import("../scroll_tiling.zig");
    if (!chrome.border_controls or !tokens.border_glow_enabled or top.workspace_id == 0 or
        top.auto_target == null or !scrolling.isMember(top)) return false;
    const strip = &input.server.world.workspaces.tiler.strips[top.workspace_id - 1];
    const point = @import("../world/panorama.zig").worldFor(top, input.cursor.x, input.cursor.y);
    const reach: u32 = @intFromFloat(@max(0, tokens.border_glow_reach * top.chromeDensity()));
    const pair = @import("../scroll_resize_seam.zig").pickNear(strip, @import("../toplevel/resize_seam_visual.zig").Shapes{ .server = input.server, .workspace = top.workspace_id }, @import("../auto_tiling.zig").key(top), @intFromFloat(@floor(point.x)), @intFromFloat(@floor(point.y)), reach) orelse return false;
    const first = scrolling.windowFor(input.server, top.workspace_id, pair.first) orelse return false;
    const second = scrolling.windowFor(input.server, top.workspace_id, pair.second) orelse return false;
    const workspaces = @import("../workspaces.zig");
    if (!workspaces.visible(first) or !workspaces.visible(second)) return false;
    setBorderGlowPair(input, first, second);
    return true;
}

pub fn setBorderGlowTarget(input: *Input, target: ?*Toplevel) void {
    setBorderGlowPair(input, target, null);
}

pub fn setBorderGlowPair(input: *Input, first: ?*Toplevel, second: ?*Toplevel) void {
    for ([_]?*Toplevel{ input.glow_toplevel, input.glow_peer }) |old| {
        if (old) |previous| {
            if (previous != first and previous != second) previous.setGlow(null);
        }
    }
    input.glow_toplevel = first;
    input.glow_peer = second;
    if (first) |top| top.setGlow(top.glowProbe(input.cursor.x, input.cursor.y));
    if (second) |top| top.setGlow(top.glowProbe(input.cursor.x, input.cursor.y));
}

pub fn setHover(input: *Input, toplevel: ?*Toplevel, control: ?chrome.ControlKind) void {
    setHoverWithBand(input, toplevel, control, null);
}

pub fn setBandHover(input: *Input, toplevel: *Toplevel, slot: BandSlot) void {
    setHoverWithBand(input, toplevel, null, slot);
}

fn setHoverWithBand(input: *Input, toplevel: ?*Toplevel, control: ?chrome.ControlKind, band_slot: ?BandSlot) void {
    if (input.hovered_toplevel) |previous| {
        if (previous != toplevel) previous.applyHover(false, null);
    }
    input.hovered_toplevel = toplevel;
    if (toplevel) |hovered| {
        hovered.applyHover(true, control);
        // Client content can still be in the same hovered window without
        // pointing at its border controls.
        hovered.setBandHover(band_slot);
    }
}

pub fn clearTaskbarHover(input: *Input) void {
    if (input.hovered_taskbar) |previous| {
        previous.pointerLeave();
        input.hovered_taskbar = null;
    }
}

pub fn clearToastHover(input: *Input) void {
    if (input.hovered_toast) |previous| {
        previous.pointerLeave();
        previous.setHovered(false, @import("../Taskbar.zig").nowMs());
        input.hovered_toast = null;
    }
}

pub fn setToastHover(input: *Input, toast: *@import("../notifications/toast.zig").Toast) void {
    if (input.hovered_toast == toast) return;
    input.clearToastHover();
    input.hovered_toast = toast;
    toast.setHovered(true, @import("../Taskbar.zig").nowMs());
}
