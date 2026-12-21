const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const model = @import("model.zig");
const HexEdit = @import("hex.zig").HexEdit;
const portal = @import("chooser.zig");
const bus = @import("dbus");
const png = @import("png.zig");
const view = @import("view.zig");
const allocator = std.heap.c_allocator;

extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fread(ptr: [*]u8, size: usize, count: usize, file: *anyopaque) usize;
extern "c" fn fwrite(ptr: [*]const u8, size: usize, count: usize, file: *anyopaque) usize;
extern "c" fn rewind(file: *anyopaque) void;
extern "c" fn fclose(file: *anyopaque) c_int;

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
    session_bus: []const u8,
    io: std.Io,
    chooser: ?portal.Chooser = null,
    tool: view.Tool = .pencil,
    color: u32 = view.swatches[0],
    hex_edit: ?HexEdit = null,
    clipboard_revision: u64 = 0,
    paste_requested: bool = false,
    x: f64 = -1,
    y: f64 = -1,
    drag: enum { none, stroke, size, opacity, red, green, blue } = .none,
    pressed: ?view.Button = null,
    file_menu: ?view.Button = null,
    titlebar_menu_available: bool = false,
    titlebar_menu: bool = false,
    menu_anchor_x: f64 = 9,
    status: [160]u8 = undefined,
    status_len: usize = 0,

    pub fn init(input: ?[:0]const u8, environ: std.process.Environ, io: std.Io) !App {
        var canvas = if (input) |path| try loadPng(path) else try model.Canvas.init(allocator, 720, 480);
        canvas.brush_size = 6;
        return .{ .canvas = canvas, .session_bus = environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse "", .io = io };
    }

    pub fn deinit(self: *App) void {
        if (self.chooser) |*chooser| chooser.deinit();
        self.canvas.deinit();
    }

    pub fn getTitle(_: *App) [*:0]const u8 {
        return "RediWM Paint";
    }

    pub fn requestClose(self: *App) void {
        self.closed = true;
    }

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
        self.drag = .none;
        self.pressed = null;
        self.x = -1;
        self.y = -1;
        self.dirty = true;
    }

    pub fn geometry(self: *const App) view.Layout {
        var layout = view.Layout.init(self.w, self.h, self.canvas.width, self.canvas.height);
        layout.titlebar_menu = self.titlebar_menu;
        layout.menu_x = std.math.clamp(self.menu_anchor_x, 6, @max(6, layout.w - view.menu_width - 6));
        return layout;
    }

    pub fn titlebarTabHandler(self: *App) kit.ui.client_tabs.Handler {
        return kit.ui.client_tabs.handlerFor(self, TitlebarMenu);
    }

    pub fn setTitlebarTabs(self: *App, available: bool) void {
        self.titlebar_menu_available = available;
    }

    pub fn publishTitlebarTabs(self: *App, tabs: *kit.ui.client_tabs) void {
        const show = self.titlebar_menu_available and tabs.supportsStandaloneMenu();
        if (show != self.titlebar_menu) {
            self.titlebar_menu = show;
            self.file_menu = null;
            self.menu_anchor_x = 9;
            self.dirty = true;
        }
        tabs.publish(&.{}, 0, show);
    }

    const TitlebarMenu = struct {
        pub fn select(_: *App, _: u32) void {}
        pub fn close(_: *App, _: u32) void {}
        pub fn newTab(_: *App) void {}
        pub fn move(_: *App, _: u32, _: u32) void {}

        pub fn leading(self: *App, x: f64) void {
            if (!self.titlebar_menu or self.chooser != null) return;
            self.cancelDrag();
            self.hex_edit = null;
            self.menu_anchor_x = x;
            self.activate(.file_menu);
        }
    };

    pub fn cursorName(self: *App) [*:0]const u8 {
        const l = self.geometry();
        if (self.file_menu != null) return if (l.buttonAt(self.x, self.y, true) != null) "pointer" else "default";
        if (l.hexField().contains(self.x, self.y)) return "text";
        if (l.canvas.contains(self.x, self.y)) return "crosshair";
        if (l.buttonAt(self.x, self.y, false) != null or l.swatchAt(self.x, self.y) != null or
            l.size.contains(self.x, self.y) or l.opacity.contains(self.x, self.y)) return "pointer";
        for (0..3) |i| if (l.channel(i).contains(self.x, self.y)) return "pointer";
        return "default";
    }

    fn canvasPoint(self: *const App, rect: view.Rect) struct { x: i32, y: i32 } {
        // Input and layout use the same logical box, independent of the output scale.
        const w: f64 = @floatFromInt(self.canvas.width);
        const h: f64 = @floatFromInt(self.canvas.height);
        return .{
            .x = @intFromFloat(@floor(std.math.clamp((self.x - rect.x) * w / rect.w, -w, 2 * w))),
            .y = @intFromFloat(@floor(std.math.clamp((self.y - rect.y) * h / rect.h, -h, 2 * h))),
        };
    }

    pub fn handleMotion(self: *App, x: f64, y: f64) void {
        self.x = x;
        self.y = y;
        const l = self.geometry();
        if (self.file_menu != null) {
            if (l.buttonAt(x, y, true)) |item| {
                if (item == .open or item == .save) self.file_menu = item;
            }
        } else self.updateDrag(l);
        self.dirty = true;
    }

    fn updateDrag(self: *App, l: view.Layout) void {
        switch (self.drag) {
            .none => {},
            .stroke => {
                const point = self.canvasPoint(l.canvas);
                self.canvas.extendStroke(point.x, point.y);
            },
            .size => self.canvas.brush_size = view.sliderValue(l.size, self.x, 1, 64),
            .opacity => self.canvas.brush_opacity = view.sliderValue(l.opacity, self.x, 0, 255),
            .red, .green, .blue => {
                const i: usize = switch (self.drag) {
                    .red => 0,
                    .green => 1,
                    .blue => 2,
                    else => unreachable,
                };
                const shift_by: u5 = @intCast((2 - i) * 8);
                const value: u32 = view.sliderValue(l.channel(i), self.x, 0, 255);
                self.color = (self.color & ~(@as(u32, 255) << shift_by)) | (value << shift_by);
            },
        }
    }

    pub fn handleButton(self: *App, code: u32, down: bool) void {
        if (code != 0x110) return;
        const l = self.geometry();
        self.dirty = true;
        const button_at_pointer = l.buttonAt(self.x, self.y, self.file_menu != null);
        if (!down) {
            if (self.drag == .stroke) self.canvas.endStroke();
            self.drag = .none;
            if (self.pressed) |button| {
                if (button_at_pointer == button) self.activate(button);
            }
            self.pressed = null;
            return;
        }
        if (self.file_menu != null and button_at_pointer == null) {
            self.file_menu = null;
            self.pressed = null;
            return;
        }
        if (self.file_menu == null and l.hexField().contains(self.x, self.y)) {
            var edit: HexEdit = .{};
            const initial = std.fmt.bufPrint(&edit.bytes, "#{X:0>6}", .{self.color & 0xffffff}) catch unreachable;
            edit.len = initial.len;
            edit.cursor = initial.len;
            self.hex_edit = edit;
            self.pressed = null;
            return;
        }
        self.hex_edit = null;
        if (button_at_pointer) |button| {
            if ((button == .undo and !self.canvas.canUndo()) or
                (button == .redo and !self.canvas.canRedo()) or
                (button == .file_menu and self.chooser != null)) return;
            self.pressed = button;
            return;
        }
        if (l.swatchAt(self.x, self.y)) |i| {
            self.color = view.swatches[i];
            return;
        }
        if (l.size.contains(self.x, self.y)) {
            self.drag = .size;
        } else if (l.opacity.contains(self.x, self.y)) {
            self.drag = .opacity;
        } else if (l.channel(0).contains(self.x, self.y)) {
            self.drag = .red;
        } else if (l.channel(1).contains(self.x, self.y)) {
            self.drag = .green;
        } else if (l.channel(2).contains(self.x, self.y)) {
            self.drag = .blue;
        } else if (l.canvas.contains(self.x, self.y)) {
            const point = self.canvasPoint(l.canvas);
            if (self.tool == .picker) {
                if (self.canvas.sample(point.x, point.y)) |color| self.color = color;
                self.tool = .pencil;
            } else {
                self.canvas.beginStroke(point.x, point.y, if (self.tool == .eraser) .eraser else .pencil, self.color) catch {
                    self.setStatus("Not enough memory to start a stroke", .{});
                    return;
                };
                self.drag = .stroke;
            }
            return;
        }
        self.updateDrag(l);
    }

    fn activate(self: *App, button: view.Button) void {
        switch (button) {
            .file_menu => if (self.chooser == null) {
                if (!self.titlebar_menu) self.menu_anchor_x = 9;
                self.file_menu = if (self.file_menu == null) .open else null;
            },
            .pencil => self.tool = .pencil,
            .eraser => self.tool = .eraser,
            .picker => self.tool = .picker,
            .undo => _ = self.canvas.undo(),
            .redo => _ = self.canvas.redo(),
            .open => self.choose(.open),
            .save => self.choose(.save_as),
        }
        self.dirty = true;
    }

    pub fn handleKey(self: *App, symbol: u32, utf8: []const u8) void {
        if (!self.focused or self.alt or self.drag != .none) return;
        if (self.hex_edit != null) {
            self.handleHexKey(symbol, utf8);
            return;
        }
        if (self.file_menu) |selected| {
            self.dirty = true;
            switch (symbol) {
                c.XKB_KEY_Escape, c.XKB_KEY_F10 => self.file_menu = null,
                c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Tab => self.file_menu = if (selected == .open) .save else .open,
                c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => self.activate(selected),
                else => {},
            }
            if (!self.ctrl or symbol == c.XKB_KEY_F10) return;
        }
        if (symbol == c.XKB_KEY_F10) {
            self.activate(.file_menu);
            return;
        }
        if (self.ctrl) {
            switch (symbol) {
                c.XKB_KEY_z, c.XKB_KEY_Z => self.activate(if (self.shift) .redo else .undo),
                c.XKB_KEY_y, c.XKB_KEY_Y => self.activate(.redo),
                c.XKB_KEY_o, c.XKB_KEY_O => self.activate(.open),
                c.XKB_KEY_s, c.XKB_KEY_S => self.activate(.save),
                c.XKB_KEY_e, c.XKB_KEY_E => if (self.shift and self.chooser == null) {
                    self.save();
                    self.dirty = true;
                },
                c.XKB_KEY_q, c.XKB_KEY_Q => self.requestClose(),
                else => {},
            }
            return;
        }
        switch (symbol) {
            c.XKB_KEY_b, c.XKB_KEY_B => self.activate(.pencil),
            c.XKB_KEY_e, c.XKB_KEY_E => self.activate(.eraser),
            c.XKB_KEY_i, c.XKB_KEY_I => self.activate(.picker),
            else => {},
        }
    }

    fn handleHexKey(self: *App, symbol: u32, utf8: []const u8) void {
        const edit = if (self.hex_edit) |*value| value else return;
        self.dirty = true;
        if (self.ctrl) {
            switch (symbol) {
                c.XKB_KEY_a, c.XKB_KEY_A => edit.select_all = true,
                c.XKB_KEY_v, c.XKB_KEY_V => self.paste_requested = true,
                else => {},
            }
            return;
        }
        switch (symbol) {
            c.XKB_KEY_Escape => self.hex_edit = null,
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => {
                self.color = edit.color() catch {
                    edit.invalid = true;
                    return;
                };
                self.hex_edit = null;
            },
            c.XKB_KEY_BackSpace, c.XKB_KEY_Delete => {
                if (edit.select_all) {
                    edit.len = 0;
                    edit.cursor = 0;
                } else if (symbol == c.XKB_KEY_BackSpace and edit.cursor > 0) {
                    edit.cursor -= 1;
                    edit.erase(edit.cursor);
                } else if (symbol == c.XKB_KEY_Delete) edit.erase(edit.cursor);
                edit.select_all = false;
                edit.invalid = false;
            },
            c.XKB_KEY_Left, c.XKB_KEY_Home => {
                edit.cursor = if (edit.select_all or symbol == c.XKB_KEY_Home) 0 else edit.cursor -| 1;
                edit.select_all = false;
            },
            c.XKB_KEY_Right, c.XKB_KEY_End => {
                edit.cursor = if (edit.select_all or symbol == c.XKB_KEY_End) edit.len else @min(edit.len, edit.cursor + 1);
                edit.select_all = false;
            },
            else => edit.insert(utf8),
        }
    }

    pub fn clipboardText(_: *App) []const u8 {
        return "";
    }

    pub fn pasteText(self: *App, text: []const u8) void {
        if (self.hex_edit) |*edit| {
            edit.insert(std.mem.trim(u8, text, " \t\r\n"));
            self.dirty = true;
        }
    }

    pub fn keyRepeats(_: *App, _: u32, _: []const u8) bool {
        return false;
    }

    pub fn inspectionSnapshot(self: *const App, arena: std.mem.Allocator, titlebar_height: i32, _: u32, _: u32) !kit.ui.client_inspection.Snapshot {
        const inspection = kit.ui.client_inspection;
        const title: f64 = @floatFromInt(titlebar_height);
        const l = self.geometry();
        const buttons = l.toolbarButtons();
        const regular_controls = 1 + buttons.len + 6 + view.swatches.len;
        const controls = try arena.alloc(inspection.Control, regular_controls + if (self.file_menu == null) @as(usize, 0) else view.file_items.len);
        controls[0] = .{ .id = "canvas", .rect = inspectRect(l.canvas, title) };
        for (buttons, 1..) |button, i| controls[i] = .{
            .id = @tagName(button),
            .rect = inspectRect(l.button(button), title),
            .enabled = switch (button) {
                .undo => self.canvas.canUndo(),
                .redo => self.canvas.canRedo(),
                .file_menu => self.chooser == null,
                else => true,
            },
        };
        const start = 1 + buttons.len;
        controls[start] = .{ .id = "size", .rect = inspectRect(l.size, title) };
        controls[start + 1] = .{ .id = "opacity", .rect = inspectRect(l.opacity, title) };
        for ([_][]const u8{ "red", "green", "blue" }, 0..) |id, i| controls[start + 2 + i] = .{
            .id = id,
            .rect = inspectRect(l.channel(i), title),
        };
        for (0..view.swatches.len) |i| controls[start + 5 + i] = .{
            .id = try std.fmt.allocPrint(arena, "swatch_{d}", .{i}),
            .rect = inspectRect(l.swatch(i), title),
        };
        controls[regular_controls - 1] = .{ .id = "hex_color", .rect = inspectRect(l.hexField(), title) };
        if (self.file_menu != null) for (view.file_items, controls[regular_controls..]) |item, *control| {
            control.* = .{ .id = @tagName(item), .rect = inspectRect(l.button(item), title) };
        };
        return .{
            .width = self.w,
            .height = self.h + titlebar_height,
            .scale = self.scale,
            .folder = "",
            .list_view = false,
            .location_field = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
            .toolbar = if (self.closed or self.suspended)
                &.{}
            else if (self.file_menu != null)
                controls[regular_controls..]
            else
                controls,
            .breadcrumbs = &.{},
            .sidebar_rows = &.{},
            .viewport = inspectRect(l.canvas, title),
            .entries = &.{},
            .entries_offset = 0,
            .entries_total = 0,
        };
    }

    pub fn render(self: *App, cr: *c.cairo_t) void {
        view.render(self, cr);
    }

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const result = std.fmt.bufPrint(&self.status, fmt, args) catch "";
        self.status_len = result.len;
    }

    fn choose(self: *App, kind: portal.Kind) void {
        self.file_menu = null;
        if (self.chooser != null) return;
        if (self.session_bus.len == 0) {
            self.setStatus("System file chooser is unavailable", .{});
            return;
        }
        // The opener keeps a pointer to the chooser, so start it in place.
        self.chooser = .{ .kind = kind, .loop = undefined, .started_at = 0 };
        if (self.chooser) |*chooser| chooser.start(kind, self.session_bus, self.io, bus.connection.nowMs()) catch {
            self.chooser = null;
            self.setStatus("Could not contact the system file chooser", .{});
            return;
        };
        self.setStatus("Waiting for the system file chooser", .{});
    }

    pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
        const chooser = if (self.chooser) |*active| active else return 0;
        if (fds.len == 0) return 0;
        fds[0] = .{ .fd = chooser.fd(), .events = c.POLLIN, .revents = 0 };
        return 1;
    }

    pub fn pollReady(self: *App, fds: []const c.struct_pollfd) void {
        if (fds.len != 0 and fds[0].revents != 0) {
            if (self.chooser) |*chooser| chooser.dispatch();
        }
    }

    pub fn timeoutMs(self: *App, now: i64) ?i64 {
        const chooser = if (self.chooser) |*active| active else return null;
        if (chooser.conn != null) return null;
        return @max(0, chooser.started_at + 5000 - now);
    }

    pub fn onLoop(self: *App, now: i64) void {
        const chooser = if (self.chooser) |*active| active else return;
        const result = chooser.result orelse if (chooser.conn == null and now >= chooser.started_at + 5000)
            portal.Selection.failed
        else
            return;
        if (chooser.result != null) chooser.result = .canceled;
        defer portal.freeSelection(result);
        const kind = chooser.kind;
        chooser.deinit();
        self.chooser = null;
        self.dirty = true;
        switch (result) {
            .canceled => self.setStatus("", .{}),
            .failed => self.setStatus("System file chooser failed or is unavailable", .{}),
            .path => |path| switch (kind) {
                .open => self.openChosen(path),
                .save_as => self.saveChosen(path),
            },
        }
    }

    fn openChosen(self: *App, path: [:0]const u8) void {
        var canvas = loadPng(path) catch {
            self.setStatus("Could not open this PNG", .{});
            return;
        };
        self.cancelDrag();
        canvas.brush_size = self.canvas.brush_size;
        canvas.brush_opacity = self.canvas.brush_opacity;
        self.canvas.deinit();
        self.canvas = canvas;
        self.setStatus("Opened {s}", .{std.fs.path.basename(path)});
    }

    fn saveChosen(self: *App, path: [:0]const u8) void {
        const bytes = png.encode(allocator, self.canvas.width, self.canvas.height, self.canvas.pixels) catch {
            self.setStatus("Could not encode the PNG", .{});
            return;
        };
        defer allocator.free(bytes);
        var file = std.Io.Dir.cwd().createFileAtomic(self.io, path, .{ .replace = true }) catch {
            self.setStatus("Could not open the selected save location", .{});
            return;
        };
        defer file.deinit(self.io);
        file.file.writeStreamingAll(self.io, bytes) catch {
            self.setStatus("Could not finish writing the PNG", .{});
            return;
        };
        file.replace(self.io) catch {
            self.setStatus("Could not replace the selected PNG", .{});
            return;
        };
        self.setStatus("Saved {s}", .{std.fs.path.basename(path)});
    }

    fn save(self: *App) void {
        const bytes = png.encode(allocator, self.canvas.width, self.canvas.height, self.canvas.pixels) catch {
            self.setStatus("Could not encode the PNG", .{});
            return;
        };
        defer allocator.free(bytes);
        var name: [64]u8 = undefined;
        for (1..100) |i| {
            const path = std.fmt.bufPrintSentinel(&name, "rediwm-paint-{d}.png", .{i}, 0) catch unreachable;
            // Exclusive creation: saving never overwrites an existing file.
            const file = fopen(path, "wbx") orelse continue;
            const written = fwrite(bytes.ptr, 1, bytes.len, file);
            const closed = fclose(file);
            if (written != bytes.len or closed != 0) {
                self.setStatus("Could not finish writing {s}", .{path});
                return;
            }
            self.setStatus("Saved {s}", .{path});
            return;
        }
        self.setStatus("Could not create a new PNG in this directory", .{});
    }
};

