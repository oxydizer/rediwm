//! Consume journalctl's newline-delimited JSON in bounded batches. A paused
//! view stops reading the pipe, so its rows and selection remain stationary.
const std = @import("std");
const kit = @import("app_kit");
const platform = @import("platform");
const tr = kit.i18n.tr;
const c = kit.c;
const a = std.heap.c_allocator;
const eq = @import("../utility.zig").eq;

pub const Source = enum {
    all,
    personal,
    applications,
    system,
    kernel,
    updates,
    rediwm,

    pub fn label(self: Source) []const u8 {
        return switch (self) {
            .all => tr("All logs"),
            .personal => tr("Your logs"),
            .applications => tr("Applications"),
            .system => tr("System"),
            .kernel => tr("Kernel"),
            .updates => tr("OS updates"),
            .rediwm => "RediWM",
        };
    }
};

pub const Level = enum {
    all,
    err,
    warning,
    info,
    debug,

    pub fn label(self: Level) []const u8 {
        return switch (self) {
            .all => tr("All levels"),
            .err => tr("Error"),
            .warning => tr("Warning"),
            .info => tr("Info"),
            .debug => tr("Debug"),
        };
    }
};

const Fields = struct {
    __REALTIME_TIMESTAMP: []const u8,
    MESSAGE: std.json.Value,
    SYSLOG_IDENTIFIER: []const u8 = "",
    _COMM: []const u8 = "",
    _PID: []const u8 = "",
    _UID: []const u8 = "",
    _SYSTEMD_OWNER_UID: []const u8 = "",
    _SYSTEMD_USER_UNIT: []const u8 = "",
    _SYSTEMD_UNIT: []const u8 = "",
    _TRANSPORT: []const u8 = "",
    PRIORITY: []const u8 = "6",

    fn belongsTo(self: Fields, uid: u32) bool {
        for ([_][]const u8{ self._UID, self._SYSTEMD_OWNER_UID }) |value| {
            if ((std.fmt.parseInt(u32, value, 10) catch continue) == uid) return true;
        }
        return false;
    }

    fn classify(self: Fields, name: []const u8, personal: bool) Source {
        if (eq(self._TRANSPORT, "kernel") or eq(name, "kernel")) return .kernel;
        for ([_][]const u8{ name, self._COMM, self._SYSTEMD_UNIT, self._SYSTEMD_USER_UNIT }) |field| {
            if (std.ascii.eqlIgnoreCase(field, "rediwm") or std.ascii.startsWithIgnoreCase(field, "rediwm-") or
                std.ascii.eqlIgnoreCase(field, "rediwm.service")) return .rediwm;
            for ([_][]const u8{ "pacman", "pamac", "apt", "apt-get", "apt.systemd.daily", "dpkg", "dnf", "dnf5", "yum", "rpm", "rpm-ostree", "zypper", "packagekit", "packagekitd", "flatpak", "unattended-upgrade", "snapd", "fwupd", "systemd-sysupdate", "redios-update" }) |tool| {
                if (std.ascii.eqlIgnoreCase(field, tool) or (std.ascii.startsWithIgnoreCase(field, tool) and field.len > tool.len and field[tool.len] == '.')) return .updates;
            }
        }
        if (personal and self._SYSTEMD_USER_UNIT.len == 0 and
            (self._SYSTEMD_UNIT.len == 0 or std.mem.startsWith(u8, self._SYSTEMD_UNIT, "session-"))) return .applications;
        if (std.mem.startsWith(u8, self._SYSTEMD_USER_UNIT, "app-")) return .applications;
        return .system;
    }

    fn message(self: Fields, arena: std.mem.Allocator) ![]const u8 {
        switch (self.MESSAGE) {
            .string => |value| return value,
            .array => |values| {
                // Journal JSON encodes non-printable data as byte arrays.
                const bytes = try arena.alloc(u8, values.items.len);
                for (bytes, values.items) |*byte, value| {
                    if (value != .integer) return error.InvalidMessage;
                    byte.* = std.math.cast(u8, value.integer) orelse return error.InvalidMessage;
                }
                if (!std.unicode.utf8ValidateSlice(bytes)) return tr("[Binary message]");
                return bytes;
            },
            else => return error.InvalidMessage,
        }
    }
};

