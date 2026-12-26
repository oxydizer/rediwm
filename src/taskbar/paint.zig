//! Taskbar painting: the bar raster and its parts.

const std = @import("std");
const Taskbar = @import("../Taskbar.zig");
const sn = @import("../node.zig");
const chrome = @import("../chrome.zig");
const icon_service = @import("../icon_service.zig");
const battery = @import("../taskbar/battery.zig");
const battery_badge = @import("ui").widgets.battery;
const start_button = @import("../taskbar/start_button.zig");
const shape = @import("../taskbar/shape.zig");
const window_shape = @import("ui").window_shape;
const ui_theme = @import("ui").theme;
const stats = @import("../ipc/stats.zig");
const log = std.log.scoped(.taskbar);
const bar_height = Taskbar.bar_height;
const icon_scale = Taskbar.icon_scale;
const tile_radius = Taskbar.tile_radius;
const tray_radius = Taskbar.tray_radius;
const paint_start = Taskbar.paint_start;
const paint_chips = Taskbar.paint_chips;
const paint_tray = Taskbar.paint_tray;
const paint_clock = Taskbar.paint_clock;
const paint_hover = Taskbar.paint_hover;
const paint_press = Taskbar.paint_press;
const paint_audio = Taskbar.paint_audio;
const TrayKind = Taskbar.TrayKind;
const ChipMemo = Taskbar.ChipMemo;
const ChipRasterKey = Taskbar.ChipRasterKey;
const battery_width = Taskbar.battery_width;
const Color = Taskbar.Color;
const BarBuffer = Taskbar.BarBuffer;
const Part = Taskbar.Part;
const ChipPaint = Taskbar.ChipPaint;
const barRadius = Taskbar.barRadius;
const chipSize = Taskbar.chipSize;
const tileSize = Taskbar.tileSize;
const chipPad = Taskbar.chipPad;
const trayHit = Taskbar.trayHit;
const buttonSize = Taskbar.buttonSize;
const startIconSize = Taskbar.startIconSize;
const clockColumnWidth = Taskbar.clockColumnWidth;
const trayItem = Taskbar.trayItem;
const tileStyle = Taskbar.tileStyle;
const gradientColor = Taskbar.gradientColor;
const glyphSd = Taskbar.glyphSd;
const edgeCoverage = Taskbar.edgeCoverage;
const chipRasterPad = Taskbar.chipRasterPad;
const chip_button = @import("../taskbar/chip_button.zig");
const glyph_layers = @import("glyph_layers.zig");
const repaintChipTitle = Taskbar.repaintChipTitle;
const drawPartText = Taskbar.drawPartText;

/// Prepare an independent background raster without changing the scene.
pub fn prepareBackground(bar: *Taskbar, omit_fill: bool) !*BarBuffer {
    const width = bar.box.width + bar.bleed.x;
    const height = bar.box.height + bar.bleed.y;
    const buf = try BarBuffer.forPart(bar, 0, 0, width, height);
    const scale = bar.wlr_output.scale;
    const fill = Color.bar_fill().scaled(if (omit_fill) 0 else 1);
    const stride: usize = @intCast(buf.width);
    if (Taskbar.hasPolygon()) {
        if (shape.polygon(ui_theme.global.taskbar_shape, @floatFromInt(bar.box.width), @floatFromInt(bar.box.height))) |poly| {
            shape.paintPolygon(Color, .{ .pixels = buf.pixels, .stride = stride, .width = @intCast(buf.width), .height = @intCast(buf.height), .scale = scale }, poly, ui_theme.global.taskbar_outline_width, fill, Color.outline());
            return buf;
        }
    }
    for (0..@intCast(buf.height)) |dy| {
        const py = (@as(f32, @floatFromInt(dy)) + 0.5) / scale;
        for (0..stride) |dx| {
            const px = (@as(f32, @floatFromInt(dx)) + 0.5) / scale;
            buf.pixels[dy * stride + dx] = backgroundPixel(bar, px, py, scale, fill).argb();
        }
    }
    return buf;
}

/// Replace the retained pair only after both allocations succeed.
pub fn prepareBackgroundPair(bar: *Taskbar) !void {
    const fallback = try prepareBackground(bar, false);
    errdefer fallback.base.drop();
    const outline = try prepareBackground(bar, true);
    if (bar.background_fallback) |old| old.base.drop();
    if (bar.background_outline) |old| old.base.drop();
    bar.background_fallback = fallback;
    bar.background_outline = outline;
    bar.background_dirty = false;
    bar.background_material_active = false;
    presentBackground(bar, false);
}

/// The scene takes its own reference; both alternatives remain owned by the bar.
pub fn presentBackground(bar: *Taskbar, material_active: bool) void {
    const buf = (if (material_active) bar.background_outline else bar.background_fallback) orelse return;
    bar.buffer_node.node.setPosition(0, 0);
    bar.buffer_node.setBuffer(&buf.base);
    bar.buffer_node.setDestSize(bar.box.width + bar.bleed.x, bar.box.height + bar.bleed.y);
    bar.background_material_active = material_active;
}

