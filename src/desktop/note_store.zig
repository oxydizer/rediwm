//! Private desktop note data. File order is back to front. Only the worker
//! reads or writes this file, independently of desktop icon scans.
const std = @import("std");
const a = std.heap.c_allocator;

pub const max_notes = 128;
pub const title_limit = 512;
pub const body_limit = 16 * 1024;
const output_limit = 1024;
// A control byte needs up to six JSON bytes. Include room for keys and numbers.
const file_limit = max_notes * (6 * (title_limit + body_limit + output_limit) + 512);
const version = 1;

pub const Accent = enum { theme, red, orange, purple, green, yellow, blue, pink };

pub const Record = struct {
    id: u64,
    title: []const u8,
    body: []const u8,
    output: []const u8,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    pinned: bool,
    accent: Accent,
    opacity: u8,
};

const Document = struct {
    version: u32,
    notes: []const Record,
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator = .init(a),
    notes: []const Record = &.{},
    failed: bool = false,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Freeze the compositor's text and output names before handing them to
    /// the worker. The editor may resize its storage on the next keystroke.
    pub fn capture(notes: []const Record) !Snapshot {
        var snapshot: Snapshot = .{};
        errdefer snapshot.deinit();
        const mem = snapshot.arena.allocator();
        const owned = try mem.dupe(Record, notes);
        for (owned) |*note| {
            note.title = try mem.dupe(u8, note.title);
            note.body = try mem.dupe(u8, note.body);
            note.output = try mem.dupe(u8, note.output);
        }
        snapshot.notes = owned;
        return snapshot;
    }
};

fn path(env: std.process.Environ) ![]u8 {
    const root = try @import("config").app_theme.follow.dataHome(a, env);
    defer a.free(root);
    return std.fs.path.join(a, &.{ root, "rediwm", "sticky-notes.json" });
}

fn checkText(text: []const u8, limit: usize, multiline: bool) !void {
    if (text.len > limit or !std.unicode.utf8ValidateSlice(text)) return error.InvalidNoteText;
    if (std.mem.indexOfAny(u8, text, if (multiline) "\x00\r" else "\x00\r\n") != null) return error.InvalidNoteText;
}

fn validate(notes: []const Record) !void {
    if (notes.len > max_notes) return error.TooManyNotes;
    for (notes, 0..) |note, i| {
        if (note.id == 0 or note.w <= 0 or note.h <= 0) return error.InvalidNote;
        for (notes[0..i]) |earlier| if (earlier.id == note.id) return error.DuplicateNote;
        switch (note.opacity) {
            40, 60, 80, 100 => {},
            else => return error.InvalidNoteOpacity,
        }
        try checkText(note.title, title_limit, false);
        try checkText(note.body, body_limit, true);
        try checkText(note.output, output_limit, false);
    }
}

fn decode(bytes: []const u8) !Snapshot {
    var snapshot: Snapshot = .{};
    errdefer snapshot.deinit();
    const doc = try std.json.parseFromSliceLeaky(Document, snapshot.arena.allocator(), bytes, .{
        .allocate = .alloc_always,
        .max_value_len = body_limit,
    });
    if (doc.version != version) return error.UnsupportedNotesVersion;
    try validate(doc.notes);
    snapshot.notes = doc.notes;
    return snapshot;
}

pub fn load(io: std.Io, env: std.process.Environ) !Snapshot {
    const file_path = try path(env);
    defer a.free(file_path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(file_limit)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer a.free(bytes);
    return decode(bytes);
}

pub fn save(io: std.Io, env: std.process.Environ, notes: []const Record) !void {
    try validate(notes);
    const file_path = try path(env);
    defer a.free(file_path);
    const bytes = try std.json.Stringify.valueAlloc(a, Document{ .version = version, .notes = notes }, .{});
    defer a.free(bytes);
    const dir = std.Io.Dir.cwd();
    _ = try dir.createDirPathStatus(io, std.fs.path.dirname(file_path).?, .fromMode(0o700));
    var file = try dir.createFileAtomic(io, file_path, .{ .permissions = .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

test "note snapshots freeze editor bytes and round trip Unicode, placement and appearance" {
    var body = "é\n• \"milk\"".*;
    const original = Record{
        .id = 42,
        .title = "Today",
        .body = &body,
        .output = "DP-1",
        .x = 15,
        .y = 24,
        .w = 360,
        .h = 180,
        .pinned = true,
        .accent = .purple,
        .opacity = 60,
    };
    var captured = try Snapshot.capture(&.{original});
    defer captured.deinit();
    body[0] = 0;
    const bytes = try std.json.Stringify.valueAlloc(a, Document{ .version = version, .notes = captured.notes }, .{});
    defer a.free(bytes);
    var restored = try decode(bytes);
    defer restored.deinit();
    try std.testing.expectEqualDeep(captured.notes, restored.notes);
    try std.testing.expectEqualStrings("é\n• \"milk\"", restored.notes[0].body);
    try std.testing.expectError(error.DuplicateNote, validate(&.{ restored.notes[0], restored.notes[0] }));
}

test "a newer notes file cannot be mistaken for an empty desktop" {
    try std.testing.expectError(error.UnsupportedNotesVersion, decode("{\"version\":2,\"notes\":[]}"));
}
