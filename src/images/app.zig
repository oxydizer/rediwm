const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("c_gfx");
const decoder = @import("loader.zig");
const view = @import("view.zig");
const cache_mod = @import("cache.zig");
const Rect = view.Rect;
const edit = @import("edit.zig");
const Editor = @import("../files/editor.zig").Editor;
const shell_ui = @import("ui").cairo;
const ui_button = @import("ui").widgets.button;
const ui_dialog = @import("ui").widgets.dialog;
const ui_field = @import("ui").widgets.field;
const deletion = @import("../delete_dialog.zig");
const anim = @import("ui").anim;
const hover_glide = @import("ui").hover_glide;
const scrollbar = @import("ui").widgets.scrollbar;
const ui_theme = @import("ui").theme;
const IconId = @import("ui").layout.IconId;
const app_thumbs = @import("app_thumbs.zig");
const app_input = @import("app_input.zig");
const app_edit = @import("app_edit.zig");
const app_dialogs = @import("app_dialogs.zig");
const app_render = @import("app_render.zig");
const app_host = @import("app_host.zig");
const a = std.heap.c_allocator;
const Dialog = enum { none, save, trash, discard };
const Pending = union(enum) { none, close, select: usize };
pub const Action = enum { back, previous, next, rotate, crop, undo, smaller, larger, fit, actual, save, trash };
pub const labels = [_]i18n.Message{ i18n.msg("Back"), i18n.msg("Previous"), i18n.msg("Next"), i18n.msg("Rotate"), i18n.msg("Crop"), i18n.msg("Undo edits"), i18n.msg("Zoom out"), i18n.msg("Zoom in"), i18n.msg("Fit"), i18n.msg("100%"), i18n.msg("Save as"), i18n.msg("Trash") };
const Thumb = struct { index: usize, image: ?decoder.Image, stamp: ?cache_mod.Stamp };

