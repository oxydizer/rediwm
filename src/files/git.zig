//! Read-only Git snapshots, produced exclusively by the directory worker.
//!
//! A folder's .git comes with the folder: an archive or a USB stick can carry
//! a .git/config whose filter drivers `git status` runs while it compares
//! files. Files never runs a repository's own programs. Such a repository is
//! shown as a plain folder; every other is queried with fsmonitor, hooks,
//! submodule recursion and every transport (lazy fetches included) disabled.
const std = @import("std");
const tr = @import("i18n").tr;
const c = @import("c_gfx");
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.git);

/// Prepended to every Git command Files runs.
pub const safe_options = [_][]const u8{ "git", "--no-optional-locks", "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null" };

pub const Status = enum {
    clean,
    modified,
    added,
    deleted,
    renamed,
    conflict,
    untracked,

    pub fn label(self: Status) []const u8 {
        return switch (self) {
            .clean => "—",
            .modified => "M",
            .added => "A",
            .deleted => "D",
            .renamed => "R",
            .conflict => "U",
            .untracked => "?",
        };
    }
};
pub const LineCounts = struct {
    added: u64 = 0,
    removed: u64 = 0,

    pub fn merge(first: ?LineCounts, second: ?LineCounts) ?LineCounts {
        const left = first orelse return second;
        const right = second orelse return first;
        return .{ .added = left.added +| right.added, .removed = left.removed +| right.removed };
    }
};
pub const Change = struct {
    path: []const u8,
    status: Status,
    lines: ?LineCounts = null,
    /// A rename's old path: committing the rename takes both.
    orig: ?[]const u8 = null,
};
pub const Repository = struct {
    root: []const u8 = "",
    directory: []const u8 = "",
    branch: []const u8 = "",
    /// Local branches, alphabetical. Excludes a detached or unborn HEAD.
    branches: []const []const u8 = &.{},
    oid: []const u8 = "",
    ahead: u64 = 0,
    behind: u64 = 0,
    upstream: bool = false,
    changes: []Change = &.{},
    watch_paths: []const []const u8 = &.{},

    statuses: std.StringHashMapUnmanaged(Status) = .empty,
    line_counts: std.StringHashMapUnmanaged(LineCounts) = .empty,

    pub fn index(self: *Repository, mem: Allocator) !void {
        self.statuses.clearRetainingCapacity();
        self.line_counts.clearRetainingCapacity();
        const prefix = if (self.directory.len > self.root.len) self.directory[self.root.len + 1 ..] else "";
        for (self.changes) |change| {
            var path = change.path;
            if (prefix.len > 0) {
                if (!std.mem.startsWith(u8, path, prefix) or path.len <= prefix.len or path[prefix.len] != '/') continue;
                path = path[prefix.len + 1 ..];
            }
            const name = std.mem.sliceTo(path, '/');
            if (change.lines) |delta| {
                const counts = try self.line_counts.getOrPut(mem, name);
                counts.value_ptr.* = if (counts.found_existing) LineCounts.merge(counts.value_ptr.*, delta).? else delta;
            }
            const entry = try self.statuses.getOrPut(mem, name);
            if (!entry.found_existing) {
                entry.value_ptr.* = change.status;
            } else if (entry.value_ptr.* == .conflict or change.status == .conflict) {
                entry.value_ptr.* = .conflict;
            } else if (entry.value_ptr.* != change.status) {
                entry.value_ptr.* = .modified;
            }
        }
    }

    pub fn status(self: Repository, name: []const u8) Status {
        return self.statuses.get(name) orelse .clean;
    }

    pub fn lines(self: Repository, name: []const u8) ?LineCounts {
        return self.line_counts.get(name);
    }
};

