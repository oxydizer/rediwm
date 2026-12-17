// How a window frame looks, and the CPU rasterizer that draws it.
const std = @import("std");
const sdf = @import("ui").sdf;

const wlr = @import("wlroots");
const col = @import("color.zig");

const gpa = @import("main.zig").gpa;
const geometry = @import("geometry.zig");
const icon_service = @import("icon_service.zig");
const theme = @import("ui").theme;
const text = @import("ui").text;

const log = std.log.scoped(.chrome);
const plate = @import("chrome_plate.zig");

// App dialogs use these same decoration metrics and control hit targets.
const window_chrome = @import("ui").window_chrome;
/// True when `[compositor] window_controls = "border"`: server-decorated
/// windows get the control band inside their frame and no titlebar buttons.
/// Set at startup and on reload (`config_runtime/apply.zig`).
pub var border_controls: bool = false;

/// The band's width in logical px, or 0 without border controls.
pub fn controlBand() i32 {
    if (!border_controls) return 0;
    return @intFromFloat(@round(std.math.clamp(theme.global.window_band_width, 4, 12)));
}

/// The compositor's frame border: the ring, the inner border and the control
/// band. App dialogs share `window_chrome.frameBorder`, which has no band.
pub fn frameBorder() i32 {
    return window_chrome.frameBorder() + controlBand();
}
pub const outerBorder = window_chrome.outerBorder;
pub const innerBorder = window_chrome.innerBorder;
pub const Metrics = window_chrome.Metrics;
pub const frameRadius = window_chrome.frameRadius;

/// At or above this effective titlebar alpha the blur behind it contributes
/// at most 2%, too little to repaint on every frame of an interactive move.
const glass_hold_min_alpha: f32 = 0.98;
pub fn titlebarGlassMayHold(opacity: f32) bool {
    return theme.global.window_bg[3] * opacity >= glass_hold_min_alpha;
}
const btn_radius = window_chrome.control_radius;
// Min/max/close glyphs are drawn 10% larger than the app icon scale.
const button_glyph_scale = window_chrome.button_glyph_scale;

// The app icon sits where the title text used to start; the title shifts
// right to make room for it when one is found.
pub const title_icon_size = window_chrome.title_icon_size;
const title_icon_gap = window_chrome.title_icon_gap;

/// Set once at startup, before any window exists, when the output pass built its
/// shaped programs (docs/plans/scene-graph-stage4.md). Then every decorated window
/// has a shape that clips the titlebar, the client and its subsurfaces together,
/// and the pass draws its corners, border ring and shadow. Without them (a driver
/// that cannot link the programs) windows are square, with no ring or shadow.
pub var shapes: bool = false;

/// Polygon outlines (`window_shape`, `taskbar_shape`) need two more GL programs,
/// built the first time a theme asks for one (`polygonsReady`), never for a theme
/// that keeps the rounded rectangle. `polygons` is true once they exist; code that
/// draws or captures reads it, and only layout code, never a render pass, calls
/// `polygonsReady`.
pub var polygons: bool = false;
var polygons_tried: bool = false;
pub var polygon_enabler: ?*const fn (*anyopaque) bool = null;
pub var polygon_context: ?*anyopaque = null;

pub fn polygonsReady() bool {
    if (polygons or polygons_tried or !shapes) return polygons;
    polygons_tried = true;
    const enable = polygon_enabler orelse return false;
    polygons = enable(polygon_context orelse return false);
    if (!polygons) std.log.scoped(.chrome).warn("polygon outlines are unavailable: the programs did not build", .{});
    return polygons;
}

pub const ControlKind = window_chrome.ControlKind;

const drm_format_argb8888: u32 = 0x34325241;

