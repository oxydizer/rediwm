//! Keep the file and face index. A family name alone loses individual styles,
//! named instances of variable fonts and faces inside collections.
const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const a = std.heap.c_allocator;

pub const Face = struct {
    family: []const u8,
    style: []const u8,
    path: [:0]const u8,
    index: c_int,

    fn less(_: void, first: Face, second: Face) bool {
        const families = std.ascii.orderIgnoreCase(first.family, second.family);
        if (families != .eq) return families == .lt;
        const styles = std.ascii.orderIgnoreCase(first.style, second.style);
        if (styles != .eq) return styles == .lt;
        const paths = std.mem.order(u8, first.path, second.path);
        if (paths != .eq) return paths == .lt;
        return first.index < second.index;
    }

    pub fn id(self: Face) u64 {
        return std.hash.Wyhash.hash(@as(u32, @bitCast(self.index)), self.path);
    }

    pub fn matches(self: Face, query: []const u8) bool {
        var words = std.mem.tokenizeAny(u8, query, " \t");
        while (words.next()) |word| {
            if (!kit.ui.fold.contains(self.family, word, .{}) and
                !kit.ui.fold.contains(self.style, word, .{}) and
                !kit.ui.fold.contains(std.fs.path.basename(self.path), word, .{})) return false;
        }
        return true;
    }
};

fn string(pattern: *c.FcPattern, key: [*:0]const u8) ?[:0]const u8 {
    var value: [*c]u8 = null;
    if (c.FcPatternGetString(pattern, key, 0, &value) != c.FcResultMatch or value == null) return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(value)));
}

pub const Catalog = struct {
    fonts: *c.FcFontSet,
    faces: std.ArrayList(Face) = .empty,

    pub fn init() !Catalog {
        if (!kit.ui.font_fallback.ensureInit()) return error.FontconfigUnavailable;
        const pattern = c.FcPatternCreate() orelse return error.OutOfMemory;
        defer c.FcPatternDestroy(pattern);
        _ = c.FcPatternAddBool(pattern, c.FC_SCALABLE, c.FcTrue);
        const fields = c.FcObjectSetCreate() orelse return error.OutOfMemory;
        defer c.FcObjectSetDestroy(fields);
        inline for (.{ c.FC_FAMILY, c.FC_STYLE, c.FC_FILE, c.FC_INDEX }) |key| _ = c.FcObjectSetAdd(fields, key);
        var self = Catalog{ .fonts = c.FcFontList(null, pattern, fields) orelse return error.FontListFailed };
        errdefer self.deinit();
        for (0..@intCast(self.fonts.nfont)) |i| {
            const item = self.fonts.fonts[i] orelse continue;
            const family = string(item, c.FC_FAMILY) orelse continue;
            const style = string(item, c.FC_STYLE) orelse "Regular";
            const path = string(item, c.FC_FILE) orelse continue;
            if (!std.unicode.utf8ValidateSlice(path) or !std.unicode.utf8ValidateSlice(family) or !std.unicode.utf8ValidateSlice(style)) continue;
            var index: c_int = 0;
            _ = c.FcPatternGetInteger(item, c.FC_INDEX, 0, &index);
            try self.faces.append(a, .{ .family = family, .style = style, .path = path, .index = index });
        }
        std.mem.sort(Face, self.faces.items, {}, Face.less);
        return self;
    }

    pub fn deinit(self: *Catalog) void {
        self.faces.deinit(a);
        c.FcFontSetDestroy(self.fonts);
    }
};

const max_bytes = 64 * 1024 * 1024;