pub const Entry = struct {
    id: usize,
    time: i64,
    stamp: [19]u8,
    level: Level,
    personal: bool,
    application: bool,
    source: Source,
    process: [:0]const u8,
    pid: []const u8,
    message: [:0]const u8,
    bytes: []u8,

    pub fn parse(line: []const u8, id: usize, uid: u32) !Entry {
        var temp = std.heap.ArenaAllocator.init(a);
        defer temp.deinit();
        const fields = try std.json.parseFromSliceLeaky(Fields, temp.allocator(), line, .{ .ignore_unknown_fields = true });
        const time = @divFloor(try std.fmt.parseInt(i64, fields.__REALTIME_TIMESTAMP, 10), std.time.us_per_s);
        const name = if (fields.SYSLOG_IDENTIFIER.len != 0) fields.SYSLOG_IDENTIFIER else if (fields._COMM.len != 0) fields._COMM else if (eq(fields._TRANSPORT, "kernel")) "kernel" else if (fields._SYSTEMD_UNIT.len != 0) fields._SYSTEMD_UNIT else "—";
        if (name.len > 1024 or std.mem.indexOfAny(u8, name, "\x00\r\n") != null) return error.InvalidProcess;
        const pid = if ((std.fmt.parseInt(u32, fields._PID, 10) catch 0) > 0 and fields._PID.len <= 10) fields._PID else "—";
        const message = try fields.message(temp.allocator());
        const personal = fields.belongsTo(uid);
        const source = fields.classify(name, personal);
        const level: Level = switch (std.fmt.parseInt(u8, fields.PRIORITY, 10) catch 6) {
            0...3 => .err,
            4 => .warning,
            7 => .debug,
            else => .info,
        };
        const app = source == .applications or (personal and fields._SYSTEMD_USER_UNIT.len != 0 and !eq(name, "systemd")) or (personal and source == .rediwm);
        return make(id, time, name, pid, message, level, source, personal, app);
    }

    pub fn fromText(id: usize, time: i64, name: []const u8, message: []const u8, session: bool) !Entry {
        const prefix = message[0..@min(message.len, 45)];
        const level: Level = if (kit.ui.fold.contains(prefix, "error", .{})) .err else if (kit.ui.fold.contains(prefix, "warn", .{})) .warning else if (kit.ui.fold.contains(prefix, "debug", .{})) .debug else .info;
        var entry = try make(id, time, name, "—", message, level, if (session) .rediwm else .updates, session, session);
        // The relay records elapsed times or no clock at all. Never present
        // the file modification time as the time of an individual event.
        if (session) entry.stamp = "session    --:--:--".*;
        return entry;
    }

    fn make(id: usize, time: i64, name: []const u8, pid: []const u8, message: []const u8, level: Level, source: Source, personal: bool, app: bool) !Entry {
        var local: c.struct_tm = undefined;
        var stamp: [20]u8 = undefined;
        if (c.localtime_r(&time, &local) == null or c.strftime(&stamp, stamp.len, "%Y-%m-%d %H:%M:%S", &local) != 19) return error.InvalidTime;
        const bytes = try a.alloc(u8, name.len + pid.len + message.len + 2);
        const start = name.len + 1 + pid.len;
        bytes[name.len] = 0;
        @memcpy(bytes[0..name.len], name);
        @memcpy(bytes[name.len + 1 .. start], pid);
        @memcpy(bytes[start..][0..message.len], message);
        for (bytes[start..][0..message.len]) |*byte| if (byte.* < 32 and byte.* != '\n' and byte.* != '\t') {
            byte.* = ' ';
        };
        bytes[bytes.len - 1] = 0;
        return .{
            .id = id,
            .time = time,
            .stamp = stamp[0..19].*,
            .personal = personal,
            .source = source,
            .application = app,
            .level = level,
            .bytes = bytes,
            .process = bytes[0..name.len :0],
            .pid = bytes[name.len + 1 .. start],
            .message = bytes[start .. bytes.len - 1 :0],
        };
    }

    pub fn matches(self: Entry, source: Source) bool {
        return switch (source) {
            .all => true,
            .personal => self.personal,
            .applications => self.application,
            else => self.source == source,
        };
    }

    pub fn deinit(self: Entry) void {
        a.free(self.bytes);
    }
};

pub fn openRegular(io: std.Io, path: []const u8) !std.Io.File {
    var name: [std.posix.PATH_MAX]u8 = undefined;
    const terminated = try std.fmt.bufPrintSentinel(&name, "{s}", .{path}, 0);
    const fd = c.open(terminated.ptr, c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK | c.O_NOFOLLOW);
    if (fd < 0) return error.OpenFailed;
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.ExpectedRegularFile;
    return file;
}

