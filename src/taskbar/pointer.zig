//! Taskbar pointer: hit testing, hover, press and wheel.

const std = @import("std");
const wlr = @import("wlroots");
const taskbar_items = @import("config").taskbar_items;
const tray_count = Taskbar.tray_count;
const Taskbar = @import("../Taskbar.zig");
const Toplevel = @import("../Toplevel.zig");
const anim = @import("ui").anim;
const battery = @import("../taskbar/battery.zig");
const start_button = @import("../taskbar/start_button.zig");
const Output = @import("../Output.zig");
const chip_button = @import("../taskbar/chip_button.zig");
const ButtonRect = @import("ui").widgets.button.Rect;
const nowMs = Taskbar.nowMs;
const paint_start = Taskbar.paint_start;
const paint_chips = Taskbar.paint_chips;
const paint_tray = Taskbar.paint_tray;
const paint_hover = Taskbar.paint_hover;
const paint_press = Taskbar.paint_press;
const paint_capture = Taskbar.paint_capture;
const press_scale = Taskbar.press_scale;
const volume_scroll_step = Taskbar.volume_scroll_step;
const TrayKind = Taskbar.TrayKind;
const Target = Taskbar.Target;
const battery_width = Taskbar.battery_width;
const trayHit = Taskbar.trayHit;
const buttonSize = Taskbar.buttonSize;
const targetEql = Taskbar.targetEql;
const markPaintCauseFromTarget = Taskbar.markPaintCauseFromTarget;
const trayItem = Taskbar.trayItem;

const source_scroll_step: f32 = 60;
pub const drag_threshold: f64 = 6;

/// Whether pointer movement from the initial press is large enough to drag.
pub fn dragThresholdCrossed(press_x: f64, press_y: f64, x: f64, y: f64) bool {
    const dx = x - press_x;
    const dy = y - press_y;
    return dx * dx + dy * dy >= drag_threshold * drag_threshold;
}

/// A visible chip's horizontal bounds, used to calculate a drag insertion slot.
pub const ChipSlot = struct {
    id: u64,
    x: f64,
    width: f64,
};

pub const InsertionTarget = struct {
    neighbor_id: u64,
    before: bool,
};

/// Find the next taskbar chip in display order, wrapping at either end.
pub fn nextFocusChipIndex(count: usize, current: ?usize, forward: bool) ?usize {
    if (count == 0) return null;
    const index = current orelse return if (forward) 0 else count - 1;
    if (index >= count) return if (forward) 0 else count - 1;
    if (forward) return (index + 1) % count;
    return if (index == 0) count - 1 else index - 1;
}

/// Scroll through taskbar windows in their displayed order.
/// Scrolling workspaces use chip order rather than the focus/raise stack.
/// Other desktop modes retain their existing focus-cycle behavior.
pub fn scrollFocus(bar: *Taskbar, steps: i32) bool {
    if (steps == 0) return true;
    const output = Output.fromWlr(bar.wlr_output) orelse return false;
    const server = bar.server;
    const scrolling = @import("../scroll_tiling.zig");
    if (!scrolling.scrolling(server, output.workspace_id)) return false;
    if (bar.chips.items.len == 0) return true;

    const focused = @import("../ipc/handlers.zig").findFocusedToplevel(server);
    var index: ?usize = null;
    if (focused) |top| {
        for (bar.chips.items, 0..) |chip, i| {
            if (chip.toplevel == top) {
                index = i;
                break;
            }
        }
    }

    const forward = steps > 0;
    var remaining: u32 = @intCast(@abs(steps));
    while (remaining > 0) : (remaining -= 1) {
        index = nextFocusChipIndex(bar.chips.items.len, index, forward);
        const top = bar.chips.items[index.?].toplevel;
        if (top.minimized) {
            top.restore();
        } else {
            server.world.focus(top);
        }
        server.world.navigateTo(top, output);
    }
    return true;
}

/// Find the visible chip immediately after the dragged chip's insertion
/// point. The dragged chip itself is excluded from the slot calculation.
pub fn insertionTarget(chips: []const ChipSlot, dragged_id: u64, x: f64) ?InsertionTarget {
    var last_id: ?u64 = null;
    for (chips) |chip| {
        if (chip.id == dragged_id) continue;
        last_id = chip.id;
        if (x < chip.x + chip.width / 2) {
            return .{ .neighbor_id = chip.id, .before = true };
        }
    }
    const id = last_id orelse return null;
    return .{ .neighbor_id = id, .before = false };
}