pub fn render(bar: *Taskbar, now_ms: i64, tray_ms: i64, causes: u8) void {
    if (bar.box.width <= 0) return;
    bar.renderAppTray();
    const taskbar_height = bar.box.height;
    if (bar.background_dirty and bar.server.config.compositor.taskbar_material_enabled) {
        prepareBackgroundPair(bar) catch {
            bar.material.hide();
            if (bar.background_material_active) presentBackground(bar, false);
        };
    } else if (bar.background_dirty) {
        bar.background_dirty = !renderPartChecked(bar, now_ms, .background, 0, 0, bar.box.width + bar.bleed.x, taskbar_height + bar.bleed.y, bar.buffer_node, null, .all);
    }
    const layers = glyphLayersWanted(bar);
    renderStart(bar, now_ms, startSplitWanted(bar, layers));
    for (&bar.tray_dirty, 0..) |*dirty, i| {
        const split = glyph_layers.adapts(layers, trayGlyph(bar, i));
        // Going between one raster and two repaints the item.
        if (split != bar.tray_split[i]) dirty.* = true;
        if (renderTray(bar, tray_ms, i, split, dirty) and
            i == @backingInt(TrayKind.volume) and (causes & paint_audio) != 0) stats.recordTaskbarAudioPaint();
    }
    _ = renderItem(bar, now_ms, .clock, .clock, 0, bar.clock_node, &bar.clock_dirty);
    _ = renderItem(bar, now_ms, .battery, .battery, 0, bar.battery_node, &bar.battery_dirty);
    _ = renderItem(bar, now_ms, .capture, .capture, 2, bar.capture_node, &bar.capture_dirty);
    const pad = chipRasterPad();
    for (bar.chips.items) |*chip| if (chip.dirty) {
        const area = bar.chipLocalBox(chip, now_ms);
        const left = area.x - pad;
        const height = bar.partHeight();
        const top = area.y - @divTrunc(height - chipSize(), 2);
        const width: i32 = @as(i32, @intFromFloat(@ceil(chip.width))) + 2 * pad;
        const memo = ChipMemo.capture(bar, chip, now_ms);
        if (chip.buffer_node) |node| {
            const key = ChipRasterKey.capture(bar, now_ms, chip, left, width);
            const visible = bar.chipVisible(chip, now_ms);
            node.node.setEnabled(visible);
            if (visible) {
                if (titleSplitWanted(bar, chip, now_ms, layers)) {
                    if (!renderSplitTitle(bar, now_ms, chip, memo, key, height, node)) continue;
                } else {
                    if (chip.title_split or bar.position.vertical() or !repaintChipTitle(bar, now_ms, chip, memo, key, height, node)) {
                        if (!renderPartChecked(bar, now_ms, .{ .chip = chip }, left, top, width, height, node, &chip.raster, .all)) continue;
                    }
                    clearTitleLayer(chip);
                }
                chip.raster_key = key;
            } else {
                clearTitleLayer(chip);
                chip.releaseRasters();
                chip.raster_key = null;
                node.setBuffer(null);
            }
        }
        chip.painted = memo;
        chip.dirty = false;
    };
    if ((causes & paint_hover) != 0) stats.recordTaskbarHoverPaint();
    if ((causes & paint_press) != 0) stats.recordTaskbarPressPaint();
}

pub fn titleSplitWanted(bar: *Taskbar, chip: *const Taskbar.ChipState, now_ms: i64, layers: bool) bool {
    return glyph_layers.titleAdapts(layers, bar.position.vertical(), bar.icons_only, ui_theme.taskbar(.taskbar_surface)[3]) and
        bar.chipVisible(chip, now_ms) and Taskbar.chipTitleRect(bar.chipLocalBox(chip, now_ms).x, bar.box.height, chip.width, 0, 0) != null;
}

fn clearTitleLayer(chip: *Taskbar.ChipState) void {
    if (chip.title_glyph_node) |glyph| dropGlyphLayer(glyph);
    chip.title_split = false;
    chip.title_glyph_key = 0;
}

fn renderSplitTitle(bar: *Taskbar, now_ms: i64, chip: *Taskbar.ChipState, memo: ChipMemo, key: ChipRasterKey, height: i32, node: *sn.Buffer) bool {
    const glyph = chip.ensureTitleGlyphNode(bar) catch return false;
    const rect = Taskbar.chipTitleRect(bar.chipLocalBox(chip, now_ms).x, bar.box.height, chip.width, key.left, 0) orelse return false;
    const scale = bar.wlr_output.scale;
    const color = Taskbar.chipTitleColor(bar, chip);
    const identity = glyph_layers.titleKey(.{
        .rect = [4]i32{ rect.x, rect.y, rect.w, rect.h },
        .box = [3]i32{ key.left, key.width, height },
        .scale = @bitCast(scale),
        .title = Taskbar.chipTitle(chip.toplevel),
        .font_generation = @import("ui").text.font_generation,
        .size = @bitCast(ui_theme.global.taskbar_title_size),
        .color = [4]u32{ @bitCast(color.r), @bitCast(color.g), @bitCast(color.b), @bitCast(color.a) },
    });
    var old_memo = chip.painted orelse memo;
    old_memo.title_hash = memo.title_hash;
    const reuse_body = chip.title_split and chip.raster != null and chip.painted != null and
        chip.raster_key != null and std.meta.eql(chip.raster_key.?, key) and std.meta.eql(old_memo, memo);
    const body: ?*BarBuffer = if (reuse_body) null else BarBuffer.forPart(bar, key.left, 0, key.width, height) catch return false;
    const replacement: ?*BarBuffer = if (!chip.title_split or identity != chip.title_glyph_key)
        BarBuffer.forPart(bar, key.left, 0, key.width, height) catch {
            if (body) |buf| buf.base.drop();
            return false;
        }
    else
        null;
    defer if (replacement) |buf| buf.base.drop();
    const started = stats.nowNs();
    if (body) |buf| paintPreparedPart(bar, now_ms, .{ .chip = chip }, key.left, 0, key.width, height, buf, .body);
    if (replacement) |buf| {
        @memset(buf.pixels, 0);
        Taskbar.drawChipTitle(buf.pixels, buf.width, buf.height, rect, Taskbar.chipTitle(chip.toplevel), color, scale);
    }
    if (body) |buf| {
        node.node.setPosition(key.left, 0);
        node.setBuffer(&buf.base);
        node.setDestSize(key.width, height);
        if (chip.raster) |old| old.base.drop();
        chip.raster = buf;
        const under = @import("chip_text.zig").titleUnder(buf, rect, scale);
        glyph.setContrastUnder(&under);
        if (titleContrastTrace()) {
            const sample = key.sample;
            std.log.info("D3_TRACE fill ms={d} chip={d} rgba={any} rect={d},{d},{d},{d} scale={d} active={any} attention={any} hover={d} press={d} proximity={any}", .{
                now_ms,        chip.toplevel.id, under,        rect.x,       rect.y,           rect.w, rect.h, scale,
                sample.active, sample.attention, sample.hover, sample.press, sample.proximity,
            });
        }
    }
    if (replacement) |buf| {
        glyph.setBuffer(&buf.base);
        glyph.setDestSize(key.width, height);
    }
    glyph.node.setPosition(key.left, 0);
    glyph.node.setEnabled(true);
    chip.title_split = true;
    chip.title_glyph_key = identity;
    if (titleContrastTrace()) std.log.info("D3_TRACE publish ms={d} chip={d} key={x} body={any} glyph={any} left={d} width={d}", .{
        now_ms, chip.toplevel.id, identity, body != null, replacement != null, key.left, key.width,
    });
    const pixels = @as(u64, @intCast(chip.raster.?.width)) * @as(u64, @intCast(chip.raster.?.height));
    stats.recordTaskbarPaint(stats.nowNs() -% started, pixels * (@as(u64, @intFromBool(body != null)) + @as(u64, @intFromBool(replacement != null))), paint_chips);
    return true;
}