fn inspectRect(rect: view.Rect, title: f64) kit.ui.client_inspection.Rect {
    return .{ .x = rect.x, .y = rect.y + title, .w = rect.w, .h = rect.h };
}

fn readPngData(context: ?*anyopaque, bytes: [*c]u8, length: c_uint) callconv(.c) c.cairo_status_t {
    if (fread(bytes, 1, length, context.?) != length) return c.CAIRO_STATUS_READ_ERROR;
    return c.CAIRO_STATUS_SUCCESS;
}

fn loadPng(path: [:0]const u8) !model.Canvas {
    const file = fopen(path, "rb") orelse return error.CannotOpenImage;
    defer _ = fclose(file);
    // Check the canvas limits before the decoder allocates an image buffer.
    var header: [24]u8 = undefined;
    if (fread(&header, 1, header.len, file) != header.len or
        !std.mem.eql(u8, header[0..8], "\x89PNG\r\n\x1a\n") or
        !std.mem.eql(u8, header[12..16], "IHDR")) return error.InvalidPng;
    const w = std.mem.readInt(u32, header[16..20], .big);
    const h = std.mem.readInt(u32, header[20..24], .big);
    _ = try model.pixelCount(w, h);
    rewind(file);
    const image = c.cairo_image_surface_create_from_png_stream(readPngData, file) orelse return error.InvalidPng;
    defer c.cairo_surface_destroy(image);
    if (c.cairo_surface_status(image) != c.CAIRO_STATUS_SUCCESS or
        c.cairo_image_surface_get_width(image) != @as(c_int, @intCast(w)) or
        c.cairo_image_surface_get_height(image) != @as(c_int, @intCast(h))) return error.InvalidPng;
    var canvas = try model.Canvas.init(allocator, w, h);
    errdefer canvas.deinit();
    {
        const target = view.surface(&canvas) orelse return error.InvalidImageSurface;
        defer c.cairo_surface_destroy(target);
        if (c.cairo_surface_status(target) != c.CAIRO_STATUS_SUCCESS) return error.InvalidImageSurface;
        const cr = c.cairo_create(target) orelse return error.InvalidImageSurface;
        defer c.cairo_destroy(cr);
        if (c.cairo_status(cr) != c.CAIRO_STATUS_SUCCESS) return error.InvalidImageSurface;
        // Import premultiplied pixels, including alpha.
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        c.cairo_set_source_surface(cr, image, 0, 0);
        c.cairo_paint(cr);
        c.cairo_surface_flush(target);
    }
    try canvas.replaceFromPixels(canvas.pixels);
    return canvas;
}
