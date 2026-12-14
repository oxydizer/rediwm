//! Taskbar chips: start logo, icons and reconciling chips with the windows.

const std = @import("std");
const Taskbar = @import("../Taskbar.zig");
const gpa = @import("../main.zig").gpa;
const anim = @import("ui").anim;
const geometry = @import("../geometry.zig");
const icon_service = @import("../icon_service.zig");
const scene_data = @import("../scene_data.zig");
const taskbar_items = @import("config").taskbar_items;
const start_button = @import("../taskbar/start_button.zig");
const ui_theme = @import("ui").theme;
const Output = @import("../Output.zig");
const Server = @import("../Server.zig");
const Toplevel = @import("../Toplevel.zig");
const log = std.log.scoped(.taskbar);
const paint_start = Taskbar.paint_start;
const paint_tray = Taskbar.paint_tray;
const paint_clock = Taskbar.paint_clock;
const paint_capture = Taskbar.paint_capture;
const ChipState = Taskbar.ChipState;
const ChipMemo = Taskbar.ChipMemo;
const chipGap = Taskbar.chipGap;
const tileSize = Taskbar.tileSize;
const startIconSize = Taskbar.startIconSize;
const sharedChipWidth = Taskbar.sharedChipWidth;
const classify = Taskbar.classify;

pub fn refreshStartLogo(bar: *Taskbar) void {
    const size_px = geometry.devicePixels(startIconSize(), bar.wlr_output.scale);
    const custom = ui_theme.global.start_button_icon;
    var lookup = bar.server.iconLookup(if (custom.len > 0) custom else start_button.builtin_logo, size_px);
    const actual_custom = custom.len > 0 and lookup == .ready;
    const source_changed = bar.start_logo_custom != actual_custom;
    bar.start_logo_custom = actual_custom;
    if (lookup != .ready and custom.len > 0) {
        lookup = bar.server.iconLookup(start_button.builtin_logo, size_px);
    }
    const old_id: ?u64 = if (bar.start_logo) |icon| icon.id else null;
    updateIcon(bar.server, &bar.start_logo, lookup);
    const new_id: ?u64 = if (bar.start_logo) |icon| icon.id else null;
    if (old_id != new_id or source_changed) {
        bar.start_dirty = true;
        bar.markDirty(paint_start);
    }
}

// Keeps `IconService`'s refcount in sync with whichever icon `*held` last
// pointed at, mirroring `Toplevel.updateHeldIcon`. `held` is either
// `&bar.start_logo` or a chip's `&state.icon`.
pub fn updateIcon(server: *Server, held: *?icon_service.Entry, lookup: icon_service.Lookup) void {
    const new_icon: ?icon_service.Entry = switch (lookup) {
        .ready => |entry| entry,
        .pending, .missing => null,
    };
    const old_id: ?u64 = if (held.*) |entry| entry.id else null;
    const new_id: ?u64 = if (new_icon) |entry| entry.id else null;
    if (old_id != new_id) {
        if (new_id) |id| server.iconAcquire(id);
        if (old_id) |id| server.iconRelease(id);
    }
    held.* = new_icon;
}

// `world.toplevels` is the focus/raise stack (front = topmost), which
// reorders on every click. Chips must not visually shuffle when a window is
// merely focused or minimized, so we walk a copy sorted by each toplevel's
// stable creation-order `id` instead — the on-screen chip order then only
// changes when a window actually opens or closes.
pub fn taskbarOrderLessThan(_: void, left: *Toplevel, right: *Toplevel) bool {
    return left.id < right.id;
}

/// Returns a window's position in the taskbar-owned order, if present.
pub fn chipOrderIndex(order: []const u64, id: u64) ?usize {
    return std.mem.indexOfScalar(u64, order, id);
}

/// Moves an existing chip to another position without changing the relative
/// order of the other chips. Returns false for invalid or unchanged moves.
pub fn moveChipOrder(order: []u64, from: usize, to: usize) bool {
    if (from >= order.len or to >= order.len or from == to) return false;

    const id = order[from];
    if (from < to) {
        var i = from;
        while (i < to) : (i += 1) {
            order[i] = order[i + 1];
        }
    } else {
        var i = from;
        while (i > to) {
            order[i] = order[i - 1];
            i -= 1;
        }
    }
    order[to] = id;
    return true;
}

fn chipOrderLessThan(order: []const u64, left: *Toplevel, right: *Toplevel) bool {
    const a_index = chipOrderIndex(order, left.id) orelse return taskbarOrderLessThan({}, left, right);
    const b_index = chipOrderIndex(order, right.id) orelse return taskbarOrderLessThan({}, left, right);
    return a_index < b_index;
}

const StripOrder = struct {
    strip: *const @import("../scroll_layout.zig").Strip,
    chips: []const u64,
};