fn renderItem(bar: *Taskbar, now_ms: i64, item: @import("config").taskbar_items.Item, part: Part, pad: i32, node: *sn.Buffer, dirty: *bool) bool {
    const area = bar.itemLocalBox(item) orelse {
        node.node.setEnabled(false);
        return false;
    };
    node.node.setEnabled(true);
    if (!dirty.*) return false;
    renderPart(bar, now_ms, part, rasterLeft(bar, part, area.x) - pad, area.y, area.width + 2 * pad, area.height, node, null);
    dirty.* = false;
    return true;
}

/// The left edge (bar-local logical px) of an item's raster before padding.
fn rasterLeft(bar: *Taskbar, part: Part, area_x: i32) i32 {
    return if (bar.position.vertical()) area_x else switch (part) {
        .start => bar.startX(),
        .tray => |index| @as(i32, @intFromFloat(@floor(bar.trayPositions()[index]))),
        .clock => @as(i32, @intFromFloat(@floor(bar.clockX()))),
        .battery => @as(i32, @intFromFloat(@floor(bar.batteryX()))),
        .capture => @as(i32, @intFromFloat(@floor(bar.captureX()))),
        else => unreachable,
    };
}

/// Whether this bar paints glyph layers (`glyph_layers.wanted`).
pub fn glyphLayersWanted(bar: *Taskbar) bool {
    const look = @import("../effects/material_scene.zig").currentTaskbar(bar.server);
    return glyph_layers.wanted(bar.server.config.compositor.taskbar_material_enabled, look != null and look.?.preset == .clear, bar.glass_effect != null);
}

pub fn startSplitWanted(bar: *Taskbar, layers: bool) bool {
    return glyph_layers.startAdapts(layers, bar.start_logo_custom, ui_theme.global.start_button_icon_adaptive);
}

fn renderStart(bar: *Taskbar, now_ms: i64, split: bool) void {
    const node = bar.start_node;
    const glyph = bar.start_glyph_node;
    const area = bar.itemLocalBox(.start) orelse {
        node.node.setEnabled(false);
        glyph.node.setEnabled(false);
        return;
    };
    node.node.setEnabled(true);
    glyph.node.setEnabled(bar.start_split);
    if (!bar.start_dirty and split == bar.start_split) return;
    bar.start_dirty = true;
    const x = rasterLeft(bar, .start, area.x) - 2;
    const width = area.width + 4;
    if (!split) {
        if (!renderPartChecked(bar, now_ms, .start, x, area.y, width, area.height, node, null, .all)) return;
        dropGlyphLayer(glyph);
        bar.start_glyph_key = 0;
    } else {
        const tint = ui_theme.taskbar(.start_button_logo_color);
        const key = glyph_layers.key(.{
            .box = [4]i32{ x, area.y, width, area.height },
            .bar = [2]i32{ bar.box.width, bar.box.height },
            .vertical = bar.position.vertical(),
            .scale = @as(u32, @bitCast(bar.wlr_output.scale)),
            .button = buttonSize(),
            .icon_size = startIconSize(),
            .start_x = bar.startX(),
            .icon = if (bar.start_logo) |icon| icon.id else 0,
            .custom = bar.start_logo_custom,
            .configured_custom = ui_theme.global.start_button_icon.len != 0,
            .tint = if (tint) |c| [4]u32{ @bitCast(c[0]), @bitCast(c[1]), @bitCast(c[2]), @bitCast(c[3]) } else @as([4]u32, @splat(0)),
            .has_tint = tint != null,
            .mono = ui_theme.global.mono_font,
            .font = ui_theme.global.font,
            .rendering = ui_theme.global.font_rendering,
        });
        const body = BarBuffer.forPart(bar, x, area.y, width, area.height) catch return;
        defer body.base.drop();
        const replacement: ?*BarBuffer = if (!bar.start_split or key != bar.start_glyph_key)
            BarBuffer.forPart(bar, x, area.y, width, area.height) catch return
        else
            null;
        defer if (replacement) |buf| buf.base.drop();
        const started = stats.nowNs();
        paintPreparedPart(bar, now_ms, .start, x, area.y, width, area.height, body, .body);
        if (replacement) |buf| paintPreparedPart(bar, now_ms, .start, x, area.y, width, area.height, buf, .glyph);
        node.node.setPosition(x, area.y);
        node.setBuffer(&body.base);
        node.setDestSize(width, area.height);
        if (replacement) |buf| {
            glyph.node.setPosition(x, area.y);
            glyph.setBuffer(&buf.base);
            glyph.setDestSize(width, area.height);
        }
        const sampled = start_button.Paint.init(bar.start, now_ms);
        const under = glyph_layers.hoverUnder(ui_theme.taskbar(.start_button_hover), @max(sampled.hover, sampled.open_amt));
        glyph.setContrastUnder(&under);
        glyph.node.setEnabled(true);
        bar.start_glyph_key = key;
        const pixels = @as(u64, @intCast(body.width)) * @as(u64, @intCast(body.height));
        stats.recordTaskbarPaint(stats.nowNs() -% started, pixels * @as(u64, if (replacement != null) 2 else 1), paint_start);
    }
    bar.start_split = split;
    bar.start_dirty = false;
}

/// Whether tray item `i` is painted as body and glyph layers now. `render`
/// repaints an item whose paint differs from its last one, but it runs only
/// when something else marks the bar dirty, so `tick` reconciles the split
/// before that gate: a policy change (a reload back to Clear Air, a renderer
/// recovering) must not wait for an unrelated repaint.
pub fn traySplitWanted(bar: *Taskbar, i: usize, layers: bool) bool {
    return glyph_layers.adapts(layers, trayGlyph(bar, i));
}

