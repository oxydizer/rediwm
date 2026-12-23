//! Sizing and relayout, loading and prefetching icons, painting and presentation.

const std = @import("std");
const glass = @import("../glass.zig");
const popup_foreground = @import("../popup_foreground.zig");
const wlr = @import("wlroots");
const gpa = @import("../main.zig").gpa;
const anim = @import("ui").anim;
const geometry = @import("../geometry.zig");
const panel_buffer = @import("../panel_buffer.zig");
const panel_present = @import("../panel_present.zig");
const PanelBuffer = panel_buffer.PanelBuffer;
const Taskbar = @import("../Taskbar.zig");
const Output = @import("../Output.zig");
const icon_service = @import("../icon_service.zig");
const ui = @import("ui");
const theme = ui.theme;
const model_mod = @import("model.zig");
const size_mod = @import("size.zig");
const SearchResult = model_mod.SearchResult;
const log = std.log.scoped(.start_menu);
const panel = @import("panel.zig");
const slide_distance = panel.slide_distance;
const updateIcon = panel.updateIcon;
const menuPalette = panel.menuPalette;
const StartMenu = @import("StartMenu.zig");
const menu_view = @import("menu_view.zig");
const menu_start = @import("menu_start.zig");
const menu_list = @import("menu_list.zig");
const Widget = ui.layout.Widget;

/// The size the theme asks for on this menu's output, before the caps in
/// `relayout`: its own values, else the automatic ones (`size.zig`).
pub fn wantedSize(menu: *StartMenu) size_mod.Size {
    var box: wlr.Box = undefined;
    menu.server.output_layout.getBox(menu.wlr_output, &box);
    if (menu.mode == .emoji) return .{ .width = 520, .height = 550 };
    if (menu.mode == .clipboard) return .{ .width = 680, .height = 628 };
    if (menu.mode == .launcher) return .{
        .width = if (theme.global.start_menu_width > 0) theme.global.start_menu_width else 768,
        .height = if (theme.global.start_menu_max_height > 0) theme.global.start_menu_max_height else 540,
    };
    return size_mod.wanted(theme.global, @floatFromInt(box.width), @floatFromInt(box.height));
}

/// The panel's size on this output: the wanted size, kept on screen.
pub fn targetSize(menu: *StartMenu) size_mod.Size {
    var output_box: wlr.Box = undefined;
    menu.server.output_layout.getBox(menu.wlr_output, &output_box);
    const wanted = menu.wantedSize();
    const max_allowed_h = @min(wanted.height, @as(f32, @floatFromInt(output_box.height)) * 0.85);
    if (menu.mode == .start and menu.server.config.compositor.taskbar_position.vertical()) {
        if (Output.fromWlr(menu.wlr_output)) |output| {
            const available = output.taskbarPopupBounds();
            return .{
                .width = @max(1, @min(wanted.width, @as(f32, @floatFromInt(available.width - 2 * popup_gap)))),
                .height = @max(1, max_allowed_h),
            };
        }
    }
    const max_allowed_w = @min(wanted.width, @as(f32, @floatFromInt(output_box.width)) - 40);
    return .{
        .width = if (menu.mode != .start) @max(1, max_allowed_w) else @max(320, max_allowed_w),
        .height = if (menu.mode != .start) @max(1, max_allowed_h) else @max(240, max_allowed_h),
    };
}

/// The width the tree is built for, as `relayout` will give the panel.
pub fn layoutWidth(menu: *StartMenu) f32 {
    return @floor(targetSize(menu).width);
}

