//! Taskbar value types: chip state, memos and raster keys, tray state, colors and fills, the bar buffer and chip paint records.

const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const gpa = @import("../main.zig").gpa;
const anim = @import("ui").anim;
const geometry = @import("../geometry.zig");
const icon_service = @import("../icon_service.zig");
const text = @import("ui").text;
const ui_theme = @import("ui").theme;
const Toplevel = @import("../Toplevel.zig");
const taskbar_metrics = @import("metrics.zig");
const geometry_model = @import("geometry_model.zig");
const taskbar_classify = @import("classify.zig");
const taskbar_paint_util = @import("paint_util.zig");
const Anim = anim.Anim;
const chip_button = @import("chip_button.zig");
const chipSize = taskbar_metrics.chipSize;
const tileSize = taskbar_metrics.tileSize;
const chipPad = taskbar_metrics.chipPad;
const chipTitle = taskbar_classify.chipTitle;
const monogramOf = taskbar_classify.monogramOf;
const Taskbar = @import("../Taskbar.zig");
const bar_height = Taskbar.bar_height;
const base_chip_size = Taskbar.base_chip_size;
const press_scale = Taskbar.press_scale;
const TrayKind = Taskbar.TrayKind;
const AppKind = Taskbar.AppKind;
const create = Taskbar.create;

pub const MeasuredWidth = struct {
    width: f32 = 0,
    scale: f32 = 0,
    font_generation: u32 = 0,
    valid: bool = false,

    pub fn get(self: *const MeasuredWidth, scale: f32) ?f32 {
        if (!self.valid or self.scale != scale or self.font_generation != text.font_generation) return null;
        return self.width;
    }

    pub fn put(self: *MeasuredWidth, scale: f32, width: f32) f32 {
        self.* = .{ .width = width, .scale = scale, .font_generation = text.font_generation, .valid = true };
        return width;
    }
};

pub const ChipState = struct {
    toplevel: *Toplevel,
    window_id: u64 = 0, // Still valid when reconciliation discards a dead window's chip.
    buffer_node: ?*sn.Buffer = null,
    // Owned by the bar tree; created lazily when a title layer is needed.
    title_glyph_node: ?*sn.Buffer = null,
    title_split: bool = false,
    title_glyph_key: u64 = 0,
    title_trace_serial: ?u64 = null,
    dirty: bool = true,
    kind: AppKind = .other,
    // A real icon found via the XDG icon theme, when one exists; falls back
    // to the hand-drawn `tileStyle`/`glyphSd` tile below when null.
    icon: ?icon_service.Entry = null,
    target_x: f32 = 0,
    // Struct field defaults must be comptime; the anchor size is fine here
    // since `reconcile` always overwrites this with the live `chipSize()`
    // (via `sharedChipWidth`) right after construction.
    width: f32 = @floatFromInt(base_chip_size),
    flip: Anim = .{},
    hover: Anim = .{},
    press: Anim = .{ .to = 1 },
    // The pointer as this chip's proximity glow last saw it
    // (`taskbar/pointer.zig` `syncProximity`); part of the raster key.
    proximity: chip_button.Proximity = .none,
    // What the raster on screen was painted from; see `ChipMemo`.
    painted: ?ChipMemo = null,
    // That raster, still referenced here, and the sampled paint and placement
    // it used: a change of title alone copies it and repaints only the title.
    raster: ?*BarBuffer = null,
    raster_key: ?ChipRasterKey = null,
    // The title box's pixels without text, for title-only repaints.
    title_background: ?TitleBackground = null,

    /// Create the sibling above the body without changing the visible raster.
    pub fn ensureTitleGlyphNode(self: *ChipState, bar: *Taskbar) !*sn.Buffer {
        if (self.title_glyph_node) |node| return node;
        const body = self.buffer_node orelse return error.MissingChipBody;
        const node = try bar.tree.createSceneBuffer(null);
        node.node.setEnabled(false);
        node.setFilterMode(.bilinear);
        node.setOpacity(body.opacity);
        @import("../scene_data.zig").SceneData.attach(&bar.node_data, &node.node);
        node.node.placeAbove(&body.node);
        self.title_glyph_node = node;
        return node;
    }

    pub fn renderX(self: ChipState, now_ms: i64) f32 {
        return self.target_x + self.flip.value(now_ms);
    }

    /// Frees what the chip holds besides its node and icon.
    pub fn releaseRasters(self: *ChipState) void {
        if (self.raster) |raster| raster.base.drop();
        self.raster = null;
        if (self.title_background) |title_background| gpa.free(title_background.pixels);
        self.title_background = null;
    }
};

