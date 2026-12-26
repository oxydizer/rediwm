//! Taskbar layout: placement on the output, bleed and relayout.

const std = @import("std");
const Taskbar = @import("../Taskbar.zig");
const glass = @import("../glass.zig");
const wlr = @import("wlroots");
const battery = @import("../taskbar/battery.zig");
const taskbar_items = @import("config").taskbar_items;
const shape = @import("../taskbar/shape.zig");
const text = @import("ui").text;
const ui_theme = @import("ui").theme;
const projection = @import("../projection.zig");
const log = std.log.scoped(.taskbar);
const Output = @import("../Output.zig");
const nowMs = Taskbar.nowMs;
const tray_gap = Taskbar.tray_gap;
const clock_gap = Taskbar.clock_gap;
const paint_start = Taskbar.paint_start;
const paint_chips = Taskbar.paint_chips;
const paint_tray = Taskbar.paint_tray;
const paint_clock = Taskbar.paint_clock;
const capture_label = Taskbar.capture_label;
const TrayKind = Taskbar.TrayKind;
const Bleed = Taskbar.Bleed;
const battery_width = Taskbar.battery_width;
const barHeight = Taskbar.barHeight;
const edgeGap = Taskbar.edgeGap;
const barRadius = Taskbar.barRadius;
const hasPolygon = Taskbar.hasPolygon;
const chipGap = Taskbar.chipGap;
const chipSize = Taskbar.chipSize;
const trayHit = Taskbar.trayHit;
const buttonSize = Taskbar.buttonSize;
const startButtonLeft = Taskbar.startButtonLeft;
const rightPad = Taskbar.rightPad;

/// Where the bar belongs on `output_box` under the current theme and edge.
pub fn placement(bar: *Taskbar, output_box: wlr.Box) shape.Placement {
    const position = bar.server.config.compositor.taskbar_position;
    const vertical = position.vertical();
    const thickness: i32 = if (vertical) @intFromFloat(@round(if (bar.server.config.compositor.taskbar_icons_only)
        ui_theme.global.taskbar_icon_width
    else
        ui_theme.global.taskbar_width)) else barHeight();
    const axis_box = if (vertical) shape.transpose(output_box) else output_box;
    const gap = edgeGap();
    const min_length = if (vertical) sideMinLength(bar) else shape.min_width;
    var placed = shape.place(axis_box, .{
        .height = if (vertical) @min(thickness, @max(1, axis_box.height - gap - 1)) else thickness,
        .edge_gap = if (vertical) @min(gap, @max(0, axis_box.height - 2)) else gap,
        .min_length = min_length,
        .length = ui_theme.global.taskbar_length,
        .alignment = bar.server.config.compositor.taskbar_alignment,
        .radius = barRadius(),
        .top = position == .top or position == .left,
    });
    if (vertical) placed.box = shape.transpose(placed.box);
    return placed;
}

/// Fractional scale floors an output's logical size (2560 / 1.5 is 1706), so a
/// flush bar that ends there stops a device pixel short of the panel and
/// shows whatever is under it. It reaches one logical pixel further, where no
/// other output starts just past that edge: the raster would draw on it.
pub fn bleedFor(bar: *Taskbar, output_box: wlr.Box, placed: wlr.Box) Bleed {
    if (!isFlush(bar, output_box, placed)) return .{};
    const out = bar.wlr_output;
    const turned = @backingInt(out.transform) & 1 != 0;
    const scale: f64 = out.scale;
    const device_width: f64 = @floatFromInt(if (turned) out.height else out.width);
    const device_height: f64 = @floatFromInt(if (turned) out.width else out.height);
    var bleed: Bleed = .{};
    if (placed.x + placed.width == output_box.x + output_box.width and device_width > @round(scale * @as(f64, @floatFromInt(output_box.width)))) bleed.x = 1;
    if (placed.y + placed.height == output_box.y + output_box.height and
        device_height > @round(scale * @as(f64, @floatFromInt(output_box.height)))) bleed.y = 1;
    if (bleed.x == 0 and bleed.y == 0) return bleed;
    const right: wlr.Box = .{ .x = output_box.x + output_box.width, .y = output_box.y, .width = 1, .height = output_box.height };
    const below: wlr.Box = .{ .x = output_box.x, .y = output_box.y + output_box.height, .width = output_box.width, .height = 1 };
    var outputs = bar.server.outputs.iterator(.forward);
    while (outputs.next()) |other| {
        if (other.wlr_output == out) continue;
        var box: wlr.Box = undefined;
        bar.server.output_layout.getBox(other.wlr_output, &box);
        if (boxesOverlap(box, right)) bleed.x = 0;
        if (boxesOverlap(box, below)) bleed.y = 0;
    }
    return bleed;
}