pub const App = struct {
    paths: []const [:0]const u8,
    loader: *decoder.Loader,
    thumbnail_loader: *decoder.Loader,
    thumbnail_generation: u64 = 0,
    image_cache: cache_mod.Cache = .{},
    image_stamp: ?cache_mod.Stamp = null,
    selected: usize,
    generation: u64 = 0,
    image: ?decoder.Image = null,
    thumbs: [64]?Thumb = @splat(null),
    error_message: ?[]const u8 = null,
    w: i32 = 1080,
    h: i32 = 720,
    scale: i32 = 1,
    /// Fractional device pixels per logical pixel; `scale` is its ceiling.
    density: f64 = 1,
    dirty: bool = true,
    /// Only the toolbar strip changed (its buttons' proximity glow): the
    /// client may repaint and damage just that strip instead of the window.
    toolbar_dirty: bool = false,
    /// Local content damage outside the toolbar strip, in app coordinates:
    /// proximity glow, hover hints, or the Save As focus trace. Like
    /// `toolbar_dirty`, a frame with only this repaints just these rects.
    pointer_damage: @import("ui").repaint.Region = .{},
    title: [1024:0]u8 = @splat(0),
    closed: bool = false,
    focused: bool = false,
    suspended: bool = false,
    /// Opened by Files as a preview: focus goes back to it on closing.
    return_focus: bool = false,
    axis_source: @import("app_kit").wayland.client.wl.Pointer.AxisSource = .wheel,
    swipe: @import("ui").trackpad_navigation.Gesture = .{},
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    dragging: bool = false,
    px: f64 = 0,
    py: f64 = 0,
    hover: ?Action = null,
    view: view.View = .{},
    io: std.Io = undefined,
    order: std.ArrayList(usize) = .empty,
    strip_start: ?usize = null,
    strip_drag: scrollbar.Drag = .{},
    selection_glide: hover_glide.Glide = .{},
    strip_appearance: scrollbar.Appearance = .{},
    strip_observed: usize = 0,
    animation_active: bool = false,
    deletion: deletion.State = .{},
    original: ?decoder.Image = null,
    modified: bool = false,
    crop_mode: bool = false,
    crop_drag: bool = false,
    filename_drag: bool = false,
    crop_start: [2]f64 = .{ 0, 0 },
    crop_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    dialog: Dialog = .none,
    /// The button order the open dialog was last painted with.
    dialog_order: ?@import("ui").widgets.dialog_footer.Order = null,
    pending: Pending = .none,
    filename: Editor = .{},
    filename_trace_phase: ?f32 = null,
    notice: [1024]u8 = @splat(0),
    notice_len: usize = 0,
    operation: ?*edit.Operation = null,
    trash_stamp: ?cache_mod.Stamp = null,

    pub fn init(paths: []const [:0]const u8, selected: usize) !App {
        const loader = try decoder.Loader.init(paths);
        errdefer loader.deinit();
        const thumbnail_loader = try decoder.Loader.init(paths);
        errdefer thumbnail_loader.deinit();
        var self: App = .{ .paths = paths, .selected = selected, .loader = loader, .thumbnail_loader = thumbnail_loader };
        try self.order.ensureTotalCapacity(a, paths.len);
        for (0..paths.len) |i| self.order.appendAssumeCapacity(i);
        self.select(selected);
        return self;
    }
    pub fn deinit(self: *App) void {
        self.deletion.deinit();
        if (self.operation) |operation| operation.deinit();
        if (self.original) |image| image.deinit();
        self.filename.deinit(a);
        self.order.deinit(a);
        self.loader.deinit();
        self.thumbnail_loader.deinit();
        self.image_cache.deinit();
        if (self.image) |image| image.deinit();
        for (self.thumbs) |item| if (item) |thumb| {
            if (thumb.image) |image| image.deinit();
        };
    }
    pub fn getTitle(self: *App) [*:0]const u8 {
        return &self.title;
    }

    pub const setTitle = app_thumbs.setTitle;
    pub const queueRequests = app_thumbs.queueRequests;
    pub const select = app_thumbs.select;
    pub const thumbCount = app_thumbs.thumbCount;
    pub const thumbStart = app_thumbs.thumbStart;
    pub const thumbHeight = app_thumbs.thumbHeight;
    pub const thumbRect = app_thumbs.thumbRect;
    pub const cached = app_thumbs.cached;
    pub const thumbImage = app_thumbs.thumbImage;
    pub const requestThumbnails = app_thumbs.requestThumbnails;
    pub const sync = app_thumbs.sync;
    pub const storeThumb = app_thumbs.storeThumb;
    pub const storeThumbStamped = app_thumbs.storeThumbStamped;
    pub const stepAnimations = app_thumbs.stepAnimations;
    pub const animationTimeout = app_thumbs.animationTimeout;
    pub const stripBar = app_thumbs.stripBar;
    pub const scrollStrip = app_thumbs.scrollStrip;
    pub const dragStrip = app_thumbs.dragStrip;
    pub fn resize(self: *App, w: i32, h: i32) void {
        const old_count = self.thumbCount();
        self.w = w;
        self.h = h;
        self.clamp();
        if (self.thumbCount() != old_count) {
            self.selection_glide.reset();
            self.revealSelected();
            self.requestThumbnails();
        }
        self.dirty = true;
    }

    pub const canvas = app_input.canvas;
    pub const buttonRect = app_input.buttonRect;
    pub const buttonProximity = app_input.buttonProximity;
    pub const hit = app_input.hit;
    pub const clamp = app_input.clamp;
    pub const zoom = app_input.zoom;
    pub const navigate = app_input.navigate;
    pub const perform = app_input.perform;
    pub const keyRepeats = app_input.keyRepeats;
    pub const handleKey = app_input.handleKey;
    pub const handleMotion = app_input.handleMotion;
    pub const handleButton = app_input.handleButton;
    pub const cancelDrag = app_input.cancelDrag;
    pub const overFilmstrip = app_input.overFilmstrip;
    pub const handleScroll = app_input.handleScroll;
    pub const count = app_input.count;
    pub const indexAt = app_input.indexAt;
    pub const position = app_input.position;
    pub const toolbarBottom = app_input.toolbarBottom;
    pub const enabled = app_input.enabled;
    pub const message = app_input.message;
    pub const revealSelected = app_input.revealSelected;

    pub const requestClose = app_edit.requestClose;
    pub const requestSelect = app_edit.requestSelect;
    pub const finishPending = app_edit.finishPending;
    pub const replaceImage = app_edit.replaceImage;
    pub const undo = app_edit.undo;
    pub const imageRect = app_edit.imageRect;
    pub const imagePoint = app_edit.imagePoint;
    pub const beginCrop = app_edit.beginCrop;
    pub const hasCropSelection = app_edit.hasCropSelection;
    pub const applyCrop = app_edit.applyCrop;
    pub const drawCrop = app_edit.drawCrop;

    pub const openSave = app_dialogs.openSave;
    pub const deleteAction = app_dialogs.deleteAction;
    pub const confirmDialog = app_dialogs.confirmDialog;
    pub const syncOperation = app_dialogs.syncOperation;
    pub const dialogRect = app_dialogs.dialogRect;
    pub const dialogFooter = app_dialogs.dialogFooter;
    pub const filenameRect = app_dialogs.filenameRect;
    pub const placeCaret = app_dialogs.placeCaret;
    pub const filenameText = app_dialogs.filenameText;
    pub const drawDialog = app_dialogs.drawDialog;

    pub const cursorName = app_render.cursorName;
    pub const render = app_render.render;

    pub const inspectionSnapshot = @import("app_inspection.zig").snapshot;
    pub const onLoop = app_host.onLoop;
    pub const pollFds = app_host.pollFds;
    pub const timeoutMs = app_host.timeoutMs;
    pub const setSuspended = app_host.setSuspended;
    pub const repaintPending = app_host.repaintPending;
    pub const frameDamage = app_host.frameDamage;
    pub const pointerLeave = app_host.pointerLeave;
    pub const keyboardLeave = app_host.keyboardLeave;
    pub const handleAxisSource = app_host.handleAxisSource;
    pub const handleAxis = app_host.handleAxis;
    pub const handleAxisStop = app_host.handleAxisStop;
    pub const returnFocusAppId = app_host.returnFocusAppId;
    pub const returnFocusToken = app_host.returnFocusToken;
};
pub fn clippedText(cr: *c.cairo_t, str: []const u8, rect: Rect, size: f64, bold: bool) void {
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, rect.x, rect.y, rect.w, rect.h);
    c.cairo_clip(cr);
    drawText(cr, str, rect.x, rect.y + (rect.h + size) / 2 - 2, size, bold);
}
pub fn rounded(cr: *c.cairo_t, rect: Rect, radius: f64) void {
    shell_ui.roundedPath(cr, rect.x, rect.y, rect.w, rect.h, radius);
}
pub fn paintImage(cr: *c.cairo_t, image: decoder.Image, rect: Rect) void {
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(image.pixels.ptr), c.CAIRO_FORMAT_ARGB32, image.w, image.h, image.w * 4);
    defer c.cairo_surface_destroy(surface);
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, rect.x, rect.y);
    c.cairo_scale(cr, rect.w / @as(f64, @floatFromInt(image.w)), rect.h / @as(f64, @floatFromInt(image.h)));
    c.cairo_set_source_surface(cr, surface, 0, 0);
    c.cairo_pattern_set_filter(c.cairo_get_source(cr), c.CAIRO_FILTER_BILINEAR);
    c.cairo_rectangle(cr, 0, 0, @floatFromInt(image.w), @floatFromInt(image.h));
    c.cairo_fill(cr);
}
pub fn checker(cr: *c.cairo_t, rect: Rect) void {
    setSource(cr, ui_theme.global.image_checker_dark);
    c.cairo_paint(cr);
    setSource(cr, ui_theme.global.image_checker_light);
    const cell: f64 = ui_theme.global.image_checker_size;
    if (cell <= 0) return;
    // Only the cells inside the clip: the grid stays anchored at `rect`, and a
    // partial repaint builds a few rectangles instead of thousands.
    var x0: f64 = 0;
    var y0: f64 = 0;
    var x1: f64 = 0;
    var y1: f64 = 0;
    c.cairo_clip_extents(cr, &x0, &y0, &x1, &y1);
    const right = @min(rect.x + rect.w, x1);
    const bottom = @min(rect.y + rect.h, y1);
    const first_col: usize = @intFromFloat(@max(0, @floor((x0 - rect.x) / cell)));
    var row: usize = @intFromFloat(@max(0, @floor((y0 - rect.y) / cell)));
    var y: f64 = rect.y + @as(f64, @floatFromInt(row)) * cell;
    while (y < bottom) : (y += cell) {
        // Light cells sit where column and row parity match.
        const col = first_col + (first_col + row) % 2;
        var x = rect.x + @as(f64, @floatFromInt(col)) * cell;
        while (x < right) : (x += cell * 2) c.cairo_rectangle(cr, x, y, cell, cell);
        row += 1;
    }
    c.cairo_fill(cr);
}
/// Each toolbar action's glyph in the shell's icon set (ui/layout.zig).
pub fn glyph(act: Action) IconId {
    return switch (act) {
        .back, .previous => .chevron_left,
        .next => .chevron_right,
        .rotate => .rotate,
        .crop => .crop,
        .undo => .undo,
        .smaller => .zoom_out,
        .larger => .zoom_in,
        .fit, .actual => .fit,
        .save => .save,
        .trash => .trash,
    };
}

