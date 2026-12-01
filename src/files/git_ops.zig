//! Git operations Files performs: creating a repository, creating and
//! switching branches, and committing selected files. They run on an I/O
//! service worker (`io_requests.zig`), never on a window's thread. The
//! build option gates the UI that sends them (`git.detect`), not these.
//!
//! Same rules as `git.zig`: `safe_options` and `cleanEnv` on every command,
//! and a repository whose own configuration names programs is refused. No
//! hooks run (`core.hooksPath=/dev/null`) and nothing is signed: commits are
//! made with plumbing (`commit-tree --no-gpg-sign`).
//!
//! Committing selected files never touches unrelated work. The commit is
//! built in a temporary index, from HEAD plus the working-tree state of the
//! selected paths; HEAD moves by compare-and-swap, so a commit made
//! meanwhile by anything else is never overwritten; only then do the
//! selected paths' entries in the real index follow the new commit. Every
//! other staged change stays staged and uncommitted. A failure before HEAD
//! moves leaves the repository as it was (an unreferenced object at most).

const std = @import("std");
const tr = @import("i18n").tr;
const c = @import("c.zig").api;
const git = @import("git.zig");
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.git);

/// The result of an operation, with a message to show. Fixed size: it
/// crosses threads inside a reply without owning memory.
pub const Outcome = struct {
    ok: bool = false,
    /// A branch switch that would carry this many changed files along: not
    /// done, ask first (`switchBranch` with `confirmed`).
    needs_confirmation: usize = 0,
    /// The new commit's abbreviated id, after a commit.
    oid_buf: [16]u8 = undefined,
    oid_len: usize = 0,
    message_buf: [200]u8 = undefined,
    message_len: usize = 0,

    pub fn message(self: *const Outcome) []const u8 {
        return self.message_buf[0..self.message_len];
    }
    pub fn oid(self: *const Outcome) []const u8 {
        return self.oid_buf[0..self.oid_len];
    }

    fn failed(text: []const u8) Outcome {
        var out: Outcome = .{};
        out.setMessage(text);
        return out;
    }
    fn setMessage(self: *Outcome, text: []const u8) void {
        // Cut on a UTF-8 boundary.
        var n = @min(text.len, self.message_buf.len);
        while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(self.message_buf[0..n], text[0..n]);
        self.message_len = n;
    }
};

/// Longest commit message accepted.
pub const max_message = 64 * 1024;
/// Most paths one commit takes from a selection.
pub const max_paths = 10_000;

const Output = struct {
    ok: bool,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: Output, mem: Allocator) void {
        mem.free(self.stdout);
        mem.free(self.stderr);
    }

    /// Git's first line of complaint, without "fatal:"/"error:".
    fn complaint(self: Output) ?[]const u8 {
        var lines = std.mem.splitScalar(u8, self.stderr, '\n');
        while (lines.next()) |l| {
            var text = std.mem.trim(u8, l, " \t\r");
            if (text.len == 0 or std.mem.startsWith(u8, text, "hint:")) continue;
            for ([_][]const u8{ "fatal:", "error:" }) |prefix| {
                if (std.mem.startsWith(u8, text, prefix)) text = std.mem.trimStart(u8, text[prefix.len..], " ");
            }
            return text;
        }
        return null;
    }
};

fn run(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: []const u8, args: []const []const u8, seconds: i64) !Output {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(mem);
    try argv.appendSlice(mem, &git.safe_options);
    try argv.appendSlice(mem, &.{ "-C", dir });
    try argv.appendSlice(mem, args);
    const result = try std.process.run(mem, io, .{
        .argv = argv.items,
        .environ_map = env,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } },
    });
    return .{ .ok = result.term == .exited and result.term.exited == 0, .stdout = result.stdout, .stderr = result.stderr };
}

fn trimmed(bytes: []const u8) []const u8 {
    return std.mem.trimEnd(u8, bytes, "\n");
}

/// Sets up the environment and checks the repository may be used.
fn prepare(mem: Allocator, io: std.Io, environ: std.process.Environ, dir: []const u8) !std.process.Environ.Map {
    var env = try git.cleanEnv(mem, environ);
    errdefer env.deinit();
    // Paths are paths, never patterns.
    try env.put("GIT_LITERAL_PATHSPECS", "1");
    if (!git.trustedRepository(mem, io, &env, dir)) return error.Untrusted;
    return env;
}

fn prepareFailure(err: anyerror) Outcome {
    return Outcome.failed(switch (err) {
        error.Untrusted => tr("This repository runs its own programs; use a terminal for it"),
        error.OutOfMemory => tr("Out of memory"),
        else => tr("Could not run git"),
    });
}

