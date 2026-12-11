//! Hyprcursor manifest and per-shape metadata.
//!
//! `.hl` is the assignment syntax themes ship; `.toml` is the same keys under
//! `[General]`. Repeated keys and semicolon-delimited values both append.
//! `.hl` wins when a directory has both, which the loader decides before
//! calling in. This parser does not touch the compositor or Settings.

const std = @import("std");

pub const Resize = enum { none, nearest, bilinear };

pub const DefinedSize = struct {
    /// Metadata size in pixels. Zero for an SVG, whose size is ignored.
    size: u32,
    file: []const u8,
    delay_ms: u32,
};

pub const Manifest = struct {
    name: []const u8,
    description: []const u8 = "",
    version: []const u8 = "",
    cursors_directory: []const u8,
};

pub const ShapeMeta = struct {
    hotspot_x: f32 = 0,
    hotspot_y: f32 = 0,
    /// Clamped to the upstream range, 0.1–2. Default 1.
    nominal_size: f32 = 1,
    resize: Resize = .nearest,
    overrides: [][]const u8,
    sizes: []DefinedSize,
};

const nominal_min: f32 = 0.1;
const nominal_max: f32 = 2;

pub fn parseManifest(allocator: std.mem.Allocator, text: []const u8, hyprlang: bool) !Manifest {
    const fields = try collect(allocator, text, hyprlang);
    defer freeFields(allocator, fields);
    const name = field(fields, "name") orelse return error.InvalidMeta;
    const directory = field(fields, "cursors_directory") orelse return error.InvalidMeta;
    if (!safeRelative(directory)) return error.InvalidMeta;
    // Each string is owned only when the whole manifest is; a failure after
    // one dupe must not leak the ones before it.
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const description = try allocator.dupe(u8, field(fields, "description") orelse "");
    errdefer allocator.free(description);
    const version = try allocator.dupe(u8, field(fields, "version") orelse "");
    errdefer allocator.free(version);
    return .{
        .name = owned_name,
        .description = description,
        .version = version,
        .cursors_directory = try allocator.dupe(u8, directory),
    };
}

pub fn parseShape(allocator: std.mem.Allocator, text: []const u8, hyprlang: bool) !ShapeMeta {
    const fields = try collect(allocator, text, hyprlang);
    defer freeFields(allocator, fields);

    var overrides: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (overrides.items) |item| allocator.free(item);
        overrides.deinit(allocator);
    }
    var sizes: std.ArrayList(DefinedSize) = .empty;
    errdefer {
        for (sizes.items) |item| allocator.free(item.file);
        sizes.deinit(allocator);
    }

    for (fields) |entry| {
        if (std.mem.eql(u8, entry.key, "define_override")) {
            try appendOverrides(allocator, &overrides, entry.value);
        } else if (std.mem.eql(u8, entry.key, "define_size")) {
            try appendSizes(allocator, &sizes, entry.value);
        }
    }
    if (sizes.items.len == 0) return error.InvalidMeta;

    var resize = Resize.nearest;
    if (field(fields, "resize_algorithm")) |raw| {
        resize = parseResize(raw) orelse return error.InvalidMeta;
    }
    const nominal = if (field(fields, "nominal_size")) |raw| clampNominal(try parseFinite(raw)) else 1;
    // Ownership transfers out of the lists are protected until the metadata
    // is complete: a failure after one toOwnedSlice must not leak the other.
    const owned_overrides = try overrides.toOwnedSlice(allocator);
    errdefer {
        for (owned_overrides) |item| allocator.free(item);
        allocator.free(owned_overrides);
    }
    const owned_sizes = try sizes.toOwnedSlice(allocator);
    errdefer {
        for (owned_sizes) |item| allocator.free(item.file);
        allocator.free(owned_sizes);
    }
    return .{
        .hotspot_x = if (field(fields, "hotspot_x")) |raw| try parseHotspot(raw) else 0,
        .hotspot_y = if (field(fields, "hotspot_y")) |raw| try parseHotspot(raw) else 0,
        .nominal_size = nominal,
        .resize = resize,
        .overrides = owned_overrides,
        .sizes = owned_sizes,
    };
}

