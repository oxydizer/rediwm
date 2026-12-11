//! A packed Hyprcursor theme: one manifest and a directory of `.hlc` shapes.
//!
//! Shapes with invalid metadata or archives are skipped. The caller checks
//! rasterization before activating the theme.

const std = @import("std");
const archive = @import("archive.zig");
const meta = @import("meta.zig");

const log = std.log.scoped(.hyprcursor);
const max_manifest_bytes = 64 << 10;

pub const Kind = enum { png, svg };

pub const Image = struct {
    size: u32,
    delay_ms: u32,
    bytes: []u8,
};

pub const Shape = struct {
    id: []u8,
    hotspot_x: f32,
    hotspot_y: f32,
    nominal_size: f32,
    resize: meta.Resize,
    kind: Kind,
    overrides: [][]u8,
    images: []Image,
};

pub const Theme = struct {
    allocator: std.mem.Allocator,
    id: []u8,
    name: []u8,
    shapes: []Shape,

    pub fn deinit(self: *Theme) void {
        const a = self.allocator;
        a.free(self.id);
        a.free(self.name);
        for (self.shapes) |shape| freeShape(a, shape);
        a.free(self.shapes);
        self.* = undefined;
    }

    /// Directory name, an override, then the `default` / `left_ptr` alias.
    pub fn find(self: *const Theme, name: []const u8) ?usize {
        if (findExact(self, name)) |index| return index;
        if (std.mem.eql(u8, name, "default")) return findExact(self, "left_ptr");
        if (std.mem.eql(u8, name, "left_ptr")) return findExact(self, "default");
        return null;
    }
};

pub fn load(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !Theme {
    const root_dir = try std.Io.Dir.cwd().openDir(io, root, .{ .follow_symlinks = false });
    defer root_dir.close(io);
    const parsed = try readManifest(allocator, io, root_dir);
    defer meta.deinitManifest(allocator, parsed);

    const dir = try openCursorsDir(io, root_dir, parsed.cursors_directory);
    defer dir.close(io);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var entries = dir.iterate();
    while (entries.next(io) catch return error.InvalidTheme) |entry| {
        if (entry.kind != .file or entry.name[0] == '.') continue;
        try names.ensureUnusedCapacity(allocator, 1);
        names.appendAssumeCapacity(try allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);

    var shapes: std.ArrayList(Shape) = .empty;
    errdefer {
        for (shapes.items) |shape| freeShape(allocator, shape);
        shapes.deinit(allocator);
    }
    for (names.items) |name| {
        try shapes.ensureUnusedCapacity(allocator, 1);
        const shape = loadShape(allocator, io, dir, name) catch |err| switch (err) {
            // Invalid metadata or a bad archive skips one shape; running out
            // of memory must not quietly drop cursors from the theme.
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("hyprcursor shape '{s}': {}", .{ name, err });
                continue;
            },
        };
        shapes.appendAssumeCapacity(shape);
    }
    if (shapes.items.len == 0) return error.NoShapes;

    const id = try allocator.dupe(u8, std.fs.path.basename(root));
    errdefer allocator.free(id);
    const name = try allocator.dupe(u8, parsed.name);
    errdefer allocator.free(name);
    return .{
        .allocator = allocator,
        .id = id,
        .name = name,
        .shapes = try shapes.toOwnedSlice(allocator),
    };
}

pub fn hasManifest(io: std.Io, dir: std.Io.Dir) bool {
    for ([_][]const u8{ "manifest.hl", "manifest.toml" }) |name| {
        const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind == .file) return true;
    }
    return false;
}

