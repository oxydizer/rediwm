//! Command-palette and resize-dialog integration. The shared view renders
//! the modal state; only these host commands can change document content.
const kit = @import("app_kit");
const c = kit.c;
const App = @import("app.zig").App;
const commands = @import("command_palette.zig");
const resize = @import("resize_dialog.zig");
const export_dialog = @import("export_dialog.zig");
const rename_dialog = @import("rename_dialog.zig");
const brush = @import("brush_tools.zig");

pub fn openPalette(self: *App) void {
    if (self.close_confirmation != null or self.chooser != null or self.resize_state != null or self.export_state != null or self.rename_state != null) return;
    self.commitText();
    self.cancelDrag();
    self.file_menu = null;
    self.hex_edit = null;
    self.palette = .{};
    self.palette.setEnabled(.new, self.documents.len < @import("documents.zig").max_documents);
    self.palette.setEnabled(.open, self.documents.len < @import("documents.zig").max_documents);
    self.palette.setEnabled(.undo, self.canvas.canUndo());
    self.palette.setEnabled(.redo, self.canvas.canRedo());
    const selected = if (self.selection) |selection| selection.w > 0 and selection.h > 0 else false;
    for ([_]commands.Command{ .crop, .copy, .cut, .erase_selection, .deselect }) |command|
        self.palette.setEnabled(command, selected);
    self.palette.setEnabled(.paste, self.copied_pixels != null);
    self.palette.open();
    self.dirty = true;
}

pub fn paletteKey(self: *App, symbol: u32, utf8: []const u8) void {
    if (self.ctrl and (symbol == c.XKB_KEY_k or symbol == c.XKB_KEY_K)) {
        self.palette.close();
        self.dirty = true;
        return;
    }
    if (self.ctrl and (symbol == c.XKB_KEY_v or symbol == c.XKB_KEY_V)) {
        self.paste_requested = true;
        return;
    }
    const key: commands.Key = if (self.ctrl) switch (symbol) {
        c.XKB_KEY_a, c.XKB_KEY_A => .select_all,
        else => return,
    } else switch (symbol) {
        c.XKB_KEY_Escape => .escape,
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
        c.XKB_KEY_BackSpace => .backspace,
        c.XKB_KEY_Delete => .delete,
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Home => .home,
        c.XKB_KEY_End => .end,
        c.XKB_KEY_Up => .up,
        c.XKB_KEY_Down => .down,
        c.XKB_KEY_Page_Up => .page_up,
        c.XKB_KEY_Page_Down => .page_down,
        else => .text,
    };
    self.paletteAction(self.palette.key(self.palette.layout(self.w, self.h), key, utf8, self.shift));
    self.dirty = true;
}

pub fn paletteAction(self: *App, action: commands.Action) void {
    switch (action) {
        .none => {},
        .closed => self.palette.close(),
        .execute => |command| {
            self.palette.close();
            switch (command) {
                .new => self.newDocument(),
                .open => self.choose(.open),
                .import_layer => self.choose(.open_layer),
                .rename_document => self.openRename(.document),
                .rename_layer => self.openRename(.layer),
                .save_project => self.choose(.save_project),
                .export_png => self.openExport(),
                .undo => {
                    _ = self.canvas.undo();
                    self.syncDocument();
                },
                .redo => {
                    _ = self.canvas.redo();
                    self.syncDocument();
                },
                .reset_view => self.resetView(),
                .toggle_grid => self.show_grid = !self.show_grid,
                .toggle_rulers => self.show_rulers = !self.show_rulers,
                .toggle_snap => self.snap_to_grid = !self.snap_to_grid,
                .zoom_in => self.zoomBy(1.25),
                .zoom_out => self.zoomBy(0.8),
                .crop => self.cropSelection(),
                .flip_h => self.transform(.flip_h),
                .flip_v => self.transform(.flip_v),
                .rotate_cw => self.transform(.rotate_cw),
                .rotate_ccw => self.transform(.rotate_ccw),
                .invert => self.transform(.invert),
                .grayscale => self.transform(.grayscale),
                .warm => self.transform(.warm),
                .resize => self.openResize(),
                .select_all => self.selectAll(),
                .deselect => self.selection = null,
                .cut => self.copySelection(true),
                .copy => self.copySelection(false),
                .paste => self.pasteSelection(),
                .erase_selection => self.eraseSelection(),
                .tool_select => self.tool = .select,
                .tool_pan => self.tool = .pan,
                .tool_pencil => self.tool = .pencil,
                .tool_brush => self.tool = .brush,
                .tool_calligraphy => self.tool = .calligraphy,
                .tool_airbrush => self.tool = .airbrush,
                .tool_eraser => self.tool = .eraser,
                .tool_fill => self.tool = .fill,
                .tool_eyedropper => self.tool = .picker,
                .tool_text => self.tool = .text,
                .tool_line => self.tool = .line,
                .tool_arrow => self.tool = .arrow,
                .tool_rect => self.tool = .rect,
                .tool_rounded_rect => self.tool = .rounded_rect,
                .tool_ellipse => self.tool = .ellipse,
                .tool_polygon => self.tool = .polygon,
                .tool_zoom => self.tool = .zoom,
            }
        },
    }
    self.dirty = true;
}

