//! The session's cursor theme for `native_cursor_pictures.zig`: one shape at
//! one output scale. Animated cursors show their first frame.
const std = @import("std");
const ui = @import("ui");
const native = @import("c_native");
const wp = @import("app_kit").wayland.server.wp;
const Host = @import("native_desktop.zig").Host;
const Theme = ui.xcursor.Theme;
const a = std.heap.c_allocator;
const unit: u32 = native.CURSOR_SCALE_UNIT;

/// Larger than any theme needs; scales come and go while one is chosen.
const max_scales = 8;
pub const Scaled = struct { scale: u32, theme: Theme };

fn options(self: *Host) Theme.Options {
    var wanted = Theme.Options.environment();
    const cursor = @import("native_session.zig").cursorSelection(self.env, if (self.preferences) |*prefs| prefs else null);
    wanted.name = cursor.name;
    wanted.size = cursor.size;
    return wanted;
}

/// At the configured size, for outputs without scaling.
pub fn base(self: *Host) ?*Theme {
    if (self.cursor_theme == null) self.cursor_theme = Theme.init(a, options(self)) catch return null;
    return &self.cursor_theme.?;
}

fn at(self: *Host, scale: u32) ?*Theme {
    if (scale == unit) return base(self);
    for (self.cursor_scaled.items) |*known| if (known.scale == scale) return &known.theme;
    if (self.cursor_scaled.items.len == max_scales) return base(self);
    self.cursor_scaled.ensureUnusedCapacity(a, 1) catch return null;
    var wanted = options(self);
    wanted.size = @intCast((@as(u64, wanted.size) * scale + unit / 2) / unit);
    const theme = Theme.init(a, wanted) catch return null;
    self.cursor_scaled.appendAssumeCapacity(.{ .scale = scale, .theme = theme });
    return &self.cursor_scaled.items[self.cursor_scaled.items.len - 1].theme;
}

pub fn shape(context: ?*anyopaque, value: u32, scale: u32, result: [*c]native.struct_cursor_picture) callconv(.c) bool {
    const self = Host.from(context);
    const tag = std.enums.fromInt(wp.CursorShapeDeviceV1.Shape, value) orelse return false;
    var buffer: [32]u8 = undefined;
    const text = @tagName(tag);
    if (text.len > buffer.len) return false;
    const name = buffer[0..text.len];
    _ = std.mem.replace(u8, text, "_", "-", name);
    if (current(self)) |loaded| {
        if (loaded.theme.find(name)) |index| {
            if (loaded.get(index, scale)) |image| {
                // Already rasterized in output pixels, including the hotspot.
                result.* = .{
                    .pixels = image.pixels.ptr,
                    .width = @intCast(image.side),
                    .height = @intCast(image.side),
                    .hotspot_x = image.hotspot_x,
                    .hotspot_y = image.hotspot_y,
                    .density = 1,
                };
                return true;
            }
        }
    }
    const plain = (base(self) orelse return false).get(name) orelse return false;
    const cursor = (at(self, scale) orelse return false).get(name) orelse plain;
    const frame = cursor.frames[0];
    // A theme may lack the exact size, or have it for one scale only.
    const ratio = @as(f64, @floatFromInt(plain.nominal)) / @as(f64, @floatFromInt(cursor.nominal));
    result.* = .{
        .pixels = frame.pixels.ptr,
        .width = @intCast(frame.width),
        .height = @intCast(frame.height),
        .hotspot_x = @intCast(frame.hotspot_x),
        .hotspot_y = @intCast(frame.hotspot_y),
        .density = ratio * @as(f64, @floatFromInt(scale)) / unit,
    };
    return true;
}

// A whole generation moves together. Pixman may still borrow the pixel
// slices until desktop_refresh_keyboard clears its cursor pictures.
pub const Retired = struct {
    base_theme: ?Theme,
    scaled: std.ArrayList(Scaled),
    hypr: ?Hypr,

    pub fn deinit(self: *Retired) void {
        if (self.base_theme) |*theme| theme.deinit();
        for (self.scaled.items) |*known| known.theme.deinit();
        self.scaled.deinit(a);
        if (self.hypr) |*loaded| loaded.deinit();
    }
};