/// Move a dragged chip to the slot currently indicated by the pointer.
pub fn dragMove(bar: *Taskbar, dragged_id: u64, x: f64) bool {
    const scrolling = @import("../scroll_tiling.zig");
    const tiling = @import("../auto_tiling.zig");
    const gpa = @import("../main.zig").gpa;
    const strip_id: ?u8 = if (Output.fromWlr(bar.wlr_output)) |out|
        if (scrolling.scrolling(bar.server, out.workspace_id)) out.workspace_id else null
    else
        null;
    const manager = &bar.server.world.workspaces.tiler;
    const strip = if (strip_id) |id| blk: {
        if (manager.idle != null) manager.flushNow(bar.server);
        break :blk &manager.strips[id - 1];
    } else null;
    const top = bar.server.findToplevelById(dragged_id) orelse return false;
    const strip_drag = if (strip) |found| found.contains(tiling.key(top)) else false;

    const now_ms = nowMs();
    var slots: std.ArrayList(ChipSlot) = .empty;
    defer slots.deinit(gpa);
    var strip_order: std.ArrayList(u64) = .empty;
    defer strip_order.deinit(gpa);
    for (bar.chips.items) |chip| {
        const on_strip = if (strip) |found| found.contains(tiling.key(chip.toplevel)) else false;
        if (on_strip != strip_drag) continue;
        if (strip_drag) strip_order.append(gpa, chip.toplevel.id) catch return false;
        slots.append(gpa, .{
            .id = chip.toplevel.id,
            .x = chip.renderX(now_ms),
            .width = if (bar.position.vertical()) @floatFromInt(Taskbar.chipSize()) else chip.width,
        }) catch return false;
    }

    const order = if (strip_drag) strip_order.items else bar.chip_order.items;
    const from = Taskbar.chipOrderIndex(order, dragged_id) orelse return false;
    const pointer_axis = if (bar.position.vertical()) blk: {
        const area = bar.itemLocalBox(.windows) orelse return false;
        break :blk std.math.clamp(x, @as(f64, @floatFromInt(area.y)), @as(f64, @floatFromInt(area.y + area.height - 1)));
    } else x;
    const target = insertionTarget(slots.items, dragged_id, pointer_axis) orelse return false;
    const neighbor_index = Taskbar.chipOrderIndex(order, target.neighbor_id) orelse return false;
    const insertion_index = neighbor_index + @intFromBool(!target.before);
    const to = if (from < insertion_index) insertion_index - 1 else insertion_index;
    if (!Taskbar.moveChipOrder(order, from, to)) return false;
    if (strip_drag) scrolling.reorderFromTaskbar(bar.server, strip_id.?, order);
    _ = bar.reconcile(now_ms);
    bar.server.scheduleFrames();
    bar.wlr_output.scheduleFrame();
    return true;
}

pub fn hitTest(bar: *Taskbar, sx: f64, sy: f64) Target {
    if (bar.position.vertical()) return hitVertical(bar, sx, sy);
    const height = bar.box.height;
    if (sy < 0 or sy >= @as(f64, @floatFromInt(height))) return .none;
    if (bar.itemShown(.clock) and sx >= bar.clockX() and sx < bar.clockX() + bar.clockColumnWidth()) return .clock;
    if (bar.itemShown(.battery) and sx >= bar.batteryX() and sx < bar.batteryX() + battery_width) return .battery;
    if (bar.itemShown(.start) and start_button.hitTest(sx, sy, height, bar.startX(), buttonSize())) return .start_button;
    const now_ms = nowMs();
    for (bar.chips.items) |chip| {
        const x = chip.renderX(now_ms);
        if (sx >= x and sx < x + @as(f64, chip.width)) return .{ .chip = chip.toplevel };
    }
    const positions = bar.trayPositions();
    const ty: f64 = @floatFromInt(@divTrunc(height - trayHit(), 2));
    if (sy >= ty and sy < ty + @as(f64, @floatFromInt(trayHit()))) {
        if (bar.capturing()) {
            const capture_x = bar.captureX();
            const capture_width: f64 = @floatFromInt(bar.captureWidth());
            if (sx >= capture_x and sx < capture_x + capture_width) return captureHit(bar, sx, sy);
        }
        for (positions, 0..) |tx, i| {
            if (!bar.itemShown(trayItem(i))) continue;
            if (sx >= tx and sx < tx + @as(f64, @floatFromInt(trayHit()))) return .{ .tray = i };
        }
    }
    return .none;
}

