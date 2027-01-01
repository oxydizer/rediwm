const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const model = @import("model.zig");
const raster = @import("raster_tools.zig");
const actions = @import("actions.zig");
const command_palette = @import("command_palette.zig");
const resize_dialog = @import("resize_dialog.zig");
const export_dialog = @import("export_dialog.zig");
const rename_dialog = @import("rename_dialog.zig");
const tabs_mod = @import("documents.zig");
const HexEdit = @import("hex.zig").HexEdit;
const portal = @import("chooser.zig");
const view = @import("view.zig");
const allocator = std.heap.c_allocator;

pub const App = struct {
    w: i32 = 1000,
    h: i32 = 680,
    scale: i32 = 1,
    density: f64 = 1,
    dirty: bool = true,
    closed: bool = false,
    suspended: bool = false,
    focused: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    canvas: model.Canvas,
    documents: tabs_mod.Manager,
    native_tabs: bool = false,
    fallback_strip: kit.ui.tab_strip = .{},
    close_confirmation: ?u32 = null,
    close_focus_confirm: bool = false,
    palette: command_palette.Palette = .{},
    resize_state: ?resize_dialog.State = null,
    export_state: ?export_dialog.State = null,
    rename_state: ?rename_dialog.State = null,
    rename_document_id: u32 = 0,
    export_quality: u8 = 90,
    palette_pressed: ?command_palette.Hit = null,
    inspector: view.Inspector = .color,
    color_slot: view.ColorSlot = .foreground,
    color_picker: view.Picker = .init(view.toColor(view.swatches[0])),
    recent_colors: @TypeOf(view.suggestions) = view.suggestions,
    background_color: u32 = 0xffffffff,
    picker_focused: bool = false,
    layer_scroll: usize = 0,
    history_scroll: usize = 0,
    pending_layer_opacity: ?u8 = null,
    shape_origin: raster.Point = .{ .x = 0, .y = 0 },
    shape_end: raster.Point = .{ .x = 0, .y = 0 },
    preview_pixels: ?[]u32 = null,
    preview_active: ?[]u32 = null,
    preview_damage: ?[]raster.RowSpan = null,
    shape_mode: raster.ShapeMode = .stroke,
    shape_dashed: bool = false,
    corner_radius: f64 = 8,
    polygon_sides: u8 = 5,
    star_mode: bool = false,
    fill_tolerance: u8 = 0,
    fill_contiguous: bool = true,
    sample_all_layers: bool = false,
    selection: ?raster.Rect = null,
    selection_move: ?@import("selection_move.zig").State = null,
    show_grid: bool = false,
    show_rulers: bool = false,
    snap_to_grid: bool = false,
    grid_spacing: u32 = 16,
    copied_pixels: ?raster.OwnedRaster = null,
    pan_last_x: f64 = 0,
    pan_last_y: f64 = 0,
    text_point: ?raster.Point = null,
    text_bytes: [512]u8 = undefined,
    text_len: usize = 0,
    text_size: u8 = 24,
    text_mono: bool = false,
    text_bold: bool = false,
    text_italic: bool = false,
    stroke_pixels: ?[]u32 = null,
    smooth_brush: bool = true,
    last_brush_point: raster.Point = .{ .x = 0, .y = 0 },
    brush_angle: f64 = 45,
    airbrush_density: u8 = 35,
    brush_seed: u64 = 0x1d764f783bed17f9,
    last_spray_ms: i64 = 0,
    session_bus: []const u8,
    io: std.Io,
    chooser: ?portal.Chooser = null,
    tool: view.Tool = .brush,
    color: u32 = view.swatches[0],
    secondary_stroke: bool = false,
    hex_edit: ?HexEdit = null,
    clipboard_revision: u64 = 0,
    paste_requested: bool = false,
    x: f64 = -1,
    y: f64 = -1,
    drag: enum { none, stroke, specialty, size, opacity, color_picker, layer_opacity, shape, select, move_selection, pan } = .none,
    pressed: ?view.Button = null,
    file_menu: ?view.Button = null,
    titlebar_menu_available: bool = false,
    titlebar_menu: bool = false,
    menu_anchor_x: f64 = 9,
    status: [160]u8 = undefined,
    status_len: usize = 0,

    pub fn init(input: ?[:0]const u8, environ: std.process.Environ, io: std.Io) !App {
        var canvas = if (input) |path| try @import("app_io.zig").loadDocument(io, path) else try model.Canvas.init(allocator, 720, 480);
        canvas.brush_size = 6;
        var docs = tabs_mod.Manager.init(if (input) |path| std.fs.path.basename(path) else "Untitled");
        docs.activeDocument().markSaved(canvas.state_id);
        return .{ .canvas = canvas, .documents = docs, .session_bus = environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse "", .io = io };
    }

    pub fn deinit(self: *App) void {
        if (self.chooser) |*chooser| chooser.deinit();
        self.cancelSelectionMove();
        self.clearPreview();
        if (self.copied_pixels) |*pixels| pixels.deinit(allocator);
        self.documents.deinit();
        self.canvas.deinit();
    }

    pub fn getTitle(_: *App) [*:0]const u8 {
        return "RediWM Paint";
    }

    pub const requestClose = actions.requestClose;
    pub const syncDocument = actions.syncDocument;
    pub const stripTabs = actions.stripTabs;
    pub const adoptDocument = actions.adoptDocument;
    pub const newDocument = actions.newDocument;
    pub const switchDocument = actions.switchDocument;
    pub const cycleDocument = actions.cycleDocument;
    pub const closeDocument = actions.closeDocument;
    pub const confirmClose = actions.confirmClose;
    pub const tabAction = actions.tabAction;
    pub const activeColor = actions.activeColor;
    pub const paintColor = actions.paintColor;
    pub const setColor = actions.setColor;
    pub const rememberColor = actions.rememberColor;
    pub const chooseColorSlot = actions.chooseColorSlot;
    pub const clearPreview = actions.clearPreview;
    pub const beginShape = actions.beginShape;
    pub const updateShape = actions.updateShape;
    pub const commitShape = actions.commitShape;
    pub const fillAt = actions.fillAt;
    pub const layerAction = actions.layerAction;
    pub const layerOpacity = actions.layerOpacity;
    pub const previewLayerOpacity = actions.previewLayerOpacity;
    pub const selectLayer = actions.selectLayer;
    pub const historySelect = actions.historySelect;
    pub const zoomBy = actions.zoomBy;
    pub const zoomAt = actions.zoomAt;
    pub const resetView = actions.resetView;
    pub const updateSelection = actions.updateSelection;
    pub const copySelection = actions.copySelection;
    pub const pasteSelection = actions.pasteSelection;
    pub const cropSelection = actions.cropSelection;
    pub const transform = actions.transform;
    pub const openPalette = @import("app_commands.zig").openPalette;
    pub const paletteKey = @import("app_commands.zig").paletteKey;
    pub const paletteAction = @import("app_commands.zig").paletteAction;
    pub const openResize = @import("app_commands.zig").openResize;
    pub const openExport = @import("app_commands.zig").openExport;
    pub const openRename = @import("app_commands.zig").openRename;
    pub const renameAction = @import("app_commands.zig").renameAction;
    pub const exportAction = @import("app_commands.zig").exportAction;
    pub const resizeAction = @import("app_commands.zig").resizeAction;
    pub const selectAll = @import("app_commands.zig").selectAll;
    pub const eraseSelection = @import("app_commands.zig").eraseSelection;
    pub const containsSelection = @import("app_selection.zig").containsSelection;
    pub const beginSelectionMove = @import("app_selection.zig").beginSelectionMove;
    pub const updateSelectionMove = @import("app_selection.zig").updateSelectionMove;
    pub const cancelSelectionMove = @import("app_selection.zig").cancelSelectionMove;
    pub const commitSelectionMove = @import("app_selection.zig").commitSelectionMove;

    pub fn setSuspended(self: *App, suspended: bool) void {
        self.suspended = suspended;
        if (suspended) {
            self.hex_edit = null;
            self.file_menu = null;
            self.cancelDrag();
        }
        self.dirty = true;
    }

    pub fn keyboardLeave(self: *App) void {
        self.hex_edit = null;
        self.file_menu = null;
    }

    pub fn resize(self: *App, width: i32, height: i32) void {
        self.cancelDrag();
        self.w = width;
        self.h = height;
        self.dirty = true;
    }

    pub fn cancelDrag(self: *App) void {
        if (self.drag == .stroke) self.canvas.endStroke();
        if (self.drag == .specialty) self.finishSpecialty();
        if (self.drag == .color_picker) self.color_picker.release();
        if (self.drag == .move_selection) self.cancelSelectionMove();
        self.clearPreview();
        self.pending_layer_opacity = null;
        self.secondary_stroke = false;
        self.syncDocument();
        self.drag = .none;
        self.pressed = null;
        self.x = -1;
        self.y = -1;
        self.dirty = true;
    }

    pub fn geometry(self: *const App) view.Layout {
        var layout = view.Layout.init(self.w, self.h, self.canvas.width, self.canvas.height);
        layout.inspector = self.inspector;
        layout.tool = self.tool;
        layout.titlebar_menu = self.titlebar_menu;
        if (!self.native_tabs) layout = layout.withFallbackTabs();
        if (self.show_rulers) layout = layout.withRulers();
        const doc = self.documents.activeDocumentConst();
        const fit = layout.fit;
        layout.canvas = .{
            .x = fit.x + fit.w / 2 - fit.w * doc.zoom / 2 + doc.pan_x,
            .y = fit.y + fit.h / 2 - fit.h * doc.zoom / 2 + doc.pan_y,
            .w = fit.w * doc.zoom,
            .h = fit.h * doc.zoom,
        };
        layout.menu_x = std.math.clamp(self.menu_anchor_x, 6, @max(6, layout.w - view.menu_width - 6));
        return layout;
    }

    pub fn titlebarTabHandler(self: *App) kit.ui.client_tabs.Handler {
        var handler = kit.ui.client_tabs.handlerFor(self, TitlebarMenu);
        handler.cycle_shortcut = true;
        return handler;
    }

    pub fn setTitlebarTabs(self: *App, available: bool) void {
        self.titlebar_menu_available = available;
        self.native_tabs = available;
        self.dirty = true;
    }

    pub fn publishTitlebarTabs(self: *App, tabs: *kit.ui.client_tabs) void {
        // Paint V2 always publishes a document tab. The existing v5 leading
        // button is sufficient; no standalone empty-strip protocol change.
        const show = self.titlebar_menu_available and self.documents.len != 0;
        if (show != self.titlebar_menu) {
            self.titlebar_menu = show;
            self.file_menu = null;
            self.menu_anchor_x = 9;
            self.dirty = true;
        }
        var storage: [kit.ui.tab_strip.max_tabs]kit.ui.client_tabs.Tab = undefined;
        tabs.publish(self.stripTabs(&storage), self.documents.active, show);
    }

    const TitlebarMenu = struct {
        pub fn select(self: *App, id: u32) void {
            self.switchDocument(id);
        }
        pub fn close(self: *App, id: u32) void {
            self.closeDocument(id, false);
        }
        pub fn newTab(self: *App) void {
            self.newDocument();
        }
        pub fn move(self: *App, id: u32, index: u32) void {
            if (self.chooser != null or self.close_confirmation != null) return;
            _ = self.documents.reorder(id, index);
            self.dirty = true;
        }

        pub fn leading(self: *App, x: f64) void {
            if (!self.titlebar_menu or self.chooser != null or self.close_confirmation != null) return;
            self.cancelDrag();
            self.hex_edit = null;
            self.menu_anchor_x = x;
            self.activate(.file_menu);
        }
    };

    pub const cursorName = @import("app_input.zig").cursorName;
    pub const canvasPoint = @import("app_input.zig").canvasPoint;
    pub const handleMotion = @import("app_input.zig").handleMotion;
    pub const updateDrag = @import("app_input.zig").updateDrag;
    pub const releasePointer = @import("app_input.zig").releasePointer;
    pub const handleButton = @import("app_input.zig").handleButton;
    pub const handleAxis = @import("app_input.zig").handleAxis;
    pub const activate = @import("app_input.zig").activate;
    pub const menuStep = @import("app_input.zig").menuStep;
    pub const handleKey = @import("app_input.zig").handleKey;
    pub const handleHexKey = @import("app_input.zig").handleHexKey;
    pub const clipboardText = @import("app_input.zig").clipboardText;
    pub const pasteText = @import("app_input.zig").pasteText;
    pub const keyRepeats = @import("app_input.zig").keyRepeats;
    pub const inspectionSnapshot = @import("app_inspection.zig").snapshot;

    pub fn render(self: *App, cr: *c.cairo_t) void {
        view.render(self, cr);
        if (self.palette.visible) self.palette.paint(cr, self.palette.layout(self.w, self.h), self.focused, .{ .x = self.x, .y = self.y });
        if (self.resize_state) |*state| state.paint(cr, resize_dialog.Geometry.init(self.w, self.h), self.x, self.y);
        if (self.export_state) |*state| state.paint(cr, export_dialog.Geometry.init(self.w, self.h), self.x, self.y);
        if (self.rename_state) |*state| state.paint(cr, rename_dialog.Geometry.init(self.w, self.h), self.x, self.y);
    }

    pub fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const result = std.fmt.bufPrint(&self.status, fmt, args) catch "";
        self.status_len = result.len;
    }

    pub const choose = @import("app_io.zig").choose;
    pub const pollFds = @import("app_io.zig").pollFds;
    pub const pollReady = @import("app_io.zig").pollReady;
    pub fn timeoutMs(self: *App, now: i64) ?i64 {
        if (self.drag == .specialty and self.tool == .airbrush) return @max(0, self.last_spray_ms + 40 - now);
        return @import("app_io.zig").timeoutMs(self, now);
    }
    pub fn onLoop(self: *App, now: i64) void {
        @import("app_gestures.zig").sprayTick(self, now);
        @import("app_io.zig").onLoop(self, now);
    }
    pub fn pointerLeave(self: *App) void {
        if (self.drag != .none) self.cancelDrag();
        self.secondary_stroke = false;
    }
    pub const save = @import("app_io.zig").save;
    pub const beginSpecialty = @import("app_gestures.zig").beginSpecialty;
    pub const extendSpecialty = @import("app_gestures.zig").extendSpecialty;
    pub const finishSpecialty = @import("app_gestures.zig").finishSpecialty;
    pub const handleTextKey = @import("app_gestures.zig").handleTextKey;
    pub const commitText = @import("app_gestures.zig").commitText;
};
