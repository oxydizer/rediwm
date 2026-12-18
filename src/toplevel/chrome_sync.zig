//! Toplevel chrome sync: titlebar, shadow, resize grab, shape and borders.

const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const glass = @import("../glass.zig");
const sn = @import("../node.zig");
const col = @import("../color.zig");
const chrome = @import("../chrome.zig");
const geometry = @import("../geometry.zig");
const icon_service = @import("../icon_service.zig");
const resize = @import("../resize.zig");
const projection = @import("../projection.zig");
const theme = @import("ui").theme;
const stats = @import("../ipc/stats.zig");
const xdg = @import("../xdg.zig");
const border_glow = @import("ui").border_glow;
const gpa = @import("../main.zig").gpa;
const log = std.log.scoped(.toplevel);
const rail = @import("rail.zig");
const titlebar_stretch = Toplevel.titlebar_stretch;
const applySizeClip = Toplevel.applySizeClip;
const nowMs = Toplevel.nowMs;

/// Repaint theme-dependent chrome. `rebuild_shadow` is true here: a theme edit can change the shadow's
/// color/size, so already-open windows must pick it up immediately, same as
/// border/titlebar colors already do.
pub fn refreshTheme(toplevel: *Toplevel) void {
    paintTheme(toplevel, true);
}

/// Chrome colors and metrics, without moving a tiled window. A settings drag
/// uses this; the commit refits (`refreshTheme`).
pub fn repaintTheme(toplevel: *Toplevel) void {
    paintTheme(toplevel, false);
}

fn paintTheme(toplevel: *Toplevel, refit: bool) void {
    defer @import("../auto_tiling.zig").observe(toplevel);
    const geometry_changed = if (toplevel.last_titlebar) |memo|
        (memo.rail != null) != toplevel.verticalChrome() or
            toplevel.rail.band != rail.secondaryBand(toplevel) or
            memo.chrome_height != theme.global.chrome_height or memo.border_width != chrome.frameBorder()
    else
        false;
    if (toplevel.hasRail()) {
        toplevel.clearChromeCache();
        toplevel.rail.title.key = null;
        toplevel.rail.fly.key = null;
    }
    switch (toplevel.backend) {
        .placeholder => |*placeholder| col.setRect(placeholder.body_rect, col.Straight.fromRgba(theme.global.window_bg).premultiply()),
        .shell => |*shell| if (shell.control_center) |cc| cc.requestRepaint(),
        else => {},
    }
    syncChrome(toplevel, true, nowMs()) catch |err| {
        log.warn("refreshTheme: could not rebuild chrome: {}", .{err});
    };
    if (refit and geometry_changed) refitFrame(toplevel);
}

/// Negotiated frames change on the acknowledging commit. X11 and Wayland
/// windows without a decoration protocol can change immediately.
pub fn refreshDecorations(toplevel: *Toplevel) void {
    if (toplevel.decoration) |decoration| decoration.applyMode();
    if (toplevel.kde_decoration) |decoration| decoration.applyMode(false);
    const decorated = toplevel.hasServerDecorations();
    const border_only = decorated and @import("chrome_metrics.zig").borderOnlyChrome(toplevel);
    if (toplevel.titlebar_buffer.node.enabled == decorated and
        toplevel.last_border_only_chrome == border_only and
        toplevel.rail.visibility == rail.headerVisibility(toplevel)) return;
    toplevel.syncChrome(true, nowMs()) catch |err| {
        log.warn("could not update window decorations: {}", .{err});
    };
    if (toplevel.backend == .xwayland and toplevel.in_world and toplevel.layout() == .floating) {
        const size = toplevel.clientGeometry();
        _ = toplevel.requestSize(size.width, size.height);
    }
}

fn refitFrame(toplevel: *Toplevel) void {
    if (toplevel.in_world) {
        if (toplevel.maximized and !toplevel.fullscreen) {
            if (toplevel.currentOutput()) |out| toplevel.setMaximizedOn(out);
        } else if (toplevel.tile) |tile| {
            if (toplevel.currentOutput()) |out| toplevel.setTiledOn(out, tile);
        }
    }
}

