//! Wayland session desktop entry discovery, parsing, validation and login rules.
//! Shared by rediwm-dm and rediwm --greeter so session resolution and rules can never disagree.
const std = @import("std");
const key_file = @import("key_file");

pub const standard_data_dirs: []const []const u8 = &.{
    @import("install_paths").data,
    "/usr/local/share",
    "/usr/share",
};

pub const UidRange = struct { min: u32 = 1000, max: u32 = 60000 };

pub fn parseLoginDefs(bytes: []const u8) UidRange {
    var range: UidRange = .{};
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const key = words.next() orelse continue;
        const value = std.fmt.parseInt(u32, words.next() orelse continue, 10) catch continue;
        if (std.mem.eql(u8, key, "UID_MIN")) range.min = value;
        if (std.mem.eql(u8, key, "UID_MAX")) range.max = value;
    }
    return range;
}

/// The regular UID range from /etc/login.defs, or the usual defaults.
pub fn readLoginDefs(io: std.Io) UidRange {
    var buf: [256 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, "/etc/login.defs", fba.allocator(), .limited(buf.len / 2)) catch return .{};
    return parseLoginDefs(bytes);
}

/// Accounts a person can log in to: the regular UID range with a real shell.
pub fn loginAccount(range: UidRange, uid: u32, shell: []const u8) bool {
    if (uid < range.min or uid > range.max) return false;
    const base = std.fs.path.basename(shell);
    return !std.mem.eql(u8, base, "nologin") and !std.mem.eql(u8, base, "false");
}

pub const Session = struct {
    /// Desktop file stem; becomes XDG_SESSION_DESKTOP, as with GDM.
    id: []const u8,
    name: []const u8,
    exec: []const u8,
    /// DesktopNames, ':'-separated for XDG_CURRENT_DESKTOP.
    desktops: []const u8,
};

fn parseDesktopEntry(bytes: []const u8) ?key_file.DesktopEntry {
    // Sessions may omit Type and Name. Preserve Exec for the user's shell.
    const entry = key_file.DesktopEntry.parseRaw(bytes, .{}) orelse return null;
    if (entry.hidden or entry.no_display or entry.exec == null or entry.exec.?.len == 0) return null;
    return entry;
}

fn sessionFromEntry(a: std.mem.Allocator, entry: key_file.DesktopEntry, id: []const u8) !Session {
    const name = entry.name orelse id;
    const owned_id = try a.dupe(u8, id);
    errdefer a.free(owned_id);
    const owned_name = try a.dupe(u8, if (name.len > 0) name else id);
    errdefer a.free(owned_name);
    const exec = try stripFieldCodes(a, entry.exec.?);
    errdefer a.free(exec);
    return .{
        .id = owned_id,
        .name = owned_name,
        .exec = exec,
        .desktops = if (entry.desktop_names.raw.len > 0) try desktopList(a, entry.desktop_names) else try a.dupe(u8, id),
    };
}

/// Sessions take no files or URLs; drop %f-style field codes.
pub fn stripFieldCodes(a: std.mem.Allocator, exec: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var i: usize = 0;
    while (i < exec.len) : (i += 1) {
        if (exec[i] == '%' and i + 1 < exec.len) {
            i += 1;
            if (exec[i] == '%') try out.append(a, '%');
            continue;
        }
        try out.append(a, exec[i]);
    }
    const trimmed = std.mem.trim(u8, out.items, " \t");
    std.mem.copyForwards(u8, out.items[0..trimmed.len], trimmed);
    out.shrinkRetainingCapacity(trimmed.len);
    return out.toOwnedSlice(a);
}

fn desktopList(a: std.mem.Allocator, names: key_file.List) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var list = names;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    while (try list.next(scratch.allocator())) |name| {
        if (name.len == 0) continue;
        if (out.items.len > 0) try out.append(a, ':');
        try out.appendSlice(a, name);
    }
    return out.toOwnedSlice(a);
}

const c = @import("c");

fn isExecutable(path_z: [:0]const u8) bool {
    return c.access(path_z.ptr, c.X_OK) == 0;
}

pub fn executable(program: []const u8, search: []const u8) bool {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (std.mem.indexOfScalar(u8, program, '/') != null) {
        const path_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{program}, 0) catch return false;
        return isExecutable(path_z);
    }
    var dirs = std.mem.tokenizeScalar(u8, search, ':');
    while (dirs.next()) |dir| {
        const path_z = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, program }, 0) catch continue;
        if (isExecutable(path_z)) return true;
    }
    return false;
}

/// RediWM first, then by display name.
pub fn sessionLess(_: void, x: Session, y: Session) bool {
    const first_ours = std.mem.startsWith(u8, x.id, "rediwm");
    const second_ours = std.mem.startsWith(u8, y.id, "rediwm");
    if (first_ours != second_ours) return first_ours;
    if (first_ours and x.id.len != y.id.len) return x.id.len < y.id.len;
    return std.ascii.lessThanIgnoreCase(x.name, y.name);
}

/// Validates that a session id is a plain file stem: no '/', '\', null, '.' or '..'.
pub fn validateSessionId(id: []const u8) bool {
    if (id.len == 0) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |byte| {
        if (byte == '/' or byte == '\\' or byte == 0) return false;
    }
    return true;
}