/// The device columns `x0..x1` of a chip raster with the pill's pixels and no
/// title: every title-only repaint starts from them instead of evaluating the
/// pill's distance field for each pixel again (36% of a terminal title
/// spinner's compositor instructions, 2026-11-25). Valid for the raster key and
/// memo (title aside) it was taken for.
pub const TitleBackground = struct {
    pixels: []u32,
    key: ChipRasterKey,
    memo: ChipMemo,
    x0: usize,
    x1: usize,
    height: i32,
};

// Inputs to a chip raster that `reconcile` can change, so a title change
// (terminal spinners, tab counters) repaints only its own chip. Hover and
// press curves mark chips dirty from `tick`, and `relayout` repaints
// everything. The theme fields are snapshotted because color-only reskins
// arrive through here, like chrome.TitlebarMemo.
pub const ChipMemo = struct {
    x: f32,
    width: f32,
    active: bool,
    needs_attention: bool,
    kind: AppKind,
    icon: ?u64,
    title_hash: u64,
    icons_only: bool = false,
    visible: bool = true,
    scale: f32,
    bar_height: i32,
    chip_size: i32,
    tile_size: i32,
    chip_pad: i32,
    radius: f32,
    title_size: f32,
    font: []const u8,
    minimized: bool,
    // The button palette's colors, relief and glow (`chip_button.Look`).
    look: chip_button.Look,

    pub fn capture(bar: *Taskbar, chip: *const ChipState, now_ms: i64) ChipMemo {
        const tokens = ui_theme.global;
        return .{
            .x = chip.renderX(now_ms),
            .width = chip.width,
            .active = chip.toplevel == bar.server.world.toplevels.first() and !chip.toplevel.desktop_hidden,
            .needs_attention = chip.toplevel.needs_attention,
            .kind = chip.kind,
            .icon = if (chip.icon) |icon| icon.id else null,
            // Covers the monogram too: both fall back from title to app_id.
            .title_hash = std.hash.Wyhash.hash(0, chipTitle(chip.toplevel)),
            .icons_only = bar.icons_only,
            .visible = bar.chipVisible(chip, now_ms),
            .scale = bar.wlr_output.scale,
            .bar_height = bar.box.height,
            .chip_size = chipSize(),
            .tile_size = tileSize(),
            .chip_pad = chipPad(),
            .radius = tokens.radius,
            .title_size = tokens.taskbar_title_size,
            .font = tokens.font,
            .minimized = chip.toplevel.minimized,
            .look = .of(chip_button.palette()),
        };
    }
};

// Chip raster inputs that `ChipMemo` leaves to the hover/press curves, the
// pointer's glow and the FLIP offset, sampled as `ChipPaint` does, plus the
// buffer placement. Chips without an icon draw a monogram taken from the
// title into their tile.
pub const ChipRasterKey = struct {
    left: i32,
    width: i32,
    scale: f32,
    x: f32,
    sample: chip_button.Sample,
    monogram: [4]u8 = @splat(0),
    monogram_len: usize = 0,

    pub fn capture(bar: *Taskbar, now_ms: i64, chip: *const ChipState, left: i32, width: i32) ChipRasterKey {
        const paint = ChipPaint.init(bar, now_ms, chip);
        var key: ChipRasterKey = .{
            .left = left,
            .width = width,
            .scale = bar.wlr_output.scale,
            .x = paint.x,
            .sample = paint.sample,
        };
        if (chip.icon == null and chip.kind == .other) {
            var storage: [4]u8 = undefined;
            const label = monogramOf(chip.toplevel, &storage);
            @memcpy(key.monogram[0..label.len], label);
            key.monogram_len = label.len;
        }
        return key;
    }
};

pub const TrayState = struct {
    kind: TrayKind,
    hover: Anim = .{},
    press: Anim = .{ .to = 1 },
};

pub const Color = taskbar_paint_util.Color;
pub const Fill = taskbar_paint_util.Fill;
pub const TileStyle = taskbar_paint_util.TileStyle;