/// Keeps `IconService`'s refcount in sync with whatever icon this titlebar
/// last displayed (`toplevel.last_titlebar.?.icon`), so a future eviction
/// pass can tell a live titlebar's icon apart from an unreferenced one.
/// No-op when the icon didn't change (the common case: most `syncChrome`
/// calls are unrelated commits/hover changes on an already-resolved icon).
pub fn updateHeldIcon(toplevel: *Toplevel, new_icon: ?icon_service.Entry) void {
    const old_id: ?u64 = if (toplevel.last_titlebar) |prev| (if (prev.icon) |entry| entry.id else null) else null;
    const new_id: ?u64 = if (new_icon) |entry| entry.id else null;
    if (old_id == new_id) return;
    if (new_id) |id| toplevel.server.iconAcquire(id);
    if (old_id) |id| toplevel.server.iconRelease(id);
}

/// Releases whatever icon handle this titlebar currently holds, if any.
/// Called before dropping `last_titlebar` outside of the normal
/// `updateHeldIcon` path (window destroyed, decorations turned off).
pub fn releaseIcon(toplevel: *Toplevel) void {
    if (toplevel.last_titlebar) |prev| {
        if (prev.icon) |entry| toplevel.server.iconRelease(entry.id);
    }
}

/// Density of the sharpest output touched by the displayed frame. Keep the
/// previous density while offscreen to avoid repainting invisible windows.
pub fn syncOutputScale(toplevel: *Toplevel) void {
    var origin = toplevel.server.world.toLayout(@floatFromInt(toplevel.x), @floatFromInt(toplevel.y));
    var width = @as(f64, @floatFromInt(toplevel.chrome_width)) * toplevel.zoom();
    var height = @as(f64, @floatFromInt(toplevel.chrome_height)) * toplevel.zoom();
    if (@import("../world/overview_cards.zig").find(&toplevel.server.world.overview, toplevel.id)) |card| {
        origin = .{ .x = card.presented.x, .y = card.presented.y };
        width = card.presented.width;
        height = card.presented.height;
    }
    var scale: f32 = 0;
    const home = @import("../workspaces.zig").outputFor(toplevel);
    var iterator = toplevel.server.outputs.iterator(.forward);
    while (iterator.next()) |out| {
        if (home != null and out != home) continue;
        if (!out.isLogicallyEnabled()) continue;
        const box = out.cached_box;
        if (origin.x < @as(f64, @floatFromInt(box.x)) + @as(f64, @floatFromInt(box.width)) and
            origin.y < @as(f64, @floatFromInt(box.y)) + @as(f64, @floatFromInt(box.height)) and
            origin.x + width > @as(f64, @floatFromInt(box.x)) and
            origin.y + height > @as(f64, @floatFromInt(box.y)))
        {
            scale = @max(scale, out.wlr_output.scale);
        }
    }
    if (scale == 0 or scale == toplevel.render_scale) return;
    toplevel.render_scale = scale;
    toplevel.syncChrome(true, nowMs()) catch |err| {
        log.warn("output scale: could not rebuild chrome: {}", .{err});
    };
}

pub fn clearChromeCache(toplevel: *Toplevel) void {
    if (toplevel.cached_titlebar) |buffer| buffer.base.drop();
    toplevel.cached_titlebar = null;
}