/// Resolves a single session id from the given search directories.
/// Returns null if the session id is invalid or not found.
pub fn lookupSession(a: std.mem.Allocator, io: std.Io, id: []const u8, search_dirs: []const []const u8) !?Session {
    if (!validateSessionId(id)) return null;
    var filename_buf: [256]u8 = undefined;
    const filename = std.fmt.bufPrint(&filename_buf, "{s}.desktop", .{id}) catch return null;

    for (search_dirs) |base| {
        const trimmed = std.mem.trimEnd(u8, base, "/");
        const full_path = std.fs.path.join(a, &.{ trimmed, "wayland-sessions", filename }) catch continue;
        defer a.free(full_path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, full_path, a, .limited(64 * 1024)) catch continue;
        defer a.free(bytes);
        const parsed = parseDesktopEntry(bytes) orelse continue;

        return try sessionFromEntry(a, parsed, id);
    }
    return null;
}

/// Loads all valid sessions from colon-separated data_dirs.
pub fn loadSessions(a: std.mem.Allocator, io: std.Io, data_dirs: []const u8, search: []const u8) ![]Session {
    var sessions: std.ArrayList(Session) = .empty;
    var dirs = std.mem.tokenizeScalar(u8, data_dirs, ':');
    while (dirs.next()) |base| {
        const path = try std.fs.path.join(a, &.{ base, "wayland-sessions" });
        defer a.free(path);
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch null) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".desktop")) continue;
            const id = entry.name[0 .. entry.name.len - ".desktop".len];
            if (!validateSessionId(id)) continue;
            var seen = false;
            for (sessions.items) |session| seen = seen or std.mem.eql(u8, session.id, id);
            // Earlier data directories take precedence, as for any XDG lookup.
            if (seen) continue;
            const bytes = dir.readFileAlloc(io, entry.name, a, .limited(64 * 1024)) catch continue;
            defer a.free(bytes);
            const parsed = parseDesktopEntry(bytes) orelse continue;
            if (parsed.try_exec) |program| {
                if (program.len > 0 and !executable(program, search)) continue;
            }
            try sessions.append(a, try sessionFromEntry(a, parsed, id));
        }
    }
    std.mem.sort(Session, sessions.items, {}, sessionLess);
    return sessions.items;
}

test "desktop entries become sessions" {
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const entry = parseDesktopEntry(
        \\[Desktop Entry]
        \\Name=RediWM
        \\Name[de]=RediWM (de)
        \\Exec=/usr/local/bin/rediwm-session %U
        \\TryExec=/usr/local/bin/rediwm-session
        \\DesktopNames=rediwm;wlroots;
        \\[Desktop Action other]
        \\Exec=ignored
    ).?;
    try std.testing.expectEqualStrings("RediWM", entry.name.?);
    try std.testing.expectEqualStrings("/usr/local/bin/rediwm-session", try stripFieldCodes(arena.allocator(), entry.exec.?));
    try std.testing.expectEqualStrings("rediwm:wlroots", try desktopList(arena.allocator(), entry.desktop_names));
    try std.testing.expectEqualStrings("env A=100% sway", try stripFieldCodes(arena.allocator(), "env A=100%% sway %f"));
    try std.testing.expect(parseDesktopEntry("[Desktop Entry]\nExec=x\nNoDisplay=true\n") == null);
    try std.testing.expect(parseDesktopEntry("[Desktop Entry]\nName=No command\n") == null);
    var list = [_]Session{
        .{ .id = "sway", .name = "Sway", .exec = "", .desktops = "" },
        .{ .id = "rediwm-release-safe", .name = "RediWM (safe)", .exec = "", .desktops = "" },
        .{ .id = "labwc", .name = "labwc", .exec = "", .desktops = "" },
        .{ .id = "rediwm", .name = "RediWM", .exec = "", .desktops = "" },
    };
    std.mem.sort(Session, &list, {}, sessionLess);
    for ([_][]const u8{ "rediwm", "rediwm-release-safe", "labwc", "sway" }, list) |id, s| try std.testing.expectEqualStrings(id, s.id);
}

test "session id validation rules" {
    try std.testing.expect(validateSessionId("rediwm"));
    try std.testing.expect(validateSessionId("sway-wayland"));
    try std.testing.expect(!validateSessionId(""));
    try std.testing.expect(!validateSessionId("."));
    try std.testing.expect(!validateSessionId(".."));
    try std.testing.expect(!validateSessionId("foo/bar"));
    try std.testing.expect(!validateSessionId("../secret"));
    try std.testing.expect(!validateSessionId("foo\\bar"));
    try std.testing.expect(!validateSessionId("foo\x00bar"));
}

test "login defs accounts filtering" {
    const range = parseLoginDefs("# comment\nUID_MIN\t\t 1500\nUID_MAX 2000\nGID_MIN 100\n");
    try std.testing.expectEqual(@as(u32, 1500), range.min);
    try std.testing.expectEqual(@as(u32, 2000), range.max);
    try std.testing.expect(loginAccount(.{}, 1000, "/bin/bash"));
    try std.testing.expect(loginAccount(.{}, 1000, ""));
    try std.testing.expect(!loginAccount(.{}, 999, "/bin/bash"));
    try std.testing.expect(!loginAccount(.{}, 65534, "/bin/bash"));
    try std.testing.expect(!loginAccount(.{}, 1001, "/usr/bin/nologin"));
    try std.testing.expect(!loginAccount(.{}, 1001, "/bin/false"));
}
