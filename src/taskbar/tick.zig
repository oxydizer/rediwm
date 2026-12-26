//! Taskbar tick: animation, capture indicator and live repaint scheduling.

const std = @import("std");
const Taskbar = @import("../Taskbar.zig");
const anim = @import("ui").anim;
const battery = @import("../taskbar/battery.zig");
const reveal = @import("../taskbar/reveal.zig");
const taskbar_items = @import("config").taskbar_items;
const start_button = @import("../taskbar/start_button.zig");
const protocol = @import("../ipc/protocol.zig");
const appendLive = @import("../ipc/animations.zig").appendLive;
const Anim = Taskbar.Anim;
const paint_start = Taskbar.paint_start;
const paint_chips = Taskbar.paint_chips;
const paint_tray = Taskbar.paint_tray;
const paint_hover = Taskbar.paint_hover;
const paint_press = Taskbar.paint_press;
const paint_audio = Taskbar.paint_audio;
const paint_capture = Taskbar.paint_capture;
const TrayKind = Taskbar.TrayKind;
const tray_count = Taskbar.tray_count;
const battery_width = Taskbar.battery_width;
const chipSize = Taskbar.chipSize;
const trayHit = Taskbar.trayHit;

// Runs once per output frame while anything is unsettled. Returns whether
// the caller should schedule another frame to keep the animation going.
pub fn tick(bar: *Taskbar, start_ns: u64, target_ns: ?u64) bool {
    // Geometry, hit testing and any nested input use the host's frame start.
    const now_ms = Taskbar.nowMs();
    const was_parked = bar.parked;
    const revealing = reveal.syncReveal(bar, now_ms);
    if (bar.parked != was_parked) {
        if (bar.parked) if (@import("../Output.zig").fromWlr(bar.wlr_output)) |output|
            @import("preview.zig").invalidateTarget(bar.server, output.id, null);
        bar.server.updateTaskbarFullscreenVisibility();
    }
    if (bar.parked) {
        @import("capture_tip.zig").clear(bar);
        // Away: the tree stays off, so nothing paints or takes hits; its
        // pending dirt is kept and renders once the bar is revealed again.
        @import("paint.zig").hideMaterial(bar);
        return revealing;
    }
    // A fullscreen window on this output keeps the bar hidden.
    bar.tree.node.setEnabled(!bar.fullscreen_hidden);
    if (bar.fullscreen_hidden) @import("capture_tip.zig").clear(bar);

    var causes = bar.paint_causes;
    bar.paint_causes = 0;

    if (bar.server.audio) |mgr| {
        const gen = mgr.generation.load(.monotonic);
        if (gen != bar.audio_generation_seen) {
            bar.audio_generation_seen = gen;
            bar.audio_volume = mgr.getMasterVolume();
            bar.audio_muted = mgr.isMasterMuted();
            bar.tray_dirty[@backingInt(TrayKind.volume)] = true;
            causes |= paint_audio;
            bar.dirty = true;
        }
    }

    const sessions = if (bar.server.capture_mgr) |capture_mgr| capture_mgr.activeCount() else 0;
    const recording = bar.server.recording.elapsed_seconds;
    const saving = bar.server.recording.saving();
    const completed = bar.captureCompleted();
    const completion_changed = completed != bar.recording_completed;
    if (completion_changed) {
        if (completed and bar.recording_seconds != null) {
            // The elapsed-time slot becomes the reveal button; the stop slot
            // becomes Close. Sample the same progress for paint and geometry.
            bar.capture_completion_seconds = bar.recording_seconds;
            bar.capture_completion_anim = Anim.initCurve(0, 1, now_ms, anim.curveFor(.taskbar_hover));
            bar.capture_completion_progress = std.math.clamp(bar.capture_completion_anim.value(now_ms), 0, 1);
        } else {
            bar.capture_completion_anim = .{ .to = 1 };
            bar.capture_completion_progress = 1;
            bar.capture_completion_seconds = null;
        }
    }
    const recording_changed = recording != bar.recording_seconds or saving != bar.recording_saving or completion_changed;
    if (sessions != bar.capture_sessions or recording_changed) {
        const layout_changed = sessions != bar.capture_sessions or (recording == null) != (bar.recording_seconds == null) or completion_changed;
        bar.capture_sessions = sessions;
        bar.recording_seconds = recording;
        bar.recording_saving = saving;
        bar.recording_completed = completed;
        bar.capture_dirty = true;
        causes |= paint_capture;
        bar.dirty = true;
        if (layout_changed) {
            causes |= paint_chips;
            _ = bar.reconcile(now_ms);
        }
    }

    var animating = false;
    if (completed and bar.capture_completion_seconds != null) {
        const before = bar.captureWidth();
        const progress = std.math.clamp(bar.capture_completion_anim.value(now_ms), 0, 1);
        if (bar.capture_completion_anim.sampleChanged(now_ms, anim.rasterAlphaQuantum())) {
            bar.capture_completion_progress = progress;
            if (before != bar.captureWidth()) _ = bar.reconcile(now_ms);
            bar.capture_dirty = true;
            bar.dirty = true;
            causes |= paint_capture;
        }
        if (bar.capture_completion_anim.settled(now_ms)) {
            bar.capture_completion_progress = 1;
            bar.capture_completion_seconds = null;
            if (before != bar.captureWidth()) _ = bar.reconcile(now_ms);
            bar.capture_dirty = true;
            bar.dirty = true;
            causes |= paint_capture;
        } else animating = true;
    }
    // Capture controls may move under a stationary pointer during collapse.
    if (bar.pointer) |xy| {
        if (completion_changed or animating) bar.pointerMotion(xy[0], xy[1]);
        @import("capture_tip.zig").sync(bar, bar.hitTest(xy[0], xy[1]));
    } else @import("capture_tip.zig").clear(bar);

    if (bar.battery_shimmer.sweep.sampleChanged(now_ms, anim.rasterPixelQuantum(bar.wlr_output.scale) / (battery_width + 46))) {
        if (bar.battery_state.percent != null) {
            bar.battery_dirty = true;
            causes |= paint_tray;
        }
    }
    if (!bar.battery_shimmer.sweep.settled(now_ms)) animating = true;
    // Press scales around the center: convert the device-pixel step to the
    // amount that moves the outer edge by that distance.
    const press_quantum = 2 * anim.rasterPixelQuantum(bar.wlr_output.scale);
    const start_hover = bar.start.hover.sampleChanged(now_ms, anim.rasterAlphaQuantum());
    const start_open = bar.start.open_amt.sampleChanged(now_ms, anim.rasterAlphaQuantum());
    if (start_hover or start_open) {
        causes |= paint_start;
        if (start_hover) causes |= paint_hover;
        bar.start_dirty = true;
    }
    if (bar.start.animating(now_ms)) animating = true;

    for (bar.chips.items) |*chip| {
        const hover_moved = chip.hover.sampleChanged(now_ms, anim.rasterAlphaQuantum());
        const press_moved = chip.press.sampleChanged(now_ms, press_quantum / @max(chip.width, @as(f32, @floatFromInt(chipSize()))));
        if (hover_moved or press_moved) {
            causes |= paint_chips;
            if (hover_moved) causes |= paint_hover;
            if (press_moved) causes |= paint_press;
            chip.dirty = true;
        }
        // `flip` is the one chip curve with no `sampleChanged` above it (the
        // node position is applied straight from `renderX`), so it has to
        // record its own observation or it re-arms the output invisibly.
        const flip_live = anim.observeUnsettled(chip.flip, now_ms);
        if (flip_live or !chip.hover.settled(now_ms) or !chip.press.settled(now_ms)) {
            animating = true;
        }
        if (chip.buffer_node) |node| {
            if (bar.position.vertical()) continue;
            const left = @as(i32, @intFromFloat(@round(chip.renderX(now_ms)))) - Taskbar.chipRasterPad();
            node.node.setPosition(left, 0);
            if (chip.title_glyph_node) |glyph| glyph.node.setPosition(left, 0);
            // Slide the existing buffer. Once at rest, snap its raster to the
            // destination if the move could have changed its device width.
            const scale = bar.wlr_output.scale;
            if (!flip_live and scale != @floor(scale)) {
                if (chip.raster_key) |key| if (key.left != left) {
                    chip.dirty = true;
                    causes |= paint_chips;
                };
            }
        }
    }
    // Chips that slid under a resting pointer (FLIP, a new window) light up
    // where it now is; a pointer that left clears them.
    if (bar.syncProximity(now_ms)) causes |= paint_chips | paint_hover;
    // Advance only after pointer reconciliation has retargeted the old sample.
    var frame = bar.tray_clock.frame(start_ns, target_ns, anim.override_ms);
    for (&bar.tray, 0..) |*item, i| {
        const hover_moved = frame.transition(&item.hover, anim.rasterAlphaQuantum());
        const press_moved = frame.transition(&item.press, press_quantum / @as(f32, @floatFromInt(trayHit())));
        if (hover_moved or press_moved) {
            causes |= paint_tray;
            if (hover_moved) causes |= paint_hover;
            if (press_moved) causes |= paint_press;
            bar.tray_dirty[i] = true;
        }
    }
    const cap_hover = bar.capture_hover.sampleChanged(now_ms, anim.rasterAlphaQuantum());
    const cap_press = bar.capture_press.sampleChanged(now_ms, press_quantum / @as(f32, @floatFromInt(@max(bar.captureWidth(), trayHit()))));
    const dismiss_hover = bar.capture_dismiss_hover.sampleChanged(now_ms, anim.rasterAlphaQuantum());
    if (cap_hover or cap_press or dismiss_hover) {
        causes |= paint_capture;
        if (cap_hover or dismiss_hover) causes |= paint_hover;
        if (cap_press) causes |= paint_press;
        bar.capture_dirty = true;
    }
    if (!bar.capture_hover.settled(now_ms) or !bar.capture_press.settled(now_ms) or !bar.capture_dismiss_hover.settled(now_ms)) animating = true;
    // Items painted as glyph layers follow the material policy, which changes
    // with no other reason to repaint the bar (a reload back to Clear Air
    // leaves the rasters as the last material painted them). Reconcile before
    // the dirty gate so `render` repaints what the policy moved, without
    // waiting for an unrelated event to mark the tray.
    {
        const paint = @import("paint.zig");
        const layout = @import("../taskbar/layout.zig");
        const layers = paint.glyphLayersWanted(bar);
        for (bar.chips.items) |*chip| {
            if (paint.titleSplitWanted(bar, chip, now_ms, layers) != chip.title_split or chip.dirty) {
                chip.dirty = true;
                causes |= paint_chips;
            }
        }
        if (bar.itemLocalBox(.start) != null and paint.startSplitWanted(bar, layers) != bar.start_split) {
            bar.start_dirty = true;
            causes |= paint_start;
        }
        for (&bar.tray_dirty, 0..) |*dirty, i| {
            // Hidden items have no layout slot and never update `tray_split`
            // (`renderTray` declines them), so leave them alone.
            if (bar.itemLocalBox(layout.trayItem(i)) == null) continue;
            if (paint.traySplitWanted(bar, i, layers) != bar.tray_split[i]) {
                dirty.* = true;
                causes |= paint_tray;
            }
        }
    }
    // A final changed sample still needs painting after the spring settles;
    // an unsettled sub-pixel tail alone does not need a raster pass.
    if (bar.dirty or causes != 0) {
        bar.render(now_ms, frame.ms, causes);
        bar.dirty = bar.background_dirty or (bar.start_dirty and bar.itemLocalBox(.start) != null);
        // An audio/capture event or `markDirty` repaints with no curve behind
        // it; say the picture moved or the frame reads as a wasted wakeup.
        anim.observeNoteChanged();
    }
    reveal.applyReveal(bar, now_ms);
    @import("paint.zig").syncMaterial(bar);
    return frame.needs_next or animating or revealing;
}

