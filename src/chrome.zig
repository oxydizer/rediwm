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
/// windows get the control band and a standalone Close button.
/// Set at startup and on reload (`config_runtime/apply.zig`).
pub var border_controls: bool = false;

/// The band's width in logical px, or 0 without border controls.
pub fn controlBand() i32 {
    return window_chrome.controlBandWidth(border_controls);
}

/// The compositor's frame border: the ring, the inner border and the control
/// band. App dialogs share `window_chrome.frameBorder`, which has no band.
pub fn frameBorder() i32 {
    return window_chrome.rimWidths(border_controls).depth();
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
pub const ChromeState = @import("ui").chrome_raster.State(icon_service.Entry);

// Inputs that produced the titlebar currently on screen. `rasterize` also reads
// `theme.global`; those are snapshotted here so a live reskin cannot be skipped.
pub const TitlebarMemo = @import("ui").chrome_raster.Memo(icon_service.Entry, frameBorder);

pub const Rect = window_chrome.Rect;

/// The app icon in a titlebar without tabs, in frame coordinates: drawn
/// there, and clicked there to open the window menu.
pub const iconRect = @import("ui").chrome_raster.iconRect;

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
        try @import("ui").chrome_raster.paintFull(frame, state, &plate.kept, gpa);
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
        try @import("ui").chrome_raster.paintUpdated(frame, previous, state, title_changed, &plate.kept, gpa);
        return frame;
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
};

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
            std.mem.eql(f32, &first.color, &second.color) and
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

pub const sdQuad = chrome_paint.sdQuad;
pub const sdRoundedBox = chrome_paint.sdRoundedBox;
pub const coverage = chrome_paint.coverage;
pub const devicePixels = chrome_paint.devicePixels;