pub fn openResize(self: *App) void {
    if (self.chooser != null or self.close_confirmation != null) return;
    self.cancelDrag();
    self.file_menu = null;
    self.palette.close();
    self.resize_state = .init(self.canvas.width, self.canvas.height);
    self.dirty = true;
}

pub fn resizeAction(self: *App, action: resize.Action) void {
    switch (action) {
        .none => {},
        .cancel => self.resize_state = null,
        .apply => |params| {
            const result = if (params.mode == .scale)
                self.canvas.resizeScaled(params.width, params.height)
            else
                self.canvas.resize(params.width, params.height);
            result catch {
                self.setStatus("Resize exceeds document memory limits", .{});
                return;
            };
            self.resize_state = null;
            self.selection = null;
            self.resetView();
            self.syncDocument();
        },
    }
    self.dirty = true;
}

pub fn selectAll(self: *App) void {
    self.selection = .{ .x = 0, .y = 0, .w = self.canvas.width, .h = self.canvas.height };
    self.dirty = true;
}

pub fn eraseSelection(self: *App) void {
    const selection = self.selection orelse return;
    const pixels = self.canvas.beginEdit("Erase selection") catch return;
    _ = brush.eraseRect(.{ .width = self.canvas.width, .height = self.canvas.height, .pixels = pixels }, selection);
    _ = self.canvas.finishEdit();
    self.syncDocument();
}

pub fn openExport(self: *App) void {
    if (self.chooser != null or self.close_confirmation != null) return;
    self.commitText();
    self.cancelDrag();
    self.file_menu = null;
    self.palette.close();
    self.export_state = .init();
    self.dirty = true;
}

pub fn exportAction(self: *App, action: export_dialog.Action) void {
    switch (action) {
        .none => {},
        .cancel => self.export_state = null,
        .apply => |params| {
            self.export_state = null;
            self.export_quality = params.quality;
            self.choose(switch (params.format) {
                .png => .save_as,
                .jpeg => .save_jpeg,
                .webp => .save_webp,
            });
        },
    }
    self.dirty = true;
}

pub fn openRename(self: *App, kind: rename_dialog.Kind) void {
    if (self.chooser != null or self.close_confirmation != null) return;
    self.commitText();
    self.cancelDrag();
    self.file_menu = null;
    self.palette.close();
    self.rename_document_id = self.documents.active;
    self.rename_state = switch (kind) {
        .document => .init(kind, self.documents.active, self.documents.activeDocumentConst().title()),
        .layer => .init(kind, self.canvas.activeLayer().id, self.canvas.activeLayer().label()),
    };
    self.dirty = true;
}

pub fn renameAction(self: *App, action: rename_dialog.Action) void {
    switch (action) {
        .none => {},
        .cancel => self.rename_state = null,
        .apply => |params| {
            if (self.rename_document_id != self.documents.active) {
                self.rename_state = null;
                return;
            }
            switch (params.kind) {
                .document => if (params.id == self.documents.active) {
                    if (!self.documents.activeDocument().setTitle(params.name())) return;
                },
                .layer => self.canvas.setLayerName(params.id, params.name()) catch {
                    self.setStatus("Could not rename the layer", .{});
                    return;
                },
            }
            self.rename_state = null;
            self.syncDocument();
        },
    }
    self.dirty = true;
}