pub fn readManifest(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !meta.Manifest {
    const file, const hyprlang = if (openRegular(io, dir, "manifest.hl")) |file|
        .{ file, true }
    else |err| switch (err) {
        error.FileNotFound => .{ try openRegular(io, dir, "manifest.toml"), false },
        else => return err,
    };
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const bytes = try reader.interface.allocRemaining(allocator, .limited(max_manifest_bytes));
    defer allocator.free(bytes);
    return meta.parseManifest(allocator, bytes, hyprlang);
}

fn openCursorsDir(io: std.Io, root: std.Io.Dir, relative: []const u8) !std.Io.Dir {
    // The manifest parser already rejected absolute and dot components. Open
    // each component separately so a symlink anywhere in the path is refused.
    var parts = std.mem.splitScalar(u8, relative, '/');
    const first = parts.next().?;
    var dir = try root.openDir(io, first, .{ .follow_symlinks = false, .iterate = parts.peek() == null });
    errdefer dir.close(io);
    while (parts.next()) |component| {
        const child = try dir.openDir(io, component, .{ .follow_symlinks = false, .iterate = parts.peek() == null });
        dir.close(io);
        dir = child;
    }
    return dir;
}

fn openRegular(io: std.Io, dir: std.Io.Dir, name: []const u8) !std.Io.File {
    const fd = try std.posix.openat(dir.handle, name, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NOCTTY = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    }, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularFile;
    return file;
}

fn loadShape(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, archive_name: []const u8) !Shape {
    const file = try openRegular(io, dir, archive_name);
    defer file.close(io);
    const members = try archive.read(allocator, io, file);
    defer archive.deinit(allocator, members);
    const hyprlang = archive.find(members, "meta.hl") != null;
    const text = (if (hyprlang) archive.find(members, "meta.hl") else archive.find(members, "meta.toml")) orelse return error.InvalidShape;
    const parsed = meta.parseShape(allocator, text, hyprlang) catch |err| return switch (err) {
        // An allocation failure must reach the caller; only bad metadata
        // makes the shape skippable.
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidShape,
    };
    defer meta.deinitShape(allocator, parsed);

    var kind: ?Kind = null;
    var images: std.ArrayList(Image) = .empty;
    errdefer {
        for (images.items) |image| allocator.free(image.bytes);
        images.deinit(allocator);
    }
    // Reserve before acquiring: a failed append after a successful dupe
    // would otherwise leak the copied bytes.
    try images.ensureTotalCapacity(allocator, parsed.sizes.len);
    for (parsed.sizes) |defined| {
        const image_kind: Kind = if (std.mem.endsWith(u8, defined.file, ".svg")) .svg else if (std.mem.endsWith(u8, defined.file, ".png")) .png else return error.InvalidShape;
        if (kind) |have| {
            if (have != image_kind) return error.InvalidShape;
        } else kind = image_kind;
        const bytes = archive.find(members, defined.file) orelse return error.InvalidShape;
        const copy = try allocator.dupe(u8, bytes);
        images.appendAssumeCapacity(.{ .size = defined.size, .delay_ms = defined.delay_ms, .bytes = copy });
    }
    const shape_kind = kind orelse return error.InvalidShape;

    var overrides: std.ArrayList([]u8) = .empty;
    errdefer {
        for (overrides.items) |name| allocator.free(name);
        overrides.deinit(allocator);
    }
    try overrides.ensureTotalCapacity(allocator, parsed.overrides.len);
    for (parsed.overrides) |name| overrides.appendAssumeCapacity(try allocator.dupe(u8, name));

    // Ownership transfers out of the lists are protected until the Shape is
    // complete: a failure after one toOwnedSlice must not leak the other.
    const id = try allocator.dupe(u8, stem(archive_name));
    errdefer allocator.free(id);
    const owned_overrides = try overrides.toOwnedSlice(allocator);
    errdefer {
        for (owned_overrides) |name| allocator.free(name);
        allocator.free(owned_overrides);
    }
    const owned_images = try images.toOwnedSlice(allocator);
    errdefer {
        for (owned_images) |image| allocator.free(image.bytes);
        allocator.free(owned_images);
    }
    return .{
        .id = id,
        .hotspot_x = parsed.hotspot_x,
        .hotspot_y = parsed.hotspot_y,
        .nominal_size = parsed.nominal_size,
        .resize = parsed.resize,
        .kind = shape_kind,
        .overrides = owned_overrides,
        .images = owned_images,
    };
}

fn freeShape(allocator: std.mem.Allocator, shape: Shape) void {
    allocator.free(shape.id);
    for (shape.overrides) |name| allocator.free(name);
    allocator.free(shape.overrides);
    for (shape.images) |image| allocator.free(image.bytes);
    allocator.free(shape.images);
}

fn findExact(theme: *const Theme, name: []const u8) ?usize {
    for (theme.shapes, 0..) |shape, index| {
        if (std.mem.eql(u8, shape.id, name)) return index;
        for (shape.overrides) |override| if (std.mem.eql(u8, override, name)) return index;
    }
    return null;
}

fn stem(name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, name, ".hlc")) return name[0 .. name.len - ".hlc".len];
    return name;
}