fn inBox(area: wlr.Box, sx: f64, sy: f64) bool {
    return sx >= @as(f64, @floatFromInt(area.x)) and sx < @as(f64, @floatFromInt(area.x + area.width)) and
        sy >= @as(f64, @floatFromInt(area.y)) and sy < @as(f64, @floatFromInt(area.y + area.height));
}

fn captureHit(bar: *Taskbar, sx: f64, sy: f64) Target {
    const x = sx + @as(f64, @floatFromInt(bar.box.x));
    const y = sy + @as(f64, @floatFromInt(bar.box.y));
    if (bar.captureCompletionBoxes()) |controls| {
        if (inBox(controls.folder, x, y)) return .capture_folder;
        if (inBox(controls.dismiss, x, y)) return .capture_dismiss;
        return .none;
    }
    if (bar.captureIndicatorBox()) |box| if (inBox(box, x, y)) return .capture_indicator;
    return .none;
}

fn hitVertical(bar: *Taskbar, sx: f64, sy: f64) Target {
    for ([_]taskbar_items.Item{ .clock, .battery, .start, .capture }) |item| {
        const area = bar.itemLocalBox(item) orelse continue;
        if (!inBox(area, sx, sy)) continue;
        return switch (item) {
            .clock => .clock,
            .battery => .battery,
            .start => .start_button,
            .capture => captureHit(bar, sx, sy),
            else => unreachable,
        };
    }
    for (0..tray_count) |index| {
        if (bar.itemLocalBox(trayItem(index))) |area| if (inBox(area, sx, sy)) return .{ .tray = index };
    }
    const now_ms = nowMs();
    for (bar.chips.items) |*chip| {
        if (bar.chipVisible(chip, now_ms) and inBox(bar.chipLocalBox(chip, now_ms), sx, sy)) return .{ .chip = chip.toplevel };
    }
    return .none;
}

pub fn pointerMotion(bar: *Taskbar, sx: f64, sy: f64) void {
    const now_ms = nowMs();
    const inside = sx >= 0 and sy >= 0 and sx < @as(f64, @floatFromInt(bar.box.width)) and sy < @as(f64, @floatFromInt(bar.box.height));
    bar.pointer = if (inside) @as([2]f32, .{ @floatCast(sx), @floatCast(sy) }) else null;
    // The glow follows the pointer inside a chip too, but only the hover
    // target's changes below touch hover curves or the peek target.
    const glow_moved = syncProximity(bar, now_ms);
    const target = bar.hitTest(sx, sy);
    @import("capture_tip.zig").sync(bar, target);
    if (targetEql(target, bar.hover_target)) {
        if (glow_moved) {
            bar.markDirty(paint_chips | paint_hover);
            bar.wlr_output.scheduleFrame();
        }
        return;
    }
    const old = markPaintCauseFromTarget(bar.hover_target);
    bar.setHover(bar.hover_target, 0, now_ms);
    bar.setHover(target, 1, now_ms);
    const next = markPaintCauseFromTarget(target);
    bar.hover_target = target;
    @import("preview.zig").hoverChanged(bar, target);
    _ = bar.server.world.peekTarget();
    bar.server.scheduleFrames();
    bar.markDirty(old | next | paint_hover);
    bar.wlr_output.scheduleFrame();
}

/// Brings every chip's proximity sample up to date with `bar.pointer` and the
/// chips' current places, marking the chips whose glow changed dirty. True
/// when any did. Samples snap to device pixels (`chip_button.sampleProximity`),
/// so motion that cannot move the glow repaints nothing, and chips out of the
/// glow's reach keep the same inactive sample.
pub fn syncProximity(bar: *Taskbar, now_ms: i64) bool {
    const tokens = @import("ui").theme.global;
    const scale = bar.wlr_output.scale;
    const bar_box: ButtonRect = .{ .x = 0, .y = 0, .w = @floatFromInt(bar.box.width), .h = @floatFromInt(bar.box.height) };
    var changed = false;
    for (bar.chips.items) |*chip| {
        const area = bar.chipLocalBox(chip, now_ms);
        const sample: chip_button.Proximity = if (bar.pointer != null and bar.chipVisible(chip, now_ms)) chip_button.sampleProximity(.{
            .x = if (bar.position.vertical()) @floatFromInt(area.x) else chip.renderX(now_ms),
            .y = @floatFromInt(area.y),
            .w = chip.width,
            .h = @floatFromInt(Taskbar.chipSize()),
        }, bar_box, bar.pointer.?[0], bar.pointer.?[1], scale, tokens) else .none;
        if (std.meta.eql(sample, chip.proximity)) continue;
        chip.proximity = sample;
        chip.dirty = true;
        changed = true;
    }
    return changed;
}