/// `git init` in `dir`: no commit, no remote. Refused inside a repository
/// (a nested one is almost never meant) and in a folder that may not be
/// written.
pub fn init(mem: Allocator, io: std.Io, environ: std.process.Environ, dir: []const u8) Outcome {
    var canonical: [std.fs.max_path_bytes]u8 = undefined;
    const zdir = mem.dupeSentinel(u8, dir, 0) catch return Outcome.failed(tr("Out of memory"));
    defer mem.free(zdir);
    if (c.realpath(zdir, &canonical) == null) return Outcome.failed(tr("The folder is unavailable"));
    const real = std.mem.sliceTo(&canonical, 0);
    if (git.insideRepository(mem, real) catch true) return Outcome.failed(tr("This folder is already in a Git repository"));
    if (c.access(zdir, c.W_OK | c.X_OK) != 0) return Outcome.failed(tr("Permission denied"));
    var env = git.cleanEnv(mem, environ) catch return Outcome.failed(tr("Out of memory"));
    defer env.deinit();
    const out = run(mem, io, &env, real, &.{ "init", "--quiet" }, 30) catch return Outcome.failed(tr("Could not run git"));
    defer out.deinit(mem);
    if (!out.ok) return Outcome.failed(out.complaint() orelse tr("git init failed"));
    return .{ .ok = true };
}

/// Whether `name` is a valid new branch name, by Git's own rules.
fn validBranchName(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8, name: []const u8) bool {
    if (name.len == 0 or name[0] == '-') return false;
    const out = run(mem, io, env, root, &.{ "check-ref-format", "--branch", name }, 5) catch return false;
    defer out.deinit(mem);
    return out.ok;
}

fn branchExists(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8, name: []const u8) bool {
    const ref = std.fmt.allocPrint(mem, "refs/heads/{s}", .{name}) catch return false;
    defer mem.free(ref);
    const out = run(mem, io, env, root, &.{ "show-ref", "--verify", "--quiet", ref }, 5) catch return false;
    defer out.deinit(mem);
    return out.ok;
}

/// Tracked files with changes, staged or not: what a branch switch would
/// carry along.
fn changedTracked(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8) !usize {
    const out = try run(mem, io, env, root, &.{ "status", "--porcelain=v2", "-z", "--untracked-files=no", "--ignore-submodules=all" }, 10);
    defer out.deinit(mem);
    if (!out.ok) return error.GitFailed;
    var count: usize = 0;
    var records = std.mem.splitScalar(u8, out.stdout, 0);
    while (records.next()) |record| {
        if (record.len == 0) continue;
        switch (record[0]) {
            '1', 'u' => count += 1,
            '2' => {
                count += 1;
                _ = records.next();
            },
            else => {},
        }
    }
    return count;
}

/// Creates branch `name` from HEAD and switches to it. Local changes come
/// along, as with `git switch -c`.
pub fn createBranch(mem: Allocator, io: std.Io, environ: std.process.Environ, root: []const u8, name: []const u8) Outcome {
    var env = prepare(mem, io, environ, root) catch |err| return prepareFailure(err);
    defer env.deinit();
    if (!validBranchName(mem, io, &env, root, name)) return Outcome.failed(tr("Invalid branch name"));
    if (branchExists(mem, io, &env, root, name)) return Outcome.failed(tr("A branch with that name already exists"));
    return doSwitch(mem, io, &env, root, name, true);
}

/// Switches to branch `name`. Unless `confirmed`, a working tree with
/// changed tracked files is not switched: the outcome asks first with
/// `needs_confirmation` (they would come along to the other branch). Git
/// itself still refuses a switch that would overwrite them.
pub fn switchBranch(mem: Allocator, io: std.Io, environ: std.process.Environ, root: []const u8, name: []const u8, confirmed: bool) Outcome {
    var env = prepare(mem, io, environ, root) catch |err| return prepareFailure(err);
    defer env.deinit();
    if (name.len == 0 or name[0] == '-' or !branchExists(mem, io, &env, root, name)) return Outcome.failed(tr("That branch no longer exists"));
    if (!confirmed) {
        const changed = changedTracked(mem, io, &env, root) catch return Outcome.failed(tr("Could not read the repository status"));
        if (changed > 0) return .{ .needs_confirmation = changed };
    }
    return doSwitch(mem, io, &env, root, name, false);
}