/// Numstat -z keeps tabs/newlines in names and gives renamed files two paths.
/// Counts compare HEAD with the working tree, including staged changes once.
pub fn applyNumstat(repo: *Repository, mem: Allocator, bytes: []const u8) !void {
    var counts: std.StringHashMapUnmanaged(LineCounts) = .empty;
    defer counts.deinit(mem);
    var records = std.mem.splitScalar(u8, bytes, 0);
    while (records.next()) |record| {
        if (record.len == 0) continue;
        const first = std.mem.indexOfScalar(u8, record, '\t') orelse return error.InvalidNumstat;
        const second = std.mem.indexOfScalarPos(u8, record, first + 1, '\t') orelse return error.InvalidNumstat;
        var path = record[second + 1 ..];
        if (path.len == 0) {
            _ = records.next() orelse return error.InvalidNumstat;
            path = records.next() orelse return error.InvalidNumstat;
        }
        // Binary files have '-' for both counts, rather than line numbers.
        if (std.mem.eql(u8, record[0..first], "-")) continue;
        try counts.put(mem, path, .{
            .added = try std.fmt.parseInt(u64, record[0..first], 10),
            .removed = try std.fmt.parseInt(u64, record[first + 1 .. second], 10),
        });
    }
    for (repo.changes) |*change| {
        if (change.status != .untracked) change.lines = counts.get(change.path);
    }
}

/// New text files count as additions. Stream regular files only, with a
/// bounded read; a FIFO, symlink or large/binary file has no line count.
/// What counting untracked files' lines may read in one scan: past it the
/// rest get no count (their status still shows). A folder of build output or
/// dependencies nobody ignored must not cost a read of every byte.
pub const untracked_budget = struct {
    pub const files: usize = 2000;
    pub const bytes: u64 = 64 * 1024 * 1024;
};

fn countUntracked(mem: Allocator, root: []const u8, changes: []Change) void {
    var files: usize = 0;
    var bytes: u64 = 0;
    for (changes) |*change| {
        if (change.status != .untracked) continue;
        if (files >= untracked_budget.files or bytes >= untracked_budget.bytes) return;
        files += 1;
        change.lines = untrackedLines(mem, root, change.path, untracked_budget.bytes - bytes, &bytes);
    }
}

fn untrackedLines(mem: Allocator, root: []const u8, path: []const u8, allowance: u64, read: *u64) ?LineCounts {
    const full = std.fmt.allocPrintSentinel(mem, "{s}/{s}", .{ root, path }, 0) catch return null;
    defer mem.free(full);
    const fd = c.open(full, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var stat: c.struct_stat = undefined;
    const limit: usize = @intCast(@min(16 * 1024 * 1024, allowance));
    if (c.fstat(fd, &stat) != 0 or stat.st_mode & c.S_IFMT != c.S_IFREG or stat.st_size > limit) return null;
    var buf: [16 * 1024]u8 = undefined;
    var total: usize = 0;
    var added: u64 = 0;
    var last: u8 = '\n';
    while (true) {
        const got = c.read(fd, &buf, buf.len);
        if (got < 0) return null;
        if (got == 0) break;
        const bytes = buf[0..@intCast(got)];
        total += bytes.len;
        read.* += bytes.len;
        if (total > limit or std.mem.indexOfScalar(u8, bytes, 0) != null) return null;
        added += std.mem.count(u8, bytes, "\n");
        last = bytes[bytes.len - 1];
    }
    if (last != '\n') added += 1;
    return .{ .added = added };
}

/// Bounds on a scan: a deadline for the whole of it, so a slow repository
/// costs one budget rather than a timeout per process, and a check the scan
/// asks between processes so leaving a folder stops it (`worker_git.zig`).
pub const Limits = struct {
    /// Milliseconds on the monotonic clock (`nowMs`); none by default.
    deadline_ms: ?i64 = null,
    context: ?*anyopaque = null,
    cancelled: ?*const fn (context: *anyopaque) bool = null,

    /// No process may run longer than this, budget or not.
    const per_process_ms: i64 = 5000;

    fn check(self: *const Limits) !i64 {
        if (self.cancelled) |cancelled| if (cancelled(self.context.?)) return error.Cancelled;
        const deadline = self.deadline_ms orelse return per_process_ms;
        const left = deadline - nowMs();
        if (left <= 0) return error.TimedOut;
        return @min(left, per_process_ms);
    }
};

pub const nowMs = @import("platform").clock.monotonicMs;

fn command(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: []const u8, args: []const []const u8) ![]const u8 {
    return commandWithin(mem, io, env, dir, args, &.{});
}

fn commandWithin(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: []const u8, args: []const []const u8, limits: *const Limits) ![]const u8 {
    const budget_ms = try limits.check();
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(mem);
    try argv.appendSlice(mem, &safe_options);
    try argv.appendSlice(mem, &.{ "-C", dir });
    try argv.appendSlice(mem, args);
    const result = std.process.run(mem, io, .{
        .argv = argv.items,
        .environ_map = env,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(budget_ms), .clock = .awake } },
    }) catch |err| return switch (err) {
        error.Timeout => error.TimedOut,
        error.FileNotFound => error.GitMissing,
        else => err,
    };
    defer mem.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        mem.free(result.stdout);
        // Git refuses a repository owned by someone else (`safe.directory`).
        if (std.mem.indexOf(u8, result.stderr, "dubious ownership") != null) return error.DubiousOwnership;
        log.info("git {s} failed in {s}: {s}", .{ args[0], dir, firstLine(result.stderr) });
        return error.GitUnavailable;
    }
    return result.stdout;
}