pub fn pointerLeave(bar: *Taskbar) void {
    bar.pointerMotion(-1, -1);
}

pub fn setHover(bar: *Taskbar, target: Target, to: f32, now_ms: i64) void {
    switch (target) {
        .none, .clock, .battery => {},
        .start_button => {
            bar.start.hover.retargetTo(now_ms, to, anim.curveFor(.taskbar_hover));
            bar.start_dirty = true;
        },
        .chip => |toplevel| {
            for (bar.chips.items) |*chip| {
                if (chip.toplevel == toplevel) {
                    chip.hover.retargetTo(now_ms, to, anim.curveFor(.taskbar_hover));
                    chip.dirty = true;
                    break;
                }
            }
        },
        .tray => |i| {
            bar.tray[i].hover.retargetTo(now_ms, to, anim.curveFor(.taskbar_hover));
            bar.tray_dirty[i] = true;
        },
        .capture_indicator, .capture_folder => {
            bar.capture_hover.retargetTo(now_ms, to, anim.curveFor(.taskbar_hover));
            bar.capture_dirty = true;
        },
        .capture_dismiss => {
            bar.capture_dismiss_hover.retargetTo(now_ms, to, anim.curveFor(.taskbar_hover));
            bar.capture_dirty = true;
        },
    }
}

fn pressChip(bar: *Taskbar, toplevel: *Toplevel) void {
    const now_ms = nowMs();
    bar.markDirty(paint_chips | paint_press);
    for (bar.chips.items) |*chip| {
        if (chip.toplevel == toplevel) {
            chip.dirty = true;
            chip.press.pulseTo(now_ms, press_scale, 1, anim.curveFor(.taskbar_press));
            break;
        }
    }
    if (Output.fromWlr(bar.wlr_output)) |output| {
        const world = &bar.server.world;
        const focused = @import("../ipc/handlers.zig").findFocusedToplevel(bar.server) == toplevel;
        if (!toplevel.minimized and focused and world.isWindowVisible(toplevel, output, .fully_visible)) {
            toplevel.minimize();
        } else {
            if (toplevel.minimized) toplevel.restore() else world.focus(toplevel);
            world.navigateFromTaskbar(toplevel, output);
        }
    }
}

/// Complete a deferred chip click by stable window ID.
pub fn pointerPressChip(bar: *Taskbar, window_id: u64) void {
    for (bar.chips.items) |chip| {
        if (chip.toplevel.id == window_id) {
            pressChip(bar, chip.toplevel);
            bar.wlr_output.scheduleFrame();
            return;
        }
    }
}