/// `rebuild_shadow` is false on a pure hover repaint, which cannot change the
/// shadow; geometry and theme changes pass true.
/// Every change goes through node and projection setters, which ask for a
/// frame themselves: a client commit that changes nothing schedules none.
pub fn syncChrome(toplevel: *Toplevel, rebuild_shadow: bool, now_ms: i64) !void {
    defer if (toplevel.server.input.grabbed_toplevel == toplevel) toplevel.server.input.updateGrabBorderGlow();
    const geometry_box = toplevel.clientGeometry();
    if (geometry_box.width <= 0 or geometry_box.height <= 0) return;
    defer toplevel.syncSidebarGlass(geometry_box.width, geometry_box.height);
    const paired = @import("paired_resize.zig");
    const offset = paired.contentOffset(toplevel, geometry_box);
    defer paired.syncFill(toplevel, geometry_box) catch {};

    const decorated = toplevel.hasServerDecorations();
    const pinned = toplevel.rail.visibility == .always_visible;
    rail.syncLayout(toplevel);
    const border_only = decorated and @import("chrome_metrics.zig").borderOnlyChrome(toplevel);
    const changed = toplevel.titlebar_buffer.node.enabled != decorated or
        toplevel.last_border_only_chrome != border_only or pinned != (toplevel.rail.visibility == .always_visible);
    toplevel.last_border_only_chrome = border_only;
    defer if (changed and toplevel.in_world and !toplevel.fullscreen and !toplevel.isFullscreen()) {
        refitFrame(toplevel);
        @import("../auto_tiling.zig").observe(toplevel);
    };
    toplevel.titlebar_buffer.node.setEnabled(decorated);
    for (toplevel.frame_fills) |rect| rect.node.setEnabled(decorated);
    // A decorated window's border is the shape's ring; the rects only outline
    // windows that draw their own decorations.
    for (toplevel.border_rects) |rect| rect.node.setEnabled(!decorated and toplevel.hasWorkspaceFocusBorder());
    if (!decorated) {
        toplevel.releaseIcon();
        toplevel.clearChromeCache();
        toplevel.last_titlebar = null;
        toplevel.shadow_tree.node.setEnabled(false);
        toplevel.resize_grab.node.setEnabled(false);
        toplevel.content_tree.node.setPosition(offset.x, offset.y);
        const animated = visualChromeSize(toplevel, now_ms, geometry_box.width, geometry_box.height);
        toplevel.chrome_width = animated.w;
        toplevel.chrome_height = animated.h;
        applySizeClip(toplevel);
        toplevel.hovered = false;
        toplevel.hovered_control = null;
        toplevel.hover_anim.cancel(0);
        toplevel.resetChip();
        toplevel.last_painted_hover = 0;
        toplevel.syncBorders(animated.w, animated.h);
        toplevel.applyShape();
        try toplevel.syncInnerBorder();
        try toplevel.syncControlBand();
        try toplevel.syncCornerAccents();
        try @import("border_close.zig").sync(toplevel, now_ms);
        return;
    }

    const radius: f32 = toplevel.cornerRadius();
    const natural_w = geometry_box.width + toplevel.horizontalFrame();
    const natural_h = geometry_box.height + toplevel.titlebarHeight() + chrome.frameBorder();
    const animated = visualChromeSize(toplevel, now_ms, natural_w, natural_h);
    const displayed = rail.frame(toplevel, animated.w, animated.h, now_ms);
    const width = displayed.w;
    const height = displayed.h;
    const window_title = if (border_only) "" else toplevel.title();
    const app_id = toplevel.appId();
    const icon_side = if (toplevel.verticalChrome()) @as(i32, 64) else toplevel.chromeMetrics().iconSize();
    const icon: ?icon_service.Entry = if (border_only) null else switch (toplevel.server.iconLookup(app_id, geometry.devicePixels(icon_side, toplevel.render_scale))) {
        .ready => |ready| ready,
        .pending => null,
        // Every server-decorated window shows an icon: it opens the window menu.
        .missing => fallbackIcon(geometry.devicePixels(icon_side, toplevel.render_scale)),
    };
    const hover = toplevel.hover_anim.value(now_ms);
    const chip_alpha = if (chrome.border_controls) 0 else toplevel.chip_alpha.value(now_ms);
    // Only a window with published tabs has a strip. Others skip the 4 KiB scratch, which
    // ReleaseSafe would fill on every client commit.
    const tab_storage = if (toplevel.hasTabStrip()) try gpa.create([@import("ui").tab_strip.max_tabs]@import("../chrome_tabs.zig").Tab) else null;
    defer if (tab_storage) |storage| gpa.destroy(storage);
    toplevel.chrome_width = width;
    toplevel.chrome_height = height;
    var state: chrome.ChromeState = .{
        .tabs = toplevel.tabStrip(tab_storage),
        .active = toplevel.activated,
        .workspace_focus = toplevel.hasWorkspaceFocusBorder(),
        .maximized = toplevel.isMaximized(),
        .density = toplevel.chromeDensity(),
        .title = window_title,
        .scale = toplevel.render_scale,
        .hover = hover,
        // An invisible chip has no position: keeps the raster memo stable.
        .chip_pos = if (chip_alpha > 0) toplevel.chip_pos.value(now_ms) else 0,
        .chip_alpha = chip_alpha,
        .icon = icon,
        .controls = !chrome.border_controls,
    };
    const insets = toplevel.controlInsets();
    state.inset_left = insets.left;
    state.inset_right = insets.right;
    state.outline = toplevel.shapePolygon(width, height);
    if (state.tabs.tabs.len > 0) {
        const tabs = @import("../chrome_tabs.zig");
        const strip_geometry = tabs.geometry(state.controlsWidth(width), state.density, state.tabs);
        if (state.tabs.hasSpinner(strip_geometry)) state.tabs.spinner_phase = @import("ui").widgets.progress_ring.frame(now_ms);
    }

    if (state.tabs.rail) |layout| {
        if (layout.separate) {
            try rail.overlays(toplevel, state, now_ms);
            state.tabs = .{};
        }
    }
    const bounds: chrome.Rect = if (state.tabs.rail) |layout| layout.bounds() else .{ .x = 0, .y = 0, .w = width, .h = toplevel.titlebarHeight() };
    const catalog = if (state.tabs.rail != null and state.tabs.rail.?.wide) toplevel.server.start_menu_catalog.retainSnapshot() else null;
    defer if (catalog) |snapshot| snapshot.release();
    if (state.tabs.rail != null) {
        state.rail_app = app_id;
        if (catalog) |snapshot| {
            if (@import("../start_menu/applications.zig").entryForAppId(snapshot.entries, app_id)) |entry| state.rail_app = entry.name;
        }
        state.rail_hover = toplevel.rail.hover;
        if (state.rail_hover == .collapse or state.rail_hover == .toggle)
            state.rail_highlight = toplevel.rail.highlight.value(now_ms);
        state.hover = 0;
        try rail.overlays(toplevel, state, now_ms);
    }
    const title_memo = chrome.TitlebarMemo.capture(bounds.w, if (border_only) null else toplevel.titlePtr(), state);
    const skip_titlebar = toplevel.cached_titlebar != null and if (toplevel.last_titlebar) |prev| prev.eql(title_memo) or toplevel.stretchesTitlebar(prev, title_memo, now_ms) else false;
    if (!skip_titlebar) {
        const rendered = if (toplevel.cached_titlebar != null and toplevel.last_titlebar != null and toplevel.last_titlebar.?.reusableFor(title_memo))
            chrome.ChromeBuffer.createUpdated(toplevel.cached_titlebar.?, state, toplevel.last_titlebar.?.title_ptr != title_memo.title_ptr)
        else
            chrome.ChromeBuffer.create(bounds.w, state);
        try publishTitlebar(toplevel, title_memo, rendered);
    }
    toplevel.last_painted_hover = hover;

    toplevel.titlebar_buffer.node.setPosition(bounds.x, bounds.y);
    toplevel.titlebar_buffer.setDestSize(bounds.w, bounds.h);
    @import("appearance.zig").configureTitlebarGlass(toplevel, radius);

    toplevel.syncBorders(width, height);
    toplevel.applyShape();
    try toplevel.syncInnerBorder();
    try toplevel.syncControlBand();
    try toplevel.syncCornerAccents();
    toplevel.syncResizeGrab(width, height);
    if (rebuild_shadow) try toplevel.syncShadow(width, height, radius);

    // wlr_scene_xdg_surface_create origin is the geometry top-left.
    toplevel.content_tree.node.setPosition(toplevel.clientLeft() + offset.x, toplevel.titlebarHeight() + offset.y);
    switch (toplevel.backend) {
        .placeholder => |*placeholder| placeholder.body_rect.setSize(geometry_box.width, geometry_box.height),
        else => {},
    }
    applySizeClip(toplevel);
    try @import("border_close.zig").sync(toplevel, now_ms);
}

