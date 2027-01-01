//! Tooltips for the symbolic buttons (capture, Show Desktop); the target and its bounds are
//! revalidated when the delay expires, including completion layout changes.
const std = @import("std");
const wlr = @import("wlroots");
const i18n = @import("i18n");
const Taskbar = @import("../Taskbar.zig");
const Tooltip = @import("../ui_tooltip.zig");
const Target = Taskbar.Target;

const Info = struct { label: []const u8, anchor: wlr.Box };

fn info(bar: *Taskbar, target: Target) ?Info {
    if (bar.parked or bar.fullscreen_hidden or bar.server.locker != null or bar.server.polkit_dialog != null or
        bar.server.screenshot_selector.output != null) return null;
    var result: Info = switch (target) {
        .capture_indicator => .{
            .label = if (bar.server.recording.saving()) i18n.tr("Saving recording") else if (bar.server.recording.elapsed_seconds != null) i18n.tr("Stop recording") else i18n.tr("Stop sharing"),
            .anchor = bar.captureIndicatorBox() orelse return null,
        },
        .capture_folder => .{ .label = @import("../capture/folders.zig").openLabel(bar.server), .anchor = (bar.captureCompletionBoxes() orelse return null).folder },
        .capture_dismiss => .{ .label = i18n.tr("Close"), .anchor = (bar.captureCompletionBoxes() orelse return null).dismiss },
        .show_desktop => .{ .label = if (@import("../show_desktop.zig").active(bar.server)) i18n.tr("Show windows") else i18n.tr("Show desktop"), .anchor = area: {
            var area = @import("pointer.zig").lipBox(bar);
            area.x += bar.box.x;
            area.y += bar.box.y;
            break :area area;
        } },
        else => return null,
    };
    if (bar.position.vertical()) {
        result.anchor.x = bar.box.x;
        result.anchor.width = bar.box.width;
    } else {
        result.anchor.y = bar.box.y;
        result.anchor.height = bar.box.height;
    }
    return result;
}

pub fn clear(bar: *Taskbar) void {
    if (bar.capture_tip_target == .none and bar.capture_tip.box == null) return;
    bar.capture_tip_target = .none;
    bar.capture_tip_anchor = null;
    bar.capture_tip_label = null;
    if (bar.capture_tip.hide()) bar.wlr_output.scheduleFrame();
}

pub fn sync(bar: *Taskbar, target: Target) void {
    const current = info(bar, target) orelse {
        clear(bar);
        return;
    };
    if (Taskbar.targetEql(target, bar.capture_tip_target) and
        std.meta.eql(bar.capture_tip_anchor, @as(?wlr.Box, current.anchor)) and
        std.mem.eql(u8, bar.capture_tip_label orelse "", current.label)) return;
    clear(bar);
    bar.capture_tip_target = target;
    bar.capture_tip_anchor = current.anchor;
    bar.capture_tip_label = current.label;
    bar.capture_tip.arm(bar.server.wl_server.getEventLoop(), bar, expired);
}

fn expired(owner: *anyopaque) void {
    const bar: *Taskbar = @ptrCast(@alignCast(owner));
    const xy = bar.pointer orelse return;
    const target = bar.hitTest(xy[0], xy[1]);
    if (!Taskbar.targetEql(target, bar.capture_tip_target)) return;
    const current = info(bar, target) orelse return;
    if (!std.mem.eql(u8, bar.capture_tip_label orelse "", current.label)) return;
    const side: Tooltip.Side = switch (bar.position) {
        .top => .bottom,
        .bottom => .top,
        .left => .right,
        .right => .left,
    };
    var bounds: wlr.Box = undefined;
    bar.server.output_layout.getBox(bar.wlr_output, &bounds);
    bar.capture_tip.show(current.label, current.anchor, bounds, side, bar.box.x, bar.box.y, bar.wlr_output.scale) catch return;
    if (bar.capture_tip.box != null) bar.wlr_output.scheduleFrame();
}