/// Git's first non-hint line of complaint, for the log.
fn firstLine(stderr: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line_value| {
        const text = std.mem.trim(u8, line_value, " \t\r");
        if (text.len > 0 and !std.mem.startsWith(u8, text, "hint:")) return text;
    }
    return "(no message)";
}

fn line(bytes: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, bytes, "\n")) bytes[0 .. bytes.len - 1] else bytes;
}

/// A file browser follows its location, even if launched from a Git hook.
/// It never reaches a remote, not even for objects a partial clone lacks
/// (a repository's own config could name the command that fetches them),
/// and never prompts.
pub fn cleanEnv(mem: Allocator, environ: std.process.Environ) !std.process.Environ.Map {
    var env = try environ.createMap(mem);
    errdefer env.deinit();
    var i: usize = 0;
    while (i < env.count()) {
        const key = env.keys()[i];
        if (std.mem.startsWith(u8, key, "GIT_")) {
            _ = env.swapRemove(key);
        } else i += 1;
    }
    try env.put("GIT_ALLOW_PROTOCOL", "none");
    try env.put("GIT_NO_LAZY_FETCH", "1");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    return env;
}

/// Configuration naming a program Git (or Git LFS, itself a filter) would run
/// while Files compares or checks out files.
fn runsProgram(key: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(key, "filter.")) {
        const variable = key[(std.mem.lastIndexOfScalar(u8, key, '.') orelse return false) + 1 ..];
        for ([_][]const u8{ "clean", "smudge", "process" }) |name| {
            if (std.ascii.eqlIgnoreCase(variable, name)) return true;
        }
        return false;
    }
    return std.ascii.startsWithIgnoreCase(key, "lfs.extension.") or
        std.ascii.startsWithIgnoreCase(key, "lfs.customtransfer.") or
        std.ascii.eqlIgnoreCase(key, "lfs.standalonetransferagent");
}

/// Whether the repository at `dir` may be queried: none of its own
/// configuration (.git/config, worktree config, and what they include) names
/// a program. The user's and the system's configuration are trusted. Fails
/// closed when Git cannot list the configuration.
pub fn trustedRepository(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: []const u8) bool {
    return trustedWithin(mem, io, env, dir, &.{}) catch false;
}

/// False only when the repository's own configuration names a program;
/// failing to read the configuration is an error, so the caller can say why.
fn trustedWithin(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: []const u8, limits: *const Limits) !bool {
    const listing = try commandWithin(mem, io, env, dir, &.{ "config", "--list", "--show-scope", "--name-only", "-z" }, limits);
    defer mem.free(listing);
    // NUL-separated scope/key pairs.
    var fields = std.mem.splitScalar(u8, listing, 0);
    while (fields.next()) |scope| {
        const key = fields.next() orelse break;
        const repository_owned = !(std.mem.eql(u8, scope, "system") or std.mem.eql(u8, scope, "global") or std.mem.eql(u8, scope, "command"));
        if (repository_owned and runsProgram(key)) {
            log.info("not showing Git status for {s}: its {s} configuration sets {s}", .{ dir, scope, key });
            return false;
        }
    }
    return true;
}

pub const max_branches = 200;