pub fn captureAnimations(
    bar: *Taskbar,
    allocator: std.mem.Allocator,
    list: *std.ArrayList(anim.LiveCapture),
    now_ms: i64,
) !void {
    try anim.captureIfLive(allocator, list, &bar.start.hover, .taskbar_hover, now_ms);
    try anim.captureIfLive(allocator, list, &bar.start.open_amt, .start_button, now_ms);
    try anim.captureIfLive(allocator, list, &bar.capture_hover, .taskbar_hover, now_ms);
    try anim.captureIfLive(allocator, list, &bar.capture_press, .taskbar_press, now_ms);
    try anim.captureIfLive(allocator, list, &bar.capture_dismiss_hover, .taskbar_hover, now_ms);
    try anim.captureIfLive(allocator, list, &bar.capture_completion_anim, .taskbar_hover, now_ms);
    for (bar.chips.items) |*chip| {
        try anim.captureIfLive(allocator, list, &chip.hover, .taskbar_hover, now_ms);
        try anim.captureIfLive(allocator, list, &chip.press, .taskbar_press, now_ms);
        try anim.captureIfLive(allocator, list, &chip.flip, .taskbar_flip, now_ms);
    }
    const tray_ms = bar.tray_clock.sampleTime(now_ms);
    for (&bar.tray) |*item| {
        try anim.captureIfLive(allocator, list, &item.hover, .taskbar_hover, tray_ms);
        try anim.captureIfLive(allocator, list, &item.press, .taskbar_press, tray_ms);
    }
}