/// Open once, validate every face with FreeType, and install exactly the bytes
/// the user inspected. Even a file replaced between preview and Install is safe.
pub const Candidate = struct {
    path: [:0]u8,
    data: []u8,
    family: []u8,
    style: []u8,
    count: usize,

    pub fn init(io: std.Io, path: []const u8) !Candidate {
        const name = std.fs.path.basename(path);
        if (!std.unicode.utf8ValidateSlice(path) or name.len == 0 or name[0] == '.' or std.mem.indexOfAny(u8, path, "\x00\r\n") != null) return error.InvalidFontName;
        const ext = std.fs.path.extension(name);
        inline for (.{ ".ttf", ".otf", ".ttc", ".otc" }) |allowed| {
            if (std.ascii.eqlIgnoreCase(ext, allowed)) break;
        } else return error.UnsupportedFontType;
        const path_z = try a.dupeSentinel(u8, path, 0);
        errdefer a.free(path_z);
        const fd = c.open(path_z, c.O_RDONLY | c.O_NONBLOCK | c.O_CLOEXEC | c.O_NOFOLLOW);
        if (fd < 0) return error.CannotOpenFont;
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.size < 12 or stat.size > max_bytes) return error.InvalidFontSize;
        const bytes = try a.alloc(u8, @intCast(stat.size));
        errdefer a.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.TruncatedFont;
        // FreeType can also open web fonts and other formats under a
        // renamed extension. Only accept raw SFNTs and SFNT collections.
        const signature = bytes[0..4];
        if (!std.mem.eql(u8, signature, "\x00\x01\x00\x00") and !std.mem.eql(u8, signature, "OTTO") and
            !std.mem.eql(u8, signature, "true") and !std.mem.eql(u8, signature, "ttcf")) return error.InvalidFont;
        var library: c.FT_Library = null;
        if (c.FT_Init_FreeType(&library) != 0) return error.FreeTypeUnavailable;
        defer _ = c.FT_Done_FreeType(library);
        var face: c.FT_Face = null;
        if (c.FT_New_Memory_Face(library, bytes.ptr, @intCast(bytes.len), 0, &face) != 0) return error.InvalidFont;
        defer _ = c.FT_Done_Face(face);
        try checkFace(face);
        if (face.*.num_faces < 1 or face.*.num_faces > 256) return error.InvalidCollection;
        const count: usize = @intCast(face.*.num_faces);
        for (1..count) |i| {
            var member: c.FT_Face = null;
            if (c.FT_New_Memory_Face(library, bytes.ptr, @intCast(bytes.len), @intCast(i), &member) != 0) return error.InvalidCollection;
            defer _ = c.FT_Done_Face(member);
            try checkFace(member);
        }
        const family = try a.dupe(u8, std.mem.span(face.*.family_name));
        errdefer a.free(family);
        const style = try a.dupe(u8, if (face.*.style_name != null) std.mem.span(face.*.style_name) else "Regular");
        return .{ .data = bytes, .path = path_z, .family = family, .style = style, .count = count };
    }

    fn checkFace(face: c.FT_Face) !void {
        if (face.*.face_flags & c.FT_FACE_FLAG_SFNT == 0 or face.*.face_flags & c.FT_FACE_FLAG_SCALABLE == 0 or
            face.*.family_name == null or face.*.num_glyphs < 1) return error.InvalidFont;
        const family = std.mem.span(face.*.family_name);
        const style = if (face.*.style_name != null) std.mem.span(face.*.style_name) else "Regular";
        if (family.len == 0 or !std.unicode.utf8ValidateSlice(family) or !std.unicode.utf8ValidateSlice(style))
            return error.InvalidFont;
    }

    pub fn deinit(self: *Candidate) void {
        a.free(self.path);
        a.free(self.data);
        a.free(self.family);
        a.free(self.style);
    }

    pub fn install(self: *const Candidate, io: std.Io, env: std.process.Environ) ![:0]u8 {
        const home = try @import("config").app_theme.follow.dataHome(a, env);
        defer a.free(home);
        const path = try std.fs.path.joinZ(a, &.{ home, "fonts", std.fs.path.basename(self.path) });
        errdefer a.free(path);
        var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = false, .permissions = .fromMode(0o600) });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, self.data);
        try atomic.file.sync(io);
        try atomic.link(io);
        return path;
    }
};