fn publishTitlebar(toplevel: *Toplevel, memo: chrome.TitlebarMemo, rendered: anyerror!*chrome.ChromeBuffer) !void {
    const titlebar = try rendered;
    toplevel.titlebar_buffer.setBuffer(&titlebar.base);
    if (toplevel.cached_titlebar) |previous| previous.base.drop();
    toplevel.cached_titlebar = titlebar;
    // The old memo owns its pin until the new buffer is ready to publish.
    toplevel.updateHeldIcon(memo.icon);
    toplevel.last_titlebar = memo;
    stats.recordTitlebarPaint();
}

test "titlebar lifecycle preserves the old icon pin and memo on a failed render" {
    try @import("chrome_sync_tests.zig").publicationFailure(publishTitlebar);
}

pub fn syncSidebarGlass(toplevel: *Toplevel, width: i32, height: i32) void {
    const themed = switch (toplevel.backend) {
        .shell => |shell| !shell.welcome,
        .xdg => std.mem.eql(u8, toplevel.appId(), "rediwm-files") or
            std.mem.eql(u8, toplevel.appId(), "rediwm-file-chooser"),
        else => false,
    };
    const enabled = themed and theme.global.app_sidebar_blur and theme.global.app_sidebar[3] < 1;
    if (enabled and toplevel.sidebar_glass_target == null) {
        const target = toplevel.content_tree.createSceneBuffer(null) catch return;
        target.point_accepts_input = struct {
            fn accepts(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
                return false;
            }
        }.accepts;
        target.node.placeBelow(toplevel.scene_tree);
        const effect = glass.Engine.attach(toplevel.server.glass_engine, target, &target.node, .sidebar) orelse {
            target.node.destroy();
            return;
        };
        // Both nodes belong to content_tree and are freed with the window.
        toplevel.sidebar_glass_target = target;
        toplevel.sidebar_glass_effect = effect;
    }
    if (toplevel.sidebar_glass_target) |target| {
        target.node.setEnabled(enabled);
        if (enabled) {
            target.setDestSize(width, height);
            glass.Effect.configure(toplevel.sidebar_glass_effect, 0, toplevel.shape_opacity);
        }
    }
}