test "packed theme resolves overrides and the default alias" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "demo/hyprcursors");
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/manifest.hl", .data = "name = Demo\ncursors_directory = hyprcursors\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/manifest.toml", .data = "[General]\nname = \"Ignored\"\ncursors_directory = \"nope\"\n" });

    const left = try @import("archive.zig").storedForTest(a, &.{
        .{ .name = "meta.hl", .bytes = "hotspot_x = 0.25\nhotspot_y = 0.5\ndefine_override = default\ndefine_size = 2, dot.png\n" },
        .{ .name = "dot.png", .bytes = "left" },
    });
    defer a.free(left);
    const hand = try @import("archive.zig").storedForTest(a, &.{
        .{ .name = "meta.toml", .bytes = "[General]\nresize_algorithm = \"none\"\nnominal_size = 2\ndefine_size = \"4, hand.png, 30\"\n" },
        .{ .name = "hand.png", .bytes = "hand" },
    });
    defer a.free(hand);
    const bad = try @import("archive.zig").storedForTest(a, &.{.{ .name = "meta.hl", .bytes = "define_size = 1, missing.png\n" }});
    defer a.free(bad);
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/hyprcursors/left_ptr.hlc", .data = left });
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/hyprcursors/hand.hlc", .data = hand });
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/hyprcursors/broken.hlc", .data = bad });

    const root = try tmp.dir.realPathFileAlloc(io, "demo", a);
    defer a.free(root);
    var theme = try load(a, io, root);
    defer theme.deinit();
    try std.testing.expectEqualStrings("Demo", theme.name);
    try std.testing.expectEqualStrings("demo", theme.id);
    try std.testing.expectEqual(@as(usize, 2), theme.shapes.len);
    const arrow = theme.find("default").?;
    try std.testing.expectEqualStrings("left_ptr", theme.shapes[arrow].id);
    try std.testing.expectEqualStrings("left", theme.shapes[arrow].images[0].bytes);
    const pointer = theme.find("hand").?;
    try std.testing.expectEqual(meta.Resize.none, theme.shapes[pointer].resize);
    try std.testing.expectEqual(@as(u32, 30), theme.shapes[pointer].images[0].delay_ms);
    try std.testing.expectEqual(@as(?usize, null), theme.find("progress"));
}

test "cursors directory rejects symlinks at any depth" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "theme/sub/cursors");
    try tmp.dir.createDirPath(io, "outside/cursors");
    try tmp.dir.symLink(io, "../outside", "theme/linked", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../../outside/cursors", "theme/sub/linked", .{ .is_directory = true });
    const root = try tmp.dir.openDir(io, "theme", .{});
    defer root.close(io);

    const nested = try openCursorsDir(io, root, "sub/cursors");
    defer nested.close(io);
    for ([_][]const u8{ "linked/cursors", "sub/linked" }) |path| {
        if (openCursorsDir(io, root, path)) |dir| {
            dir.close(io);
            return error.UnexpectedSymlink;
        } else |err| switch (err) {
            error.NotDir, error.SymLinkLoop => {},
            else => return err,
        }
    }
}

test "manifest and archive leaves must be regular files opened without following links" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "outside", .data = "name = Outside\ncursors_directory = cursors\n" });
    try tmp.dir.symLink(io, "outside", "manifest.hl", .{});
    try tmp.dir.symLink(io, "outside", "cursor.hlc", .{});
    try std.testing.expect(!hasManifest(io, tmp.dir));
    try std.testing.expectError(error.SymLinkLoop, readManifest(a, io, tmp.dir));
    try std.testing.expectError(error.SymLinkLoop, openRegular(io, tmp.dir, "cursor.hlc"));
}

test "theme load allocation failures unwind without leaks" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "demo/hyprcursors");
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/manifest.hl", .data = "name = Demo\ncursors_directory = hyprcursors\n" });
    const hand = try @import("archive.zig").storedForTest(a, &.{
        .{ .name = "meta.hl", .bytes = "hotspot_x = 0.25\nhotspot_y = 0.5\ndefine_override = default\ndefine_size = 2, dot.png, 40\ndefine_size = 2, dot.png, 40\n" },
        .{ .name = "dot.png", .bytes = "hand" },
    });
    defer a.free(hand);
    // broken.hlc keeps the invalid-metadata skip path in play while every
    // intermediate allocation of the load is failed in turn.
    const bad = try @import("archive.zig").storedForTest(a, &.{.{ .name = "meta.hl", .bytes = "define_size = 1, missing.png\n" }});
    defer a.free(bad);
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/hyprcursors/hand.hlc", .data = hand });
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/hyprcursors/broken.hlc", .data = bad });
    const root = try tmp.dir.realPathFileAlloc(io, "demo", a);
    defer a.free(root);

    const Case = struct {
        fn run(allocator: std.mem.Allocator, path: []const u8) !void {
            var theme = try load(allocator, std.testing.io, path);
            theme.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(a, Case.run, .{root});
}