const journal_limit = 10000;
pub const capacity = journal_limit + 6000;
const max_bytes = 32 * 1024 * 1024;
const max_line = 2 * 1024 * 1024;
pub const Journal = struct {
    io: std.Io,
    child: ?std.process.Child = null,
    file: ?std.Io.File = null,
    line: std.ArrayList(u8) = .empty,
    discarding: bool = false,
    skipped: usize = 0,
    entries: []Entry,
    total: usize = 0,
    count: usize = 0,
    bytes: usize = 0,

    pub fn init(io: std.Io) !Journal {
        return .{ .io = io, .entries = try a.alloc(Entry, capacity) };
    }

    pub fn deinit(self: *Journal) void {
        self.reset();
        a.free(self.entries);
        self.line.deinit(a);
    }

    fn reset(self: *Journal) void {
        if (self.child) |*child| {
            // A follower can be blocked writing a full pipe while paused.
            // Release the reader before waiting for journalctl to exit.
            if (child.stdout) |pipe| pipe.close(self.io);
            child.stdout = null;
            child.kill(self.io);
        }
        self.child = null;
        if (self.file) |file| file.close(self.io);
        self.file = null;
        while (self.count > 0) self.evict();
        self.line.clearRetainingCapacity();
        self.skipped = 0;
        self.discarding = false;
    }

    pub fn start(self: *Journal, path: ?[]const u8, previous: bool) !void {
        self.reset();
        if (path) |name| {
            self.file = try openRegular(self.io, name);
            return;
        }
        const tool = platform.tool.system(self.io, "journalctl") orelse return error.NoJournal;
        var args: [10][]const u8 = .{ tool, "--no-pager", "--quiet", "--all", "--output=json", "--output-fields=MESSAGE,SYSLOG_IDENTIFIER,_COMM,_PID,_UID,_SYSTEMD_OWNER_UID,_SYSTEMD_USER_UNIT,_SYSTEMD_UNIT,_TRANSPORT,PRIORITY", if (previous) "--boot=-1" else "--boot=0", "--lines", std.fmt.comptimePrint("{d}", .{journal_limit}), "--follow" };
        self.child = try std.process.spawn(self.io, .{ .argv = args[0..if (previous) args.len - 1 else args.len], .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
    }

    pub fn fd(self: *const Journal) ?c_int {
        if (self.child) |child| return child.stdout.?.handle;
        if (self.file) |file| return file.handle;
        return null;
    }

    pub fn get(self: *const Journal, id: usize) ?*const Entry {
        if (id >= self.total or id < self.total - self.count) return null;
        return &self.entries[id % capacity];
    }

    fn evict(self: *Journal) void {
        const entry = self.get(self.total - self.count).?;
        self.bytes -= entry.bytes.len;
        entry.deinit();
        self.count -= 1;
    }

    fn finishLine(self: *Journal) void {
        defer self.line.clearRetainingCapacity();
        defer self.discarding = false;
        if (self.discarding) {
            self.skipped += 1;
            return;
        }
        if (self.line.items.len == 0) return;
        const entry = Entry.parse(self.line.items, self.total, c.getuid()) catch {
            self.skipped += 1;
            return;
        };
        self.append(entry);
    }

    pub fn append(self: *Journal, entry: Entry) void {
        while (self.count == capacity or self.bytes + entry.bytes.len > max_bytes) self.evict();
        self.entries[self.total % capacity] = entry;
        self.total += 1;
        self.count += 1;
        self.bytes += entry.bytes.len;
    }

    pub fn feed(self: *Journal, bytes: []const u8) !void {
        var parts = std.mem.splitScalar(u8, bytes, '\n');
        while (parts.next()) |part| {
            if (self.line.items.len + part.len > max_line) self.discarding = true;
            if (!self.discarding) try self.line.appendSlice(a, part);
            if (parts.index != null) self.finishLine();
        }
    }

    pub fn read(self: *Journal) !void {
        var buffer: [65536]u8 = undefined;
        const got = c.read(self.fd() orelse return, &buffer, buffer.len);
        if (got > 0) return self.feed(buffer[0..@intCast(got)]);
        if (got < 0 and std.posix.errno(got) == .INTR) return;
        self.finishLine();
        if (self.file) |file| {
            file.close(self.io);
            self.file = null;
        }
        if (self.child) |*child| {
            defer self.child = null;
            if (got < 0) {
                child.kill(self.io);
                return error.ReadFailed;
            }
            const term = try child.wait(self.io);
            if (term != .exited or term.exited != 0) return error.JournalUnavailable;
        }
        if (got < 0) return error.ReadFailed;
    }
};
