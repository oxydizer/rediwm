//! Classic's horizontal titlebar painter, including title plates, tabs,
//! icons, text, buttons and the original damage spans. The presenter owns
//! buffer allocation, icon lifetimes, output transforms and frame scheduling.
const std = @import("std");
const theme = @import("theme.zig");
const text = @import("text.zig");
const window_chrome = @import("window_chrome.zig");
const window_shape = @import("window_shape.zig");
const rail_widget = @import("widgets/title_rail.zig");
const title_tabs = @import("widgets/title_tabs.zig");
const paint = @import("paint.zig");
const plate = @import("chrome_plate.zig");
const chrome_paint = @import("chrome_paint.zig");
const Color = chrome_paint.Color;
const Controls = chrome_paint.Controls;
const Metrics = window_chrome.Metrics;
const title_icon_gap = window_chrome.title_icon_gap;
const controlRectFor = window_chrome.controlRectFor;
pub const Rect = window_chrome.Rect;
const Strip = title_tabs.Strip;

pub const Icon = struct { id: u64, pixels: []const u32, size: i32 };

pub fn State(comptime IconType: type) type {
    return struct {
        rail_app: []const u8 = "",
        rail_hover: rail_widget.Action = .none,
        rail_highlight: f32 = 0,
        tabs: title_tabs.Strip = .{},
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
        icon: ?IconType = null,
        // Border mode paints its only button separately.
        controls: bool = true,
        // Logical px the icon and title keep in from the left, and the controls from the
        // right, so a polygon outline's slanted ends do not cut them (`Toplevel.controlInsets`).
        inset_left: i32 = 0,
        inset_right: i32 = 0,
        // The window's polygon outline in frame coordinates, if it has one: the
        // title plate keeps an even margin inside its cut corners and steps.
        outline: ?window_shape.Resolved = null,

        /// The frame's width as the controls see it: less the right inset.
        pub fn controlsWidth(self: @This(), logical_width: i32) i32 {
            return logical_width - self.inset_right;
        }

        pub fn metrics(self: @This()) Metrics {
            return .{ .density = self.density };
        }

        pub fn titleFont(self: @This()) text.Font {
            return if (self.active) .manrope_bold else .manrope;
        }
    };
}

pub fn iconRect(inset_left: i32, sizes: Metrics) Rect {
    const side = sizes.iconSize();
    return .{ .x = inset_left + sizes.titleInset(), .y = @divTrunc(sizes.titlebarHeight() - side, 2), .w = side, .h = side };
}

pub fn titleRect(logical_width: i32, state: anytype) text.Rect {
    const sizes = state.metrics();
    const title_left: i32 = state.inset_left + sizes.titleInset() + if (state.icon != null) sizes.iconSize() + sizes.length(title_icon_gap) else 0;
    // Leave room for Close in Border mode, even without the full button group.
    const controls_left = controlRectFor(state.controlsWidth(logical_width), if (state.controls) .minimize else .close, sizes).x;
    const title_right = @min(controls_left, plate.titleRight(logical_width, state) orelse std.math.maxInt(i32));
    return .{ .x = title_left, .y = 0, .w = @max(0, title_right - title_left), .h = sizes.titlebarHeight() - window_chrome.frameBorder() };
}

pub fn rasterize(frame: anytype, clip: ?Rect, cache: *plate.Mask, allocator: std.mem.Allocator) !void {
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
    const plate_mask = if (title_plate) |polygon| try plate.mask(cache, allocator, polygon, frame.logical_width, frame.state, @intCast(frame.height)) else null;
    // Away from the controls and the icon every pixel in a row has the same
    // fill. Pack that color once instead of repeating four rounded float
    // conversions across the bar.
    const stride: usize = @intCast(frame.width);

    const x0: usize = if (clip) |box| @intCast(@min(frame.width, @max(0, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(box.x)) * scale)))))) else 0;
    const x1: usize = if (clip) |box| @intCast(@min(frame.width, @max(0, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(box.x + box.w)) * scale)))))) else stride;
    const controls = Controls.init(min_btn, max_btn, close_btn, frame.state.chip_pos, frame.state.chip_alpha, diag, scale, sizes.contentScale(), frame.state.maximized);
    const icon_right = icon_left + @as(f32, @floatFromInt(sizes.iconSize()));
    // The columns of the control group and of the icon. A column's center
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
        // The plate is one color inside and absent outside: but for the
        // pixels on its edge, a row of it is two packed colors.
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
        paintTabs(frame.pixels, frame.width, frame.height, frame.state.controlsWidth(frame.logical_width), frame.state.density, scale, frame.state.tabs, frame.state.icon, clip);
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

/// How much of the pixel row centered at logical `py` the theme's top band covers.
fn bandCoverage(py: f32, scale: f32, density: f32) f32 {
    const height = @min(theme.global.window_top_band_height * density, theme.global.chrome_height * density);
    if (height <= 0 or theme.global.window_top_band[3] <= 0) return 0;
    return std.math.clamp((height - (py - 0.5 / scale)) * scale, 0, 1);
}

/// Device columns `start..end` of a raster; empty while `start == end`.
const ColumnRun = struct {
    start: usize,
    end: usize,

    fn add(run: *ColumnRun, x: usize) void {
        if (run.start == run.end) run.start = x;
        run.end = x + 1;
    }
};

pub fn paintTabs(pixels: []u32, width: i32, height: i32, logical_width: i32, density: f32, scale: f32, strip: Strip, icon: anytype, clip: ?Rect) void {
    var renderer = paint.Renderer.init(pixels, width, height, scale);
    if (clip) |area| renderer.damage_clip = .{ .x = @floatFromInt(area.x), .y = @floatFromInt(area.y), .w = @floatFromInt(area.w), .h = @floatFromInt(area.h) };
    title_tabs.paint(&renderer, logical_width, density, strip, .{
        .image = if (icon) |image| .{ .pixels = image.pixels, .width = image.size, .height = image.size } else null,
    });
}

test "shared titlebar geometry and typography are independent of raster scale" {
    const t = std.testing;
    const base: State(Icon) = .{ .title = "Window", .icon = .{ .id = 1, .pixels = &.{0}, .size = 1 } };
    var scaled = base;
    scaled.scale = 1.25;
    try t.expectEqualDeep(iconRect(base.inset_left, base.metrics()), iconRect(scaled.inset_left, scaled.metrics()));
    try t.expectEqualDeep(titleRect(800, base), titleRect(800, scaled));
    try t.expectEqual(text.Font.manrope, base.titleFont());
    scaled.active = true;
    try t.expectEqual(text.Font.manrope_bold, scaled.titleFont());
}