// ---- The buffer itself: same data-pointer wlr.Buffer technique as
// chrome.ChromeBuffer, recreated wholesale on every repaint. ----
pub const BarBuffer = struct {
    base: wlr.Buffer,
    width: i32,
    height: i32,
    pixels: []u32,

    pub const drm_format_argb8888: u32 = 0x34325241;

    pub const impl = wlr.Buffer.Impl{
        .destroy = destroyBuffer,
        .get_dmabuf = null,
        .get_shm = null,
        .begin_data_ptr_access = beginDataPtrAccess,
        .end_data_ptr_access = endDataPtrAccess,
    };

    pub fn forPart(bar: *Taskbar, left: i32, top: i32, width: i32, height: i32) !*BarBuffer {
        var output_box: wlr.Box = undefined;
        bar.server.output_layout.getBox(bar.wlr_output, &output_box);
        return BarBuffer.create(.{
            .x = bar.box.x - output_box.x + left,
            .y = bar.box.y - output_box.y + top,
            .width = width,
            .height = height,
        }, bar.wlr_output.scale);
    }

    pub fn create(output_local: wlr.Box, scale: f32) !*BarBuffer {
        const buf = try gpa.create(BarBuffer);
        errdefer gpa.destroy(buf);

        const width = geometry.deviceSpan(output_local.x, output_local.width, scale);
        const height = geometry.deviceSpan(output_local.y, output_local.height, scale);
        const length: usize = @intCast(width * height);
        const pixels = try gpa.alloc(u32, length);
        errdefer gpa.free(pixels);

        buf.* = .{ .base = undefined, .width = width, .height = height, .pixels = pixels };
        buf.base.init(&impl, width, height);
        return buf;
    }

    pub fn destroyBuffer(base: *wlr.Buffer) callconv(.c) void {
        base.finish();
        const buf: *BarBuffer = @fieldParentPtr("base", base);
        gpa.free(buf.pixels);
        gpa.destroy(buf);
    }

    pub fn beginDataPtrAccess(base: *wlr.Buffer, _: u32, data: **anyopaque, format: *u32, stride: *usize) callconv(.c) bool {
        const buf: *BarBuffer = @fieldParentPtr("base", base);
        data.* = @ptrCast(buf.pixels.ptr);
        format.* = drm_format_argb8888;
        stride.* = @as(usize, @intCast(buf.width)) * @sizeOf(u32);
        return true;
    }

    pub fn endDataPtrAccess(_: *wlr.Buffer) callconv(.c) void {}
};

/// One chip raster's inputs, sampled once: the chip, where it is, the button
/// palette and the button state its curves and the pointer stand for.
pub const ChipPaint = struct {
    width: f32,
    kind: AppKind,
    icon: ?icon_service.Entry,
    x: f32,
    bar_height: i32,
    palette: ui_theme.Theme,
    sample: chip_button.Sample,
    icons_only: bool = false,

    pub fn init(bar: *Taskbar, now_ms: i64, chip: *const ChipState) ChipPaint {
        const press_strength = std.math.clamp((1 - chip.press.value(now_ms)) / (1 - press_scale), 0, 1);
        return .{
            .width = chip.width,
            .kind = chip.kind,
            .icon = chip.icon,
            .x = if (bar.position.vertical()) @floatFromInt(bar.chipLocalBox(chip, now_ms).x) else chip.renderX(now_ms),
            .bar_height = bar.partHeight(),
            .icons_only = bar.icons_only,
            .palette = chip_button.palette(),
            .sample = .{
                .active = chip.toplevel == bar.server.world.toplevels.first() and !chip.toplevel.desktop_hidden,
                .attention = chip.toplevel.needs_attention,
                .hover = chip.hover.value(now_ms),
                .press = press_strength,
                .proximity = chip.proximity,
            },
        };
    }

    pub fn tileX(paint: *const ChipPaint) f32 {
        return geometry_model.tileX(paint.width, paint.x, paint.icons_only);
    }

    /// The chip's button box in the logical coordinates of a raster whose
    /// origin is (`origin_x`, `origin_y`).
    pub fn box(paint: *const ChipPaint, origin_x: i32, origin_y: i32) @import("ui").widgets.button.Rect {
        return geometry_model.chipBox(paint.width, paint.x, paint.bar_height, origin_x, origin_y);
    }
};