pub fn shellRect(rect: Rect) shell_ui.Rect {
    return .{ .x = @floatCast(rect.x), .y = @floatCast(rect.y), .w = @floatCast(rect.w), .h = @floatCast(rect.h) };
}

pub fn setSource(cr: *c.cairo_t, color: [4]f32) void {
    c.cairo_set_source_rgba(cr, color[0], color[1], color[2], color[3]);
}
// Text goes through the shell's renderer (text.zig, Manrope), like Files.
pub fn drawText(cr: *c.cairo_t, str: []const u8, x: f64, y: f64, size: f64, bold: bool) void {
    if (!std.unicode.utf8ValidateSlice(str)) return;
    shell_ui.drawText(cr, str, x, y, size, bold);
}
pub fn measureText(cr: *c.cairo_t, str: []const u8, size: f64, bold: bool) f64 {
    if (!std.unicode.utf8ValidateSlice(str)) return 0;
    return shell_ui.measureText(cr, str, size, bold);
}

test "filmstrip keeps current image visible across narrow layouts" {
    const paths = [_][:0]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" };
    var app: App = .{ .paths = &paths, .selected = 0, .loader = undefined, .thumbnail_loader = undefined };
    for ([_]i32{ 360, 760, 1080, 2000, 3840 }) |width| {
        app.w = width;
        for (0..paths.len) |index| {
            app.selected = index;
            const start = app.thumbStart();
            try std.testing.expectApproxEqAbs(@as(f64, 16), app.thumbRect(0).x, 0.001);
            const last = app.thumbRect(app.thumbCount() - 1);
            try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(width - 16)), last.x + last.w, 0.001);
            try std.testing.expect(index >= start and index < start + app.thumbCount());
            for (0..app.thumbCount()) |slot| {
                const r = app.thumbRect(slot);
                try std.testing.expect(r.x >= 0 and r.x + r.w <= @as(f64, @floatFromInt(width)));
            }
        }
    }
}