pub fn boxesOverlap(first: wlr.Box, second: wlr.Box) bool {
    return first.x < second.x + second.width and second.x < first.x + first.width and first.y < second.y + second.height and second.y < first.y + first.height;
}

fn isFlush(bar: *Taskbar, output_box: wlr.Box, placed: wlr.Box) bool {
    const vertical = bar.server.config.compositor.taskbar_position.vertical();
    return shape.flush(if (vertical) shape.transpose(output_box) else output_box, if (vertical) shape.transpose(placed) else placed, barRadius(), hasPolygon());
}

/// The polygon outline of the bar as the clip of its tree: every item, and the
/// glass behind them, is cut to it on the GPU (the projection declines a pointer
/// pick outside it too, so a notch is the window below). No clip, and no cost,
/// for the rounded or the flush bar.
pub fn applyClip(bar: *Taskbar) void {
    const text_value = ui_theme.global.taskbar_shape;
    const poly = if (hasPolygon()) shape.polygon(text_value, @floatFromInt(bar.box.width), @floatFromInt(bar.box.height)) else null;
    const found = poly orelse {
        _ = projection.setTreeClip(&bar.tree.node, null);
        return;
    };
    var spec: projection.ClipSpec = .{
        .width = bar.box.width,
        .height = bar.box.height,
        .poly_count = @intCast(found.count),
        .radii = @splat(0),
        .border = 0,
        .border_color = @splat(0),
    };
    spec.poly = found.points;
    if (!projection.setTreeClip(&bar.tree.node, spec)) log.warn("could not set the taskbar shape ({d}x{d})", .{ bar.box.width, bar.box.height });
}

/// Whether the bar already sits where `placement` puts it.
pub fn isPlaced(bar: *Taskbar, output_box: wlr.Box) bool {
    const wanted = bar.placement(output_box);
    return bar.position == bar.server.config.compositor.taskbar_position and
        bar.icons_only == bar.server.config.compositor.taskbar_icons_only and
        std.meta.eql(bar.box, wanted.box) and bar.reserved == wanted.reserved and
        std.meta.eql(bar.bleed, bar.bleedFor(output_box, wanted.box));
}

// Repositions the strip along the configured output edge.
pub fn relayout(bar: *Taskbar, output_box: wlr.Box) void {
    if (bar.server.input.window_menu.bar == bar) bar.server.input.window_menu.close();
    if (bar.server.tray) |tray_mgr| tray_mgr.closeMenu();
    bar.refreshStartLogo();
    const placed = bar.placement(output_box);
    const position = bar.server.config.compositor.taskbar_position;
    if (bar.position != position or !std.meta.eql(bar.box, placed.box)) {
        if (Output.fromWlr(bar.wlr_output)) |output|
            @import("preview.zig").invalidateTarget(bar.server, output.id, null);
    }
    if (bar.position.vertical() != position.vertical()) {
        bar.window_scroll = 0;
        bar.window_scroll_delta = 0;
        for (bar.chips.items) |*chip| chip.flip.cancel(0);
    }
    bar.position = position;
    bar.icons_only = bar.server.config.compositor.taskbar_icons_only;
    bar.box = placed.box;
    bar.reserved = placed.reserved;
    bar.flush = isFlush(bar, output_box, bar.box);
    bar.bleed = bar.bleedFor(output_box, bar.box);
    glass.Effect.configure(bar.glass_effect, barRadius(), 1);
    bar.applyClip();
    bar.tree.node.setPosition(bar.box.x, bar.box.y);
    // An auto-hiding bar starts away; one that is shown (or never hides) is in place.
    if (bar.server.config.compositor.taskbar_auto_hide and !bar.shown) bar.reveal.cancel(0);
    const now_ms = nowMs();
    bar.pointerLeave();
    _ = bar.reconcile(now_ms);
    bar.app_tray_generation = 0;
    bar.background_dirty = true;
    bar.start_dirty = true;
    bar.clock_dirty = true;
    bar.tray_dirty = @splat(true);
    bar.capture_dirty = true;
    bar.battery_dirty = true;
    for (bar.chips.items) |*chip| chip.dirty = true;
    bar.render(now_ms, bar.tray_clock.sampleTime(now_ms), paint_start | paint_chips | paint_tray | paint_clock);
    bar.scheduleClockTick();
    bar.dirty = bar.background_dirty;
    bar.paint_causes = 0;
    if (Output.fromWlr(bar.wlr_output)) |output| if (output.wifi_popup) |popup| {
        if (bar.itemBox(.wifi) == null) output.closeWifi() else popup.refresh();
    };
    if (Output.fromWlr(bar.wlr_output)) |output| if (output.transfers_popup) |popup| {
        if (bar.itemBox(popup.anchorItem()) == null) output.closeTransfers() else popup.refresh();
    };
    if (Output.fromWlr(bar.wlr_output)) |output| if (output.volume_popup) |popup| {
        if (bar.itemBox(.volume) == null) popup.close() else popup.requestPaint();
    };
    if (Output.fromWlr(bar.wlr_output)) |output| if (output.battery_popup) |popup| {
        if (bar.itemBox(.battery) == null) output.closeBattery() else popup.refresh();
    };
    // The calendar follows the clock as the bar lays its items out again.
    if (Output.fromWlr(bar.wlr_output)) |output| if (output.calendar) |calendar| calendar.refresh();
}