fn doSwitch(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8, name: []const u8, create: bool) Outcome {
    const args: []const []const u8 = if (create)
        &.{ "switch", "--no-recurse-submodules", "--quiet", "-c", name }
    else
        &.{ "switch", "--no-recurse-submodules", "--quiet", name };
    // A checkout can rewrite many files: do not kill it half way.
    const out = run(mem, io, env, root, args, 120) catch return Outcome.failed(tr("Could not run git"));
    defer out.deinit(mem);
    if (!out.ok) return Outcome.failed(out.complaint() orelse tr("git switch failed"));
    return .{ .ok = true };
}

/// The message as Git would store it: trailing whitespace off each line,
/// blank lines at the start and end dropped, one final newline. Null when
/// nothing is left.
pub fn cleanMessage(mem: Allocator, text: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(mem);
    var pending_blank: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, " \t\r");
        if (l.len == 0) {
            if (out.items.len > 0) pending_blank += 1;
            continue;
        }
        // Runs of blank lines inside become one, as `git commit` does.
        if (pending_blank > 0) try out.append(mem, '\n');
        pending_blank = 0;
        try out.appendSlice(mem, l);
        try out.append(mem, '\n');
    }
    if (out.items.len == 0) {
        out.deinit(mem);
        return null;
    }
    return try out.toOwnedSlice(mem);
}