test "filmstrip selection glides and scrollbar feedback settles without idle timers" {
    const saved = anim.currentSettings();
    defer anim.applySettings(saved);
    anim.applySettings(.{ .reduced_motion = .off });
    const paths = [_][:0]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" };
    var app: App = .{ .paths = &paths, .selected = 0, .strip_start = 0, .loader = undefined, .thumbnail_loader = undefined };
    app.stepAnimations(0);
    app.stepAnimations(10000);
    try std.testing.expect(app.animationTimeout(10000) == null);
    app.selected = 1;
    app.stepAnimations(10010);
    app.stepAnimations(10060);
    try std.testing.expect(app.selection_glide.frame.col > 0 and app.selection_glide.frame.col < 1);
    app.stepAnimations(20000);
    try std.testing.expectEqual(@as(f32, 1), app.selection_glide.frame.col);
    const bar = app.stripBar().?;
    app.px = @as(f64, bar.thumb.x) + 5;
    app.py = @as(f64, bar.thumb.y) + 5;
    app.stepAnimations(20010);
    app.stepAnimations(20200);
    try std.testing.expectEqual(@as(f32, 1), app.strip_appearance.accent);
    try std.testing.expectEqual(@as(f32, 9), app.strip_appearance.width(8));
    app.px = -1;
    app.py = -1;
    app.strip_start = 1;
    app.stepAnimations(20210);
    app.stepAnimations(20400);
    try std.testing.expectEqual(@as(f32, 0.35), app.strip_appearance.accent);
    try std.testing.expect(app.animationTimeout(20400) != null);
    app.stepAnimations(20610);
    app.stepAnimations(21000);
    try std.testing.expect(app.animationTimeout(21000) == null);
    anim.applySettings(.{ .reduced_motion = .on });
    app.selected = 2;
    app.stepAnimations(22000);
    try std.testing.expectEqual(@as(f32, 1), app.selection_glide.frame.col);
    try std.testing.expect(app.animationTimeout(22000) == null);
}