// Called whenever world.toplevels changes shape or order (map, unmap,
// focus) or a window's identity changes. Rebuilds the chip list, starting
// FLIP animations for chips whose on-screen position actually moved, and
// repaints only chips whose pixels would differ.
pub fn notifyToplevelsChanged(bar: *Taskbar) void {
    bar.refreshStartLogo();
    if (bar.server.tray) |tray_mgr| {
        if (bar.app_tray_generation != tray_mgr.service.generation) bar.markDirty(paint_tray);
    }
    const chips_changed = bar.reconcile(nowMs());
    if (chips_changed) bar.markDirty(paint_chips);
    if (bar.dirty) bar.wlr_output.scheduleFrame();
}

pub fn rightLayout(bar: *Taskbar) taskbar_items.Layout {
    return bar.item_layout;
}

pub fn startX(bar: *Taskbar) i32 {
    if (bar.position.vertical()) return @divTrunc(bar.box.width - buttonSize(), 2);
    return @intFromFloat(@round(bar.item_layout.x[@backingInt(taskbar_items.Item.start)] orelse @as(f32, @floatFromInt(startButtonLeft()))));
}

pub fn calculateLayout(bar: *Taskbar, window_count: usize) taskbar_items.Layout {
    const items = bar.server.config.compositor.taskbar_items.effective(bar.network_presence);
    if (bar.position.vertical()) return verticalLayout(bar, items, window_count);
    const app_count = bar.appTrayCount();
    const app_width: f32 = @floatFromInt(app_count * @as(usize, @intCast(trayHit() + tray_gap)));
    const capture_width: f32 = if (bar.capturing()) @floatFromInt(bar.captureWidth()) else 0;
    const windows_width = if (window_count == 0) 0 else @as(f32, @floatFromInt(window_count)) * preferredChipWidth(bar) +
        @as(f32, @floatFromInt(window_count - 1)) * @as(f32, @floatFromInt(chipGap()));
    return taskbar_items.arrange(items, @floatFromInt(startButtonLeft()), @floatFromInt(bar.box.width - rightPad()), @as(f32, @floatFromInt(bar.box.width)) / 2, .{ if (bar.battery_state.percent != null) battery_width else 0, @floatFromInt(trayHit()), @floatFromInt(trayHit()), bar.clockColumnWidth(), @floatFromInt(buttonSize()), windows_width, app_width, @floatFromInt(trayHit()), capture_width, @floatFromInt(trayHit()), @floatFromInt(trayHit()), @floatFromInt(trayHit()), @floatFromInt(trayHit()), @floatFromInt(trayHit()) }, tray_gap, clock_gap);
}

pub fn itemBox(bar: *Taskbar, item: taskbar_items.Item) ?wlr.Box {
    var area = bar.itemLocalBox(item) orelse return null;
    area.x += bar.box.x;
    area.y += bar.box.y;
    return area;
}

pub fn batteryX(bar: *Taskbar) f32 {
    if (bar.position.vertical()) return @floatFromInt(@divTrunc(bar.box.width - battery_width, 2));
    return bar.rightLayout().x[@backingInt(taskbar_items.Item.battery)] orelse 0;
}

pub fn clockX(bar: *Taskbar) f32 {
    if (bar.position.vertical()) return 0;
    return bar.rightLayout().x[@backingInt(taskbar_items.Item.clock)] orelse 0;
}