// Everything the rasterizer needs to reproduce a window's current appearance.
const rail_widget = @import("ui").widgets.title_rail;
pub const ChromeState = struct {
    rail_app: []const u8 = "",
    rail_hover: rail_widget.Action = .none,
    rail_highlight: f32 = 0,
    tabs: @import("chrome_tabs.zig").Strip = .{},
    active: bool = false,
    workspace_focus: bool = false,
    maximized: bool = false,
    density: f32 = 1,
    title: []const u8 = "",
    // Device pixels per logical pixel. Every metric here is logical; only the
    // sampling grid and the antialiasing ramp change with it.
    scale: f32 = 1,
    // 0 idle, 1 fully hovered; in-between is the border fade.
    hover: f32 = 0,
    // Window-button hover chip. `chip_pos` is a slot coordinate (0 minimize,
    // 1 maximize, 2 close, fractions in between) so it can glide between
    // buttons; `chip_alpha` fades it in and out independently.
    chip_pos: f32 = 0,
    chip_alpha: f32 = 0,
    // A real app icon found via icon_service.zig (see Toplevel.syncChrome),
    // drawn at the titlebar's top-left in place of nothing at all. Absent
    // clients just get the title text starting further left, same as today.
    icon: ?icon_service.Entry = null,
    // False with border controls: no minimize, maximize and close buttons.
    controls: bool = true,
    // Logical px the icon and title keep in from the left, and the controls from the
    // right, so a polygon outline's slanted ends do not cut them (`Toplevel.controlInsets`).
    inset_left: i32 = 0,
    inset_right: i32 = 0,
    // The window's polygon outline in frame coordinates, if it has one: the
    // title plate keeps an even margin inside its cut corners and steps.
    outline: ?@import("ui").window_shape.Resolved = null,

    /// The frame's width as the controls see it: less the right inset.
    pub fn controlsWidth(self: ChromeState, logical_width: i32) i32 {
        return logical_width - self.inset_right;
    }

    pub fn metrics(self: ChromeState) Metrics {
        return .{ .density = self.density };
    }

    fn titleFont(self: ChromeState) text.Font {
        return if (self.active) .manrope_bold else .manrope;
    }
};

