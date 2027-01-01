//! Clint's titlebar: Classic's shared raster and control layout, in a view
//! beneath the rim. `native_band` owns the frame; this file owns the part of
//! it between the rim and the client. Coordinates are the frame's.
const std = @import("std");
const c = @import("native_scene");
const root = @import("root");
const ui = @import("ui");
const chrome = ui.window_chrome;
const raster = ui.chrome_raster;
const title_tabs = ui.widgets.title_tabs;
const Surface = c.struct_surface;
const View = c.struct_scene_view;
const alloc = std.heap.c_allocator;

pub const Kind = chrome.ControlKind;
/// `icon` carries its box in layout coordinates.
pub const Part = union(enum) { control: Kind, icon: c.struct_rediwm_snap, tab: title_tabs.Hit, title };
/// X11 windows have a smaller bar, as in Classic.
fn metricsFor(density: f32) chrome.Metrics {
    return .{ .density = density };
}
const State = raster.State(raster.Icon);
const Memo = raster.Memo(raster.Icon, chrome.frameBorder);

/// The frame a titlebar belongs to. `depth` is the rim's, which the titlebar
/// contains at its top, as in Classic.
pub const Frame = struct {
    width: i32,
    height: i32,
    depth: i32,
    header: i32,
    border_controls: bool,
    scale: f32,
    density: f32 = 1,
    polygon: ?ui.window_shape.Resolved = null,
    fn insets(self: Frame) ui.window_shape.Insets {
        const metrics = metricsFor(self.density);
        return ui.chrome_frame.controlInsets(self.polygon, self.width, metrics.titlebarHeight(), metrics);
    }
    /// The frame as its controls and tabs see it: less an outline's cut end.
    pub fn controlsWidth(self: Frame) i32 {
        return self.width - self.insets().right;
    }
};

/// Side titlebars are not painted here yet.
pub fn available() bool {
    return std.mem.eql(u8, ui.theme.global.chrome_position, "top");
}

/// What the titlebar adds to the rim above the client.
pub fn header(depth: i32, density: f32) i32 {
    return @max(0, metricsFor(density).titlebarHeight() - depth);
}

pub fn control(frame: Frame, kind: Kind) ?chrome.Rect {
    const metrics = metricsFor(frame.density);
    if (!frame.border_controls) return chrome.controlRectFor(frame.controlsWidth(), kind, metrics);
    if (kind != .close) return null;
    return ui.chrome_frame.closeLayout(.{
        .width = frame.width,
        .height = frame.height,
        .border = frame.depth,
        .outer_border = chrome.outerBorder(),
        .metrics = metrics,
        .header = frame.depth + frame.header,
        .vertical = false,
        .top_tabs = false,
        .hover_header = false,
        .has_rail = false,
        .rail = std.mem.zeroes(@FieldType(ui.chrome_frame.CloseLayout, "rail")),
        .polygon = frame.polygon,
    });
}

pub fn controlAt(frame: Frame, x: f64, y: f64) ?Kind {
    for ([_]Kind{ .close, .maximize, .minimize }) |kind| {
        if (control(frame, kind)) |box| if (box.contains(x, y)) return kind;
    }
    return null;
}

/// The app icon in the frame, as `paintFull` draws it.
pub fn iconRect(frame: Frame) chrome.Rect {
    return raster.iconRect(frame.insets().left, metricsFor(frame.density));
}

/// What `paintFull` draws into and keeps for its own partial repaints.
const Canvas = struct {
    width: i32,
    height: i32,
    logical_width: i32,
    state: State,
    pixels: []u32,
    title_extent: i32 = 0,
    tabs_layout_hash: u64 = 0,
    tabs_content: [128]u64 = @splat(0),
    tabs_spinning: bool = false,
};

const Key = struct { memo: Memo, title: u64, frame: Frame };
const Chip = struct { pos: f32 = 0, alpha: f32 = 0 };
/// The part of the raster inside the rim, in its device pixels.
const Cut = struct { x: i32, y: i32, width: i32, height: i32 };

