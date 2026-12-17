//! The full-size preview: a nested `rediwm` (wlroots' Wayland backend, a
//! window on the user's desktop) in a private sandbox, showing the draft on
//! every surface: titlebars, taskbar, start menu, popups and apps. The live
//! desktop is never touched and no new IPC exists for this.
//!
//! A temporary directory under `$XDG_RUNTIME_DIR` holds its own
//! `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME` and `XDG_CACHE_HOME`
//! (so it never writes the user's config, desktop or state) and its
//! `REDIWM_SOCKET`. The draft is the pack `editor-draft` in the private data
//! directory, and `config.toml` says `[theme] base = "editor-draft"`. The
//! config watcher follows only `config.toml`'s directory, so each update
//! writes the pack first and then replaces `config.toml`; apps inside follow
//! through their own settings reloads.
//!
//! The session runs in its own process group and is stopped (the group
//! signalled, the compositor reaped, the directory removed) when the editor
//! stops it or quits.
const std = @import("std");
const platform = @import("platform");
const packs = @import("packs.zig");
const child = platform.child;
const A = std.mem.Allocator;
const Io = std.Io;

pub const pack_id = "editor-draft";

/// What the session opens beside the desktop: the widget factory, Files and
/// Settings, so app content and a dialog-like page show the draft too.
const autostart = [_][]const u8{
    "rediwm-widget-factory",
    "rediwm-files",
    "rediwm-msg open-control-center",
};

pub const Session = struct {
    gpa: A,
    io: Io,
    /// The sandbox root; empty while stopped.
    dir: []u8 = "",
    pid: ?child.Pid = null,
    handle: ?child.Handle = null,
    /// Its IPC socket exists: the compositor is up.
    ready: bool = false,

    pub fn running(self: *const Session) bool {
        return self.pid != null;
    }

    /// Starts the session with `pack_text` (a pack whose `[meta] id` is
    /// `pack_id`) as its theme. `exe_dir` is where the editor's binary is,
    /// searched first for `rediwm` and the apps; `assets_from` is the opened
    /// pack's directory, whose wallpapers and icons are copied along.
    pub fn start(self: *Session, env: std.process.Environ, exe_dir: []const u8, pack_text: []const u8, assets_from: []const u8) !void {
        if (self.running()) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const runtime = env.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
        if (env.getPosix("WAYLAND_DISPLAY") == null) return error.NoWaylandDisplay;
        const root = try std.fmt.allocPrint(self.gpa, "{s}/rediwm-theme-editor-{d}", .{ runtime, std.c.getpid() });
        errdefer self.gpa.free(root);
        Io.Dir.cwd().deleteTree(self.io, root) catch {};
        // Private like $XDG_RUNTIME_DIR itself: it holds the IPC socket.
        if (std.c.mkdir(try a.dupeSentinel(u8, root, 0), 0o700) != 0) return error.CannotCreateSandbox;
        self.dir = root;
        errdefer self.removeDir();
        for ([_][]const u8{ "config/rediwm", "data/rediwm/themes/" ++ pack_id, "state/rediwm", "cache" }) |sub| {
            try Io.Dir.cwd().createDirPath(self.io, try std.fs.path.join(a, &.{ root, sub }));
        }
        try skipWelcome(self.io, a, root);
        try self.writeTheme(a, pack_text);
        if (assets_from.len > 0) packs.copyAssets(self.io, assets_from, try std.fs.path.join(a, &.{ root, "data/rediwm/themes", pack_id })) catch |err| {
            std.log.warn("theme editor: preview without the pack's assets: {s}", .{@errorName(err)});
        };
        try self.writeConfig(a);

        var map = try env.createMap(a);
        // The host's theme and config must not leak in.
        for ([_][]const u8{ "REDIWM_CONFIG", "REDIWM_THEME", "REDIWM_SOCKET", "WAYLAND_SOCKET", "DISPLAY" }) |key| _ = map.swapRemove(key);
        const pairs = [_][2][]const u8{
            .{ "XDG_CONFIG_HOME", try std.fs.path.join(a, &.{ root, "config" }) },
            .{ "XDG_DATA_HOME", try std.fs.path.join(a, &.{ root, "data" }) },
            .{ "XDG_STATE_HOME", try std.fs.path.join(a, &.{ root, "state" }) },
            .{ "XDG_CACHE_HOME", try std.fs.path.join(a, &.{ root, "cache" }) },
            .{ "REDIWM_CONFIG", try self.configPath(a) },
            .{ "REDIWM_SOCKET", try self.socketPath(a) },
            .{ "WLR_BACKENDS", "wayland" },
            .{ "WLR_WL_OUTPUTS", "1" },
            .{ "PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ exe_dir, env.getPosix("PATH") orelse "/usr/local/bin:/usr/bin:/bin" }) },
        };
        for (pairs) |pair| try map.put(pair[0], pair[1]);
        const sibling = try std.fs.path.join(a, &.{ exe_dir, "rediwm" });
        const program = if (Io.Dir.cwd().access(self.io, sibling, .{})) |_| sibling else |_| "rediwm";
        const started = try std.process.spawn(self.io, .{ .argv = &.{program}, .environ_map = &map, .stdin = .ignore, .pgid = 0 });
        const pid = started.id orelse return error.SpawnFailed;
        self.pid = pid;
        self.handle = child.Handle.open(pid) catch null;
        self.ready = false;
    }

    /// The descriptor that turns readable when the compositor exits.
    pub fn exitFd(self: *const Session) ?i32 {
        return if (self.handle) |handle| handle.fd else null;
    }

    /// Notes an exit (the user closed the nested window) and polls for the
    /// IPC socket. Returns true when something changed.
    pub fn check(self: *Session) bool {
        const pid = self.pid orelse return false;
        const gone = if (self.handle) |handle| handle.exited() else !child.exists(pid);
        if (gone) {
            _ = child.reap(pid);
            self.cleanUp();
            return true;
        }
        if (!self.ready) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const socket = std.fmt.bufPrint(&buf, "{s}/rediwm.sock", .{self.dir}) catch return false;
            if (Io.Dir.cwd().access(self.io, socket, .{})) |_| {
                self.ready = true;
                return true;
            } else |_| {}
        }
        return false;
    }

    /// Shows `pack_text` in the running session.
    pub fn update(self: *Session, pack_text: []const u8) !void {
        if (!self.running()) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        try self.writeTheme(arena.allocator(), pack_text);
        // The watcher sees only config.toml's directory.
        try self.writeConfig(arena.allocator());
    }

    /// Ends the session and removes its directory.
    pub fn stop(self: *Session) void {
        if (self.pid) |pid| {
            child.signalGroup(pid, .TERM);
            // Give the compositor a moment to close its clients, then make sure.
            var waited: u32 = 0;
            while (waited < 20 and child.exists(pid) and !(if (self.handle) |handle| handle.exited() else false)) : (waited += 1) {
                std.Io.sleep(self.io, .fromMilliseconds(50), .awake) catch break;
            }
            child.signalGroup(pid, .KILL);
            _ = child.reap(pid);
        }
        self.cleanUp();
    }

    fn cleanUp(self: *Session) void {
        if (self.handle) |handle| handle.close();
        self.handle = null;
        self.pid = null;
        self.ready = false;
        self.removeDir();
    }

    fn removeDir(self: *Session) void {
        if (self.dir.len == 0) return;
        Io.Dir.cwd().deleteTree(self.io, self.dir) catch {};
        self.gpa.free(self.dir);
        self.dir = "";
    }

    fn configPath(self: *const Session, a: A) ![]const u8 {
        return std.fs.path.join(a, &.{ self.dir, "config/rediwm/config.toml" });
    }

    fn socketPath(self: *const Session, a: A) ![]const u8 {
        return std.fs.path.join(a, &.{ self.dir, "rediwm.sock" });
    }

    fn writeTheme(self: *Session, a: A, pack_text: []const u8) !void {
        const file = try std.fs.path.join(a, &.{ self.dir, "data/rediwm/themes", pack_id, "theme.toml" });
        try replaceFile(self.io, a, file, pack_text);
    }

    fn writeConfig(self: *Session, a: A) !void {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(a, "# Written by rediwm-theme-editor for its preview session.\n[theme]\nbase = \"" ++ pack_id ++ "\"\n");
        for (autostart) |cmd| try text.print(a, "\n[[autostart]]\ncmd = \"{s}\"\n", .{cmd});
        try replaceFile(self.io, a, try self.configPath(a), text.items);
    }
};