// Inputs that produced the titlebar currently on screen. `rasterize` also reads
// `theme.global`; those are snapshotted here so a live reskin cannot be skipped.
pub const TitlebarMemo = struct {
    rail: ?rail_widget.Layout = null,
    rail_hover: rail_widget.Action = .none,
    rail_highlight: f32 = 0,
    rail_app: u64 = 0,
    font_generation: u32 = 0,
    tabs_hash: u64 = 0,
    // The band's width. The frame's height is not an input: a window resized
    // only in height keeps its titlebar.
    width: i32,
    density: f32 = 1,
    active: bool = false,
    workspace_focus: bool = false,
    workspace_active_border: [4]f32 = @splat(0),
    // wlroots strdup's the title on set_title, so pointer equality implies
    // content equality without owning a copy of the string.
    title_ptr: ?[*:0]const u8,
    scale: f32,
    hover: f32,
    chip_pos: f32,
    chip_alpha: f32,
    maximized: bool,
    controls: bool = true,
    icon: ?icon_service.Entry,
    glass: [4]f32,
    border: [4]f32,
    border_width: i32 = 1,
    border_soft: [4]f32,
    fg: [4]f32,
    dim: [4]f32,
    border_hover: [4]f32,
    surface_hover: [4]f32,
    danger: [4]f32,
    close_fg: [4]f32 = .{ 1, 1, 1, 1 },
    close_hover_alpha: f32 = 0.85,
    title_size: f32,
    chrome_height: f32 = 46,
    chrome_control_gap: f32 = 4,
    chrome_control_right_pad: f32 = 12,
    chrome_control_offset_y: f32 = 0,
    chrome_round_buttons: bool = false,
    chrome_button_bevel: f32 = 0,
    top_band: [4]f32 = @splat(0),
    top_band_height: f32 = 0,
    title_plate: [4]f32 = @splat(0),
    title_plate_width: f32 = 0,
    title_plate_fg: ?[4]f32 = null,
    title_plate_geometry: [6]f32 = @splat(0),
    title_plate_outline: u64 = 0,
    inset_left: i32 = 0,
    inset_right: i32 = 0,

    pub fn capture(width: i32, title_ptr: ?[*:0]const u8, state: ChromeState) TitlebarMemo {
        const tokens = theme.global;
        return .{
            .rail = state.tabs.rail,
            .rail_hover = state.rail_hover,
            .rail_highlight = state.rail_highlight,
            .rail_app = std.hash.Wyhash.hash(0, state.rail_app),
            .font_generation = text.font_generation,
            .width = width,
            .density = state.density,
            .active = state.active,
            .workspace_focus = state.workspace_focus,
            .workspace_active_border = tokens.workspace_active_border,
            .title_ptr = title_ptr,
            .tabs_hash = @import("chrome_tabs.zig").hash(state.tabs),
            .scale = state.scale,
            .hover = state.hover,
            .chip_pos = state.chip_pos,
            .chip_alpha = state.chip_alpha,
            .maximized = state.maximized,
            .controls = state.controls,
            .icon = state.icon,
            .glass = tokens.window_bg,
            .border = tokens.window_border,
            .border_width = frameBorder(),
            .border_soft = tokens.window_divider,
            .fg = tokens.window_fg,
            .dim = tokens.window_dim,
            .border_hover = tokens.window_border_hover,
            .surface_hover = tokens.surface_hover,
            .danger = tokens.window_close_hover,
            .close_fg = tokens.window_close_fg,
            .close_hover_alpha = tokens.window_close_hover_alpha,
            .title_size = tokens.title_size,
            .chrome_height = tokens.chrome_height,
            .chrome_control_gap = tokens.chrome_control_gap,
            .chrome_control_right_pad = tokens.chrome_control_right_pad,
            .chrome_control_offset_y = tokens.chrome_control_offset_y,
            .chrome_round_buttons = tokens.chrome_round_buttons,
            .chrome_button_bevel = tokens.chrome_button_bevel,
            .top_band = tokens.window_top_band,
            .top_band_height = tokens.window_top_band_height,
            .title_plate = tokens.window_title_plate,
            .title_plate_width = tokens.window_title_plate_width,
            .title_plate_fg = tokens.window_title_plate_fg,
            .title_plate_geometry = plate.geometry(tokens),
            .title_plate_outline = plate.outlineKey(width, state),
            .inset_left = state.inset_left,
            .inset_right = state.inset_right,
        };
    }

    pub fn stableEql(first: TitlebarMemo, second: TitlebarMemo) bool {
        var normalized = first;
        normalized.hover = second.hover;
        normalized.chip_pos = second.chip_pos;
        normalized.chip_alpha = second.chip_alpha;
        return normalized.eql(second);
    }

    /// Whether `ChromeBuffer.createUpdated` can derive `b` from the buffer
    /// painted for `a`: only hover, focus, the hovered control, title or weight differ.
    pub fn reusableFor(first: TitlebarMemo, second: TitlebarMemo) bool {
        var normalized = first;
        if (first.rail != null or second.rail != null) return false;
        normalized.title_ptr = second.title_ptr;
        normalized.tabs_hash = second.tabs_hash;
        normalized.active = second.active;
        normalized.workspace_focus = second.workspace_focus;
        return normalized.stableEql(second);
    }

    pub fn eql(first: TitlebarMemo, second: TitlebarMemo) bool {
        if (!std.meta.eql(first.rail, second.rail) or first.rail_hover != second.rail_hover or
            first.rail_highlight != second.rail_highlight or first.rail_app != second.rail_app) return false;
        if (first.font_generation != second.font_generation) return false;
        if (first.width != second.width) return false;
        if (first.border_width != second.border_width) return false;
        if (first.chrome_button_bevel != second.chrome_button_bevel) return false;
        if (first.density != second.density) return false;
        if (first.active != second.active) return false;
        if (first.workspace_focus != second.workspace_focus) return false;
        if (first.title_ptr != second.title_ptr or first.tabs_hash != second.tabs_hash) return false;
        if (first.scale != second.scale) return false;
        if (first.hover != second.hover) return false;
        if (first.chip_pos != second.chip_pos or first.chip_alpha != second.chip_alpha) return false;
        if (first.maximized != second.maximized or first.controls != second.controls) return false;
        if (!iconEql(first.icon, second.icon)) return false;
        inline for (.{ "glass", "border", "border_soft", "fg", "dim", "border_hover", "surface_hover", "danger", "close_fg", "workspace_active_border" }) |field| {
            if (!rgbaEql(@field(first, field), @field(second, field))) return false;
        }
        if (!std.mem.eql(f32, &first.title_plate_geometry, &second.title_plate_geometry) or first.title_plate_outline != second.title_plate_outline) return false;
        if (!rgbaEql(first.title_plate, second.title_plate) or first.title_plate_width != second.title_plate_width or !std.meta.eql(first.title_plate_fg, second.title_plate_fg)) return false;
        if (first.chrome_control_right_pad != second.chrome_control_right_pad or first.chrome_control_offset_y != second.chrome_control_offset_y) return false;
        return first.close_hover_alpha == second.close_hover_alpha and first.title_size == second.title_size and first.chrome_height == second.chrome_height and first.chrome_control_gap == second.chrome_control_gap and first.chrome_round_buttons == second.chrome_round_buttons and
            rgbaEql(first.top_band, second.top_band) and first.top_band_height == second.top_band_height and first.inset_left == second.inset_left and first.inset_right == second.inset_right;
    }
};