pub fn relayout(menu: *StartMenu) void {
    menu.background.invalidate();
    var output_box: wlr.Box = undefined;
    menu.server.output_layout.getBox(menu.wlr_output, &output_box);
    if (output_box.width <= 0 or output_box.height <= 0) return;

    const target = targetSize(menu);
    const target_height = target.height;
    const target_width = target.width;

    const scroll_offset = menu.currentScrollOffset();
    // The tree is built for a width (tile columns, launcher rows): rebuild on a change.
    if (menu.panel_box.width > 0 and
        (menu.panel_box.width != @as(i32, @intFromFloat(target_width)) or menu.panel_box.height != @as(i32, @intFromFloat(target_height)))) menu.buildTree();
    menu.root.width = .{ .fixed = target_width };
    menu.root.height = .{ .fixed = target_height };
    ui.measure.measureAtScale(&menu.root, target_width, target_height, menu.wlr_output.scale);
    ui.arrange.arrange(&menu.root, 0, 0, target_width, target_height);
    menu.restoreScrollOffset(scroll_offset);

    const bottom_offset: f32 = @as(f32, @floatFromInt(Taskbar.reservedHeight())) + theme.global.start_menu_bottom_pad;
    const start_offset: f32 = if (Output.fromWlr(menu.wlr_output)) |output| if (output.taskbar) |bar| @floatFromInt(bar.startButtonBox().x - output_box.x - Taskbar.startButtonLeft()) else 0 else 0;
    const panel_left = std.math.clamp(theme.global.start_menu_left_pad + start_offset, 0, @max(0, @as(f32, @floatFromInt(output_box.width)) - target_width));

    menu.panel_box = .{
        .x = output_box.x + @as(i32, @intFromFloat(panel_left)),
        .y = if (menu.server.config.compositor.taskbar_position == .top) output_box.y + @as(i32, @intFromFloat(bottom_offset)) else output_box.y + output_box.height - @as(i32, @intFromFloat(bottom_offset)) - @as(i32, @intFromFloat(target_height)),
        .width = @intFromFloat(target_width),
        .height = @intFromFloat(target_height),
    };
    if (menu.mode == .start and menu.server.config.compositor.taskbar_position.vertical()) {
        if (Output.fromWlr(menu.wlr_output)) |output| {
            const anchor_y = if (output.taskbar) |bar| blk: {
                const button = bar.startButtonBox();
                break :blk button.y + @divTrunc(button.height, 2);
            } else output_box.y;
            menu.panel_box = output.sideTaskbarPopup(anchor_y, menu.panel_box.width, menu.panel_box.height, popup_gap) orelse menu.panel_box;
        }
    }
    // Projected, Start stands on the same base as the taskbar popups.
    if (menu.mode == .start and !menu.server.config.compositor.taskbar_position.vertical() and @import("../effects/laser_scene.zig").enabled(menu.server, .start)) {
        if (Output.fromWlr(menu.wlr_output)) |output| menu.panel_box.y = output.taskbarPopupY(menu.panel_box.height, @import("../effects/laser.zig").popup_base_gap);
    }
    // Not projected, Start points at the start button with the popups' tail
    // and stands where their panels do.
    if (chevronWanted(menu)) {
        if (Output.fromWlr(menu.wlr_output)) |output| {
            const y = output.taskbarPopupY(menu.panel_box.height + chevron_tail, popup_gap);
            menu.panel_box.y = if (menu.server.config.compositor.taskbar_position == .top) y + chevron_tail else y;
        }
    }
    if (menu.mode != .start) {
        menu.panel_box.x = output_box.x + @divTrunc(output_box.width - menu.panel_box.width, 2);
        menu.panel_box.y = output_box.y + @divTrunc(output_box.height - menu.panel_box.height, 2);
    }
    menu.dirty = true;
    syncChevron(menu);
    menu.paintContent();
    menu.applyPresentation(anim.nowMs());
}

/// Worker completions also include speculative/offscreen icons. Only a
/// changed visible raster needs a panel repaint.
pub fn iconsReady(menu: *StartMenu) void {
    if (menu.loadVisibleIcons()) menu.requestWidgetRepaint();
}

pub fn loadVisibleIcons(menu: *StartMenu) bool {
    return menu.mode != .clipboard and menu.mode != .emoji and loadStartIcons(menu);
}