/// Whether a frame easing to a new size keeps its titlebar raster, stretched,
/// instead of rastering it for every frame (`ChromeBuffer.create` costs
/// milliseconds, and a reflow eases several frames at once): only the size
/// changed, the width by at most `titlebar_stretch`. The band does not depend
/// on the height, and the settled size always rasters exactly.
pub fn stretchesTitlebar(toplevel: *const Toplevel, raster: chrome.TitlebarMemo, next: chrome.TitlebarMemo, now_ms: i64) bool {
    if (toplevel.size_w.settle_ms == 0 and toplevel.size_h.settle_ms == 0) return false;
    if (toplevel.size_w.settled(now_ms) and toplevel.size_h.settled(now_ms)) return false;
    var resized = raster;
    resized.width = next.width;
    if (!resized.eql(next)) return false;
    const ratio = @as(f32, @floatFromInt(next.width)) / @as(f32, @floatFromInt(@max(raster.width, 1)));
    return @abs(ratio - 1) <= titlebar_stretch;
}

pub fn visualChromeSize(toplevel: *Toplevel, now_ms: i64, natural_w: i32, natural_h: i32) struct { w: i32, h: i32 } {
    if (@import("paired_resize.zig").target(toplevel)) |size| {
        const frame = toplevel.chromeSizeForClient(size.width, size.height);
        return .{ .w = frame.w, .h = frame.h };
    }
    if (toplevel.size_w.settle_ms == 0 and toplevel.size_h.settle_ms == 0) {
        return .{ .w = natural_w, .h = natural_h };
    }
    const w: i32 = @intFromFloat(@round(toplevel.size_w.value(now_ms)));
    const h: i32 = @intFromFloat(@round(toplevel.size_h.value(now_ms)));
    if (toplevel.size_w.settled(now_ms) and toplevel.size_h.settled(now_ms) and
        ((w == natural_w and h == natural_h) or toplevel.size_wait == .none))
    {
        toplevel.size_w.cancel(@floatFromInt(natural_w));
        toplevel.size_h.cancel(@floatFromInt(natural_h));
        return .{ .w = natural_w, .h = natural_h };
    }
    return .{ .w = @max(w, 1), .h = @max(h, 1) };
}