// Strip members follow their columns and cells. Floating chips follow their saved order.
fn stripOrderLessThan(order: StripOrder, left: *Toplevel, right: *Toplevel) bool {
    const tiling = @import("../auto_tiling.zig");
    const b_at = order.strip.locate(tiling.key(right));
    if (order.strip.locate(tiling.key(left))) |a_at| {
        const b_loc = b_at orelse return true;
        return if (a_at.column == b_loc.column) a_at.cell < b_loc.cell else a_at.column < b_loc.column;
    }
    if (b_at != null) return false;

    // A window may lack a saved position if reserving chip order failed.
    const a_index = chipOrderIndex(order.chips, left.id) orelse std.math.maxInt(usize);
    const b_index = chipOrderIndex(order.chips, right.id) orelse std.math.maxInt(usize);
    if (a_index != b_index) return a_index < b_index;
    if (taskbarOrderLessThan({}, left, right)) return true;
    if (taskbarOrderLessThan({}, right, left)) return false;
    return left.id < right.id;
}

/// Whether the bar has a chip for `toplevel` (when it shows windows at all).
pub fn lists(bar: *const Taskbar, toplevel: *Toplevel) bool {
    return @import("../workspaces.zig").visible(toplevel) and
        !(bar.server.world.workspaces.active and toplevel.currentOutput() != Output.fromWlr(bar.wlr_output)) and
        !(toplevel.live_rules.skip_taskbar orelse false);
}

/// Puts windows in chip order, left to right: a scrolling workspace's strip
/// order, else the order the user dragged chips into. Whatever else lists
/// windows by the taskbar (the cover-flow switcher in scrolling mode) sorts
/// with this too, so the two always agree. `by_chip_order` is false while the
/// saved order could not take every window.
pub fn sortWindows(bar: *const Taskbar, items: []*Toplevel, by_chip_order: bool) void {
    std.mem.sort(*Toplevel, items, {}, taskbarOrderLessThan);
    const strip = if (Output.fromWlr(bar.wlr_output)) |out|
        if (@import("../scroll_tiling.zig").scrolling(bar.server, out.workspace_id))
            &bar.server.world.workspaces.tiler.strips[out.workspace_id - 1]
        else
            null
    else
        null;
    if (strip) |found| {
        std.mem.sort(*Toplevel, items, StripOrder{ .strip = found, .chips = bar.chip_order.items }, stripOrderLessThan);
    } else if (by_chip_order) {
        std.mem.sort(*Toplevel, items, bar.chip_order.items, chipOrderLessThan);
    }
}

fn discardChip(bar: *Taskbar, chip: *ChipState) void {
    if (bar.hover_target == .chip and bar.hover_target.chip == chip.toplevel) bar.hover_target = .none;
    if (Output.fromWlr(bar.wlr_output)) |output|
        @import("preview.zig").invalidateTarget(bar.server, output.id, chip.window_id);
    if (chip.title_glyph_node) |node| node.node.destroy();
    if (chip.buffer_node) |node| node.node.destroy();
    chip.releaseRasters();
    if (chip.icon) |entry| bar.server.iconRelease(entry.id);
}

/// An allocation failure keeps the live chips. Remove closed windows
/// without allocating or dereferencing a pointer outside the world list.
fn discardClosedChips(bar: *Taskbar) bool {
    var changed = false;
    var i: usize = 0;
    while (i < bar.chips.items.len) {
        const target = bar.chips.items[i].toplevel;
        var iterator = bar.server.world.toplevels.iterator(.forward);
        while (iterator.next()) |toplevel| {
            if (toplevel == target) break;
        } else {
            var chip = bar.chips.orderedRemove(i);
            discardChip(bar, &chip);
            changed = true;
            continue;
        }
        i += 1;
    }
    return changed;
}

// Returns whether any chip needs a frame: a new raster, a FLIP, or removal.
pub fn reconcile(bar: *Taskbar, now_ms: i64) bool {
    return reconcileAlloc(bar, now_ms, gpa);
}