pub fn trayItem(index: usize) taskbar_items.Item {
    return switch (@as(TrayKind, @fromBackingInt(@intCast(index)))) {
        .volume => .volume,
        .wifi => .wifi,
        .power => .power,
        .wired => .wired,
        .input_source => .input_source,
        .desktop_mode => .desktop_mode,
        .transfers => .transfers,
        .notifications => .notifications,
    };
}

pub fn itemShown(bar: *Taskbar, item: taskbar_items.Item) bool {
    return bar.server.config.compositor.taskbar_items.resolved(item, bar.network_presence) and (item != .battery or bar.battery_state.percent != null);
}

pub fn capturing(bar: *Taskbar) bool {
    if (!bar.itemShown(.capture)) return false;
    if (bar.server.recording.elapsed_seconds != null or bar.server.capture_folders.present()) return true;
    const capture_mgr = bar.server.capture_mgr orelse return false;
    return capture_mgr.activeCount() > 0;
}

const completion_gap: i32 = 4;

pub fn captureCompleted(bar: *Taskbar) bool {
    if (!bar.itemShown(.capture) or !bar.server.capture_folders.present() or bar.server.recording.child != null) return false;
    return if (bar.server.capture_mgr) |mgr| mgr.activeCount() == 0 else true;
}

pub const CaptureCompletionBoxes = struct { folder: wlr.Box, dismiss: wlr.Box };
pub const RecordingBoxes = struct { duration: wlr.Box, stop: wlr.Box };
const CapturePair = struct { first: wlr.Box, second: wlr.Box };

fn capturePair(bar: *Taskbar) ?CapturePair {
    const area = captureAreaBox(bar) orelse return null;
    const vertical = bar.position.vertical();
    const span = if (vertical) area.height else area.width;
    if (span < 2 or area.width <= 0 or area.height <= 0) return null;
    const gap = @min(completion_gap, span - 2);
    const second_span = @min(trayHit(), @max(1, if (vertical) @divTrunc(span - gap, 2) else span - gap - 1));
    const first_span = span - second_span - gap;
    var first = area;
    var second = area;
    if (vertical) {
        first.height = first_span;
        second.y += first_span + gap;
        second.height = second_span;
    } else {
        first.width = first_span;
        second.x += first_span + gap;
        second.width = second_span;
    }
    return .{ .first = first, .second = second };
}

pub fn captureCompletionBoxes(bar: *Taskbar) ?CaptureCompletionBoxes {
    if (!bar.captureCompleted()) return null;
    const pair = capturePair(bar) orelse return null;
    return .{ .folder = pair.first, .dismiss = pair.second };
}

pub fn recordingBoxes(bar: *Taskbar) ?RecordingBoxes {
    if (bar.server.recording.elapsed_seconds == null or bar.captureCompleted()) return null;
    const pair = capturePair(bar) orelse return null;
    return .{ .duration = pair.first, .stop = pair.second };
}

fn recordingDurationWidth(bar: *Taskbar) i32 {
    const scale = bar.wlr_output.scale;
    if (bar.recording_width.get(scale)) |width| return @intFromFloat(width);
    var storage: [32]u8 = undefined;
    const sample = @import("../capture/recording.zig").label(999 * std.time.s_per_min + 59, &storage);
    const measured = text.measureWidth(sample, .manrope, 12, scale) catch 48;
    return @intFromFloat(bar.recording_width.put(scale, @floatFromInt(@max(trayHit(), measured + 12))));
}

pub fn captureWidth(bar: *Taskbar) i32 {
    const completed = bar.captureCompleted();
    const recording = bar.server.recording.elapsed_seconds != null;
    if (completed or recording) {
        const width = @import("../capture/controls_geometry.zig").completionWidth(trayHit(), recordingDurationWidth(bar), completion_gap, if (completed) bar.capture_completion_progress else 0);
        if (bar.position.vertical()) return @max(1, @min(bar.box.width - 8, width - trayHit() - completion_gap));
        return width;
    }
    if (bar.position.vertical()) return @max(1, @min(bar.box.width - 8, @max(trayHit(), bar.captureLabelWidth() + 24)));
    return @max(trayHit(), bar.captureLabelWidth() + 24);
}

pub fn captureWidthFor(label_width: i32, side_width: ?i32) i32 {
    const padded = @max(trayHit(), label_width + 24);
    return if (side_width) |width| @max(1, @min(width - 8, padded)) else padded;
}