pub fn deinitManifest(allocator: std.mem.Allocator, manifest: Manifest) void {
    allocator.free(manifest.name);
    allocator.free(manifest.description);
    allocator.free(manifest.version);
    allocator.free(manifest.cursors_directory);
}

pub fn deinitShape(allocator: std.mem.Allocator, meta: ShapeMeta) void {
    for (meta.overrides) |name| allocator.free(name);
    allocator.free(meta.overrides);
    for (meta.sizes) |size| allocator.free(size.file);
    allocator.free(meta.sizes);
}

/// A manifest `cursors_directory` or archive member that stays inside its tree.
pub fn safeRelative(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path[0] == '\\') return false;
    if (std.mem.indexOfAny(u8, path, "\\\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

const Field = struct { key: []u8, value: []u8 };

fn collect(allocator: std.mem.Allocator, text: []const u8, hyprlang: bool) ![]Field {
    var fields: std.ArrayList(Field) = .empty;
    errdefer {
        for (fields.items) |entry| {
            allocator.free(entry.key);
            allocator.free(entry.value);
        }
        fields.deinit(allocator);
    }
    // `.hl` has no sections. TOML stays quiet until `[General]`.
    var in_general = hyprlang;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const uncommented = stripComment(raw);
        const line = std.mem.trim(u8, uncommented, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            in_general = std.mem.eql(u8, line, "[General]");
            continue;
        }
        if (!in_general) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidMeta;
        const key = std.mem.trim(u8, line[0..equals], " \t");
        if (key.len == 0 or std.mem.indexOfAny(u8, key, " \t\"'") != null) return error.InvalidMeta;
        const value = unquote(std.mem.trim(u8, line[equals + 1 ..], " \t"));
        // Reserve before copying: a failed append after a successful dupe
        // would otherwise leak the key, the value, or both.
        try fields.ensureUnusedCapacity(allocator, 1);
        const key_copy = try allocator.dupe(u8, key);
        errdefer allocator.free(key_copy);
        const value_copy = try allocator.dupe(u8, value);
        errdefer allocator.free(value_copy);
        fields.appendAssumeCapacity(.{ .key = key_copy, .value = value_copy });
    }
    return fields.toOwnedSlice(allocator);
}

fn freeFields(allocator: std.mem.Allocator, fields: []Field) void {
    for (fields) |entry| {
        allocator.free(entry.key);
        allocator.free(entry.value);
    }
    allocator.free(fields);
}

fn field(fields: []const Field, key: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (fields) |entry| if (std.mem.eql(u8, entry.key, key)) {
        found = entry.value;
    };
    return found;
}

fn stripComment(line: []const u8) []const u8 {
    var quoted: u8 = 0;
    for (line, 0..) |byte, index| {
        if (quoted == 0 and (byte == '"' or byte == '\'')) {
            quoted = byte;
        } else if (byte == quoted) {
            quoted = 0;
        } else if (quoted == 0 and byte == '#') {
            return line[0..index];
        }
    }
    return line;
}

fn unquote(value: []const u8) []const u8 {
    if (value.len >= 2) {
        const open = value[0];
        if ((open == '"' or open == '\'') and value[value.len - 1] == open) return value[1 .. value.len - 1];
    }
    return value;
}

fn appendOverrides(allocator: std.mem.Allocator, overrides: *std.ArrayList([]const u8), value: []const u8) !void {
    var parts = std.mem.splitScalar(u8, value, ';');
    while (parts.next()) |raw| {
        const name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0) continue;
        if (!validToken(name)) return error.InvalidMeta;
        // Reserve before copying so a failed append cannot leak the dupe.
        try overrides.ensureUnusedCapacity(allocator, 1);
        overrides.appendAssumeCapacity(try allocator.dupe(u8, name));
    }
}