/// The tiles, list rows and an open app's icon. An item's id is its slot in
/// `visible_icon_ids`: a tile's is its result index, a row's its position
/// (`list_icons` names the result whose icon it shows).
fn loadStartIcons(menu: *StartMenu) bool {
    const viewport = menu.resultsScroll() orelse return false;
    var changed = false;
    var first_visible: ?usize = null;
    var last_visible: usize = 0;
    // Start pins the app identity above the scrolling results. The centered
    // launcher retains its original back row within the result viewport.
    for (menu.root.children) |*child| {
        if (std.mem.eql(u8, child.name orelse "", "drill_header")) {
            const back = &child.children[0];
            changed = loadItemIcon(menu, &menu.root, back, &back.children[1], 32, back.kind.row.id) or changed;
        }
    }
    for (viewport.children) |*child| {
        if (std.mem.eql(u8, child.name orelse "", "drill_back")) {
            changed = loadItemIcon(menu, viewport, child, &child.children[1], 32, child.kind.row.id) or changed;
            continue;
        }
        // Rows and tiles sit at the top or in lines (pairs, grid rows).
        const items: []Widget = if (child.kind == .row) @as(*[1]Widget, child) else child.children;
        for (items) |*item| {
            const name = item.name orelse "";
            if (std.mem.eql(u8, name, "app_row")) {
                const position = item.kind.row.id;
                const icon = if (position < menu.list_icons.len) menu.list_icons[position] else null;
                changed = loadItemIcon(menu, viewport, item, &item.children[0], menu_view.row_icon, icon) or changed;
                if (visible(viewport, item)) if (menu_list.appAt(menu, position)) |index| {
                    if (first_visible == null) first_visible = index;
                    last_visible = index;
                };
            } else if (std.mem.eql(u8, name, "app_tile")) {
                changed = loadItemIcon(menu, viewport, item, &item.children[1], menu_view.tile_icon, item.kind.row.id) or changed;
            }
        }
    }
    // App rows come first, in result order, so they prefetch by result.
    if (!menu_start.showingHome(menu) and !menu_list.commandMode(menu)) menu.prefetchAhead(viewport.kind.scroll_container.scroll_offset, first_visible, last_visible);
    return changed;
}

fn visible(viewport: *const ui.layout.Widget, item: *const ui.layout.Widget) bool {
    return item.computed_y + item.computed_height > viewport.computed_y and item.computed_y < viewport.computed_y + viewport.computed_height;
}

fn loadItemIcon(menu: *StartMenu, viewport: *const ui.layout.Widget, item: *ui.layout.Widget, image: *ui.layout.Widget, size: f32, result: ?usize) bool {
    const slot = item.kind.row.id;
    if (slot >= menu.visible_icon_ids.len) return false;
    const index = result orelse menu.model.results.len;
    const lookup = if (!visible(viewport, item) or index >= menu.model.results.len)
        icon_service.Lookup.missing
    else if (menu.model.results[index].icon) |name|
        menu.server.iconLookup(name, geometry.devicePixels(@intFromFloat(size), menu.wlr_output.scale))
    else
        icon_service.Lookup.missing;
    if (!updateIcon(&image.kind.image, &menu.visible_icon_ids[slot], lookup)) return false;
    image.markPaintDirty();
    return true;
}

// Step 5 (scroll-direction + initial-results prefetch) and step 6
// (stale-interest cancellation), folded into one pass since they're two
// halves of the same decision: once the visible viewport or result set
// has moved since the last paint, whatever was speculatively queued for
// the *old* one is no longer useful, so cancel it before queuing fresh
// prefetch for the new one. `results.ptr` changing is a cheap, reliable
// "new query/category" signal — `Model.update` always rebuilds
// `results` from a fresh arena allocation, even for identical content.
// Recent-card icons are visible lookups handled alongside the list above.
pub fn prefetchAhead(menu: *StartMenu, scroll_offset: f32, first_visible: ?usize, last_visible: usize) void {
    const results_ptr: [*]const SearchResult = menu.model.results.ptr;
    const results_changed = !menu.prefetch_initialized or results_ptr != menu.prefetch_results_ptr;
    const scroll_changed = menu.prefetch_initialized and scroll_offset != menu.prefetch_scroll_offset;
    const stale = results_changed or scroll_changed;

    defer {
        menu.prefetch_results_ptr = results_ptr;
        menu.prefetch_scroll_offset = scroll_offset;
        menu.prefetch_initialized = true;
    }
    if (!stale) return;
    menu.server.iconCancelSpeculative();

    const first = first_visible orelse return; // nothing on screen (empty results) to prefetch around
    const visible_count = last_visible - first + 1;
    const size_px = geometry.devicePixels(@intFromFloat(menu_view.row_icon), menu.wlr_output.scale);
    // A fresh query/category has no established scroll direction of its
    // own yet: prefetch forward from what's visible, matching "initial
    // menu results" in the plan.
    const forward = results_changed or scroll_offset >= menu.prefetch_scroll_offset;

    if (forward) {
        var idx = last_visible + 1;
        var count: usize = 0;
        while (count < visible_count and idx < menu.model.results.len) : ({
            idx += 1;
            count += 1;
        }) {
            if (menu.model.results[idx].icon) |name| menu.server.iconPrefetch(name, size_px);
        }
    } else {
        var idx = first;
        var count: usize = 0;
        while (count < visible_count and idx > 0) : (count += 1) {
            idx -= 1;
            if (menu.model.results[idx].icon) |name| menu.server.iconPrefetch(name, size_px);
        }
    }
}