fn take(self: *Host) Retired {
    const old = Retired{ .base_theme = self.cursor_theme, .scaled = self.cursor_scaled, .hypr = self.cursor_hypr };
    self.cursor_theme = null;
    self.cursor_scaled = .empty;
    self.cursor_hypr = null;
    self.cursor_hypr_checked = false;
    return old;
}

pub fn retire(self: *Host, retired: *std.ArrayList(Retired)) !void {
    try retired.ensureUnusedCapacity(a, 1);
    retired.appendAssumeCapacity(take(self));
}

pub fn deinit(self: *Host) void {
    var old = take(self);
    old.deinit();
}

const catalog = @import("cursor_theme.zig");
const packed_theme = @import("hyprcursor/theme.zig");
const raster = @import("hyprcursor/raster.zig");

pub const Hypr = struct {
    theme: packed_theme.Theme,
    size: u32,
    frames: std.ArrayList(Entry) = .empty,
    remaining: usize = ui.xcursor.max_file_bytes,

    const Entry = struct { index: usize, scale: u32, frame: raster.Frame };

    pub fn load(io: std.Io, id: []const u8, size: u32) !Hypr {
        const path = (try catalog.hyprcursorPath(a, io, id)) orelse return error.NotFound;
        defer a.free(path);
        return fromRoot(io, path, size);
    }

    fn fromRoot(io: std.Io, root: []const u8, size: u32) !Hypr {
        var loaded: Hypr = .{ .theme = try packed_theme.load(a, io, root), .size = size };
        errdefer loaded.deinit();
        // As in Classic, allow partial themes with a working companion.
        const arrow = loaded.theme.find("default");
        if (arrow) |index| {
            if (loaded.get(index, unit) != null) return loaded;
        }
        for (loaded.theme.shapes, 0..) |_, index| {
            if (arrow != index and loaded.get(index, unit) != null) return loaded;
        }
        return error.NoRenderableShapes;
    }

    pub fn deinit(self: *Hypr) void {
        for (self.frames.items) |entry| entry.frame.deinit(a);
        self.frames.deinit(a);
        self.theme.deinit();
    }

    fn get(self: *Hypr, index: usize, scale: u32) ?raster.Frame {
        for (self.frames.items) |entry| {
            if (entry.index == index and entry.scale == scale) return entry.frame;
        }
        if (scale == 0 or self.frames.items.len >= max_scales * 64) return null;
        const factor = @as(f32, @floatFromInt(scale)) / unit;
        var source = self.theme.shapes[index];
        if (source.images.len == 0) return null;
        // Clint shows frame zero. Select the Classic PNG size group before
        // limiting the input to one frame, including for animated archives.
        var first: usize = 0;
        if (source.kind == .png) {
            const sides = a.alloc(u32, source.images.len) catch return null;
            defer a.free(sides);
            for (source.images, sides) |image, *side| side.* = image.size;
            const selected = raster.selectPngSide(sides, raster.pixelSide(self.size, factor, source.nominal_size), source.resize) orelse return null;
            first = std.mem.indexOfScalar(u32, sides, selected) orelse return null;
        }
        source.images = source.images[first..][0..1];
        self.frames.ensureUnusedCapacity(a, 1) catch return null;
        const frames = raster.render(a, source, self.size, factor) catch return null;
        defer a.free(frames);
        const frame = frames[0];
        const bytes = frame.pixels.len * @sizeOf(u32);
        if (bytes > self.remaining) {
            frame.deinit(a);
            return null;
        }
        self.remaining -= bytes;
        self.frames.appendAssumeCapacity(.{ .index = index, .scale = scale, .frame = frame });
        return frame;
    }
};

fn current(self: *Host) ?*Hypr {
    if (!self.cursor_hypr_checked) {
        const prefs = if (self.preferences) |*p| p else return null;
        const id = prefs.input.hyprcursor_theme;
        if (id.len == 0 or !self.managed_seat) return null;
        self.cursor_hypr_checked = true;
        self.cursor_hypr = Hypr.load(self.io, id, prefs.input.cursor_size) catch null;
    }
    return if (self.cursor_hypr) |*loaded| loaded else null;
}

pub fn activeId(self: *Host) []const u8 {
    return if (current(self)) |loaded| loaded.theme.id else "";
}