test "image delete dialog shares keyboard navigation and cancel preserves the image" {
    const paths = [_][:0]const u8{"/nonexistent/image.png"};
    var app: App = .{ .paths = &paths, .selected = 0, .loader = undefined, .thumbnail_loader = undefined };
    defer app.deletion.deinit();
    app.handleKey(c.XKB_KEY_Delete, "");
    try std.testing.expectEqual(Dialog.trash, app.dialog);
    try std.testing.expectEqualStrings(paths[0], app.deletion.paths.items[0]);
    const initial = app.deletion.geometry(app.w, app.h);
    app.handleMotion(initial.x + 100, initial.y + 20);
    app.handleButton(0x110, true);
    app.dirty = false;
    app.handleMotion(initial.x + 170, initial.y + 60);
    const moved = app.deletion.geometry(app.w, app.h);
    try std.testing.expectEqual(initial.x + 70, moved.x);
    try std.testing.expectEqual(initial.y + 40, moved.y);
    try std.testing.expect(app.dirty);
    // Motion outside the host keeps the card reachable; release ends the grab.
    app.handleMotion(-100, -100);
    const edge = app.deletion.geometry(app.w, app.h);
    try std.testing.expectEqual(@as(f64, 8), edge.x);
    try std.testing.expectEqual(@as(f64, 8), edge.y);
    app.handleButton(0x110, false);
    app.handleMotion(400, 300);
    try std.testing.expectEqual(edge, app.deletion.geometry(app.w, app.h));
    app.handleMotion(edge.x + 100, edge.y + 20);
    app.handleButton(0x110, true);
    app.cancelDrag();
    app.handleMotion(400, 300);
    try std.testing.expectEqual(edge, app.deletion.geometry(app.w, app.h));
    // A body control still receives its click after movement.
    app.handleMotion(edge.x + edge.toggle.x + 5, edge.y + edge.toggle.y + 5);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    try std.testing.expect(app.deletion.permanent);
    try std.testing.expect(app.deletion.placement.grab == null);
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    try std.testing.expect(!app.deletion.permanent);
    // The first Tab reveals focus on Cancel; the checkbox sits left of the
    // buttons, one step back in the displayed order.
    app.handleKey(c.XKB_KEY_Tab, "");
    app.handleKey(c.XKB_KEY_ISO_Left_Tab, "");
    app.handleKey(c.XKB_KEY_space, "");
    try std.testing.expect(app.deletion.permanent);
    // Escape must cancel even with permanent deletion selected.
    app.deletion.keyboard_focus = false;
    try std.testing.expectEqual(Dialog.trash, app.dialog);
    app.handleKey(c.XKB_KEY_Escape, "");
    try std.testing.expectEqual(Dialog.none, app.dialog);
    try std.testing.expectEqual(@as(usize, 0), app.deletion.paths.items.len);
    try std.testing.expect(app.operation == null and !app.closed);
}

test "save filename pointer leave interrupts click history and drag" {
    const paths = [_][:0]const u8{"image.png"};
    var app: App = .{ .paths = &paths, .selected = 0, .loader = undefined, .thumbnail_loader = undefined };
    defer app.filename.deinit(std.heap.c_allocator);
    try app.filename.set(std.heap.c_allocator, "image.png");
    app.dialog = .save;
    try std.testing.expectEqual(@as(u8, 1), app.filename.clickCount(1000, 20, 20, false));
    app.filename_drag = true;
    app.pointerLeave();
    try std.testing.expect(!app.filename_drag);
    try std.testing.expectEqual(@as(u8, 1), app.filename.clickCount(1010, 20, 20, false));
}

test "save filename keyboard leave resets click history but release preserves it" {
    const paths = [_][:0]const u8{"image.png"};
    var app: App = .{ .paths = &paths, .selected = 0, .loader = undefined, .thumbnail_loader = undefined };
    defer app.filename.deinit(std.heap.c_allocator);
    try app.filename.set(std.heap.c_allocator, "image.png");
    app.dialog = .save;
    try std.testing.expectEqual(@as(u8, 1), app.filename.clickCount(1000, 20, 20, false));
    app.filename_drag = true;
    app.handleButton(0x110, false);
    try std.testing.expect(!app.filename_drag);
    try std.testing.expectEqual(@as(u8, 2), app.filename.clickCount(1010, 20, 20, false));
    app.keyboardLeave();
    try std.testing.expectEqual(@as(u8, 1), app.filename.clickCount(1020, 20, 20, false));
}