/// A fresh state directory means a first session, whose welcome would cover
/// the preview (and hold the Control Center, so Settings would not open):
/// mark it as seen, as `control_center/welcome.zig` does once shown.
fn skipWelcome(io: Io, a: A, root: []const u8) !void {
    const marker = try std.fs.path.join(a, &.{ root, "state/rediwm", welcome_marker });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "" });
}

/// The file `control_center/welcome.zig` looks for in rediwm's state directory.
const welcome_marker = "welcome-shown";

/// Writes `path` through a temporary file and a rename, so readers never see
/// half a file and the watcher sees one `moved_to`.
fn replaceFile(io: Io, a: A, path: []const u8, data: []const u8) !void {
    const temporary = try std.fmt.allocPrint(a, "{s}.new", .{path});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = temporary, .data = data });
    try Io.Dir.rename(Io.Dir.cwd(), temporary, Io.Dir.cwd(), path, io);
}

test "the sandbox's files: the draft pack, then a config naming it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "config/rediwm");
    try tmp.dir.createDirPath(io, "data/rediwm/themes/" ++ pack_id);
    var session: Session = .{ .gpa = std.testing.allocator, .io = io, .dir = try a.dupe(u8, root) };
    const text = "[meta]\nformat = 1\nid = \"editor-draft\"\nname = \"Draft\"\n[theme]\nrelief_depth = 2\n";
    // Not running: update does nothing.
    try session.update(text);
    try session.writeTheme(a, text);
    try session.writeConfig(a);
    try tmp.dir.createDirPath(io, "state/rediwm");
    try skipWelcome(io, a, root);
    _ = try tmp.dir.statFile(io, "state/rediwm/" ++ welcome_marker, .{});
    const config = try tmp.dir.readFileAlloc(io, "config/rediwm/config.toml", a, .limited(4096));
    try std.testing.expect(std.mem.indexOf(u8, config, "base = \"editor-draft\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, config, "cmd = \"rediwm-widget-factory\"") != null);
    // The config reads back with the draft pack found in the private data dir.
    const data = try std.fmt.allocPrintSentinel(a, "XDG_DATA_HOME={s}/data", .{root}, 0);
    const entries = [_:null]?[*:0]const u8{data.ptr};
    const env: std.process.Environ = .{ .block = .{ .slice = &entries } };
    const pack = (try @import("config").theme_pack.find(a, io, env, try session.configPath(a), pack_id)).?;
    try std.testing.expectEqual(@as(f32, 2), pack.tokens.relief_depth);
}