test "native settings dual-format cursor selection, fractional hotspot and retired pixels" {
    const t = std.testing;
    const id = "phinger-cursors-neumorph-light";
    const themes = [_]catalog.Theme{
        .{ .id = id, .label = "Light X", .format = .xcursor },
        .{ .id = id, .label = "Light H", .format = .hyprcursor },
    };
    const selected = catalog.choiceForFamily(&themes, .neumorph, catalog.variantFor("Adwaita")).?;
    try t.expect(selected.format == .hyprcursor and std.mem.eql(u8, id, selected.id));
    try t.expect(catalog.choiceForFamily(themes[0..1], .neumorph, null).?.format == .xcursor);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, id ++ "/cursors");
    try tmp.dir.createDirPath(t.io, id ++ "/hyprcursors");
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try tmp.dir.realPathFileAlloc(t.io, id, t.allocator);
    defer t.allocator.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = id ++ "/manifest.hl", .data = "name = Light\ncursors_directory = hyprcursors\n" });
    try t.expectError(error.NotFound, Hypr.load(t.io, "../invalid", 32));
    try t.expectError(error.NoShapes, Hypr.fromRoot(t.io, path, 32));
    const archive = @import("hyprcursor/archive.zig");
    const meta = "hotspot_x = 0.25\nhotspot_y = 0.5\ndefine_size = 0, arrow.svg\n";
    const broken = try archive.storedForTest(t.allocator, &.{
        .{ .name = "meta.hl", .bytes = meta },
        .{ .name = "arrow.svg", .bytes = "<svg" },
    });
    defer t.allocator.free(broken);
    const arrow = id ++ "/hyprcursors/left_ptr.hlc";
    try tmp.dir.writeFile(t.io, .{ .sub_path = arrow, .data = broken });
    try t.expectError(error.NoRenderableShapes, Hypr.fromRoot(t.io, path, 32));
    const good = try archive.storedForTest(t.allocator, &.{
        .{ .name = "meta.hl", .bytes = meta },
        .{ .name = "arrow.svg", .bytes = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"><rect width=\"10\" height=\"10\" fill=\"red\"/></svg>" },
    });
    defer t.allocator.free(good);
    try tmp.dir.writeFile(t.io, .{ .sub_path = arrow, .data = good });
    const kind = 0xfffd0002;
    const words = [_]u32{ 0x72756358, 16, 0x10000, 1, kind, 32, 28, 36, kind, 32, 1, 1, 1, 0, 0, 0, 0xff224466 };
    var bytes: [@sizeOf(@TypeOf(words))]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    try tmp.dir.writeFile(t.io, .{ .sub_path = id ++ "/cursors/pointer", .data = &bytes });

    var host: Host = .{ .io = t.io, .env = .empty, .socket = "", .managed_seat = true };
    defer deinit(&host);
    host.cursor_theme = try Theme.init(a, .{ .name = id, .path = root, .size = 32 });
    var fallback: native.struct_cursor_picture = .{};
    // wp_cursor_shape_device_v1: pointer = 4, default = 1.
    try t.expect(shape(&host, 4, unit, &fallback));
    try t.expectEqual(@as(u32, 0xff224466), fallback.pixels[0]);
    host.cursor_hypr = try Hypr.fromRoot(t.io, path, 32);
    host.cursor_hypr_checked = true;
    try t.expectEqualStrings(id, activeId(&host));
    var image: native.struct_cursor_picture = .{};
    try t.expect(shape(&host, 1, 150, &image));
    try t.expect(image.width == 40 and image.height == 40 and image.density == 1);
    try t.expect(image.hotspot_x == 10 and image.hotspot_y == 20);
    var again: native.struct_cursor_picture = .{};
    try t.expect(shape(&host, 1, 150, &again) and again.pixels == image.pixels);
    try t.expect(shape(&host, 4, unit, &again) and again.pixels == fallback.pixels);
    var retired: std.ArrayList(Retired) = .empty;
    defer {
        for (retired.items) |*old| old.deinit();
        retired.deinit(a);
    }
    try retire(&host, &retired);
    try t.expect(activeId(&host).len == 0 and host.cursor_theme == null);
    try t.expectEqual(@as(u32, 0xffff0000), image.pixels[20 * 40 + 20]);
    try t.expectEqual(@as(u32, 0xff224466), fallback.pixels[0]);
}