fn appendSizes(allocator: std.mem.Allocator, sizes: *std.ArrayList(DefinedSize), value: []const u8) !void {
    var parts = std.mem.splitScalar(u8, value, ';');
    while (parts.next()) |raw| {
        const piece = std.mem.trim(u8, raw, " \t");
        if (piece.len == 0) continue;
        const first = std.mem.indexOfScalar(u8, piece, ',') orelse return error.InvalidMeta;
        const left = std.mem.trim(u8, piece[0..first], " \t");
        var rest = std.mem.trim(u8, piece[first + 1 ..], " \t");
        var delay: u32 = 0;
        if (std.mem.indexOfScalar(u8, rest, ',')) |comma| {
            const delay_text = std.mem.trim(u8, rest[comma + 1 ..], " \t");
            delay = std.fmt.parseInt(u31, delay_text, 10) catch return error.InvalidMeta;
            rest = std.mem.trim(u8, rest[0..comma], " \t");
        }
        if (!validToken(rest)) return error.InvalidMeta;
        const svg = std.mem.endsWith(u8, rest, ".svg");
        const size: u32 = if (svg) 0 else std.fmt.parseInt(u32, left, 10) catch return error.InvalidMeta;
        // Reserve before copying so a failed append cannot leak the dupe.
        try sizes.ensureUnusedCapacity(allocator, 1);
        const file = try allocator.dupe(u8, rest);
        sizes.appendAssumeCapacity(.{ .size = size, .file = file, .delay_ms = delay });
    }
}

fn validToken(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.')) return false;
    }
    return true;
}

fn parseResize(raw: []const u8) ?Resize {
    if (raw.len == 0 or std.mem.eql(u8, raw, "nearest")) return .nearest;
    if (std.mem.eql(u8, raw, "bilinear")) return .bilinear;
    if (std.mem.eql(u8, raw, "none")) return .none;
    return null;
}

fn parseHotspot(raw: []const u8) !f32 {
    const fraction = try parseFinite(raw);
    if (fraction < 0 or fraction > 1) return error.InvalidMeta;
    return fraction;
}

fn parseFinite(raw: []const u8) !f32 {
    const number = std.fmt.parseFloat(f32, raw) catch return error.InvalidMeta;
    if (!std.math.isFinite(number)) return error.InvalidMeta;
    return number;
}

fn clampNominal(value: f32) f32 {
    return std.math.clamp(value, nominal_min, nominal_max);
}

test "hyprlang manifest and repeated shape definitions" {
    const a = std.testing.allocator;
    const manifest = try parseManifest(a,
        \\# theme
        \\name = My theme!
        \\description = Very cool!
        \\version = 0.1
        \\cursors_directory = hyprcursors
    , true);
    defer deinitManifest(a, manifest);
    try std.testing.expectEqualStrings("My theme!", manifest.name);
    try std.testing.expectEqualStrings("hyprcursors", manifest.cursors_directory);

    const shape = try parseShape(a,
        \\resize_algorithm = bilinear
        \\hotspot_x = 0.25
        \\hotspot_y = 0.5
        \\nominal_size = 4
        \\define_override = arrow
        \\define_override = default
        \\define_size = 32, image32.png
        \\define_size = 32, anim.png, 40
        \\define_size = ignored, cursor.svg, 15
    , true);
    defer deinitShape(a, shape);
    try std.testing.expectEqual(Resize.bilinear, shape.resize);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), shape.hotspot_x, 0.0001);
    try std.testing.expectApproxEqAbs(nominal_max, shape.nominal_size, 0.0001);
    try std.testing.expectEqual(@as(usize, 2), shape.overrides.len);
    try std.testing.expectEqualStrings("default", shape.overrides[1]);
    try std.testing.expectEqual(@as(u32, 32), shape.sizes[0].size);
    try std.testing.expectEqual(@as(u32, 40), shape.sizes[1].delay_ms);
    try std.testing.expectEqual(@as(u32, 0), shape.sizes[2].size);
    try std.testing.expectEqualStrings("cursor.svg", shape.sizes[2].file);
}