fn listBranches(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: []const u8, limits: *const Limits) ![]const []const u8 {
    const bytes = commandWithin(mem, io, env, dir, &.{ "for-each-ref", "--sort=refname", "--format=%(refname:short)", "refs/heads" }, limits) catch |err| switch (err) {
        error.Cancelled, error.TimedOut => return err,
        else => return &.{},
    };
    var list: std.ArrayList([]const u8) = .empty;
    var names = std.mem.splitScalar(u8, bytes, '\n');
    while (names.next()) |name| {
        if (name.len == 0) continue;
        if (list.items.len >= max_branches) break;
        list.append(mem, name) catch break;
    }
    return list.toOwnedSlice(mem) catch &.{};
}

/// What a folder is to Git. `unavailable` is a folder inside a repository
/// that Files cannot or will not query (its configuration runs programs, Git
/// is missing or failed, the owner is not trusted): it is never mistaken for
/// an ordinary folder, so nothing offers to create a repository inside it.
pub const Found = union(enum) {
    none,
    repository: Repository,
    unavailable: Unavailable,
};

/// Why a repository's state is not shown. The Git card says it in a line,
/// and in a sentence with what to do when that line is clicked.
pub const Unavailable = enum {
    /// Its own configuration names a program (a filter, Git LFS).
    untrusted,
    /// Owned by another user; Git refuses it (`safe.directory`).
    ownership,
    /// No `git` on PATH.
    missing_git,
    /// The scan ran out of its time budget.
    slow,
    /// More output than Files reads.
    too_large,
    /// Git failed some other way.
    failed,

    pub fn short(self: Unavailable) []const u8 {
        return switch (self) {
            .untrusted => tr("Runs its own programs"),
            .ownership => tr("Owned by another user"),
            .missing_git => tr("Git is not installed"),
            .slow => tr("Too slow to read"),
            .too_large => tr("Too many changes"),
            .failed => tr("Git could not read it"),
        };
    }

    pub fn explanation(self: Unavailable) []const u8 {
        return switch (self) {
            .untrusted => tr("Git status is not shown: this repository's own settings run programs. Use Git in a terminal."),
            .ownership => tr("Git status is not shown: the repository belongs to another user. Add it to safe.directory to trust it."),
            .missing_git => tr("Git status is not shown: install Git to see it."),
            .slow => tr("Git status is not shown: Git took too long. It is tried again when the folder changes."),
            .too_large => tr("Git status is not shown: the repository has more changes than Files can list."),
            .failed => tr("Git status is not shown: Git could not read this repository."),
        };
    }
};

/// The folder's repository state. Always `none` when Files is built without
/// Git integration.
pub fn detect(mem: Allocator, io: std.Io, environ: std.process.Environ, dir: []const u8) Found {
    return detectWithin(mem, io, environ, dir, &.{}) catch .{ .unavailable = .failed };
}

/// `detect` within `limits`: error.Cancelled when the scan is no longer
/// wanted. Running out of time is `unavailable`, never `none`.
pub fn detectWithin(mem: Allocator, io: std.Io, environ: std.process.Environ, dir: []const u8, limits: *const Limits) error{Cancelled}!Found {
    if (!@import("install_paths").git_integration) return .none;
    return scan(mem, io, environ, dir, limits) catch |err| switch (err) {
        error.Cancelled => error.Cancelled,
        error.TimedOut => .{ .unavailable = .slow },
        error.GitMissing => .{ .unavailable = .missing_git },
        error.DubiousOwnership => .{ .unavailable = .ownership },
        error.StreamTooLong => .{ .unavailable = .too_large },
        else => .{ .unavailable = .failed },
    };
}

/// Check for the metadata layout of a Git directory without running Git.
/// Linked worktree Git directories store their objects in the common directory.
fn validGitDir(mem: Allocator, directory: []const u8) !bool {
    const head = try std.fmt.allocPrintSentinel(mem, "{s}/HEAD", .{directory}, 0);
    defer mem.free(head);
    var info: c.struct_stat = undefined;
    if (c.stat(head, &info) != 0 or info.st_mode & c.S_IFMT != c.S_IFREG or info.st_size == 0) return false;

    const objects = try std.fmt.allocPrintSentinel(mem, "{s}/objects", .{directory}, 0);
    defer mem.free(objects);
    if (c.stat(objects, &info) == 0 and info.st_mode & c.S_IFMT == c.S_IFDIR) return true;

    const common = try std.fmt.allocPrintSentinel(mem, "{s}/commondir", .{directory}, 0);
    defer mem.free(common);
    return c.stat(common, &info) == 0 and info.st_mode & c.S_IFMT == c.S_IFREG and info.st_size > 0;
}