pub fn captureLabelWidth(bar: *Taskbar) i32 {
    const scale = bar.wlr_output.scale;
    if (bar.capture_width.get(scale)) |width| return @intFromFloat(width);
    const width = text.measureWidth(capture_label, .manrope, 12, scale) catch return 80;
    return @intFromFloat(bar.capture_width.put(scale, @floatFromInt(width)));
}

pub fn captureX(bar: *Taskbar) f32 {
    if (bar.position.vertical()) return @floatFromInt(@divTrunc(bar.box.width - bar.captureWidth(), 2));
    return bar.item_layout.x[@backingInt(taskbar_items.Item.capture)] orelse 0;
}

fn captureAreaBox(bar: *Taskbar) ?wlr.Box {
    if (!bar.capturing()) return null;
    if (bar.position.vertical()) return bar.itemBox(.capture);
    return .{
        .x = bar.box.x + @as(i32, @intFromFloat(@round(bar.captureX()))),
        .y = bar.box.y + @divTrunc(bar.box.height - trayHit(), 2),
        .width = bar.captureWidth(),
        .height = trayHit(),
    };
}

pub fn captureIndicatorBox(bar: *Taskbar) ?wlr.Box {
    if (bar.recordingBoxes()) |boxes| return boxes.stop;
    var area = captureAreaBox(bar) orelse return null;
    if (bar.position.vertical()) {
        area.y += @divTrunc(area.height - trayHit(), 2);
        area.height = trayHit();
    }
    return area;
}

pub fn sharedChipWidth(bar: *Taskbar, count: usize) f32 {
    if (bar.position.vertical()) {
        const width: f32 = @floatFromInt(@max(1, bar.box.width - 2 * side_item_inset));
        return if (bar.icons_only) @min(width, @as(f32, @floatFromInt(chipSize()))) else width;
    }
    return fitChipWidth(preferredChipWidth(bar), count, bar.item_layout.widths[@backingInt(taskbar_items.Item.windows)]);
}

pub fn fitChipWidth(max_w: f32, count: usize, available: f32) f32 {
    if (count == 0) return max_w;
    const extra_gaps: usize = if (count > 1) count - 1 else 0;
    const gap_total = @as(f32, @floatFromInt(chipGap())) * @as(f32, @floatFromInt(extra_gaps));
    const each = (available - gap_total) / @as(f32, @floatFromInt(count));
    return @max(1, @min(max_w, each));
}

const side_item_inset = 4;
const side_section_gap = 6;

fn preferredChipWidth(bar: *Taskbar) f32 {
    const minimum: f32 = @floatFromInt(chipSize());
    return if (bar.icons_only) minimum else @max(minimum, ui_theme.global.chip_width);
}

pub fn partHeight(bar: *const Taskbar) i32 {
    return if (bar.position.vertical()) barHeight() else bar.box.height;
}

pub fn rowPitch() i32 {
    return barHeight() + chipGap();
}

fn verticalLayout(bar: *Taskbar, items: taskbar_items.Config, window_count: usize) taskbar_items.Layout {
    const row: f32 = @floatFromInt(barHeight());
    const status_row: f32 = @floatFromInt(sideStatusHeight(bar));
    const columns = bar.appTrayColumns();
    const tray_rows = (bar.appTrayCount() + columns - 1) / columns;
    const tray_height = @as(f32, @floatFromInt(tray_rows)) * status_row;
    const windows_height = @as(f32, @floatFromInt(window_count)) * @as(f32, @floatFromInt(rowPitch()));
    const battery_height = if (bar.battery_state.percent == null) 0 else status_row;
    const capture_height = if (bar.captureCompleted() or bar.server.recording.elapsed_seconds != null) 2 * status_row else if (bar.capturing()) status_row else 0;
    const end: f32 = @floatFromInt(@max(side_item_inset, bar.box.height - side_item_inset));
    return taskbar_items.arrange(items, side_item_inset, end, @as(f32, @floatFromInt(bar.box.height)) / 2, .{ battery_height, status_row, status_row, row, row, windows_height, tray_height, status_row, capture_height, status_row, status_row, status_row, status_row, status_row }, 0, side_section_gap);
}

pub const side_status_items = [_]taskbar_items.Item{ .volume, .wifi, .power, .wired, .input_source, .desktop_mode, .transfers, .notifications, .battery };