// Non-chip taskbar actions still act immediately on press.
pub fn pointerPress(bar: *Taskbar, sx: f64, sy: f64) void {
    @import("capture_tip.zig").clear(bar);
    const now_ms = nowMs();
    var did_mutate = false;
    switch (bar.hitTest(sx, sy)) {
        .none => {},
        .clock => if (Output.fromWlr(bar.wlr_output)) |output| output.toggleCalendar(),
        .battery => if (Output.fromWlr(bar.wlr_output)) |output| output.toggleBattery(),
        .start_button => {
            bar.markDirty(paint_start | paint_press);
            bar.start_dirty = true;
            did_mutate = true;
            if (Output.fromWlr(bar.wlr_output)) |output| output.toggleStartMenu();
        },
        .chip => |toplevel| {
            did_mutate = true;
            pressChip(bar, toplevel);
        },
        .tray => |i| {
            bar.markDirty(paint_tray | paint_press);
            bar.tray_dirty[i] = true;
            did_mutate = true;
            bar.tray[i].press.pulseTo(now_ms, press_scale, 1, anim.curveFor(.taskbar_press));
            if (@as(TrayKind, @fromBackingInt(@intCast(i))) == .wifi) {
                if (Output.fromWlr(bar.wlr_output)) |out| out.toggleWifi();
            }
            if (@as(TrayKind, @fromBackingInt(@intCast(i))) == .wired) {
                if (Output.fromWlr(bar.wlr_output)) |out| out.openNetworkSettings();
            }
            if (@as(TrayKind, @fromBackingInt(@intCast(i))) == .input_source) {
                const x = bar.box.x + @as(i32, @intFromFloat(@round(bar.trayPositions()[i])));
                bar.server.input.window_menu.openSources(bar, x);
            }
            if (@as(TrayKind, @fromBackingInt(@intCast(i))) == .power) {
                if (Output.fromWlr(bar.wlr_output)) |out| out.openPowerMenu();
            }
            if (@as(TrayKind, @fromBackingInt(@intCast(i))) == .transfers) {
                if (Output.fromWlr(bar.wlr_output)) |out| out.toggleTransfers();
            }
            if (@as(TrayKind, @fromBackingInt(@intCast(i))) == .notifications) {
                if (Output.fromWlr(bar.wlr_output)) |out| out.toggleNotifications();
            }
            if (@as(TrayKind, @fromBackingInt(@intCast(i))) == .desktop_mode) {
                const mode = @import("../config_runtime/workspace_controls.zig").toggleTarget(bar.server);
                @import("../effects/desktop_cube.zig").choose(bar.server, mode);
            }
            if (@as(TrayKind, @fromBackingInt(@intCast(i))) == .volume) {
                if (Output.fromWlr(bar.wlr_output)) |out| @import("../volume_popup.zig").toggle(out);
            }
        },
        .capture_folder => {
            bar.markDirty(paint_capture | paint_press);
            bar.capture_dirty = true;
            did_mutate = true;
            bar.capture_press.pulseTo(now_ms, press_scale, 1, anim.curveFor(.taskbar_press));
            @import("../capture/folders.zig").open(bar.server);
        },
        .capture_dismiss => {
            @import("../capture/folders.zig").dismiss(bar.server);
            did_mutate = true;
        },
        .capture_indicator => {
            if (bar.server.recording.saving()) return;
            bar.markDirty(paint_capture | paint_press);
            bar.capture_dirty = true;
            did_mutate = true;
            bar.capture_press.pulseTo(now_ms, press_scale, 1, anim.curveFor(.taskbar_press));
            if (bar.server.recording.child != null) {
                bar.server.recording.stop();
            } else if (bar.server.capture_mgr) |capture_mgr| capture_mgr.stopAll();
        },
    }
    if (did_mutate) bar.wlr_output.scheduleFrame();
}

/// Handle scrolling over volume and input-source tray items. Returns true
/// when the tray item consumes the scroll; false lets the caller handle it.
/// Volume changes by ±`volume_scroll_step` per tick; input sources cycle per
/// notch (a touchpad steps every `source_scroll_step` px).
pub fn scrollVolume(bar: *Taskbar, sx: f64, sy: f64, delta_px: f32, notch: bool) bool {
    const idx = switch (bar.hitTest(sx, sy)) {
        .tray => |i| i,
        else => return false,
    };
    if (@as(TrayKind, @fromBackingInt(@intCast(idx))) == .input_source) {
        const sources = bar.server.input_sources orelse return true;
        if (notch) {
            if (delta_px != 0) sources.cycle(delta_px > 0);
            return true;
        }
        bar.source_scroll += delta_px;
        while (@abs(bar.source_scroll) >= source_scroll_step) {
            sources.cycle(bar.source_scroll > 0);
            bar.source_scroll -= std.math.copysign(source_scroll_step, bar.source_scroll);
        }
        return true;
    }
    if (@as(TrayKind, @fromBackingInt(@intCast(idx))) != .volume) return false;
    const mgr = bar.server.audio orelse return true;
    // Natural convention: scrolling up (negative delta) raises volume.
    const direction: f32 = if (delta_px < 0) 1 else -1;
    mgr.setMasterVolume(std.math.clamp(mgr.getMasterVolume() + direction * volume_scroll_step, 0, 1));
    @import("../audio/sounds.zig").emit(bar.server, "audio-volume-change");
    bar.tray_dirty[@backingInt(TrayKind.volume)] = true;
    bar.markDirty(paint_tray);
    bar.wlr_output.scheduleFrame();
    return true;
}
