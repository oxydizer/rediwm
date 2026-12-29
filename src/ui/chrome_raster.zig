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

pub fn Memo(comptime IconType: type, comptime borderWidth: fn () i32) type {
    const ChromeState = State(IconType);
    return struct {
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
        icon: ?IconType,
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

        pub fn capture(width: i32, title_ptr: ?[*:0]const u8, state: ChromeState) @This() {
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
                .tabs_hash = title_tabs.hash(state.tabs),
                .scale = state.scale,
                .hover = state.hover,
                .chip_pos = state.chip_pos,
                .chip_alpha = state.chip_alpha,
                .maximized = state.maximized,
                .controls = state.controls,
                .icon = state.icon,
                .glass = tokens.window_bg,
                .border = tokens.window_border,
                .border_width = borderWidth(),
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

        pub fn stableEql(first: @This(), second: @This()) bool {
            var normalized = first;
            normalized.hover = second.hover;
            normalized.chip_pos = second.chip_pos;
            normalized.chip_alpha = second.chip_alpha;
            return normalized.eql(second);
        }

        /// Whether `ChromeBuffer.createUpdated` can derive `b` from the buffer
        /// painted for `a`: only hover, focus, the hovered control, title or weight differ.
        pub fn reusableFor(first: @This(), second: @This()) bool {
            var normalized = first;
            if (first.rail != null or second.rail != null) return false;
            normalized.title_ptr = second.title_ptr;
            normalized.tabs_hash = second.tabs_hash;
            normalized.active = second.active;
            normalized.workspace_focus = second.workspace_focus;
            return normalized.stableEql(second);
        }

        pub fn eql(first: @This(), second: @This()) bool {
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
}

fn rgbaEql(first: [4]f32, second: [4]f32) bool {
    return std.mem.eql(f32, &first, &second);
}

fn iconEql(first: anytype, second: @TypeOf(first)) bool {
    const left = first orelse return second == null;
    const right = second orelse return false;
    // Compare the service's stable handle id, not `pixels.ptr`: once
    // eviction lands, a freed buffer's address could be reused for a
    // different icon, which a raw pointer comparison would miss.
    return left.id == right.id;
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

pub fn rememberTabs(frame: anytype) void {
    frame.tabs_layout_hash = title_tabs.layoutHash(frame.state.tabs);
    const strip = title_tabs.geometry(frame.state.controlsWidth(frame.logical_width), frame.state.density, frame.state.tabs);
    frame.tabs_spinning = frame.state.tabs.hasSpinner(strip);
    for (frame.state.tabs.tabs, 0..) |tab, i| frame.tabs_content[i] = tab.contentHash(frame.state.tabs.spinner_phase);
}

pub fn titleExtent(frame: anytype) i32 {
    if (frame.state.title.len == 0) return 0;
    const rect = titleRect(frame.logical_width, frame.state);
    const width = text.measureWidth(frame.state.title, frame.state.titleFont(), theme.global.title_size * frame.state.density, frame.state.scale) catch return rect.w;
    return @min(rect.w, width + 2);
}

pub fn paintFull(frame: anytype, state: anytype, cache: *plate.Mask, allocator: std.mem.Allocator) !void {
    if (state.tabs.rail != null) {
        const rgba = Color.chrome().rgba();
        @memset(frame.pixels, @import("blend.zig").argbFromPremul(.{ rgba[0] * rgba[3], rgba[1] * rgba[3], rgba[2] * rgba[3], rgba[3] }));
        var renderer = paint.Renderer.init(frame.pixels, frame.width, frame.height, state.scale);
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
        try rasterize(frame, null, cache, allocator);
        frame.title_extent = titleExtent(frame);
    }
    rememberTabs(frame);
    // The title belongs to wlroots and can change while this buffer lives.
    frame.state.title = "";
    frame.state.tabs.tabs = &.{};
}

pub fn paintUpdated(frame: anytype, previous: anytype, state: anytype, title_changed: bool, cache: *plate.Mask, allocator: std.mem.Allocator) !void {
    if (state.tabs.tabs.len > 0) {
        const tabs = title_tabs;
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
                try rasterize(frame, .{ .x = left, .y = 0, .w = right - left, .h = frame.height }, cache, allocator);
            }
        } else try rasterize(frame, null, cache, allocator);
        rememberTabs(frame);
        frame.state.tabs.tabs = &.{};
        frame.state.title = "";
        return;
    }
    const controls_changed = previous.state.chip_pos != state.chip_pos or previous.state.chip_alpha != state.chip_alpha or previous.state.maximized != state.maximized;
    const Span = struct { x0: i32, x1: i32 };
    var spans: [2]Span = undefined;
    var count: usize = 0;
    if (title_changed or previous.state.active != state.active) {
        frame.title_extent = titleExtent(frame);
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
        try rasterize(frame, .{ .x = span.x0, .y = 0, .w = span.x1 - span.x0, .h = band_h }, cache, allocator);
    }
    frame.state.title = "";
    frame.state.tabs.tabs = &.{};
    return;
}

/// A generic application glyph for windows whose app has no icon, drawn
/// in the title color. A few sizes and colors are kept (outputs of
/// different scales); the pixels outlive every titlebar raster.
pub const FallbackIcons = struct {
    const fallback_slots = 4;
    const fallback_max_size = 128;
    fallback_pixels: [fallback_slots][fallback_max_size * fallback_max_size]u32 = undefined,
    fallback_keys: [fallback_slots]u64 = @splat(0),
    fallback_next: usize = 0,
    /// Above the icon service's ids, which count up from 1.
    const fallback_id_bit: u64 = 1 << 63;

    pub fn get(self: *FallbackIcons, size: i32) ?Icon {
        if (size <= 0 or size > fallback_max_size) return null;
        const color = theme.global.window_fg;
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&size));
        hasher.update(std.mem.asBytes(&color));
        const key = hasher.final() | fallback_id_bit;
        const pixel_count: usize = @intCast(size * size);
        for (self.fallback_keys, 0..) |slot_key, slot| {
            if (slot_key == key) return .{ .id = key, .pixels = self.fallback_pixels[slot][0..pixel_count], .size = size };
        }
        const slot = self.fallback_next;
        self.fallback_next = (self.fallback_next + 1) % fallback_slots;
        const pixels = self.fallback_pixels[slot][0..pixel_count];
        @memset(pixels, 0);
        var renderer = paint.Renderer.init(pixels, size, size, 1);
        const side: f32 = @floatFromInt(size);
        renderer.drawIcon(0, 0, side, side, .{ .id = .generic, .color = color });
        self.fallback_keys[slot] = key;
        return .{ .id = key, .pixels = pixels, .size = size };
    }
};