// The output pass draws the shadow from the window's shape; the node, without a
// buffer, carries only its footprint, the window's opacity and input. Called
// where geometry or theme may have changed, never on a hover repaint.
pub fn syncShadow(toplevel: *Toplevel, width: i32, height: i32, radius: f32) !void {
    const tokens = theme.global;
    if (tokens.window_shape.len > 0) _ = chrome.polygonsReady();
    const disabled = !chrome.shapes or toplevel.isMaximized() or tokens.shadow[3] <= 0 or tokens.shadow_size <= 0;
    const memo = chrome.ShadowMemo.capture(width, height, radius, toplevel.render_scale, disabled, toplevel.shapeKey());

    if (disabled) {
        toplevel.shadow_tree.node.setEnabled(false);
        toplevel.last_shadow = memo;
        return;
    }

    toplevel.shadow_tree.node.setEnabled(true);
    // Every client commit lands here; an unchanged memo means nothing to redo.
    if (toplevel.last_shadow) |prev| {
        if (prev.eql(memo)) return;
    }

    const margin: i32 = @intFromFloat(@ceil(tokens.shadow_size));
    const offset_x: i32 = @intFromFloat(tokens.shadowOffset()[0]);
    const offset_y: i32 = @intFromFloat(tokens.shadowOffset()[1]);
    toplevel.shadow_node.node.setPosition(-margin + offset_x, -margin + offset_y);
    toplevel.shadow_node.setDestSize(width + 2 * margin, height + 2 * margin);
    const corner: f64 = radius;
    var spec: projection.ShadowSpec = .{
        .width = width,
        .height = height,
        .radii = .{ corner, corner, corner, corner },
        .offset_x = @floatFromInt(offset_x),
        .offset_y = @floatFromInt(offset_y),
        .softness = tokens.shadow_size,
        .color = col.Straight.fromRgba(tokens.shadow).premultiply().rgba,
    };
    if (toplevel.shapePolygon(width, height)) |polygon| {
        spec.poly_count = @intCast(polygon.count);
        spec.poly = polygon.points;
        spec.radii = @splat(0);
    }
    if (!projection.setTreeShadow(&toplevel.shadow_tree.node, spec)) log.warn("could not set the window shadow ({d}x{d})", .{ width, height });
    toplevel.last_shadow = memo;
}

// Unchanged position and size are no-ops in wlroots, so this runs on every
// sync. Off while maximized, like the shadow: `startResize` refuses then.
pub fn syncResizeGrab(toplevel: *Toplevel, width: i32, height: i32) void {
    const reach: i32 = @intFromFloat(@ceil(resize.reach_outside));
    // With border controls it also carries the band of a maximized window,
    // which `chromeHitAt` keeps from resizing.
    toplevel.resize_grab.node.setEnabled((!toplevel.isMaximized() or chrome.border_controls) and !toplevel.rail.parked);
    toplevel.resize_grab.node.setPosition(-reach, -reach);
    toplevel.resize_grab.setDestSize(width + 2 * reach, height + 2 * reach);
    @import("resize_seam_visual.zig").sync(toplevel);
}

/// The shape that clips the whole window, titlebar, client and subsurfaces, in
/// the output pass (see `chrome.shapes`). Windows that draw their own
/// decorations, and fullscreen ones, have none; a maximized one has a square one,
/// for its border. Nothing changes if the shape is the one already set.
pub fn applyShape(toplevel: *Toplevel) void {
    if (!chrome.shapes) return;
    const node = &toplevel.frame_tree.node;
    if (!toplevel.hasServerDecorations() or toplevel.chrome_width <= 0 or toplevel.chrome_height <= 0) {
        _ = projection.setTreeClip(node, null);
        return;
    }
    // The polygon programs are built the first time a theme asks for an outline.
    if (theme.global.window_shape.len > 0) _ = chrome.polygonsReady();
    const radius: f64 = toplevel.cornerRadius();
    const ring = toplevel.borderColor().scale(toplevel.shape_opacity);
    var spec: projection.ClipSpec = .{
        .width = toplevel.chrome_width,
        .height = toplevel.chrome_height,
        .radii = .{ radius, radius, radius, radius },
        .border = @floatFromInt(chrome.outerBorder()),
        .border_color = ring.rgba,
    };
    if (toplevel.shapePolygon(toplevel.chrome_width, toplevel.chrome_height)) |polygon| {
        spec.poly_count = @intCast(polygon.count);
        spec.poly = polygon.points;
        spec.radii = @splat(0);
    }
    const tokens = theme.global;
    const glow = toplevel.glow_anim.value(nowMs()) * toplevel.shape_opacity;
    if (tokens.border_glow_enabled and glow * tokens.border_glow[3] >= 0.004) {
        const density = toplevel.chromeDensity();
        spec.glow_x = toplevel.glow_x;
        spec.glow_y = toplevel.glow_y;
        spec.glow_radius = @max(0.5 * tokens.border_glow_length * density, 1);
        spec.glow_depth = @max(tokens.border_glow_depth * density, 0);
        spec.glow_color = col.Straight.fromRgba(tokens.border_glow).premultiply().scale(glow).rgba;
    }
    if (!projection.setTreeClip(node, spec)) {
        log.warn("could not set the window shape ({d}x{d})", .{ toplevel.chrome_width, toplevel.chrome_height });
    }
}