fn sideStatusCount(bar: *Taskbar) i32 {
    var count: i32 = if (bar.captureCompleted() or bar.server.recording.elapsed_seconds != null) 2 else @intFromBool(bar.capturing());
    for (side_status_items) |item| count += @intFromBool(bar.itemShown(item));
    return count;
}

fn sideBaseHeight(bar: *Taskbar) i32 {
    const rows: i32 = 1 + @as(i32, @intFromBool(bar.itemShown(.start))) + @as(i32, @intFromBool(bar.itemShown(.clock)));
    return rows * barHeight() + 2 * (side_item_inset + side_section_gap);
}

fn sideMinLength(bar: *Taskbar) i32 {
    return @max(shape.min_width, sideBaseHeight(bar) + sideStatusCount(bar) * (trayHit() + tray_gap));
}

fn sideStatusHeight(bar: *Taskbar) i32 {
    const status = trayHit() + tray_gap;
    const count = sideStatusCount(bar);
    if (count == 0) return status;
    return std.math.clamp(@divTrunc(bar.box.height - sideBaseHeight(bar), count), 1, status);
}

pub fn itemLocalBox(bar: *Taskbar, item: taskbar_items.Item) ?wlr.Box {
    const index = @backingInt(item);
    const offset = bar.item_layout.x[index] orelse return null;
    const start: i32 = @intFromFloat(@round(offset));
    const extent: i32 = @intFromFloat(@ceil(bar.item_layout.widths[index]));
    if (!bar.position.vertical()) return .{ .x = start, .y = 0, .width = extent, .height = bar.box.height };
    if (extent <= 0 or start < 0 or start + extent > bar.box.height) return null;
    const wanted_width: i32 = switch (item) {
        .start => buttonSize(),
        .battery => @min(bar.box.width, battery_width),
        .capture => bar.captureWidth(),
        .windows, .clock, .tray => bar.box.width,
        else => trayHit(),
    };
    const width = @min(bar.box.width, wanted_width);
    return .{ .x = @divTrunc(bar.box.width - width, 2), .y = start, .width = width, .height = extent };
}

pub fn chipLocalBox(bar: *Taskbar, chip: *const Taskbar.ChipState, now_ms: i64) wlr.Box {
    const axis: i32 = @intFromFloat(@round(chip.renderX(now_ms)));
    const width: i32 = @max(1, @as(i32, @intFromFloat(@round(chip.width))));
    const y = @divTrunc(bar.partHeight() - chipSize(), 2);
    return .{
        .x = if (bar.position.vertical()) @divTrunc(bar.box.width - width, 2) else axis,
        .y = if (bar.position.vertical()) axis + y else y,
        .width = width,
        .height = chipSize(),
    };
}

pub fn windowCapacity(bar: *Taskbar) usize {
    const length: i32 = @intFromFloat(@floor(bar.item_layout.widths[@backingInt(taskbar_items.Item.windows)]));
    if (length < barHeight()) return 0;
    return @intCast(1 + @divTrunc(length - barHeight(), rowPitch()));
}

pub fn chipVisible(bar: *Taskbar, chip: *const Taskbar.ChipState, now_ms: i64) bool {
    if (!bar.position.vertical()) return true;
    const viewport = bar.itemLocalBox(.windows) orelse return false;
    const area = bar.chipLocalBox(chip, now_ms);
    return area.y >= viewport.y and area.y + area.height <= viewport.y + viewport.height;
}

pub fn scrollRows(bar: *Taskbar, sy: f64, delta: f32) bool {
    if (!bar.position.vertical()) return false;
    const area = bar.itemLocalBox(.windows) orelse return false;
    if (sy < @as(f64, @floatFromInt(area.y)) or sy >= @as(f64, @floatFromInt(area.y + area.height))) return false;
    const limit = bar.chips.items.len -| windowCapacity(bar);
    if (limit == 0) return false;
    const scroll_step: f32 = 40;
    bar.window_scroll_delta += delta;
    const steps: i32 = @intFromFloat(@trunc(bar.window_scroll_delta / scroll_step));
    bar.window_scroll_delta -= @as(f32, @floatFromInt(steps)) * scroll_step;
    const next: usize = @intCast(std.math.clamp(@as(i64, @intCast(bar.window_scroll)) + steps, 0, @as(i64, @intCast(limit))));
    if (next != bar.window_scroll) {
        bar.window_scroll = next;
        const now_ms = nowMs();
        _ = bar.reconcile(now_ms);
        bar.server.input.refreshPointer();
        bar.markDirty(paint_chips);
        bar.wlr_output.scheduleFrame();
    }
    return true;
}