/// What tray item `i` shows now, as far as adaptation goes: alerts keep their
/// danger color, busy transfers their accent arc and dots.
fn trayGlyph(bar: *Taskbar, i: usize) glyph_layers.Glyph {
    const kind: TrayKind = @fromBackingInt(@intCast(i));
    return switch (kind) {
        .volume => .{ .alert = bar.audio_muted },
        .wifi, .wired => .{ .alert = bar.network_offline },
        .transfers => .{ .busy = if (bar.server.transfers) |client| busy: {
            const summary = client.model.summary();
            break :busy summary.active != 0 or summary.attention or summary.failed > 0;
        } else false },
        .notifications => .{ .busy = bar.notification_unread != 0 or bar.notification_dnd },
        .power, .input_source, .desktop_mode => .{},
    };
}

/// Everything that draws tray item `i`'s glyph raster (`glyph_layers.key`).
fn trayGlyphKey(bar: *Taskbar, now_ms: i64, i: usize, x: i32, y: i32, width: i32, height: i32) u64 {
    const kind: TrayKind = @fromBackingInt(@intCast(i));
    const color = Color.lerp(Color.tray_icon(), Color.tray_icon_hover(), bar.tray[i].hover.value(now_ms));
    const part_x: f32 = if (bar.position.vertical())
        @floatFromInt(@divTrunc(bar.box.width - trayHit(), 2))
    else
        bar.trayPositions()[i];
    const label: []const u8 = if (kind == .input_source)
        (if (bar.server.input_sources) |sources| sources.activeLabel() else "")
    else
        "";
    const seeding = if (bar.server.transfers) |client| client.model.summary().seeding > 0 else false;
    return glyph_layers.key(.{
        .kind = i,
        .box = [4]i32{ x, y, width, height },
        .bar = [2]i32{ bar.box.width, bar.box.height },
        .vertical = bar.position.vertical(),
        .scale = @as(u32, @bitCast(bar.wlr_output.scale)),
        .part_x = @as(u32, @bitCast(part_x)),
        .press = @as(u32, @bitCast(bar.tray[i].press.value(now_ms))),
        .color = [4]u32{ @bitCast(color.r), @bitCast(color.g), @bitCast(color.b), @bitCast(color.a) },
        .volume = @import("ui").layout.volumeIcon(bar.audio_volume, bar.audio_muted),
        .mode = bar.server.world.workspaces.mode,
        .seeding = seeding,
        .unread = if (kind == .notifications) bar.notification_unread else 0,
        .dnd = kind == .notifications and bar.notification_dnd,
        .label = label,
    });
}

/// Tray item `i`: one raster as before, or under Clear Air (`glyph_layers`)
/// its body in `tray_nodes[i]` and its glyph alone in `tray_glyph_nodes[i]`
/// above it. Both have the same box, so with no glass named they composite to
/// that one raster.
fn renderTray(bar: *Taskbar, now_ms: i64, i: usize, split: bool, dirty: *bool) bool {
    const node = bar.tray_nodes[i];
    const glyph = bar.tray_glyph_nodes[i];
    const area = bar.itemLocalBox(trayItem(i)) orelse {
        node.node.setEnabled(false);
        glyph.node.setEnabled(false);
        return false;
    };
    node.node.setEnabled(true);
    glyph.node.setEnabled(bar.tray_split[i]);
    if (!dirty.*) return false;
    const part: Part = .{ .tray = i };
    const pad = 2;
    const x = rasterLeft(bar, part, area.x) - pad;
    const width = area.width + 2 * pad;
    if (!split) {
        renderPart(bar, now_ms, part, x, area.y, width, area.height, node, null);
        if (bar.tray_split[i]) dropGlyphLayer(glyph);
        bar.tray_glyph_key[i] = 0;
    } else {
        _ = renderPartChecked(bar, now_ms, part, x, area.y, width, area.height, node, null, .body);
        // The glyph raster stays while nothing that draws it changed: a hover
        // step repaints the pill alone, and the fill under the glyph follows it.
        const key = trayGlyphKey(bar, now_ms, i, x, area.y, width, area.height);
        if (key != bar.tray_glyph_key[i])
            bar.tray_glyph_key[i] = if (renderPartChecked(bar, now_ms, part, x, area.y, width, area.height, glyph, null, .glyph)) key else 0;
        const under = glyph_layers.hoverUnder(ui_theme.taskbar(.surface_hover), bar.tray[i].hover.value(now_ms));
        glyph.setContrastUnder(&under);
        glyph.node.setEnabled(true);
    }
    bar.tray_split[i] = split;
    dirty.* = false;
    return true;
}

/// Back to one raster: the glyph layer holds and names nothing.
fn dropGlyphLayer(glyph: *sn.Buffer) void {
    glyph.setBuffer(null);
    glyph.setContrastEffect(0);
    glyph.setContrastUnder(&.{ 0, 0, 0, 0 });
    glyph.node.setEnabled(false);
}

/// `retain`, when given, keeps a reference to the new raster there (replacing
/// the one it held) instead of leaving the scene node as its only owner.
pub fn renderPart(bar: *Taskbar, now_ms: i64, part: Part, origin_x: i32, origin_y: i32, logical_width: i32, logical_height: i32, node: *sn.Buffer, retain: ?*?*BarBuffer) void {
    _ = renderPartChecked(bar, now_ms, part, origin_x, origin_y, logical_width, logical_height, node, retain, .all);
}

/// Which pixels of a part a raster holds: all of them, or, for a tray item
/// painted as glyph layers, its body (the pill) or its glyph alone.
pub const Layers = enum { all, body, glyph };

fn renderPartChecked(bar: *Taskbar, now_ms: i64, part: Part, origin_x: i32, origin_y: i32, logical_width: i32, logical_height: i32, node: *sn.Buffer, retain: ?*?*BarBuffer, layers: Layers) bool {
    const started = stats.nowNs();
    const buf = BarBuffer.forPart(bar, origin_x, origin_y, logical_width, logical_height) catch |err| {
        log.err("renderPart: could not create taskbar buffer: {}", .{err});
        // What is retained no longer matches the screen.
        if (retain) |slot| if (slot.*) |old| {
            old.base.drop();
            slot.* = null;
        };
        return false;
    };
    paintPreparedPart(bar, now_ms, part, origin_x, origin_y, logical_width, logical_height, buf, layers);
    node.node.setPosition(origin_x, origin_y);
    node.setBuffer(&buf.base);
    node.setDestSize(logical_width, logical_height);
    if (retain) |slot| {
        if (slot.*) |old| old.base.drop();
        slot.* = buf;
    } else buf.base.drop();
    stats.recordTaskbarPaint(stats.nowNs() -% started, @as(u64, @intCast(buf.width)) * @as(u64, @intCast(buf.height)), switch (part) {
        .background => 0,
        .start => paint_start,
        .clock => paint_clock,
        .chip => paint_chips,
        .tray => paint_tray,
        .capture => 0,
        .battery => paint_tray,
    });
    return true;
}