pub fn syncBorders(toplevel: *Toplevel, width: i32, height: i32) void {
    if (!toplevel.hasServerDecorations()) {
        // Outline CSD frames outside their content. Client geometry and input
        // coordinates stay unchanged, and the content remains above the stroke.
        const color = toplevel.borderColor();
        for (toplevel.border_rects) |rect| col.setRect(rect, color);
        const edge = chrome.outerBorder();
        toplevel.border_rects[0].node.setPosition(-edge, -edge);
        toplevel.border_rects[0].setSize(width + 2 * edge, edge);
        toplevel.border_rects[1].node.setPosition(-edge, 0);
        toplevel.border_rects[1].setSize(edge, height);
        toplevel.border_rects[2].node.setPosition(width, 0);
        toplevel.border_rects[2].setSize(edge, height);
        toplevel.border_rects[3].node.setPosition(-edge, height);
        toplevel.border_rects[3].setSize(width + 2 * edge, edge);
        return;
    }
    // Only back the gap the titlebar leaves: overlapping it would apply the
    // translucent chrome twice at the joins. The ring over the fills, the
    // titlebar and the client's edge is the shape's.
    const body_top = toplevel.titlebarHeight();
    const edge = chrome.frameBorder();
    const body_height = @max(0, height - body_top - edge);
    for (toplevel.frame_fills) |rect| col.setRect(rect, chrome.fillColor());
    if (toplevel.verticalChrome()) {
        const layout = toplevel.railLayout();
        const x = if (layout.left) layout.width else 0;
        const span = @max(0, width - layout.width);
        const header = toplevel.rail.header.h;
        const side_top = @max(body_top, header);
        toplevel.frame_fills[0].node.setPosition(x, header);
        toplevel.frame_fills[0].setSize(span, @max(0, edge - header));
        toplevel.frame_fills[1].node.setPosition(if (layout.left) width - edge else 0, side_top);
        toplevel.frame_fills[1].setSize(edge, @max(0, height - side_top - edge));
        toplevel.frame_fills[2].node.setPosition(x, height - edge);
        toplevel.frame_fills[2].setSize(span, edge);
        return;
    }
    toplevel.frame_fills[0].node.setPosition(0, body_top);
    toplevel.frame_fills[0].setSize(edge, body_height);
    toplevel.frame_fills[1].node.setPosition(width - edge, body_top);
    toplevel.frame_fills[1].setSize(if (toplevel.sideTabs()) 0 else edge, body_height);
    toplevel.frame_fills[2].node.setPosition(0, height - edge);
    toplevel.frame_fills[2].setSize(@max(0, width - toplevel.railWidth()), edge);
}

/// A generic application glyph for windows whose app has no icon, drawn
/// in the title color. A few sizes and colors are kept (outputs of
/// different scales); the pixels outlive every titlebar raster.
const fallback_slots = 4;
const fallback_max_size = 128;
var fallback_pixels: [fallback_slots][fallback_max_size * fallback_max_size]u32 = undefined;
var fallback_keys: [fallback_slots]u64 = @splat(0);
var fallback_next: usize = 0;
/// Above the icon service's ids, which count up from 1.
const fallback_id_bit: u64 = 1 << 63;

fn fallbackIcon(size: i32) ?icon_service.Entry {
    if (size <= 0 or size > fallback_max_size) return null;
    const color = theme.global.window_fg;
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&size));
    hasher.update(std.mem.asBytes(&color));
    const key = hasher.final() | fallback_id_bit;
    const pixel_count: usize = @intCast(size * size);
    for (fallback_keys, 0..) |slot_key, slot| {
        if (slot_key == key) return .{ .id = key, .pixels = fallback_pixels[slot][0..pixel_count], .size = size };
    }
    const slot = fallback_next;
    fallback_next = (fallback_next + 1) % fallback_slots;
    const pixels = fallback_pixels[slot][0..pixel_count];
    @memset(pixels, 0);
    var renderer = @import("ui").paint.Renderer.init(pixels, size, size, 1);
    const side: f32 = @floatFromInt(size);
    renderer.drawIcon(0, 0, side, side, .{ .id = .generic, .color = color });
    fallback_keys[slot] = key;
    return .{ .id = key, .pixels = pixels, .size = size };
}