fn rgbaEql(first: [4]f32, second: [4]f32) bool {
    return std.mem.eql(f32, &first, &second);
}

fn iconEql(first: ?icon_service.Entry, second: ?icon_service.Entry) bool {
    const left = first orelse return second == null;
    const right = second orelse return false;
    // Compare the service's stable handle id, not `pixels.ptr`: once
    // eviction lands, a freed buffer's address could be reused for a
    // different icon, which a raw pointer comparison would miss.
    return left.id == right.id;
}

pub const Rect = window_chrome.Rect;

/// The app icon in a titlebar without tabs, in frame coordinates: drawn
/// there, and clicked there to open the window menu.
pub fn iconRect(inset_left: i32, sizes: Metrics) Rect {
    const side = sizes.iconSize();
    return .{ .x = inset_left + sizes.titleInset(), .y = @divTrunc(sizes.titlebarHeight() - side, 2), .w = side, .h = side };
}

pub const controlSlot = window_chrome.controlSlot;
pub const controlRect = window_chrome.controlRect;
pub const controlRectScaled = window_chrome.controlRectScaled;
pub const controlRectFor = window_chrome.controlRectFor;

// The titlebar: a plain band. The window's shape gives it its corners and the
// output pass draws the border ring over it, so no pixel here is shaped.
pub const ChromeBuffer = struct {
    // wlroots imports this data-pointer buffer as a texture for the scene.
    base: wlr.Buffer,
    // The buffer is device pixels; the frame it draws is logical ones.
    width: i32,
    height: i32,
    logical_width: i32,
    state: ChromeState,
    pixels: []u32,
    // Logical width from the title rect's left edge that the drawn title can
    // cover, so a title change repaints only the old and new text.
    title_extent: i32 = 0,
    tabs_layout_hash: u64 = 0,
    tabs_content: [128]u64 = @splat(0),
    tabs_spinning: bool = false,

    fn rememberTabs(frame: *ChromeBuffer) void {
        frame.tabs_layout_hash = @import("chrome_tabs.zig").layoutHash(frame.state.tabs);
        const strip = @import("chrome_tabs.zig").geometry(frame.state.controlsWidth(frame.logical_width), frame.state.density, frame.state.tabs);
        frame.tabs_spinning = frame.state.tabs.hasSpinner(strip);
        for (frame.state.tabs.tabs, 0..) |tab, i| frame.tabs_content[i] = tab.contentHash(frame.state.tabs.spinner_phase);
    }

    const impl = wlr.Buffer.Impl{
        .destroy = destroy,
        .get_dmabuf = null,
        .get_shm = null,
        .begin_data_ptr_access = beginDataPtrAccess,
        .end_data_ptr_access = endDataPtrAccess,
    };

    pub fn create(logical_width: i32, state: ChromeState) !*ChromeBuffer {
        const frame = try gpa.create(ChromeBuffer);
        errdefer gpa.destroy(frame);

        const width = devicePixels(logical_width, state.scale);
        const height = devicePixels(if (state.tabs.rail) |rail| rail.height else state.metrics().titlebarHeight(), state.scale);
        const length: usize = @intCast(width * height);
        const pixels = try gpa.alloc(u32, length);
        errdefer gpa.free(pixels);

        frame.* = .{
            .base = undefined,
            .width = width,
            .height = height,
            .logical_width = logical_width,
            .state = state,
            .pixels = pixels,
        };
        frame.base.init(&impl, width, height);
        if (state.tabs.rail != null) {
            @memset(pixels, fillColor().argb());
            var renderer = @import("ui").paint.Renderer.init(pixels, width, height, state.scale);
            rail_widget.paint(&renderer, state.tabs, .{
                .app = state.rail_app,
                .title = state.title,
                .hover = state.rail_hover,
                .highlight = state.rail_highlight,
                .chip_pos = state.chip_pos,
                .chip_alpha = state.chip_alpha,
                .maximized = state.maximized,
                .image = if (state.icon) |image| .{ .pixels = image.pixels, .width = image.size, .height = image.size } else null,
            });
            frame.state.rail_app = "";
        } else {
            try frame.rasterize(null);
            frame.title_extent = frame.titleExtent();
        }
        frame.rememberTabs();
        // The title belongs to wlroots and can change while this buffer lives.
        frame.state.title = "";
        frame.state.tabs.tabs = &.{};
        return frame;
    }

    /// Reuse stable fill, title and icon pixels. The old buffer remains
    /// immutable while wlroots may still be sampling it. `title_changed`
    /// repaints the span covering the old and new title (terminals animate
    /// their titles several times a second; a full raster evaluates every
    /// control and corner SDF again for pixels that cannot change).
    pub fn createUpdated(previous: *const ChromeBuffer, state: ChromeState, title_changed: bool) !*ChromeBuffer {
        const frame = try gpa.create(ChromeBuffer);
        errdefer gpa.destroy(frame);
        const pixels = try gpa.dupe(u32, previous.pixels);
        errdefer gpa.free(pixels);
        frame.* = previous.*;
        frame.pixels = pixels;
        frame.state = state;
        frame.base.init(&impl, frame.width, frame.height);
        if (state.tabs.tabs.len > 0) {
            const tabs = @import("chrome_tabs.zig");
            if (!state.tabs.drag.dragging() and state.tabs.drop_index == null and
                previous.tabs_layout_hash == tabs.layoutHash(state.tabs) and
                previous.state.hover == state.hover and previous.state.chip_pos == state.chip_pos and previous.state.chip_alpha == state.chip_alpha and previous.state.maximized == state.maximized)
            {
                const geom = tabs.geometry(state.controlsWidth(frame.logical_width), state.density, state.tabs);
                for (state.tabs.tabs[geom.first..][0..geom.count], 0..) |tab, i| {
                    if (previous.tabs_content[geom.first + i] == tab.contentHash(state.tabs.spinner_phase)) continue;
                    const rect = geom.tab(i);
                    const left: i32 = @intFromFloat(@floor(rect.x));
                    const right: i32 = @intFromFloat(@ceil(rect.x + rect.w));
                    try frame.rasterize(.{ .x = left, .y = 0, .w = right - left, .h = frame.height });
                }
            } else try frame.rasterize(null);
            frame.rememberTabs();
            frame.state.tabs.tabs = &.{};
            frame.state.title = "";
            return frame;
        }
        const controls_changed = previous.state.chip_pos != state.chip_pos or previous.state.chip_alpha != state.chip_alpha or previous.state.maximized != state.maximized;
        const Span = struct { x0: i32, x1: i32 };
        var spans: [2]Span = undefined;
        var count: usize = 0;
        if (title_changed or previous.state.active != state.active) {
            frame.title_extent = frame.titleExtent();
            const rect = titleRect(frame.logical_width, state);
            const extent = @max(previous.title_extent, frame.title_extent);
            if (extent > 0) {
                spans[count] = .{ .x0 = rect.x, .x1 = rect.x + extent };
                count += 1;
            }
        }
        var right = frame.logical_width;
        if (controls_changed) right = @min(right, @max(0, controlRectFor(frame.state.controlsWidth(frame.logical_width), .minimize, frame.state.metrics()).x - 1));
        if (right < frame.logical_width) {
            spans[count] = .{ .x0 = right, .x1 = frame.logical_width };
            count += 1;
        }
        std.mem.sort(Span, spans[0..count], {}, struct {
            fn less(_: void, first: Span, second: Span) bool {
                return first.x0 < second.x0;
            }
        }.less);
        // A narrow frame can make the regions overlap. Rasterize their union
        // once, so text coverage is never composited twice.
        const band_h = state.metrics().titlebarHeight();
        var i: usize = 0;
        while (i < count) {
            var span = spans[i];
            i += 1;
            while (i < count and spans[i].x0 <= span.x1) : (i += 1) span.x1 = @max(span.x1, spans[i].x1);
            try frame.rasterize(.{ .x = span.x0, .y = 0, .w = span.x1 - span.x0, .h = band_h });
        }
        frame.state.title = "";
        frame.state.tabs.tabs = &.{};
        return frame;
    }

    /// The span the title can occupy: after the app icon, before the controls.
    fn titleRect(logical_width: i32, state: ChromeState) text.Rect {
        const sizes = state.metrics();
        const title_left: i32 = state.inset_left + sizes.titleInset() + if (state.icon != null) sizes.iconSize() + sizes.length(title_icon_gap) else 0;
        // Without buttons the title keeps the same margin on the right as on the left.
        const controls_left = if (state.controls) controlRectFor(state.controlsWidth(logical_width), .minimize, sizes).x else state.controlsWidth(logical_width) - sizes.titleInset();
        const title_right = @min(controls_left, plate.titleRight(logical_width, state) orelse std.math.maxInt(i32));
        return .{ .x = title_left, .y = 0, .w = @max(0, title_right - title_left), .h = sizes.titlebarHeight() - window_chrome.frameBorder() };
    }

    /// Logical width the current title can ink, measured from the title
    /// rect's left edge: its advance plus a margin for glyph overhang and
    /// antialiasing, capped by the rect (long titles are ellipsized to it).
    fn titleExtent(frame: *const ChromeBuffer) i32 {
        if (frame.state.title.len == 0) return 0;
        const rect = titleRect(frame.logical_width, frame.state);
        const width = text.measureWidth(frame.state.title, frame.state.titleFont(), theme.global.title_size * frame.state.density, frame.state.scale) catch return rect.w;
        return @min(rect.w, width + 2);
    }

    fn destroy(base: *wlr.Buffer) callconv(.c) void {
        base.finish();
        const frame: *ChromeBuffer = @fieldParentPtr("base", base);
        gpa.free(frame.pixels);
        gpa.destroy(frame);
    }

    fn beginDataPtrAccess(
        base: *wlr.Buffer,
        _: u32,
        data: **anyopaque,
        format: *u32,
        stride: *usize,
    ) callconv(.c) bool {
        const frame: *ChromeBuffer = @fieldParentPtr("base", base);
        data.* = @ptrCast(frame.pixels.ptr);
        format.* = drm_format_argb8888;
        stride.* = @as(usize, @intCast(frame.width)) * @sizeOf(u32);
        return true;
    }

    fn endDataPtrAccess(_: *wlr.Buffer) callconv(.c) void {}

    fn rasterize(frame: *ChromeBuffer, clip: ?Rect) !void {
        const scale = frame.state.scale;
        const sizes = frame.state.metrics();
        const controls_width = frame.state.controlsWidth(frame.logical_width);
        const min_btn = controlRectFor(controls_width, .minimize, sizes);
        const max_btn = controlRectFor(controls_width, .maximize, sizes);
        const close_btn = controlRectFor(controls_width, .close, sizes);
        // All glyphs fit inside their buttons. Include a full device pixel
        // around the group for antialiasing, including fractional scales.
        const control_left = @as(f32, @floatFromInt(min_btn.x)) - 1 / scale;
        const control_right = @as(f32, @floatFromInt(close_btn.x + close_btn.w)) + 1 / scale;
        const control_top = @as(f32, @floatFromInt(min_btn.y)) - 1 / scale;
        const control_bottom = @as(f32, @floatFromInt(min_btn.y + min_btn.h)) + 1 / scale;
        const diag = std.math.sqrt1_2;
        const icon_rect = iconRect(frame.state.inset_left, sizes);
        const icon_left: f32 = @floatFromInt(icon_rect.x);
        const icon_top: f32 = @floatFromInt(icon_rect.y);
        const base = Color.chrome();
        const title_plate = plate.polygon(frame.logical_width, frame.state);
        const plate_mask = if (title_plate) |polygon| try plate.mask(polygon, frame.logical_width, frame.state, @intCast(frame.height)) else null;
        // Away from the controls and the icon every pixel in a row has the same
        // fill. Pack that colour once instead of repeating four rounded float
        // conversions across the bar.
        const stride: usize = @intCast(frame.width);

        const x0: usize = if (clip) |box| @intCast(@min(frame.width, @max(0, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(box.x)) * scale)))))) else 0;
        const x1: usize = if (clip) |box| @intCast(@min(frame.width, @max(0, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(box.x + box.w)) * scale)))))) else stride;
        const controls = Controls.init(min_btn, max_btn, close_btn, frame.state.chip_pos, frame.state.chip_alpha, diag, scale, sizes.contentScale(), frame.state.maximized);
        const icon_right = icon_left + @as(f32, @floatFromInt(sizes.iconSize()));
        // The columns of the control group and of the icon. A column's centre
        // grows with x, so each is one run; the rest of a row is the flat fill.
        var control_run: ColumnRun = .{ .start = x1, .end = x1 };
        var icon_run: ColumnRun = .{ .start = x1, .end = x1 };
        for (x0..x1) |x| {
            const px = (@as(f32, @floatFromInt(x)) + 0.5) / scale;
            if (px >= control_left and px <= control_right) control_run.add(x);
            if (px >= icon_left and px < icon_right) icon_run.add(x);
        }
        if (title_plate != null) {
            icon_run.start = x0;
            icon_run.end = @max(x0, @min(x1, @as(usize, @intFromFloat(@ceil(plate.right(title_plate.?) * scale)))));
        }
        for (0..@intCast(frame.height)) |device_y| {
            const py = (@as(f32, @floatFromInt(device_y)) + 0.5) / scale;
            const pixel_row: i32 = @intFromFloat(@floor(py));
            const row = frame.pixels[device_y * stride ..][0..stride];
            var row_color = base;
            // The strip along the top edge; the row it ends in is covered in part.
            const band = bandCoverage(py, scale, sizes.density);
            if (band > 0) row_color = Color.fromRgba(theme.global.window_top_band).scaled(band).over(row_color);
            if (pixel_row == sizes.titlebarHeight() - 1) row_color = Color.divider().over(row_color);
            const flat_color = row_color.argb();
            const control_row = frame.state.controls and py >= control_top and py <= control_bottom;
            const icon_row = title_plate != null or (frame.state.tabs.tabs.len == 0 and frame.state.icon != null and
                py >= icon_top and py < icon_top + @as(f32, @floatFromInt(sizes.iconSize())));
            // The icon is left of the controls, but a narrow frame can make
            // the two overlap.
            var runs: [2]ColumnRun = undefined;
            var count: usize = 0;
            if (icon_row and icon_run.start < icon_run.end) {
                runs[count] = icon_run;
                count += 1;
            }
            if (control_row and control_run.start < control_run.end) {
                if (count > 0 and control_run.start <= runs[0].end) {
                    runs[0] = .{ .start = @min(runs[0].start, control_run.start), .end = @max(runs[0].end, control_run.end) };
                } else {
                    runs[count] = control_run;
                    count += 1;
                }
            }
            // The plate is one colour inside and absent outside: but for the
            // pixels on its edge, a row of it is two packed colours.
            const plate_color = Color.fromRgba(theme.global.window_title_plate);
            const plate_flat: [2]u32 = if (title_plate != null) .{ plate_color.scaled(0).over(row_color).argb(), plate_color.scaled(1).over(row_color).argb() } else @splat(flat_color);
            var x = x0;
            for (runs[0..count]) |run| {
                @memset(row[x..run.start], flat_color);
                for (run.start..run.end) |shaded| {
                    const px = (@as(f32, @floatFromInt(shaded)) + 0.5) / scale;
                    const in_controls = control_row and px >= control_left and px <= control_right;
                    const in_icon = icon_row and px >= icon_left and px < icon_right;
                    const plate_cover = if (plate_mask) |mask| mask.at(shaded, device_y) else 0;
                    if (!in_controls and !in_icon) {
                        if (title_plate == null) {
                            row[shaded] = flat_color;
                            continue;
                        }
                        if (plate_cover == 0 or plate_cover == 1) {
                            row[shaded] = plate_flat[@intFromFloat(plate_cover)];
                            continue;
                        }
                    }

                    var color = row_color;
                    if (title_plate != null) color = plate_color.scaled(plate_cover).over(color);
                    if (in_controls) color = controls.paint(color, px, py);

                    if (if (frame.state.tabs.tabs.len == 0) frame.state.icon else null) |icon| {
                        if (px >= icon_left and px < icon_right and
                            py >= icon_top and py < icon_top + @as(f32, @floatFromInt(sizes.iconSize())))
                        {
                            const ix: i32 = @intFromFloat(@floor((px - icon_left) * scale));
                            const iy: i32 = @intFromFloat(@floor((py - icon_top) * scale));
                            if (ix >= 0 and ix < icon.size and iy >= 0 and iy < icon.size) {
                                const sample = icon.pixels[@intCast(iy * icon.size + ix)];
                                color = Color.fromPremultiplied(sample).over(color);
                            }
                        }
                    }

                    row[shaded] = color.argb();
                }
                x = run.end;
            }
            @memset(row[x..x1], flat_color);
        }

        if (frame.state.tabs.tabs.len > 0) {
            @import("chrome_tabs.zig").paint(frame.pixels, frame.width, frame.height, frame.state.controlsWidth(frame.logical_width), frame.state.density, scale, frame.state.tabs, frame.state.icon, clip);
            return;
        }
        const text_rect = titleRect(frame.logical_width, frame.state);
        var text_clip = text_rect;
        if (clip) |box| {
            const left = @max(text_rect.x, box.x);
            const right = @min(text_rect.x + text_rect.w, box.x + box.w);
            if (right <= left) return;
            text_clip.x = left;
            text_clip.w = right - left;
        }
        const title_color = if (title_plate != null) plate.color() else Color.text();
        try text.drawOpts(
            frame.pixels,
            frame.width,
            frame.height,
            frame.state.title,
            .{ .r = title_color.r, .g = title_color.g, .b = title_color.b, .a = title_color.a },
            scale,
            frame.state.titleFont(),
            theme.global.title_size * sizes.density,
            .{ .rect = text_rect, .clip = text_clip },
        );
    }
};