/// Paint a caller-owned raster without publishing it to the scene.
fn paintPreparedPart(bar: *Taskbar, now_ms: i64, part: Part, origin_x: i32, origin_y: i32, logical_width: i32, logical_height: i32, buf: *BarBuffer, layers: Layers) void {
    const scale = bar.wlr_output.scale;
    const stride: usize = @intCast(buf.width);
    const vertical = bar.position.vertical();
    const band_y = if (vertical) 0 else origin_y;
    const band_h = if (vertical) logical_height else bar.box.height;
    // Animation easing and theme resolution are constant across this raster.
    // In particular, renderX solves a Bezier curve during FLIP: doing that
    // for every device pixel stalls the input loop on fractional-scale bars.
    const chip_paint: ?ChipPaint = switch (part) {
        .chip => |chip| ChipPaint.init(bar, now_ms, chip),
        else => null,
    };
    const sampled_start: start_button.Paint = if (part == .start) .init(bar.start, now_ms) else .{ .hover = 0, .open_amt = 0 };
    const hover = switch (part) {
        .tray => |i| bar.tray[i].hover.value(now_ms),
        .capture => bar.capture_hover.value(now_ms),
        else => 0,
    };
    const press = switch (part) {
        .tray => |i| bar.tray[i].press.value(now_ms),
        .capture => bar.capture_press.value(now_ms),
        else => 1,
    };
    // Layout measures the clock text. Never repeat it for each raster pixel.
    const part_x: f32 = switch (part) {
        .tray => |i| if (vertical) @floatFromInt(@divTrunc(bar.box.width - trayHit(), 2)) else bar.trayPositions()[i],
        .capture => bar.captureX(),
        .battery => @floor(bar.batteryX()),
        else => 0,
    };
    const battery_progress = if (part == .battery) bar.battery_shimmer.sweep.value(now_ms) else 1;
    const part_width: f32 = if (part == .capture) @floatFromInt(bar.captureWidth()) else @floatFromInt(trayHit());
    // A polygon bar: the rows are filled in runs, and only the pixels near an edge
    // pay for a distance (`shape.paintPolygon`).
    const polygon: ?window_shape.Resolved = if (part == .background and Taskbar.hasPolygon())
        shape.polygon(ui_theme.global.taskbar_shape, @floatFromInt(bar.box.width), @floatFromInt(bar.box.height))
    else
        null;
    if (layers == .glyph and part != .start) {
        // A reused buffer still holds an earlier frame: the glyph goes over nothing.
        @memset(buf.pixels, 0);
    } else if (part == .capture and (bar.captureCompleted() or bar.recordingBoxes() != null)) {
        @memset(buf.pixels, 0);
    } else if (polygon) |poly| {
        // The raster reaches no further than the bar's own box.
        shape.paintPolygon(Color, .{ .pixels = buf.pixels, .stride = stride, .width = @intCast(buf.width), .height = @intCast(buf.height), .scale = scale }, poly, ui_theme.global.taskbar_outline_width, Color.bar_fill(), Color.outline());
    } else if (chip_paint) |*paint| paintChip(paint, buf.pixels, buf.width, buf.height, origin_x, band_y, scale) else for (0..@intCast(buf.height)) |dy| {
        const py = @as(f32, @floatFromInt(band_y)) + (@as(f32, @floatFromInt(dy)) + 0.5) / scale;
        for (0..stride) |dx| {
            const px = @as(f32, @floatFromInt(origin_x)) + (@as(f32, @floatFromInt(dx)) + 0.5) / scale;
            buf.pixels[dy * stride + dx] = if (part == .battery)
                paintBatteryBand(bar, px - @as(f32, @floatFromInt(origin_x)), py, scale, battery_progress, logical_width, band_h).argb()
            else if (part == .start)
                paintStartPixel(bar, sampled_start, band_h, px, py, scale, layers).argb()
            else
                paintPartPixel(bar, sampled_start, hover, press, part_x, part_width, part, band_h, px, py, scale).argb();
        }
    }
    if (part == .tray and layers != .body) {
        const i = part.tray;
        const kind: TrayKind = @fromBackingInt(@intCast(i));
        const alert = switch (kind) {
            .volume => bar.audio_muted,
            .wifi, .wired => bar.network_offline,
            .power, .input_source, .desktop_mode, .transfers, .notifications => false,
        };
        const color = if (alert) blk: {
            var danger = Color.fromRgba(ui_theme.taskbar(.danger));
            if ((kind == .wifi or kind == .wired) and bar.blink_dim) danger.a *= 0.25;
            break :blk danger;
        } else Color.lerp(Color.tray_icon(), Color.tray_icon_hover(), hover);
        const tray_x = part_x - @as(f32, @floatFromInt(origin_x));
        const hit: f32 = @floatFromInt(trayHit());
        if (kind == .transfers) {
            var renderer = @import("ui").paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
            const size = 24 * press;
            const icon: [4]f32 = .{ color.r, color.g, color.b, color.a };
            @import("../transfers/icon.zig").paint(&renderer, bar.server, tray_x + hit / 2 - size / 2, @as(f32, @floatFromInt(band_h)) / 2 - size / 2 - @as(f32, @floatFromInt(band_y)), size, icon);
        } else if (kind == .notifications) {
            var renderer = @import("ui").paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
            const size = 20 * press;
            const y = @as(f32, @floatFromInt(band_h)) / 2 - size / 2 - @as(f32, @floatFromInt(band_y));
            var icon_color: [4]f32 = .{ color.r, color.g, color.b, color.a };
            if (bar.notification_dnd) icon_color[3] *= 0.55;
            renderer.drawIcon(tray_x + hit / 2 - size / 2, y, size, size, .{ .id = .notification, .color = icon_color });
            if (bar.notification_unread != 0) {
                var count_buf: [8]u8 = undefined;
                const label = std.fmt.bufPrint(&count_buf, "{d}", .{bar.notification_unread}) catch "";
                const badge_w: f32 = if (bar.notification_unread > 9) 18 else 13;
                const badge_x = tray_x + hit - badge_w - 2;
                const badge_y = y - 3;
                renderer.fillRect(badge_x, badge_y, badge_w, 12, .{ .color = ui_theme.taskbar(.danger), .radius = 6 });
                renderer.drawTextCentered(badge_x, badge_y, badge_w, 12, .{ .content = label, .font_size = 9, .weight = 700, .color = .{ 1, 1, 1, 1 } });
            }
        } else if (kind == .input_source) {
            paintSourceLabel(bar, buf, tray_x, @as(f32, @floatFromInt(@divTrunc(band_h - trayHit(), 2) - band_y)), hit, press, color, scale);
        } else {
            const size = 20 * press;
            var renderer = @import("ui").paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
            renderer.drawIcon(tray_x + hit / 2 - size / 2, @as(f32, @floatFromInt(band_h)) / 2 - size / 2 - @as(f32, @floatFromInt(band_y)), size, size, .{ .id = switch (kind) {
                .wifi => .wifi,
                .wired => .ethernet,
                .volume => @import("ui").layout.volumeIcon(bar.audio_volume, bar.audio_muted),
                .power => .power,
                .desktop_mode => switch (bar.server.world.workspaces.mode) {
                    .classic => .display,
                    .canvas => .desktop_canvas,
                    .tiling => .desktop_tiles,
                    .scrolling => .desktop_scroll,
                },
                .input_source, .transfers, .notifications => unreachable,
            }, .color = .{ color.r, color.g, color.b, color.a } });
        }
    }
    if (part == .chip and layers == .body) {
        @import("chip_text.zig").drawPartTextBody(bar, now_ms, part, buf, origin_x, band_y, band_h);
    } else if (if (part == .start) layers != .body else layers != .glyph) drawPartText(bar, now_ms, part, buf, origin_x, band_y, band_h);
}