pub const Titlebar = struct {
    view: View = .{},
    painted: ?Key = null,
    /// The whole bar. At a fractional scale a move changes only the cut.
    canvas: ?Canvas = null,
    cut: ?Cut = null,
    glide: chrome.ChipGlide = .{},
    gliding: bool = false,
    /// What the glide's last changed sample shows.
    chip: Chip = .{},

    pub fn deinit(self: *Titlebar) void {
        self.painted = null;
        self.cut = null;
        if (self.canvas) |canvas| alloc.free(canvas.pixels);
        self.canvas = null;
    }

    pub fn hide(self: *Titlebar) void {
        self.deinit();
        self.glide = .{};
        self.gliding = false;
        self.chip = .{};
        if (self.view.buffer != null) c.rediwm_node_set_enabled(&self.view.buffer.*.node, false);
    }

    /// Sends the chip to `hovered`, or fades it out. `sync` paints it.
    pub fn hover(self: *Titlebar, hovered: ?Kind, scale: f32) void {
        self.glide.retarget(ui.anim.nowMs(), hovered);
        self.gliding = true;
        _ = self.step(scale);
    }

    /// Takes the glide's next sample. Whether the picture changed.
    pub fn step(self: *Titlebar, scale: f32) bool {
        if (!self.gliding) return false;
        const now = ui.anim.nowMs();
        self.gliding = !self.glide.settled(now);
        if (!self.glide.sample(now, scale)) return false;
        const alpha = self.glide.alpha.value(now);
        self.chip = .{ .pos = if (alpha > 0) self.glide.pos.value(now) else 0, .alpha = alpha };
        return true;
    }

    /// `below` is the rim's lowest leaf. False if nothing could be painted.
    pub fn sync(self: *Titlebar, s: *Surface, frame: Frame, tabs: title_tabs.Strip, x: i32, y: i32, below: *View) bool {
        const box: chrome.Rect = .{ .x = frame.depth, .y = frame.depth, .w = frame.width - 2 * frame.depth, .h = frame.header };
        if (box.w <= 0 or box.h <= 0) {
            self.hide();
            return true;
        }
        const v = &self.view;
        if (v.buffer == null) {
            v.buffer = c.rediwm_buffer_create_bound(s.tree, null, null) orelse return false;
            v.buffer.*.node.data = v;
            v.physical_raster = true;
        }
        const title: []const u8 = if (s.title == null) "" else std.mem.span(s.title);
        const insets = frame.insets();
        var painted_tabs = tabs;
        painted_tabs.attention_clip = title_tabs.attentionClip(frame.width, frame.depth + frame.header, frame.depth, frame.scale);
        const state: State = .{
            .active = s.map_id != 0 and s.map_id == s.server.*.focused_window,
            .maximized = s.window.ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED,
            .title = title,
            .scale = frame.scale,
            .density = frame.density,
            .chip_pos = self.chip.pos,
            .chip_alpha = self.chip.alpha,
            .icon = icon(s, iconPixels(frame.scale, frame.density)),
            .controls = !frame.border_controls,
            .tabs = painted_tabs,
            .inset_left = insets.left,
            .inset_right = insets.right,
            .outline = frame.polygon,
        };
        // The title's address can be reused for other text.
        const key: Key = .{ .memo = .capture(frame.width, s.title, state), .title = std.hash.Wyhash.hash(0, title), .frame = frame };
        const current = if (self.painted) |old| old.memo.eql(key.memo) and old.title == key.title and std.meta.eql(old.frame, key.frame) else false;
        if (!current) {
            const partial = if (self.painted) |old| std.meta.eql(old.frame, key.frame) and
                if (tabs.tabs.len > 0) !frame.border_controls and old.memo.tabs_hash != 0 and old.memo.reusableFor(key.memo) else old.memo.stableEql(key.memo) and old.title == key.title else false;
            if (!partial or !self.repaintPart(frame, state)) {
                self.deinit();
                self.canvas = paint(frame, state) orelse return false;
            }
            self.painted = key;
            self.cut = null;
        }
        const part = cutFor(s, frame, box, x, y);
        if (self.cut == null or !std.meta.eql(self.cut.?, part)) {
            if (!publish(v, self.canvas.?, part)) return false;
            self.cut = part;
        }
        c.rediwm_node_place_below(&v.buffer.*.node, &below.buffer.*.node);
        c.rediwm_node_set_position(&v.buffer.*.node, x + box.x, y + box.y);
        c.rediwm_buffer_set_dest_size(v.buffer, box.w, box.h);
        c.rediwm_node_set_enabled(&v.buffer.*.node, true);
        return true;
    }

    /// A tab shows progress without an end: the next phase needs a repaint.
    pub fn spins(self: *const Titlebar) ?bool {
        const canvas = self.canvas orelse return null;
        if (!canvas.tabs_spinning) return null;
        return canvas.state.tabs.spinner_phase != ui.widgets.progress_ring.frame(ui.anim.nowMs());
    }

    /// Classic's partial repaint: the bar's end, where every button is, or
    /// the tabs whose content changed.
    fn repaintPart(self: *Titlebar, frame: Frame, state: State) bool {
        const previous = self.canvas orelse return false;
        self.canvas.?.state = state;
        raster.paintUpdated(&self.canvas.?, previous, state, false, &plate, alloc) catch return false;
        if (frame.border_controls) if (control(frame, .close)) |button| paintClose(&self.canvas.?, button, state);
        return true;
    }
};

pub fn iconPixels(scale: f32, density: f32) i32 {
    return device(metricsFor(density).iconSize(), scale);
}

fn device(logical: i32, scale: f32) i32 {
    return @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(logical)) * scale))));
}

