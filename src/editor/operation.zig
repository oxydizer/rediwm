//! Immutable file/chooser jobs. The UI only consumes results after the eventfd wakes it.
const std = @import("std");
const c = @import("../files/c.zig").api;
const platform = @import("platform");
const document = @import("document.zig");
const Document = document.Document;
const a = std.heap.c_allocator;
/// Saves of documents up to this size are copied, so editing can continue
/// while they are written; larger ones are written in place and editing waits.
pub const copy_limit: usize = 32 * 1024 * 1024;
/// Files smaller than this are not checked against free memory.
const memory_check_floor: usize = 64 * 1024 * 1024;
/// A binary or non-UTF-8 file is refused after this many bytes, before the rest is read.
const sniff_len: usize = 64 * 1024;
const bom_bytes = "\xef\xbb\xbf";
pub const Stamp = struct {
    dev: u64,
    ino: u64,
    size: i64,
    sec: i64,
    ns: i64,
    csec: i64,
    cns: i64,
    pub fn of(stat: c.struct_stat) Stamp {
        return .{ .dev = stat.st_dev, .ino = stat.st_ino, .size = stat.st_size, .sec = stat.st_mtim.tv_sec, .ns = stat.st_mtim.tv_nsec, .csec = stat.st_ctim.tv_sec, .cns = stat.st_ctim.tv_nsec };
    }
    pub fn eql(stamp: Stamp, other: Stamp) bool {
        return std.meta.eql(stamp, other);
    }
};
pub fn writeAll(fd: c_int, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const wrote = c.write(fd, bytes.ptr + offset, bytes.len - offset);
        if (wrote < 0 and std.posix.errno(wrote) == .INTR) continue;
        if (wrote <= 0) return error.WriteFailed;
        offset += @intCast(wrote);
    }
}
fn readAll(fd: c_int, limit: usize) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    var buf: [65536]u8 = undefined;
    while (true) {
        const got = c.read(fd, &buf, buf.len);
        if (got == 0) break;
        if (got < 0) {
            if (std.posix.errno(got) == .INTR) continue;
            return error.ReadFailed;
        }
        if (bytes.items.len + @as(usize, @intCast(got)) > limit) return error.FileTooLarge;
        try bytes.appendSlice(a, buf[0..@intCast(got)]);
    }
    return bytes.toOwnedSlice(a);
}
/// Reads the whole file into one buffer sized from `hint`, so a huge file is
/// neither grown by doubling nor copied afterwards.
fn readInto(fd: c_int, text: *std.ArrayList(u8), hint: usize, max: usize) !void {
    try text.ensureTotalCapacityPrecise(a, hint + 1);
    var sniffed = false;
    while (true) {
        if (text.unusedCapacitySlice().len == 0) {
            // The file grew while it was read.
            if (text.items.len >= max) return error.FileTooLarge;
            try text.ensureTotalCapacity(a, @min(max, text.items.len + text.items.len / 2 + 1024 * 1024));
        }
        const room = text.unusedCapacitySlice();
        const got = c.read(fd, room.ptr, room.len);
        if (got == 0) break;
        if (got < 0) {
            if (std.posix.errno(got) == .INTR) continue;
            return error.ReadFailed;
        }
        text.items.len += @intCast(got);
        if (!sniffed and text.items.len >= sniff_len) {
            sniffed = true;
            try Document.sniff(text.items[0..sniff_len]);
        }
    }
}
/// Memory the kernel could give a new allocation without swapping, in bytes.
fn availableMemory() ?usize {
    const fd = c.open("/proc/meminfo", c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var buf: [4096]u8 = undefined;
    const got = c.read(fd, &buf, buf.len);
    if (got <= 0) return null;
    const info = buf[0..@intCast(got)];
    const key = "MemAvailable:";
    const at = std.mem.indexOf(u8, info, key) orelse return null;
    var rest = std.mem.trimStart(u8, info[at + key.len ..], " ");
    rest = rest[0 .. std.mem.indexOfAny(u8, rest, " \n") orelse rest.len];
    const kib = std.fmt.parseInt(usize, rest, 10) catch return null;
    return std.math.mul(usize, kib, 1024) catch null;
}
/// Opening must not push the machine into swap or the OOM killer: refuse a
/// file that, with room to edit it, would not fit in free memory.
fn ensureMemory(size: usize) !void {
    if (size < memory_check_floor) return;
    const available = availableMemory() orelse return;
    if (size + size / 8 > available) return error.OutOfMemory;
}
pub const Operation = struct {
    pub const Kind = enum { load, save, open_dialog, save_dialog };
    kind: Kind,
    tab_id: usize,
    revision: usize = 0,
    path: [:0]u8,
    /// What a save writes after the optional BOM; owned unless `owns_bytes` is false.
    bytes: []const u8,
    owns_bytes: bool = true,
    bom: bool = false,
    expected: ?Stamp,
    stamp: ?Stamp = null,
    io: std.Io,
    fd: c_int,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    cancelled: bool = false,
    document: ?Document = null,

    pub fn start(kind: Kind, io: std.Io, tab_id: usize, path: []const u8, bytes: []const u8, expected: ?Stamp) !*Operation {
        return create(kind, io, tab_id, path, try a.dupe(u8, bytes), true, false, expected);
    }
    /// Writes `text` (after a BOM if `bom`). With `borrow` the caller keeps
    /// `text` alive and unchanged until the operation finishes, which spares
    /// a copy of a very large document.
    pub fn startSave(io: std.Io, tab_id: usize, path: []const u8, bom: bool, text: []const u8, borrow: bool, expected: ?Stamp) !*Operation {
        return create(.save, io, tab_id, path, if (borrow) text else try a.dupe(u8, text), !borrow, bom, expected);
    }
    fn create(kind: Kind, io: std.Io, tab_id: usize, path: []const u8, data: []const u8, owns: bool, bom: bool, expected: ?Stamp) !*Operation {
        errdefer if (owns) a.free(data);
        const self = try a.create(Operation);
        errdefer a.destroy(self);
        const owned = try a.dupeSentinel(u8, path, 0);
        errdefer a.free(owned);
        const fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (fd < 0) return error.EventFailed;
        errdefer _ = c.close(fd);
        self.* = .{ .kind = kind, .io = io, .tab_id = tab_id, .path = owned, .bytes = data, .owns_bytes = owns, .bom = bom, .expected = expected, .fd = fd };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    pub fn deinit(self: *Operation) void {
        self.thread.?.join();
        if (self.document) |*document_value| document_value.deinit();
        a.free(self.path);
        if (self.owns_bytes) a.free(self.bytes);
        _ = c.close(self.fd);
        a.destroy(self);
    }
    fn run(self: *Operation) void {
        self.work() catch |err| {
            self.err = err;
        };
        self.done.store(true, .release);
        var value: u64 = 1;
        _ = c.write(self.fd, &value, 8);
    }
    fn canonical(self: *Operation) !void {
        const path = c.realpath(self.path, null) orelse return error.OpenFailed;
        defer c.free(path);
        const owned = try a.dupeSentinel(u8, std.mem.span(path), 0);
        a.free(self.path);
        self.path = owned;
    }
    fn work(self: *Operation) !void {
        switch (self.kind) {
            .load => {
                try self.canonical();
                const fd = c.open(self.path, c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK);
                if (fd < 0) return error.OpenFailed;
                defer _ = c.close(fd);
                var stat: c.struct_stat = undefined;
                if (c.fstat(fd, &stat) != 0 or stat.st_mode & c.S_IFMT != c.S_IFREG) return error.NotRegularFile;
                self.stamp = Stamp.of(stat);
                const size: usize = @intCast(@max(0, stat.st_size));
                if (size > document.limit) return error.FileTooLarge;
                try ensureMemory(size);
                var text: std.ArrayList(u8) = .empty;
                errdefer text.deinit(a);
                try readInto(fd, &text, size, document.limit);
                if (c.fstat(fd, &stat) != 0 or !self.stamp.?.eql(Stamp.of(stat))) return error.FileChanged;
                const bom = std.mem.startsWith(u8, text.items, bom_bytes);
                if (bom) {
                    @memmove(text.items[0 .. text.items.len - bom_bytes.len], text.items[bom_bytes.len..]);
                    text.items.len -= bom_bytes.len;
                }
                self.document = try Document.adopt(text, bom);
            },
            .save => try self.save(),
            .open_dialog, .save_dialog => try self.choose(),
        }
    }
    fn save(self: *Operation) !void {
        var stat: c.struct_stat = undefined;
        var existing = false;
        if (c.lstat(self.path, &stat) == 0) {
            if (stat.st_mode & c.S_IFMT == c.S_IFLNK) try self.canonical();
            if (c.stat(self.path, &stat) != 0 or stat.st_mode & c.S_IFMT != c.S_IFREG) return error.NotRegularFile;
            existing = true;
            if (self.expected) |stamp| {
                if (!stamp.eql(Stamp.of(stat))) return error.FileChanged;
            } else return error.FileChanged;
            // Atomic replacement must not bypass a read-only file's permissions.
            if (c.access(self.path, c.W_OK) != 0) return error.PermissionDenied;
            if (stat.st_nlink > 1) return error.HardLinkedFile;
        } else {
            if (std.posix.errno(@as(c_int, -1)) != .NOENT) return error.OpenFailed;
            if (self.expected != null) return error.FileChanged;
        }
        const before = if (existing) Stamp.of(stat) else null;
        const parent = std.fs.path.dirname(self.path) orelse return error.InvalidPath;
        const temp = try std.fmt.allocPrintSentinel(a, "{s}/.rediwm-editor-XXXXXX", .{parent}, 0);
        defer a.free(temp);
        const fd = c.mkostemp(temp, c.O_CLOEXEC);
        if (fd < 0) return error.PermissionDenied;
        defer _ = c.close(fd);
        defer _ = c.unlink(temp);
        if (existing) {
            if (c.fchown(fd, stat.st_uid, stat.st_gid) != 0 or c.fchmod(fd, stat.st_mode & 0o777) != 0) return error.PermissionDenied;
            const source = c.open(self.path, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
            if (source < 0) return error.OpenFailed;
            defer _ = c.close(source);
            var source_stat: c.struct_stat = undefined;
            if (c.fstat(source, &source_stat) != 0 or !before.?.eql(Stamp.of(source_stat))) return error.FileChanged;
            try platform.fs.copyAttributes(a, source, fd);
        }
        if (self.bom) try writeAll(fd, bom_bytes);
        try writeAll(fd, self.bytes);
        if (c.fsync(fd) != 0) return error.WriteFailed;
        if (before) |stamp| {
            var current: c.struct_stat = undefined;
            if (c.stat(self.path, &current) != 0 or !stamp.eql(Stamp.of(current))) return error.FileChanged;
            if (c.rename(temp, self.path) != 0) return error.WriteFailed;
        } else platform.fs.renameNoReplace(temp, self.path) catch return error.FileChanged;
        if (c.stat(self.path, &stat) != 0) return error.WriteFailed;
        self.stamp = Stamp.of(stat);
        const parent_z = try a.dupeSentinel(u8, parent, 0);
        defer a.free(parent_z);
        const dir = c.open(parent_z, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
        if (dir >= 0) {
            defer _ = c.close(dir);
            if (c.fsync(dir) != 0) return error.WriteFailed;
        }
    }
    fn choose(self: *Operation) !void {
        const options: @import("../files/chooser.zig").Options = .{
            .mode = if (self.kind == .save_dialog) .save else .open,
            .title = if (self.kind == .save_dialog) "Save As" else "Open Text File",
            .current_folder = if (self.path.len > 0) std.fs.path.dirname(self.path) orelse "" else "",
            .current_name = if (self.kind == .save_dialog) (if (self.path.len > 0) std.fs.path.basename(self.path) else "Untitled.txt") else "",
        };
        const json = try std.json.Stringify.valueAlloc(a, options, .{});
        defer a.free(json);
        const input = c.memfd_create("editor-chooser-options", c.MFD_CLOEXEC);
        if (input < 0) return error.CreateFailed;
        defer _ = c.close(input);
        const output = c.memfd_create("editor-chooser-result", c.MFD_CLOEXEC);
        if (output < 0) return error.CreateFailed;
        defer _ = c.close(output);
        try writeAll(input, json);
        if (c.lseek(input, 0, c.SEEK_SET) < 0) return error.ReadFailed;
        var exe: [platform.exe.max_path]u8 = undefined;
        var child = try std.process.spawn(self.io, .{
            .argv = &.{ platform.exe.siblingOrName(&exe, "rediwm-files"), "--chooser-stdin" },
            .stdin = .{ .file = .{ .handle = input, .flags = .{ .nonblocking = false } } },
            .stdout = .{ .file = .{ .handle = output, .flags = .{ .nonblocking = false } } },
        });
        const term = try child.wait(self.io);
        if (term != .exited or term.exited != 0) return error.ChooserFailed;
        if (c.lseek(output, 0, c.SEEK_SET) < 0) return error.ReadFailed;
        const result = try readAll(output, 1024 * 1024);
        defer a.free(result);
        const parsed = try std.json.parseFromSlice(@import("../files/chooser.zig").Result, a, result, .{});
        defer parsed.deinit();
        if (parsed.value.paths.len == 0) {
            self.cancelled = true;
            return;
        }
        const chosen = parsed.value.paths[0];
        if (!std.fs.path.isAbsolute(chosen) or std.mem.indexOfScalar(u8, chosen, 0) != null) return error.InvalidPath;
        const owned = try a.dupeSentinel(u8, chosen, 0);
        a.free(self.path);
        self.path = owned;
        // Capture the destination the user just approved, before returning to the UI.
        var stat: c.struct_stat = undefined;
        if (c.stat(self.path, &stat) == 0) {
            self.stamp = Stamp.of(stat);
            try self.canonical();
        }
    }
};

test "atomic saves preserve permissions, reject stale files and follow symlink targets" {
    var template: [64:0]u8 = @splat(0);
    _ = try std.fmt.bufPrintSentinel(&template, "/tmp/rediwm-editor-XXXXXX", .{}, 0);
    const dir = c.mkdtemp(&template) orelse return error.CreateFailed;
    defer _ = c.rmdir(dir);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/note.txt", .{std.mem.span(dir)}, 0);
    defer a.free(path);
    defer _ = c.unlink(path);
    const link = try std.fmt.allocPrintSentinel(a, "{s}/link.txt", .{std.mem.span(dir)}, 0);
    defer a.free(link);
    defer _ = c.unlink(link);
    var job: Operation = .{ .kind = .save, .tab_id = 1, .path = try a.dupeSentinel(u8, path, 0), .bytes = try a.dupe(u8, "original"), .expected = null, .io = undefined, .fd = -1 };
    defer a.free(job.path);
    defer a.free(job.bytes);
    try job.work();
    try std.testing.expect(c.chmod(path, 0o640) == 0);
    var st: c.struct_stat = undefined;
    try std.testing.expect(c.stat(path, &st) == 0);
    const first = Stamp.of(st);
    a.free(job.bytes);
    job.bytes = try a.dupe(u8, "replacement");
    job.expected = first;
    try job.work();
    try std.testing.expect(c.stat(path, &st) == 0);
    try std.testing.expectEqual(@as(c.mode_t, 0o640), st.st_mode & 0o777);
    try std.testing.expectError(error.FileChanged, job.work());
    try std.testing.expect(c.symlink(path, link) == 0);
    job.expected = Stamp.of(st);
    a.free(job.path);
    job.path = try a.dupeSentinel(u8, link, 0);
    try job.work();
    try std.testing.expect(c.lstat(link, &st) == 0 and st.st_mode & c.S_IFMT == c.S_IFLNK);
    const fd = c.open(path, c.O_RDONLY);
    try std.testing.expect(fd >= 0);
    defer _ = c.close(fd);
    const bytes = try readAll(fd, 100);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("replacement", bytes);
    // A destination appearing after Save As must not be silently replaced.
    job.expected = null;
    try std.testing.expectError(error.FileChanged, job.work());
}

test "loading reads one buffer, keeps the BOM aside and refuses binary data early" {
    var template: [64:0]u8 = @splat(0);
    _ = try std.fmt.bufPrintSentinel(&template, "/tmp/rediwm-editor-XXXXXX", .{}, 0);
    const dir = c.mkdtemp(&template) orelse return error.CreateFailed;
    defer _ = c.rmdir(dir);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/big.txt", .{std.mem.span(dir)}, 0);
    defer a.free(path);
    defer _ = c.unlink(path);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(a);
    try body.appendSlice(a, bom_bytes);
    for (0..5000) |n| try body.print(a, "line {d}\r\n", .{n});
    const fd = c.open(path, c.O_WRONLY | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o600));
    try std.testing.expect(fd >= 0);
    try writeAll(fd, body.items);
    _ = c.close(fd);
    var job: Operation = .{ .kind = .load, .tab_id = 1, .path = try a.dupeSentinel(u8, path, 0), .bytes = "", .owns_bytes = false, .expected = null, .io = undefined, .fd = -1 };
    defer a.free(job.path);
    defer if (job.document) |*d| d.deinit();
    try job.work();
    const d = job.document.?;
    try std.testing.expect(d.bom and d.crlf);
    try std.testing.expectEqualSlices(u8, body.items[bom_bytes.len..], d.text.items);
    // A NUL past the sniffed prefix is still caught, by the full validation.
    job.document.?.deinit();
    job.document = null;
    try body.append(a, 0);
    const fd2 = c.open(path, c.O_WRONLY | c.O_TRUNC | c.O_CLOEXEC);
    try writeAll(fd2, body.items);
    _ = c.close(fd2);
    try std.testing.expectError(error.BinaryFile, job.work());
    // One inside it is refused before the rest of the file is read.
    body.items[1000] = 0;
    const fd3 = c.open(path, c.O_WRONLY | c.O_TRUNC | c.O_CLOEXEC);
    try writeAll(fd3, body.items);
    _ = c.close(fd3);
    try std.testing.expectError(error.BinaryFile, job.work());
}

test "free memory is read from the kernel" {
    const available = availableMemory() orelse return;
    try std.testing.expect(available > 1024 * 1024);
    try ensureMemory(1024);
    try std.testing.expectError(error.OutOfMemory, ensureMemory(available + memory_check_floor));
}
