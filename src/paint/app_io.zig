//! File chooser, bounded project loading, and atomic save/export operations.
const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const App = @import("app.zig").App;
const model = @import("model.zig");
const view = @import("view.zig");
const portal = @import("chooser.zig");
const bus = @import("dbus");
const png = @import("png.zig");
const project = @import("project_io.zig");
const codec = @import("export_codec.zig");
const allocator = std.heap.c_allocator;

extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fread(ptr: [*]u8, size: usize, count: usize, file: *anyopaque) usize;
extern "c" fn rewind(file: *anyopaque) void;
extern "c" fn fclose(file: *anyopaque) c_int;

pub fn loadDocument(io: std.Io, path: [:0]const u8) !model.Canvas {
    const input = fopen(path, "rb") orelse return error.CannotOpenImage;
    var header: [project.signature.len]u8 = undefined;
    const count = fread(&header, 1, header.len, input);
    _ = fclose(input);
    if (count == header.len and std.mem.eql(u8, &header, project.signature)) {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(project.max_encoded_bytes));
        defer allocator.free(bytes);
        return project.decode(allocator, bytes);
    }
    return loadPng(path);
}

pub fn choose(self: *App, kind: portal.Kind) void {
    self.file_menu = null;
    if (self.chooser != null) return;
    self.commitText();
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
            .open => openChosen(self, path),
            .open_layer => importChosen(self, path),
            .save_as, .save_jpeg, .save_webp, .save_project => saveChosen(self, path, kind),
        },
    }
}

fn openChosen(self: *App, path: [:0]const u8) void {
    var canvas = loadDocument(self.io, path) catch {
        self.setStatus("Could not open this image or project", .{});
        return;
    };
    canvas.brush_size = self.canvas.brush_size;
    canvas.brush_opacity = self.canvas.brush_opacity;
    self.adoptDocument(canvas, std.fs.path.basename(path)) catch {
        canvas.deinit();
        self.setStatus("Could not add another document", .{});
        return;
    };
    self.setStatus("Opened {s}", .{std.fs.path.basename(path)});
}

/// Import a PNG as one editable layer. Oversized source images fit within
/// the current document; smaller ones retain their actual pixel size.
fn importChosen(self: *App, path: [:0]const u8) void {
    var image = loadPng(path) catch {
        self.setStatus("Could not import this PNG", .{});
        return;
    };
    defer image.deinit();
    const width = self.canvas.width;
    const height = self.canvas.height;
    if (image.width > width or image.height > height) {
        const factor = @min(@as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(image.width)), @as(f64, @floatFromInt(height)) / @as(f64, @floatFromInt(image.height)));
        const fit_w: u32 = @max(1, @min(width, @as(u32, @intFromFloat(@floor(@as(f64, @floatFromInt(image.width)) * factor)))));
        const fit_h: u32 = @max(1, @min(height, @as(u32, @intFromFloat(@floor(@as(f64, @floatFromInt(image.height)) * factor)))));
        image.resizeScaled(fit_w, fit_h) catch {
            self.setStatus("Could not fit the imported image", .{});
            return;
        };
    }
    const pixels = allocator.alloc(u32, self.canvas.pixels.len) catch return;
    defer allocator.free(pixels);
    @memset(pixels, 0);
    const x: usize = (width - image.width) / 2;
    const y: usize = (height - image.height) / 2;
    for (0..image.height) |row|
        @memcpy(pixels[(y + row) * width + x ..][0..image.width], image.pixels[row * image.width ..][0..image.width]);
    const basename = std.fs.path.basename(path);
    const name = if (basename.len <= 64 and std.unicode.utf8ValidateSlice(basename)) basename else "Imported image";
    _ = self.canvas.importLayer(name, pixels) catch {
        self.setStatus("Could not add an imported layer", .{});
        return;
    };
    self.syncDocument();
    self.setStatus("Imported {s}", .{basename});
}

fn saveChosen(self: *App, path: [:0]const u8, kind: portal.Kind) void {
    const layered = kind == .save_project;
    const bytes = (switch (kind) {
        .save_project => project.encode(allocator, &self.canvas),
        .save_as => png.encode(allocator, self.canvas.width, self.canvas.height, self.canvas.pixels),
        .save_jpeg => codec.encode(allocator, .jpeg, self.canvas.width, self.canvas.height, self.canvas.pixels, self.export_quality),
        .save_webp => codec.encode(allocator, .webp, self.canvas.width, self.canvas.height, self.canvas.pixels, self.export_quality),
        .open, .open_layer => unreachable,
    }) catch {
        self.setStatus("Could not encode the document", .{});
        return;
    };
    defer allocator.free(bytes);
    var file = std.Io.Dir.cwd().createFileAtomic(self.io, path, .{ .replace = true }) catch {
        self.setStatus("Could not open the selected save location", .{});
        return;
    };
    defer file.deinit(self.io);
    file.file.writeStreamingAll(self.io, bytes) catch {
        self.setStatus("Could not finish writing the document", .{});
        return;
    };
    file.file.sync(self.io) catch {
        self.setStatus("Could not sync the saved document", .{});
        return;
    };
    file.replace(self.io) catch {
        self.setStatus("Could not replace the selected file", .{});
        return;
    };
    if (layered) {
        const doc = self.documents.activeDocument();
        _ = doc.setTitle(std.fs.path.basename(path));
        doc.markSaved(self.canvas.state_id);
        self.dirty = true;
    }
    if (layered) self.setStatus("Saved {s}", .{std.fs.path.basename(path)}) else self.setStatus("Exported {s}", .{std.fs.path.basename(path)});
}

pub fn save(self: *App) void {
    const bytes = png.encode(allocator, self.canvas.width, self.canvas.height, self.canvas.pixels) catch {
        self.setStatus("Could not encode the PNG", .{});
        return;
    };
    defer allocator.free(bytes);
    var name: [64]u8 = undefined;
    for (1..100) |i| {
        const path = std.fmt.bufPrintSentinel(&name, "rediwm-paint-{d}.png", .{i}, 0) catch unreachable;
        // Atomic link without replacement: incomplete writes never appear
        // at a destination, and concurrent exports cannot overwrite it.
        var file = std.Io.Dir.cwd().createFileAtomic(self.io, path, .{}) catch {
            self.setStatus("Could not create export", .{});
            return;
        };
        defer file.deinit(self.io);
        file.file.writeStreamingAll(self.io, bytes) catch {
            self.setStatus("Could not finish writing {s}", .{path});
            return;
        };
        file.file.sync(self.io) catch {
            self.setStatus("Could not sync {s}", .{path});
            return;
        };
        file.link(self.io) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => {
                self.setStatus("Could not publish {s}", .{path});
                return;
            },
        };
        self.setStatus("Exported {s}", .{path});
        return;
    }
    self.setStatus("Could not create a new PNG in this directory", .{});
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
        // Preserve the imported PNG's premultiplied pixels, including alpha.
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        c.cairo_set_source_surface(cr, image, 0, 0);
        c.cairo_paint(cr);
        c.cairo_surface_flush(target);
    }
    try canvas.replaceFromPixels(canvas.pixels);
    return canvas;
}