pub fn paintContent(menu: *StartMenu) void {
    if (menu.panel_box.width <= 0 or menu.panel_box.height <= 0) return;
    const scale = menu.wlr_output.scale;
    const buf = PanelBuffer.createRetained(menu.panel_box.width, menu.panel_box.height, scale, &menu.background) catch |err| {
        log.err("StartMenu.paintContent: could not create buffer: {}", .{err});
        return;
    };

    const started = panel_present.nowNs();
    _ = menu.loadVisibleIcons();
    var renderer = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
    renderer.palette = menuPalette();
    renderer.animate_text_caret = true;
    const adaptive = menu.wantsMaterial() and popup_foreground.Surface.wanted(menu.server);
    var frame: ?popup_foreground.Frame = if (adaptive)
        popup_foreground.Frame.init(menu.panel_box.width, menu.panel_box.height, scale, 1) catch null
    else
        null;
    defer if (frame) |*ink| ink.atlas.base.drop();
    if (frame) |*ink| ink.bind(&renderer);
    // Each split frame needs a complete atlas. Ordinary Start retains its
    // existing incremental renderer; backdrop-only updates never call this.
    if (adaptive or menu.foreground.active) menu.background.invalidate();
    ui.input.active_dispatcher = &menu.dispatcher;
    menu.background.paintIncremental(gpa, &menu.root, &renderer, &buf.stamp);
    ui.input.active_dispatcher = null;
    const elapsed_ns = panel_present.nowNs() -| started;

    const projecting = menu.projector.on() and
        !menu.projector.settled(anim.nowMs());
    menu.foreground.publish(menu.buffer_node, buf, if (frame) |*ink| ink else null, scale, adaptive);
    buf.publish(menu.buffer_node, scale, if (projecting) null else menu.background.damage);
    menu.buffer_node.setDestSize(menu.panel_box.width, menu.panel_box.height);
    buf.base.drop();
    panel_present.addPaint(elapsed_ns);
    menu.previews.chrome_stamp +%= 1;
    menu.dirty = false;
}

pub fn applyPresentation(menu: *StartMenu, now_ms: i64) void {
    if (menu.panel_box.width <= 0 or menu.panel_box.height <= 0) return;
    const progress = menu.slide.value(now_ms);
    // Keep the rounded blur inside a straight corner cut, as on the dock.
    const radius = @max(theme.global.start_menu_radius, theme.global.start_menu_bevel * 1.71);
    const clear = menu.wantsMaterial() and popup_foreground.clearAir(menu.server);
    const visual_blur = @max(materialBlur(menu), if (menu.usesStartSurfaceEffects()) @import("../effects/laser_scene.zig").blur(menu.server) else 0);
    if (clear and visual_blur <= 0) {
        glass.Effect.detach(menu.glass_effect);
        menu.glass_effect = null;
    } else if (menu.glass_effect == null) {
        menu.glass_effect = glass.Engine.attach(menu.server.glass_engine, menu.buffer_node, &menu.buffer_node.node, .panel);
    }
    if (menu.projector.on()) {
        if (@import("../Output.zig").fromWlr(menu.wlr_output)) |output| if (output.taskbar) |bar| menu.projector.retrigger(bar.startButtonBox());
        _ = menu.projector.present(menu.buffer_node, menu.panel_box, now_ms);
        if (menu.chevron) |chevron| chevron.node.setEnabled(false);
        glass.Effect.configure(menu.glass_effect, radius, menu.buffer_node.opacity);
    } else {
        const position = menu.server.config.compositor.taskbar_position;
        panel_present.applyTaskbarSlide(menu.buffer_node, menu.panel_box, progress, slide_distance, position);
        if (menu.chevron) |chevron| if (chevronWanted(menu)) panel_present.applyTaskbarSlide(chevron, menu.chevron_box, progress, slide_distance, position);
        glass.Effect.configure(menu.glass_effect, radius, progress);
    }
    // Clear Air with zero blur detached above; otherwise 0 uses the theme.
    glass.Effect.setSigma(menu.glass_effect, visual_blur);
    if (menu.wantsMaterial()) {
        if (@import("../Output.zig").fromWlr(menu.wlr_output)) |output| menu.material.sync(output, menu.buffer_node, .{
            .final = menu.panel_box,
            .radius = theme.global.start_menu_radius,
            .reveal = menu.projector.reveal,
            .projected = true,
            .fill = theme.global.start_menu_bg,
        });
    } else {
        // Do not leave a moving Start material in the global frame hub.
        menu.material.release();
    }
    menu.projector.restack(menu.buffer_node, &menu.material);
    menu.foreground.place(menu.server, menu.buffer_node, menu.projector.reveal, menu.glass_effect);
    if (menu.state == .opening and (menu.slide.settled(now_ms) or panel_present.slideOffset(progress, slide_distance) == 0)) menu.state = .open;
}