test "toml merges delimited definitions and prefers nothing outside General" {
    const a = std.testing.allocator;
    const manifest = try parseManifest(a,
        \\[General]
        \\name = "Quoted"
        \\cursors_directory = "cursors"
        \\[Other]
        \\name = "nope"
    , false);
    defer deinitManifest(a, manifest);
    try std.testing.expectEqualStrings("Quoted", manifest.name);

    const shape = try parseShape(a,
        \\[General]
        \\hotspot_x = 0.125
        \\hotspot_y = 0.875
        \\nominal_size = 0.01
        \\resize_algorithm = "none"
        \\define_override = "shape1; shape2;shape3"
        \\define_size = "24, image1.png, 200; 24, image2.png, 200; 32, image3.png"
    , false);
    defer deinitShape(a, shape);
    try std.testing.expectEqual(Resize.none, shape.resize);
    try std.testing.expectApproxEqAbs(nominal_min, shape.nominal_size, 0.0001);
    try std.testing.expectEqual(@as(usize, 3), shape.overrides.len);
    try std.testing.expectEqualStrings("shape2", shape.overrides[1]);
    try std.testing.expectEqual(@as(usize, 3), shape.sizes.len);
    try std.testing.expectEqual(@as(u32, 200), shape.sizes[0].delay_ms);
    try std.testing.expectEqual(@as(u32, 0), shape.sizes[2].delay_ms);
}

test "metadata rejects unsafe paths, bad names and unknown resize modes" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidMeta, parseManifest(a, "name = x\ncursors_directory = ../out\n", true));
    try std.testing.expectError(error.InvalidMeta, parseManifest(a, "name = x\ncursors_directory = /abs\n", true));
    try std.testing.expectError(error.InvalidMeta, parseShape(a, "define_size = 1, ../x.png\n", true));
    try std.testing.expectError(error.InvalidMeta, parseShape(a, "resize_algorithm = lanczos\ndefine_size = 1, a.png\n", true));
    try std.testing.expectError(error.InvalidMeta, parseShape(a, "define_size = no, a.png\n", true));
    try std.testing.expect(!safeRelative(""));
    try std.testing.expect(safeRelative("hyprcursors"));
    try std.testing.expect(!safeRelative("cursors\x00suffix"));
}

test "cursor metadata rejects out-of-range hotspots and frame delays" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidMeta, parseShape(allocator, "hotspot_x = 1e20\ndefine_size = 32, arrow.png\n", true));
    try std.testing.expectError(error.InvalidMeta, parseShape(allocator, "hotspot_y = -0.01\ndefine_size = 32, arrow.png\n", true));
    try std.testing.expectError(error.InvalidMeta, parseShape(allocator, "[General]\nhotspot_y = 1.01\ndefine_size = '32, arrow.png'\n", false));
    try std.testing.expectError(error.InvalidMeta, parseShape(allocator, "define_size = 32, arrow.png, 2147483648\n", true));
    const shape = try parseShape(allocator, "hotspot_x = 1\ndefine_size = 32, arrow.png, 2147483647\n", true);
    defer deinitShape(allocator, shape);
    try std.testing.expectEqual(@as(f32, 1), shape.hotspot_x);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(c_int)), shape.sizes[0].delay_ms);
}

test "manifest and shape allocation failures unwind without leaks" {
    const a = std.testing.allocator;
    const ManifestCase = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const parsed = try parseManifest(allocator,
                \\name = My theme!
                \\description = Very cool!
                \\version = 0.1
                \\cursors_directory = hyprcursors
            , true);
            deinitManifest(allocator, parsed);
        }
    };
    try std.testing.checkAllAllocationFailures(a, ManifestCase.run, .{});

    const ShapeCase = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const parsed = try parseShape(allocator,
                \\hotspot_x = 0.25
                \\hotspot_y = 0.5
                \\resize_algorithm = bilinear
                \\define_override = arrow; default
                \\define_size = 32, image32.png
                \\define_size = 32, anim.png, 40
            , true);
            deinitShape(allocator, parsed);
        }
    };
    try std.testing.checkAllAllocationFailures(a, ShapeCase.run, .{});
}