/// A worktree or submodule .git file contains "gitdir: <path>".
/// Only a small regular file pointing to a plausible Git directory qualifies.
fn validGitFile(mem: Allocator, marker: [:0]const u8, ancestor: []const u8) !bool {
    const fd = c.open(marker, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (fd < 0) return false;
    defer _ = c.close(fd);

    var info: c.struct_stat = undefined;
    if (c.fstat(fd, &info) != 0 or info.st_mode & c.S_IFMT != c.S_IFREG or info.st_size <= 0 or info.st_size > 4096) return false;

    var bytes: [4096]u8 = undefined;
    const size: usize = @intCast(info.st_size);
    var count: usize = 0;
    while (count < size) {
        const n = c.read(fd, bytes[count..size].ptr, size - count);
        if (n <= 0) return false;
        count += @intCast(n);
    }

    const prefix = "gitdir: ";
    if (!std.mem.startsWith(u8, bytes[0..size], prefix)) return false;
    const target = std.mem.trimEnd(u8, bytes[prefix.len..size], "\r\n");
    if (target.len == 0 or std.mem.indexOfAny(u8, target, "\r\n\x00") != null) return false;
    const resolved = try std.fs.path.resolve(mem, &.{ ancestor, target });
    defer mem.free(resolved);
    return validGitDir(mem, resolved);
}

/// Find the nearest valid .git marker without executing Git. An empty .git
/// directory (including one in /tmp) must not mark every child as a repository.
/// Stop at filesystem boundaries, as Git discovery does by default.
pub fn markerRoot(mem: Allocator, directory: []const u8) !?[]const u8 {
    var ancestor: []const u8 = directory;
    var device: ?@TypeOf(@as(c.struct_stat, undefined).st_dev) = null;
    while (true) {
        const path = try mem.dupeSentinel(u8, ancestor, 0);
        defer mem.free(path);
        var info: c.struct_stat = undefined;
        if (c.stat(path, &info) != 0) return null;
        if (device) |initial| {
            if (info.st_dev != initial) return null;
        } else {
            device = info.st_dev;
        }

        const marker = try std.fmt.allocPrintSentinel(mem, "{s}/.git", .{ancestor}, 0);
        defer mem.free(marker);
        if (c.lstat(marker, &info) == 0) {
            const kind = info.st_mode & c.S_IFMT;
            if (kind == c.S_IFDIR and try validGitDir(mem, marker)) return ancestor;
            if (kind == c.S_IFREG and try validGitFile(mem, marker, ancestor)) return ancestor;
        }
        ancestor = std.fs.path.dirname(ancestor) orelse return null;
    }
}

fn scan(mem: Allocator, io: std.Io, environ: std.process.Environ, dir: []const u8, limits: *const Limits) !Found {
    var canonical: [std.fs.max_path_bytes]u8 = undefined;
    const zdir = try mem.dupeSentinel(u8, dir, 0);
    defer mem.free(zdir);
    if (c.realpath(zdir, &canonical) == null) return .none;
    const directory = try mem.dupe(u8, std.mem.sliceTo(&canonical, 0));
    if (!try insideRepository(mem, directory)) return .none;
    var env = try cleanEnv(mem, environ);
    defer env.deinit();
    if (!try trustedWithin(mem, io, &env, directory, limits)) return .{ .unavailable = .untrusted };
    const root = line(try commandWithin(mem, io, &env, directory, &.{ "rev-parse", "--show-toplevel" }, limits));
    // A submodule's status runs under the submodule's own configuration.
    const bytes = try commandWithin(mem, io, &env, directory, &.{ "status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--ignore-submodules=all", "--", "." }, limits);
    var repo = try parse(mem, bytes);
    repo.root = root;
    repo.branches = try listBranches(mem, io, &env, directory, limits);
    repo.directory = directory;
    if (repo.changes.len > 0) {
        // An unborn branch has no HEAD. Hashing the empty tree without -w is
        // read-only and works with either SHA-1 or SHA-256 repositories.
        const base = if (std.mem.eql(u8, repo.oid, "(initial)"))
            line(commandWithin(mem, io, &env, root, &.{ "hash-object", "-t", "tree", "--stdin" }, limits) catch "")
        else
            "HEAD";
        if (base.len > 0) {
            const stats = commandWithin(mem, io, &env, root, &.{ "diff", "--numstat", "-z", "--no-ext-diff", "--no-textconv", "--ignore-submodules=all", "--find-renames", base, "--", directory }, limits) catch "";
            try applyNumstat(&repo, mem, stats);
        }
        countUntracked(mem, root, repo.changes);
    }
    try repo.index(mem);
    const git_dir = line(try commandWithin(mem, io, &env, root, &.{ "rev-parse", "--absolute-git-dir" }, limits));
    const common = line(try commandWithin(mem, io, &env, root, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" }, limits));
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.appendSlice(mem, &.{ git_dir, common });
    // Watch both parent directories (atomic ref replacement) and refs/heads
    // (new branches). Linked worktrees have separate HEAD and shared refs.
    const heads = try std.fmt.allocPrint(mem, "{s}/refs/heads", .{common});
    try paths.append(mem, heads);
    if (!std.mem.eql(u8, repo.branch, "(detached)")) {
        const ref = try std.fmt.allocPrint(mem, "{s}/{s}", .{ heads, repo.branch });
        try paths.append(mem, std.fs.path.dirname(ref).?);
    }
    repo.watch_paths = try paths.toOwnedSlice(mem);
    return .{ .repository = repo };
}

/// Whether `directory` (canonical) or a folder above it holds a `.git`.
/// Avoids spawning Git for ordinary folders. This also recognizes worktree
/// and submodule .git files; Git itself resolves their metadata location.
pub fn insideRepository(mem: Allocator, directory: []const u8) !bool {
    return (try markerRoot(mem, directory)) != null;
}

/// Porcelain v2's NUL records preserve spaces, newlines and non-UTF8 names.
/// Rename/copy records carry a second path which must never become a row.
pub fn parse(mem: Allocator, bytes: []const u8) !Repository {
    var repo: Repository = .{};
    var changes: std.ArrayList(Change) = .empty;
    var records = std.mem.splitScalar(u8, bytes, 0);
    while (records.next()) |record| {
        if (std.mem.startsWith(u8, record, "# branch.head ")) {
            repo.branch = record[14..];
        } else if (std.mem.startsWith(u8, record, "# branch.oid ")) {
            repo.oid = record[13..];
        } else if (std.mem.startsWith(u8, record, "# branch.upstream ")) {
            repo.upstream = true;
        } else if (std.mem.startsWith(u8, record, "# branch.ab ")) {
            var counts = std.mem.tokenizeScalar(u8, record[12..], ' ');
            repo.ahead = std.fmt.parseInt(u64, std.mem.trimStart(u8, counts.next() orelse "", "+"), 10) catch 0;
            repo.behind = std.fmt.parseInt(u64, std.mem.trimStart(u8, counts.next() orelse "", "-"), 10) catch 0;
        } else if (record.len >= 3 and record[0] == '?') {
            try changes.append(mem, .{ .path = std.mem.trimEnd(u8, record[2..], "/"), .status = .untracked });
        } else if (record.len >= 4 and (record[0] == '1' or record[0] == '2' or record[0] == 'u')) {
            const fields: usize = if (record[0] == '1') 8 else if (record[0] == '2') 9 else 10;
            var offset: usize = 0;
            for (0..fields) |_| {
                offset = (std.mem.indexOfScalarPos(u8, record, offset, ' ') orelse return error.InvalidStatus) + 1;
            }
            const status_codes = record[2..4];
            const status: Status = if (record[0] == 'u') .conflict else if (std.mem.indexOfScalar(u8, status_codes, 'D') != null) .deleted else if (std.mem.indexOfScalar(u8, status_codes, 'R') != null) .renamed else if (std.mem.indexOfScalar(u8, status_codes, 'A') != null or std.mem.indexOfScalar(u8, status_codes, 'C') != null) .added else .modified;
            const orig = if (record[0] == '2') records.next() else null;
            try changes.append(mem, .{ .path = record[offset..], .status = status, .orig = orig });
        }
    }
    repo.changes = try changes.toOwnedSlice(mem);
    return repo;
}