/// How much of the pixel row centred at logical `py` the theme's top band covers.
fn bandCoverage(py: f32, scale: f32, density: f32) f32 {
    const height = @min(theme.global.window_top_band_height * density, theme.global.chrome_height * density);
    if (height <= 0 or theme.global.window_top_band[3] <= 0) return 0;
    return std.math.clamp((height - (py - 0.5 / scale)) * scale, 0, 1);
}

// What the window's analytic shadow was last set from (Toplevel.syncShadow).
pub const ShadowMemo = struct {
    width: i32,
    height: i32,
    radius: f32,
    color: [4]f32,
    softness: f32,
    offset_x: f32,
    offset_y: f32,
    scale: f32,
    disabled: bool,
    /// Which polygon outline the shadow follows (`Toplevel.shapeKey`).
    shape: u64,

    pub fn capture(width: i32, height: i32, radius: f32, scale: f32, disabled: bool, shape: u64) ShadowMemo {
        const tokens = theme.global;
        return .{
            .width = width,
            .height = height,
            .radius = radius,
            .color = tokens.shadow,
            .softness = tokens.shadow_size,
            .offset_x = tokens.shadowOffset()[0],
            .offset_y = tokens.shadowOffset()[1],
            .scale = scale,
            .disabled = disabled,
            .shape = shape,
        };
    }

    pub fn eql(first: ShadowMemo, second: ShadowMemo) bool {
        if (first.disabled != second.disabled) return false;
        if (first.disabled) return true;
        return first.width == second.width and
            first.height == second.height and
            first.radius == second.radius and
            rgbaEql(first.color, second.color) and
            first.softness == second.softness and
            first.offset_x == second.offset_x and
            first.offset_y == second.offset_y and
            first.scale == second.scale and
            first.shape == second.shape;
    }
};

test {
    _ = @import("chrome_tests.zig");
}

const chrome_paint = @import("chrome_paint.zig");
pub const borderColor = chrome_paint.borderColor;
pub const windowBorderColor = chrome_paint.windowBorderColor;
pub const fillColor = chrome_paint.fillColor;
const Color = chrome_paint.Color;
const Controls = chrome_paint.Controls;

/// Device columns `start..end` of a raster; empty while `start == end`.
const ColumnRun = struct {
    start: usize,
    end: usize,

    fn add(run: *ColumnRun, x: usize) void {
        if (run.start == run.end) run.start = x;
        run.end = x + 1;
    }
};
pub const sdQuad = chrome_paint.sdQuad;
pub const sdRoundedBox = chrome_paint.sdRoundedBox;
pub const coverage = chrome_paint.coverage;
pub const devicePixels = chrome_paint.devicePixels;