/// Commits the working-tree state of `paths` (relative to `root`; a
/// rename's old path included) and nothing else. See the file comment.
pub fn commitSelected(mem: Allocator, io: std.Io, environ: std.process.Environ, root: []const u8, paths: []const []const u8, message_text: []const u8) Outcome {
    if (paths.len == 0) return Outcome.failed(tr("No files selected"));
    if (paths.len > max_paths) return Outcome.failed(tr("Too many files selected"));
    for (paths) |path| {
        if (path.len == 0 or path[0] == '/' or std.mem.indexOfScalar(u8, path, 0) != null) return Outcome.failed(tr("A selected file is outside the repository"));
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".git")) return Outcome.failed(tr("A selected file is outside the repository"));
    }
    if (message_text.len > max_message) return Outcome.failed(tr("The commit message is too long"));
    const message_clean = (cleanMessage(mem, message_text) catch return Outcome.failed(tr("Out of memory"))) orelse
        return Outcome.failed(tr("Write a commit message"));
    defer mem.free(message_clean);

    var env = prepare(mem, io, environ, root) catch |err| return prepareFailure(err);
    defer env.deinit();

    // Where HEAD is now; empty on an unborn branch.
    const head = run(mem, io, &env, root, &.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" }, 5) catch return Outcome.failed(tr("Could not run git"));
    defer head.deinit(mem);
    const old = if (head.ok) trimmed(head.stdout) else "";

    // A private temporary index.
    const dir_template = std.fmt.allocPrintSentinel(mem, "{s}/rediwm-files-commit-XXXXXX", .{tempRoot()}, 0) catch return Outcome.failed(tr("Out of memory"));
    defer mem.free(dir_template);
    const temp_dir = c.mkdtemp(dir_template.ptr) orelse return Outcome.failed(tr("Could not create a temporary index"));
    const temp = std.mem.span(temp_dir);
    defer removeTemp(mem, temp);
    const index_path = std.fmt.allocPrint(mem, "{s}/index", .{temp}) catch return Outcome.failed(tr("Out of memory"));
    defer mem.free(index_path);

    var temp_env = git.cleanEnv(mem, environ) catch return Outcome.failed(tr("Out of memory"));
    defer temp_env.deinit();
    temp_env.put("GIT_LITERAL_PATHSPECS", "1") catch return Outcome.failed(tr("Out of memory"));
    temp_env.put("GIT_INDEX_FILE", index_path) catch return Outcome.failed(tr("Out of memory"));

    {
        const read = run(mem, io, &temp_env, root, if (old.len > 0) &.{ "read-tree", old } else &.{ "read-tree", "--empty" }, 30) catch return Outcome.failed(tr("Could not run git"));
        defer read.deinit(mem);
        if (!read.ok) return Outcome.failed(read.complaint() orelse tr("Could not read the current commit"));
    }
    {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(mem);
        args.appendSlice(mem, &.{ "add", "--all", "--" }) catch return Outcome.failed(tr("Out of memory"));
        args.appendSlice(mem, paths) catch return Outcome.failed(tr("Out of memory"));
        // Hashing large files can take a while.
        const add = run(mem, io, &temp_env, root, args.items, 120) catch return Outcome.failed(tr("Could not run git"));
        defer add.deinit(mem);
        if (!add.ok) return Outcome.failed(add.complaint() orelse tr("Could not stage the selected files"));
    }
    const tree_out = run(mem, io, &temp_env, root, &.{"write-tree"}, 30) catch return Outcome.failed(tr("Could not run git"));
    defer tree_out.deinit(mem);
    if (!tree_out.ok) return Outcome.failed(tree_out.complaint() orelse tr("Could not write the commit tree"));
    const tree = trimmed(tree_out.stdout);

    if (old.len > 0) {
        const spec = std.fmt.allocPrint(mem, "{s}^{{tree}}", .{old}) catch return Outcome.failed(tr("Out of memory"));
        defer mem.free(spec);
        const old_tree = run(mem, io, &env, root, &.{ "rev-parse", "--verify", "--quiet", spec }, 5) catch return Outcome.failed(tr("Could not run git"));
        defer old_tree.deinit(mem);
        if (old_tree.ok and std.mem.eql(u8, trimmed(old_tree.stdout), tree)) return Outcome.failed(tr("The selected files have no changes to commit"));
    }

    const commit_out = (if (old.len > 0)
        run(mem, io, &env, root, &.{ "commit-tree", "--no-gpg-sign", tree, "-p", old, "-m", message_clean }, 30)
    else
        run(mem, io, &env, root, &.{ "commit-tree", "--no-gpg-sign", tree, "-m", message_clean }, 30)) catch return Outcome.failed(tr("Could not run git"));
    defer commit_out.deinit(mem);
    if (!commit_out.ok) return Outcome.failed(identityProblem(commit_out) orelse commit_out.complaint() orelse tr("Could not create the commit"));
    const new = trimmed(commit_out.stdout);

    // Compare-and-swap: fails if HEAD moved since it was read.
    {
        const zero = "0000000000000000000000000000000000000000000000000000000000000000";
        const expected = if (old.len > 0) old else zero[0..@min(new.len, zero.len)];
        const subject = std.mem.sliceTo(message_clean, '\n');
        const reflog = std.fmt.allocPrint(mem, "commit{s}: {s}", .{ if (old.len == 0) " (initial)" else "", subject }) catch return Outcome.failed(tr("Out of memory"));
        defer mem.free(reflog);
        const update = run(mem, io, &env, root, &.{ "update-ref", "-m", reflog, "HEAD", new, expected }, 10) catch return Outcome.failed(tr("Could not run git"));
        defer update.deinit(mem);
        if (!update.ok) return Outcome.failed(tr("The repository changed meanwhile; nothing was committed"));
    }

    var result: Outcome = .{ .ok = true };
    const short = new[0..@min(new.len, 7)];
    @memcpy(result.oid_buf[0..short.len], short);
    result.oid_len = short.len;

    // The real index: only the committed paths follow the new commit.
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(mem);
    args.appendSlice(mem, &.{ "reset", "--quiet", new, "--" }) catch {
        result.setMessage(tr("Committed, but the index could not be updated"));
        return result;
    };
    args.appendSlice(mem, paths) catch {
        result.setMessage(tr("Committed, but the index could not be updated"));
        return result;
    };
    const reset = run(mem, io, &env, root, args.items, 30) catch null;
    if (reset) |r| {
        defer r.deinit(mem);
        if (!r.ok) {
            log.warn("commit {s}: index not updated: {s}", .{ short, r.complaint() orelse "" });
            result.setMessage(tr("Committed, but the index could not be updated"));
        }
    } else result.setMessage(tr("Committed, but the index could not be updated"));
    return result;
}

fn identityProblem(out: Output) ?[]const u8 {
    if (std.mem.indexOf(u8, out.stderr, "user.email") != null or std.mem.indexOf(u8, out.stderr, "Please tell me who you are") != null)
        return tr("Set your Git name and email first (git config --global user.name / user.email)");
    return null;
}

fn tempRoot() []const u8 {
    if (std.c.getenv("XDG_RUNTIME_DIR")) |dir| {
        const path = std.mem.span(dir);
        if (path.len > 0 and path[0] == '/') return path;
    }
    return "/tmp";
}

fn removeTemp(mem: Allocator, dir: []const u8) void {
    for ([_][]const u8{ "index", "index.lock" }) |name| {
        const path = std.fmt.allocPrintSentinel(mem, "{s}/{s}", .{ dir, name }, 0) catch continue;
        defer mem.free(path);
        _ = c.unlink(path);
    }
    const zdir = mem.dupeSentinel(u8, dir, 0) catch return;
    defer mem.free(zdir);
    _ = c.rmdir(zdir);
}

test {
    _ = @import("git_ops_tests.zig");
}