pub fn appendAnimations(
    bar: *const Taskbar,
    allocator: std.mem.Allocator,
    list: *std.ArrayList(protocol.AnimationData),
    now_ms: i64,
) !void {
    try appendLive(allocator, list, "taskbar.battery.highlight", bar.battery_shimmer.sweep, now_ms);
    try appendLive(allocator, list, "taskbar.start.hover", bar.start.hover, now_ms);
    try appendLive(allocator, list, "taskbar.start.open", bar.start.open_amt, now_ms);
    try appendLive(allocator, list, "taskbar.capture.hover", bar.capture_hover, now_ms);
    try appendLive(allocator, list, "taskbar.capture.press", bar.capture_press, now_ms);
    try appendLive(allocator, list, "taskbar.capture.completion", bar.capture_completion_anim, now_ms);
    try appendLive(allocator, list, "taskbar.capture.dismiss_hover", bar.capture_dismiss_hover, now_ms);
    for (bar.chips.items) |chip| {
        const id = chip.toplevel.id;
        const hover_site = try std.fmt.allocPrint(allocator, "taskbar.chip.{d}.hover", .{id});
        try appendLive(allocator, list, hover_site, chip.hover, now_ms);
        const press_site = try std.fmt.allocPrint(allocator, "taskbar.chip.{d}.press", .{id});
        try appendLive(allocator, list, press_site, chip.press, now_ms);
        const flip_site = try std.fmt.allocPrint(allocator, "taskbar.chip.{d}.flip", .{id});
        try appendLive(allocator, list, flip_site, chip.flip, now_ms);
    }
    for (&bar.tray) |item| {
        const hover_site = try std.fmt.allocPrint(allocator, "taskbar.tray.{s}.hover", .{@tagName(item.kind)});
        try appendLive(allocator, list, hover_site, item.hover, now_ms);
        const press_site = try std.fmt.allocPrint(allocator, "taskbar.tray.{s}.press", .{@tagName(item.kind)});
        try appendLive(allocator, list, press_site, item.press, now_ms);
    }
}

pub fn trayPositions(bar: *Taskbar) [tray_count]f32 {
    const positions = bar.rightLayout().x;
    return .{ positions[@backingInt(taskbar_items.Item.volume)] orelse 0, positions[@backingInt(taskbar_items.Item.wifi)] orelse 0, positions[@backingInt(taskbar_items.Item.power)] orelse 0, positions[@backingInt(taskbar_items.Item.wired)] orelse 0, positions[@backingInt(taskbar_items.Item.input_source)] orelse 0, positions[@backingInt(taskbar_items.Item.desktop_mode)] orelse 0, positions[@backingInt(taskbar_items.Item.transfers)] orelse 0, positions[@backingInt(taskbar_items.Item.notifications)] orelse 0 };
}