fn reconcileAlloc(bar: *Taskbar, now_ms: i64, allocator: std.mem.Allocator) bool {
    var changed = false;
    var visible: std.ArrayList(*Toplevel) = .empty;
    defer visible.deinit(allocator);
    var iterator = bar.server.world.toplevels.iterator(.forward);
    while (iterator.next()) |toplevel| {
        if (!bar.itemShown(.windows) or !lists(bar, toplevel)) continue;
        visible.append(allocator, toplevel) catch return discardClosedChips(bar);
    }

    var next: std.ArrayList(ChipState) = .empty;
    next.ensureTotalCapacity(allocator, visible.items.len) catch return discardClosedChips(bar);
    std.mem.sort(*Toplevel, visible.items, {}, taskbarOrderLessThan);

    // Keep order entries for live windows even while they are hidden, on
    // another workspace/output, or temporarily excluded from the taskbar.
    // Only a window that has left the world is removed.
    var order_index: usize = 0;
    while (order_index < bar.chip_order.items.len) {
        const id = bar.chip_order.items[order_index];
        var live = false;
        var world_it = bar.server.world.toplevels.iterator(.forward);
        while (world_it.next()) |toplevel| {
            if (toplevel.id == id) {
                live = true;
                break;
            }
        }
        if (live) {
            order_index += 1;
        } else {
            _ = bar.chip_order.orderedRemove(order_index);
        }
    }

    // Seed new windows in the existing stable order. Once a window has an
    // entry, later focus changes and reconciliation cannot move it.
    var custom_order_ready = true;
    bar.chip_order.ensureTotalCapacity(gpa, bar.chip_order.items.len + visible.items.len) catch {
        log.err("reconcile: could not reserve taskbar order", .{});
        custom_order_ready = false;
    };
    if (custom_order_ready) {
        for (visible.items) |toplevel| {
            if (chipOrderIndex(bar.chip_order.items, toplevel.id) == null) {
                bar.chip_order.appendAssumeCapacity(toplevel.id);
            }
        }
    }
    sortWindows(bar, visible.items, custom_order_ready);

    const layout = bar.calculateLayout(visible.items.len);
    if (!std.meta.eql(layout, bar.item_layout)) {
        bar.item_layout = layout;
        bar.start_dirty = true;
        bar.clock_dirty = true;
        bar.tray_dirty = @splat(true);
        bar.battery_dirty = true;
        bar.capture_dirty = true;
        bar.app_tray_generation = 0;
        bar.markDirty(paint_start | paint_clock | paint_tray | paint_capture);
        changed = true;
    }
    const chip_w = sharedChipWidth(bar, visible.items.len);
    const vertical = bar.position.vertical();
    const geometry_layout = @import("layout.zig");
    if (vertical) bar.window_scroll = @min(bar.window_scroll, visible.items.len -| geometry_layout.windowCapacity(bar));
    const pitch: f32 = if (vertical) @floatFromInt(geometry_layout.rowPitch()) else chip_w + @as(f32, @floatFromInt(chipGap()));
    var position = (bar.item_layout.x[@backingInt(taskbar_items.Item.windows)] orelse 0) -
        @as(f32, @floatFromInt(bar.window_scroll)) * pitch;
    for (visible.items) |toplevel| {
        const new_target = position;
        var state: ChipState = found: {
            for (bar.chips.items, 0..) |chip, i| {
                if (chip.window_id == toplevel.id) break :found bar.chips.orderedRemove(i);
            }
            break :found .{ .toplevel = toplevel, .window_id = toplevel.id, .target_x = new_target };
        };
        if (state.buffer_node == null) {
            const node = bar.tree.createSceneBuffer(null) catch |err| {
                log.err("reconcile: could not create chip buffer: {}", .{err});
                discardChip(bar, &state);
                continue;
            };
            node.setFilterMode(.bilinear);
            scene_data.SceneData.attach(&bar.node_data, &node.node);
            // Chips are created after the fixed tray/clock nodes, but their
            // original painter order was below those controls.
            node.node.placeBelow(&bar.clock_node.node);
            state.buffer_node = node;
        }
        const old_render = state.renderX(now_ms);
        state.kind = classify(toplevel);
        const app_id = toplevel.appId();
        updateIcon(bar.server, &state.icon, bar.server.iconLookup(app_id, geometry.devicePixels(tileSize(), bar.wlr_output.scale)));
        state.target_x = new_target;
        // Fixed width shared by every chip: it must not change when the
        // window's title changes, only when the width setting, available
        // space or number of open windows changes `chip_w` itself.
        state.width = chip_w;
        const delta = old_render - new_target;
        if (vertical) {
            // Scroll full rows so controls in adjacent sections never overlap.
            state.flip.cancel(0);
        } else if (@abs(delta) >= 0.5) {
            // FLIP: the chip already occupies `delta` px away from its new
            // slot; ease that offset back to zero instead of jumping.
            state.flip = .initCurve(delta, 0, now_ms, anim.curveFor(.taskbar_flip));
            changed = true;
        }
        if (!state.dirty) {
            if (state.painted) |painted| {
                state.dirty = !std.meta.eql(painted, ChipMemo.capture(bar, &state, now_ms));
            } else state.dirty = true;
        }
        if (state.dirty) changed = true;
        next.appendAssumeCapacity(state);
        position += pitch;
    }
    // Whatever is left belongs to windows that closed or left the taskbar.
    if (bar.chips.items.len > 0) changed = true;
    for (bar.chips.items) |*chip| discardChip(bar, chip);
    bar.chips.deinit(allocator);
    bar.chips = next;
    return changed;
}

test "taskbar lifecycle retains live chips and drops closed chips when allocation fails" {
    try @import("reconcile_tests.zig").allocationFailures(reconcileAlloc);
}