/// The backdrop blur the menu's background material asks for, 0 for none.
fn materialBlur(menu: *const StartMenu) f32 {
    if (!menu.wantsMaterial()) return 0;
    const look = @import("../effects/material_scene.zig").current(menu.server) orelse return 0;
    return look.blur;
}

/// The popups' tail and gap (`battery_popup.zig` and the rest).
const chevron_tail: i32 = 16;
const popup_gap: i32 = 12;

/// Unprojected Start always keeps its conventional tail, including over
/// blurred backdrops. The independent popup-material switch cannot hide it.
fn chevronWanted(menu: *const StartMenu) bool {
    return menu.mode == .start and !menu.server.config.compositor.taskbar_position.vertical() and
        !menu.server.config.compositor.start_projection and !menu.projector.on();
}

/// Paint and place the chevron under the panel, its tip over the start
/// button; hidden when not wanted.
fn syncChevron(menu: *StartMenu) void {
    const bar = if (Output.fromWlr(menu.wlr_output)) |output| output.taskbar else null;
    if (!chevronWanted(menu) or bar == null or menu.panel_box.width <= 0) {
        if (menu.chevron) |chevron| chevron.node.setEnabled(false);
        return;
    }
    const chevron = menu.chevron orelse blk: {
        const node = menu.server.overlay_tree.createSceneBuffer(null) catch return;
        node.setFilterMode(.bilinear);
        node.node.placeAbove(&menu.buffer_node.node);
        menu.chevron = node;
        break :blk node;
    };
    const button = bar.?.startButtonBox();
    const margin: i32 = @as(i32, @intFromFloat(@ceil(theme.global.start_menu_radius))) + chevron_tail;
    const tip = std.math.clamp(button.x + @divTrunc(button.width, 2), menu.panel_box.x + margin, @max(menu.panel_box.x + margin, menu.panel_box.x + menu.panel_box.width - margin));
    const top = menu.server.config.compositor.taskbar_position == .top;
    // One row over the panel's edge, as the popups' tail covers its border.
    const width = 2 * chevron_tail + 2;
    const height = chevron_tail + 1;
    menu.chevron_box = .{
        .x = tip - chevron_tail - 1,
        .y = if (top) menu.panel_box.y - chevron_tail else menu.panel_box.y + menu.panel_box.height - 1,
        .width = width,
        .height = height,
    };
    const scale = menu.wlr_output.scale;
    const buf = PanelBuffer.create(width, height, scale) catch return;
    defer buf.base.drop();
    const palette = menuPalette();
    @import("../popup_style.zig").paintTail(buf, scale, @floatFromInt(height), @floatFromInt(chevron_tail), @floatFromInt(chevron_tail + 1), palette.start_menu_bg, palette.start_menu_border, top);
    chevron.setBuffer(&buf.base);
    chevron.setDestSize(width, height);
    chevron.node.setEnabled(true);
}