/// Leaves are snapped to device pixels one by one, so the rows and columns
/// between two edges depend on where the window is. One texel for each.
fn cutFor(s: *Surface, frame: Frame, box: chrome.Rect, x: i32, y: i32) Cut {
    var left = s.tree.*.node.x + x;
    var top = s.tree.*.node.y + y;
    for (s.server.*.heads[0..s.server.*.head_count]) |head| {
        const scale = @as(f32, @floatFromInt(head.mode.scale)) / c.SCALE_UNIT;
        if (scale != frame.scale or left >= head.box.x + head.box.width or left + frame.width <= head.box.x or
            top >= head.box.y + head.box.height or top + frame.height <= head.box.y) continue;
        left -= head.box.x;
        top -= head.box.y;
        break;
    }
    const first = .{ .x = snap(left, frame.scale), .y = snap(top, frame.scale) };
    const start = .{ .x = snap(left + box.x, frame.scale), .y = snap(top + box.y, frame.scale) };
    return .{
        .x = start.x - first.x,
        .y = start.y - first.y,
        .width = @max(1, snap(left + box.x + box.w, frame.scale) - start.x),
        .height = @max(1, snap(top + box.y + box.h, frame.scale) - start.y),
    };
}

fn snap(logical: i32, scale: f32) i32 {
    return @intFromFloat(@floor(@as(f64, @floatFromInt(logical)) * scale + 0.5));
}

var plate: ui.chrome_plate.Mask = .{};
var fallback: raster.FallbackIcons = .{};

pub fn icon(s: *Surface, pixels: i32) ?raster.Icon {
    return appIcon(s, pixels) orelse fallback.get(pixels);
}

/// The application's own icon.
pub fn appIcon(s: *Surface, pixels: i32) ?raster.Icon {
    if (comptime @hasDecl(root, "Host")) {
        const bar = &root.Host.from(s.server.*.desktop_input.*.context.?).bar;
        const id: []const u8 = if (s.app_id == null) "" else std.mem.span(s.app_id);
        if (bar.lookup(@import("server/icons.zig").iconNameForEntries(bar.catalog, id), pixels)) |found|
            return .{ .id = found.id, .pixels = found.pixels, .size = found.size };
    }
    return null;
}

/// The whole bar, as Classic paints it.
fn paint(frame: Frame, state: State) ?Canvas {
    const width = device(frame.width, frame.scale);
    const height = device(frame.depth + frame.header, frame.scale);
    if (width > c.MAX_SIDE or height > c.MAX_SIDE) return null;
    const pixels = alloc.alloc(u32, @intCast(width * height)) catch return null;
    var canvas: Canvas = .{ .width = width, .height = height, .logical_width = frame.width, .state = state, .pixels = pixels };
    raster.paintFull(&canvas, state, &plate, alloc) catch {
        alloc.free(pixels);
        return null;
    };
    if (frame.border_controls) if (control(frame, .close)) |button| paintClose(&canvas, button, state);
    return canvas;
}

/// Only what is inside the rim: the rim paints its own backing, and
/// translucent chrome must not add up.
fn publish(v: *View, canvas: Canvas, part: Cut) bool {
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, part.width, part.height, null, 0) orelse return false;
    defer _ = c.pixman_image_unref(image);
    const out = c.pixman_image_get_data(image);
    const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(image), 4));
    for (0..@intCast(part.height)) |row| {
        const from: usize = @intCast(@min(part.y + @as(i32, @intCast(row)), canvas.height - 1) * canvas.width);
        for (0..@intCast(part.width)) |column|
            out[row * stride + column] = canvas.pixels[from + @as(usize, @intCast(@min(part.x + @as(i32, @intCast(column)), canvas.width - 1)))];
    }
    c.pixman_image_set_repeat(image, c.PIXMAN_REPEAT_PAD);
    _ = c.pixman_image_set_filter(image, c.PIXMAN_FILTER_BILINEAR, null, 0);
    c.replace_image(v, image);
    c.rediwm_buffer_set_source(v.buffer, .{ .width = @floatFromInt(part.width), .height = @floatFromInt(part.height) });
    c.rediwm_buffer_set_filter(v.buffer, c.REDIWM_FILTER_BILINEAR);
    return true;
}

/// Border controls leave one button in the bar. Classic has it in a leaf of
/// its own, which starts on a whole device pixel.
fn paintClose(canvas: *Canvas, button: chrome.Rect, state: State) void {
    const Color = ui.chrome_paint.Color;
    const controls = ui.chrome_paint.Controls.init(button, button, button, chrome.controlSlot(.close), state.chip_alpha, std.math.sqrt1_2, state.scale, metricsFor(state.density).contentScale(), false);
    const x0: usize = @intCast(snap(button.x, state.scale));
    const y0: usize = @intCast(snap(button.y, state.scale));
    const x1: usize = @intCast(@min(canvas.width, snap(button.x, state.scale) + device(button.w, state.scale)));
    const y1: usize = @intCast(@min(canvas.height, snap(button.y, state.scale) + device(button.h, state.scale)));
    for (y0..y1) |y| for (x0..x1) |x| {
        const pixel = &canvas.pixels[y * @as(usize, @intCast(canvas.width)) + x];
        const px = @as(f32, @floatFromInt(button.x)) + (@as(f32, @floatFromInt(x - x0)) + 0.5) / state.scale;
        const py = @as(f32, @floatFromInt(button.y)) + (@as(f32, @floatFromInt(y - y0)) + 0.5) / state.scale;
        pixel.* = controls.paintCloseOnly(Color.fromPremultiplied(pixel.*), px, py).argb();
    };
}