/// The active input source's text ("EN", "あ") centered in its tray target,
/// shrinking for longer labels so three characters and a subscript still fit.
fn paintSourceLabel(bar: *Taskbar, buf: *BarBuffer, x: f32, y: f32, hit: f32, press: f32, color: Color, scale: f32) void {
    const sources = bar.server.input_sources orelse return;
    const label = sources.activeLabel();
    if (label.len == 0) return;
    const text = @import("ui").text;
    var size: f32 = 13 * press;
    var width = text.measureWidth(label, .manrope_bold, size, scale) catch return;
    const room: i32 = @intFromFloat(hit - 6);
    while (width > room and size > 8) {
        size -= 1;
        width = text.measureWidth(label, .manrope_bold, size, scale) catch return;
    }
    const left: i32 = @intFromFloat(@round(x + (hit - @as(f32, @floatFromInt(width))) / 2));
    Taskbar.drawCenteredText(buf.pixels, buf.width, buf.height, .{ .x = left, .y = @intFromFloat(@round(y)), .w = width + 1, .h = @intFromFloat(hit) }, label, .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a }, scale, .manrope_bold, size) catch {};
}

/// Bilinear sample of an icon raster. `x`/`y` are logical offsets from the
/// icon's top-left and `logical` its logical size, so a raster made at the
/// output's device size lands exactly on its texels when the placement is
/// aligned, and is filtered (not snapped) when fractional scales shift it.
/// Texels outside the raster are transparent, which keeps the edge smooth.
pub fn sampleIcon(icon: icon_service.Entry, x: f32, y: f32, logical: f32) Color {
    const ratio = @as(f32, @floatFromInt(icon.size)) / logical;
    const fx = x * ratio - 0.5;
    const fy = y * ratio - 0.5;
    const x0: i32 = @intFromFloat(@floor(fx));
    const y0: i32 = @intFromFloat(@floor(fy));
    const tx = fx - @as(f32, @floatFromInt(x0));
    const ty = fy - @as(f32, @floatFromInt(y0));
    var sum = [4]f32{ 0, 0, 0, 0 };
    inline for (.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |corner| {
        const cx = x0 + corner[0];
        const cy = y0 + corner[1];
        if (cx >= 0 and cx < icon.size and cy >= 0 and cy < icon.size) {
            const weight = (if (corner[0] == 1) tx else 1 - tx) * (if (corner[1] == 1) ty else 1 - ty);
            const texel = icon.pixels[@intCast(cy * icon.size + cx)];
            sum[0] += weight * @as(f32, @floatFromInt((texel >> 16) & 0xff));
            sum[1] += weight * @as(f32, @floatFromInt((texel >> 8) & 0xff));
            sum[2] += weight * @as(f32, @floatFromInt(texel & 0xff));
            sum[3] += weight * @as(f32, @floatFromInt((texel >> 24) & 0xff));
        }
    }
    const alpha = sum[3] / 255.0;
    if (alpha <= 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    return .{ .r = sum[0] / 255.0 / alpha, .g = sum[1] / 255.0 / alpha, .b = sum[2] / 255.0 / alpha, .a = alpha };
}

pub fn paintPartPixel(bar: *Taskbar, sampled_start: start_button.Paint, hover: f32, press: f32, part_x: f32, part_width: f32, part: Part, band_h: i32, px: f32, py: f32, scale: f32) Color {
    switch (part) {
        .background => return backgroundPixel(bar, px, py, scale, Color.bar_fill()),
        .start => return paintStartPixel(bar, sampled_start, band_h, px, py, scale, .all),
        .battery => unreachable, // Animation sampled once per raster.
        .clock => return .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        .chip => unreachable, // Prepared once by renderPart.
        .tray => return paintTrayPixel(band_h, hover, press, part_x, px, py, scale),
        .capture => return paintCapturePixel(band_h, hover, press, part_x, part_width, px, py, scale),
    }
}

fn paintStartPixel(bar: *Taskbar, sampled_start: start_button.Paint, band_h: i32, px: f32, py: f32, scale: f32, layers: Layers) Color {
    const btn_size = buttonSize();
    var color = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
    if (layers != .glyph) {
        if (start_button.paintPixel(sampled_start, px, py, band_h, scale, bar.startX(), btn_size)) |sample| {
            color = (Color{ .r = sample.r, .g = sample.g, .b = sample.b, .a = sample.a }).over(color);
        }
    }
    if (layers != .body) if (bar.start_logo) |icon| {
        const mapped = start_button.mapPoint(sampled_start, px, py, band_h, bar.startX(), btn_size);
        const pad: f32 = @floatFromInt(@divTrunc(btn_size - startIconSize(), 2));
        const logical: f32 = @floatFromInt(startIconSize());
        const ix = mapped.x - (mapped.box_x + pad);
        const iy = mapped.y - (mapped.box_y + pad);
        if (ix > -1 and iy > -1 and ix < logical + 1 and iy < logical + 1) {
            var sample = sampleIcon(icon, ix, iy, logical);
            if (ui_theme.global.start_button_icon.len == 0) {
                if (ui_theme.taskbar(.start_button_logo_color)) |tint| sample = Color.fromRgba(tint).scaled(sample.a);
            }
            color = sample.over(color);
        }
    };
    return color;
}

// The badge artwork is `ui.widgets.battery`'s; this only places it in the bar.
// `x` is measured from the badge's left edge, `py` from the bar's top.
pub fn paintBatteryPixel(bar: *Taskbar, x: f32, py: f32, scale: f32, progress: f32) Color {
    return paintBatteryBand(bar, x, py, scale, progress, battery_width, bar.box.height);
}

fn paintBatteryBand(bar: *Taskbar, x: f32, py: f32, scale: f32, progress: f32, width: i32, height: i32) Color {
    const fit = @min(1, @as(f32, @floatFromInt(width)) / battery_width);
    const trh: f32 = @floatFromInt(trayHit());
    const badge_top = (@as(f32, @floatFromInt(height)) - trh * fit) / 2;
    const sample = battery_badge.sample(x / fit, (py - badge_top) / fit, scale * fit, .{
        .percent = bar.battery_state.percent orelse 0,
        .plugged = bar.battery_state.plugged,
        .shimmer = progress,
        .height = trh,
    }, battery_badge.Colors.taskbar());
    return .{ .r = sample.r, .g = sample.g, .b = sample.b, .a = sample.a };
}

pub fn paintCapturePixel(band_h: i32, hover: f32, press: f32, tray_x: f32, tray_width: f32, px: f32, py: f32, scale: f32) Color {
    const tray_y: f32 = @floatFromInt(@divTrunc(band_h - trayHit(), 2));
    const bcx = tray_x + tray_width / 2;
    const bcy = tray_y + @as(f32, @floatFromInt(trayHit())) / 2;
    const lx = (px - bcx) / press + bcx;
    const ly = (py - bcy) / press + bcy;
    var color = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const cov = edgeCoverage(chrome.sdRoundedBox(lx, ly, tray_x, tray_y, tray_width, @floatFromInt(trayHit()), tray_radius), scale);
    if (cov > 0) {
        const fill = Color.lerp(Color.fromRgba(ui_theme.taskbar(.danger)), Color.fromRgba(ui_theme.taskbar(.window_close_hover)), hover);
        color = fill.scaled(cov).over(color);
    }
    return color;
}

/// A chip's pixels without its title: the shared button background
/// (`chip_button.paintBody`), then the icon tile over it. Full and title-only
/// repaints both start from this, so they cannot disagree.
pub fn paintChip(paint: *const ChipPaint, pixels: []u32, width: i32, height: i32, origin_x: i32, origin_y: i32, scale: f32) void {
    chip_button.paintBody(pixels, width, height, scale, paint.box(origin_x, origin_y), paint.palette, paint.sample);
    // Only the tile's own device pixels (and a pixel of feather) pay for its
    // distance field and icon sampling; the button painter already took the
    // flat interior in runs.
    const ox: f32 = @floatFromInt(origin_x);
    const oy: f32 = @floatFromInt(origin_y);
    const chip_y: f32 = @floatFromInt(@divTrunc(paint.bar_height - chipSize(), 2));
    const tile_x = paint.tileX();
    const tile_y = chip_y + @as(f32, @floatFromInt(chipPad()));
    const tile: f32 = @floatFromInt(tileSize());
    const x0: usize = @intFromFloat(std.math.clamp(@floor((tile_x - 1 - ox) * scale), 0, @as(f32, @floatFromInt(width))));
    const x1: usize = @intFromFloat(std.math.clamp(@ceil((tile_x + tile + 1 - ox) * scale), 0, @as(f32, @floatFromInt(width))));
    const y0: usize = @intFromFloat(std.math.clamp(@floor((tile_y - 1 - oy) * scale), 0, @as(f32, @floatFromInt(height))));
    const y1: usize = @intFromFloat(std.math.clamp(@ceil((tile_y + tile + 1 - oy) * scale), 0, @as(f32, @floatFromInt(height))));
    const stride: usize = @intCast(width);
    for (y0..y1) |dy| {
        const py = oy + (@as(f32, @floatFromInt(dy)) + 0.5) / scale;
        for (x0..x1) |dx| {
            const px = ox + (@as(f32, @floatFromInt(dx)) + 0.5) / scale;
            const index = dy * stride + dx;
            if (tileOver(paint, px, py, scale, pixels[index])) |color| pixels[index] = color.argb();
        }
    }
}

/// The icon tile over the premultiplied pixel `under` at (`px`, `py`), or null
/// where the tile does not reach.
fn tileOver(paint: *const ChipPaint, px: f32, py: f32, scale: f32, under: u32) ?Color {
    const chip = paint.chip;
    const chip_y: f32 = @floatFromInt(@divTrunc(paint.bar_height - chipSize(), 2));
    const tile_x = paint.tileX();
    const tile_y = chip_y + @as(f32, @floatFromInt(chipPad()));
    const tile: f32 = @floatFromInt(tileSize());
    const tile_cov = edgeCoverage(chrome.sdRoundedBox(px, py, tile_x, tile_y, tile, tile, tile_radius), scale);
    if (tile_cov == 0) return null;
    var color = Color.fromPremultiplied(under);
    if (chip.icon) |icon| {
        return sampleIcon(icon, px - tile_x, py - tile_y, tile).scaled(tile_cov).over(color);
    }
    const style = tileStyle(chip.kind);
    const fill = switch (style.fill) {
        .solid => |solid| solid,
        .gradient => |gradient| gradientColor(gradient.a, gradient.b, px, py, tile_x, tile_y, tile, tile),
    };
    color = fill.scaled(tile_cov).over(color);
    if (style.hairline) {
        const stroke = edgeCoverage(@abs(chrome.sdRoundedBox(px, py, tile_x, tile_y, tile, tile, tile_radius)) - 0.6, scale);
        if (stroke > 0) color = Color.hairline().scaled(stroke).over(color);
    }
    if (glyphSd(chip.kind, (px - tile_x - tile / 2) / icon_scale, (py - tile_y - tile / 2) / icon_scale)) |distance| {
        const glyph_cov = edgeCoverage(distance * icon_scale, scale);
        if (glyph_cov > 0) color = Color.glyph.scaled(glyph_cov).over(color);
    }
    return color;
}

pub fn paintTrayPixel(band_h: i32, hover: f32, press: f32, tray_x: f32, px: f32, py: f32, scale: f32) Color {
    const tray_y: f32 = @floatFromInt(@divTrunc(band_h - trayHit(), 2));
    const bcx = tray_x + @as(f32, @floatFromInt(trayHit())) / 2;
    const bcy = tray_y + @as(f32, @floatFromInt(trayHit())) / 2;
    const lx = (px - bcx) / press + bcx;
    const ly = (py - bcy) / press + bcy;
    var color = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
    if (hover > 0) {
        const cov = edgeCoverage(chrome.sdRoundedBox(lx, ly, tray_x, tray_y, @floatFromInt(trayHit()), @floatFromInt(trayHit()), tray_radius), scale);
        if (cov > 0) color = Color.hover_fill().scaled(hover * cov).over(color);
    }
    // SVG glyphs are painted once after this background raster.
    return color;
}

fn backgroundPixel(bar: *Taskbar, px: f32, py: f32, scale: f32, fill: Color) Color {
    return shape.background(Color, .{
        .width = @floatFromInt(bar.box.width),
        .height = @floatFromInt(bar.box.height),
        .radius = shape.effectiveRadius(barRadius(), @min(bar.box.width, bar.box.height)),
        .outline = ui_theme.global.taskbar_outline_width,
        .flush = bar.flush,
        .top = bar.position == .top,
        .side = if (bar.position.vertical()) bar.position else null,
    }, px, py, scale, fill, Color.outline());
}

/// The glass effect whose blur colors the clock and the tray glyph layers
/// black or white (`sn.Buffer.setContrastEffect`): the bar's own, by serial,
/// and only while Clear Air shows. Every other material, the conventional
/// background and a bar without glass (serial 0) keep the theme color.
pub fn contrastEffect(
    preset: @import("../effects/popup_material.zig").Preset,
    presentation: @import("../effects/material_scene.zig").Material.Presentation,
    effect_serial: u64,
) u64 {
    return if (preset == .clear and presentation == .clear) effect_serial else 0;
}

/// Reconcile after reveal, independently of foreground raster dirt.
pub fn syncMaterial(bar: *Taskbar) void {
    const scene = @import("../effects/material_scene.zig");
    const glass = @import("../glass.zig");
    const config = bar.server.config.compositor;
    const look = scene.currentTaskbar(bar.server);
    if (!config.taskbar_material_enabled or look == null or bar.parked or bar.fullscreen_hidden or bar.buffer_node.opacity <= 0) {
        hideMaterial(bar);
        return;
    }
    if (bar.background_dirty or bar.background_outline == null) {
        prepareBackgroundPair(bar) catch {
            hideMaterial(bar);
            bar.background_dirty = true;
            bar.dirty = true;
            return;
        };
    }
    const output = @import("../Output.zig").fromWlr(bar.wlr_output) orelse {
        hideMaterial(bar);
        return;
    };
    const tint = Color.bar_fill();
    const result = bar.material.syncChecked(output, bar.buffer_node, .{
        .taskbar = true,
        .final = .{ .x = 0, .y = 0, .width = bar.box.width + bar.bleed.x, .height = bar.box.height + bar.bleed.y },
        .radius = shape.effectiveRadius(barRadius(), @min(bar.box.width, bar.box.height)),
        .fill = .{ tint.r, tint.g, tint.b, tint.a },
    });
    const active = result != .conventional;
    if (active != bar.background_material_active) presentBackground(bar, active);
    glass.Effect.setSigma(bar.glass_effect, if (active) look.?.blur else 0);
    // Read the serial every sync: a recreated effect is picked up at once, and a
    // stale one would only match nothing (theme color). The raster is untouched.
    const serial = contrastEffect(look.?.preset, result, glass.Effect.serial(bar.glass_effect));
    for (bar.chips.items) |*chip| {
        if (chip.title_glyph_node) |glyph| {
            const chosen = if (chip.title_split) serial else 0;
            glyph.setContrastEffect(chosen);
            traceTitleEffect(bar, chip, chosen);
        }
    }
    bar.clock_node.setContrastEffect(serial);
    bar.start_glyph_node.setContrastEffect(if (bar.start_split) serial else 0);
    for (bar.tray_glyph_nodes, bar.tray_split) |node, split| node.setContrastEffect(if (split) serial else 0);
}

pub fn hideMaterial(bar: *Taskbar) void {
    for (bar.chips.items) |*chip| {
        if (chip.title_glyph_node) |glyph| {
            glyph.setContrastEffect(0);
            traceTitleEffect(bar, chip, 0);
        }
    }
    bar.clock_node.setContrastEffect(0);
    bar.start_glyph_node.setContrastEffect(0);
    for (bar.tray_glyph_nodes) |node| node.setContrastEffect(0);
    bar.material.hide();
    if (bar.background_material_active) presentBackground(bar, false);
    @import("../glass.zig").Effect.setSigma(bar.glass_effect, 0);
}

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

fn titleContrastTrace() bool {
    const State = struct {
        var enabled: ?bool = null;
    };
    if (State.enabled == null) {
        State.enabled = if (getenv("REDIWM_D3_TRACE")) |value| std.mem.eql(u8, std.mem.span(value), "1") else false;
    }
    return State.enabled.?;
}

fn traceTitleEffect(bar: *Taskbar, chip: *Taskbar.ChipState, serial: u64) void {
    if (!titleContrastTrace()) return;
    if (chip.title_trace_serial == serial) return;
    chip.title_trace_serial = serial;
    std.log.info("D3_TRACE effect chip={d} serial={d} split={any} bar={d},{d},{d},{d} scale={d} parked={any} fullscreen_hidden={any}", .{
        chip.toplevel.id,     serial,     chip.title_split,      bar.box.x, bar.box.y, bar.box.width, bar.box.height,
        bar.wlr_output.scale, bar.parked, bar.fullscreen_hidden,
    });
}
