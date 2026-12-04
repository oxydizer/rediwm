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
//!
//! One operation at a time per repository (`Claim`): a second one is refused
//! rather than racing the first for Git's index lock. The root an operation
//! names must be the repository's top level, and a commit takes the branch
//! the dialog showed: if HEAD has gone to another branch since, nothing is
//! committed. Selected paths reach Git through a file, never the command
//! line, and may not lead through a symbolic link, a submodule or a nested
//! repository.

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
    /// After `oldVersion`: the private file holding the old text, for the
    /// editor to read and remove.
    file_buf: [std.fs.max_path_bytes]u8 = undefined,
    file_len: usize = 0,

    pub fn message(self: *const Outcome) []const u8 {
        return self.message_buf[0..self.message_len];
    }
    pub fn oid(self: *const Outcome) []const u8 {
        return self.oid_buf[0..self.oid_len];
    }
    pub fn file(self: *const Outcome) []const u8 {
        return self.file_buf[0..self.file_len];
    }

    fn failed(text: []const u8) Outcome {
        var out: Outcome = .{};
        out.setMessage(text);
        return out;
    }
    fn setMessage(self: *Outcome, text: []const u8) void {
        // Cut on a UTF-8 boundary.
        var length = @min(text.len, self.message_buf.len);
        while (length > 0 and length < text.len and text[length] & 0xc0 == 0x80) length -= 1;
        @memcpy(self.message_buf[0..length], text[0..length]);
        self.message_len = length;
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

    /// What went wrong, in words a person can act on when Git's own are
    /// about something common: a lock another Git holds, permissions, an
    /// owner Git does not trust. Otherwise Git's first line, or `fallback`.
    fn failure(self: Output, fallback: []const u8) []const u8 {
        if (std.mem.indexOf(u8, self.stderr, "index.lock") != null or std.mem.indexOf(u8, self.stderr, ".lock': File exists") != null)
            return tr("Another Git program is working in this repository; try again when it is done");
        if (std.mem.indexOf(u8, self.stderr, "dubious ownership") != null)
            return tr("This repository belongs to another user; add it to safe.directory to use it");
        if (std.mem.indexOf(u8, self.stderr, "insufficient permission") != null or std.mem.indexOf(u8, self.stderr, "Permission denied") != null)
            return tr("You do not have permission to change this repository");
        return self.complaint() orelse fallback;
    }

    /// Git's first line of complaint, without "fatal:"/"error:".
    fn complaint(self: Output) ?[]const u8 {
        var lines = std.mem.splitScalar(u8, self.stderr, '\n');
        while (lines.next()) |line| {
            var text = std.mem.trim(u8, line, " \t\r");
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
    return runLimited(mem, io, env, dir, args, seconds, 1024 * 1024);
}

fn runLimited(mem: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: []const u8, args: []const []const u8, seconds: i64, stdout_limit: usize) !Output {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(mem);
    try argv.appendSlice(mem, &git.safe_options);
    try argv.appendSlice(mem, &.{ "-C", dir });
    try argv.appendSlice(mem, args);
    const result = try std.process.run(mem, io, .{
        .argv = argv.items,
        .environ_map = env,
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } },
    });
    return .{ .ok = result.term == .exited and result.term.exited == 0, .stdout = result.stdout, .stderr = result.stderr };
}

fn trimmed(bytes: []const u8) []const u8 {
    return std.mem.trimEnd(u8, bytes, "\n");
}

/// Sets up the environment and checks the repository may be used: trusted,
/// and `dir` its top level (paths are relative to it).
fn prepare(mem: Allocator, io: std.Io, environ: std.process.Environ, dir: []const u8) !std.process.Environ.Map {
    var env = try git.cleanEnv(mem, environ);
    errdefer env.deinit();
    // Paths are paths, never patterns.
    try env.put("GIT_LITERAL_PATHSPECS", "1");
    if (!git.trustedRepository(mem, io, &env, dir)) return error.Untrusted;
    const top = try run(mem, io, &env, dir, &.{ "rev-parse", "--show-toplevel" }, 5);
    defer top.deinit(mem);
    if (!top.ok) {
        if (std.mem.indexOf(u8, top.stderr, "dubious ownership") != null) return error.Ownership;
        return error.NotRepository;
    }
    var canonical: [std.fs.max_path_bytes]u8 = undefined;
    const zdir = try mem.dupeSentinel(u8, dir, 0);
    defer mem.free(zdir);
    if (c.realpath(zdir, &canonical) == null) return error.NotRepository;
    if (!std.mem.eql(u8, trimmed(top.stdout), std.mem.sliceTo(&canonical, 0))) return error.NotTopLevel;
    return env;
}

fn prepareFailure(err: anyerror) Outcome {
    return Outcome.failed(switch (err) {
        error.Untrusted => tr("This repository runs its own programs; use a terminal for it"),
        error.Ownership => tr("This repository belongs to another user; add it to safe.directory to use it"),
        error.NotRepository, error.NotTopLevel => tr("The repository is no longer there"),
        error.OutOfMemory => tr("Out of memory"),
        else => tr("Could not run git"),
    });
}

/// The repositories an operation is running in, process-wide: Files runs
/// one at a time per repository. Keys are canonical roots, owned.
var claims_lock: std.atomic.Mutex = .unlocked;
var claims: std.StringHashMapUnmanaged(void) = .empty;

pub const Claim = struct {
    key: []u8,

    /// Null when another operation holds the repository.
    pub fn take(dir: []const u8) ?Claim {
        const a = std.heap.c_allocator;
        const zdir = a.dupeSentinel(u8, dir, 0) catch return null;
        defer a.free(zdir);
        var canonical: [std.fs.max_path_bytes]u8 = undefined;
        const real = if (c.realpath(zdir, &canonical) != null) std.mem.sliceTo(&canonical, 0) else dir;
        const key = a.dupe(u8, real) catch return null;
        while (!claims_lock.tryLock()) std.atomic.spinLoopHint();
        defer claims_lock.unlock();
        const entry = claims.getOrPut(a, key) catch {
            a.free(key);
            return null;
        };
        if (entry.found_existing) {
            a.free(key);
            return null;
        }
        return .{ .key = key };
    }

    pub fn release(self: Claim) void {
        while (!claims_lock.tryLock()) std.atomic.spinLoopHint();
        _ = claims.remove(self.key);
        claims_lock.unlock();
        std.heap.c_allocator.free(self.key);
    }
};

fn busy() Outcome {
    return Outcome.failed(tr("Another Git operation is running in this repository"));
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
    const claim = Claim.take(real) orelse return busy();
    defer claim.release();
    var env = git.cleanEnv(mem, environ) catch return Outcome.failed(tr("Out of memory"));
    defer env.deinit();
    const out = run(mem, io, &env, real, &.{ "init", "--quiet" }, 30) catch return Outcome.failed(tr("Could not run git"));
    defer out.deinit(mem);
    if (!out.ok) return Outcome.failed(out.failure(tr("git init failed")));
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
    const claim = Claim.take(root) orelse return busy();
    defer claim.release();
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
    const claim = Claim.take(root) orelse return busy();
    defer claim.release();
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
    if (!out.ok) return Outcome.failed(out.failure(tr("git switch failed")));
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
        const text_line = std.mem.trimEnd(u8, raw, " \t\r");
        if (text_line.len == 0) {
            if (out.items.len > 0) pending_blank += 1;
            continue;
        }
        // Runs of blank lines inside become one, as `git commit` does.
        if (pending_blank > 0) try out.append(mem, '\n');
        pending_blank = 0;
        try out.appendSlice(mem, text_line);
        try out.append(mem, '\n');
    }
    if (out.items.len == 0) {
        out.deinit(mem);
        return null;
    }
    return try out.toOwnedSlice(mem);
}

/// Commits the working-tree state of `paths` (relative to `root`; a
/// rename's old path included) and nothing else, on `branch`: the branch the
/// commit dialog showed ("(detached)" for a detached HEAD; empty to skip the
/// check). See the file comment.
pub fn commitSelected(mem: Allocator, io: std.Io, environ: std.process.Environ, root: []const u8, branch: []const u8, paths: []const []const u8, message_text: []const u8) Outcome {
    if (paths.len == 0) return Outcome.failed(tr("No files selected"));
    if (paths.len > max_paths) return Outcome.failed(tr("Too many files selected"));
    for (paths) |path| if (!relativeInside(path)) return Outcome.failed(tr("A selected file is outside the repository"));
    if (message_text.len > max_message) return Outcome.failed(tr("The commit message is too long"));
    const message_clean = (cleanMessage(mem, message_text) catch return Outcome.failed(tr("Out of memory"))) orelse
        return Outcome.failed(tr("Write a commit message"));
    defer mem.free(message_clean);

    const claim = Claim.take(root) orelse return busy();
    defer claim.release();
    var env = prepare(mem, io, environ, root) catch |err| return prepareFailure(err);
    defer env.deinit();
    for (paths) |path| {
        if (insideBoundary(mem, root, path)) |problem| return Outcome.failed(problem);
    }

    // Still on the branch the dialog showed: a switch made meanwhile (in a
    // terminal, another window) must not send the commit elsewhere.
    if (branch.len > 0) {
        const head_ref = run(mem, io, &env, root, &.{ "symbolic-ref", "--quiet", "--short", "HEAD" }, 5) catch return Outcome.failed(tr("Could not run git"));
        defer head_ref.deinit(mem);
        const now = if (head_ref.ok) trimmed(head_ref.stdout) else "(detached)";
        if (!std.mem.eql(u8, now, branch)) return Outcome.failed(tr("The branch changed since this window was opened; nothing was committed"));
    }

    // Another Git program at work (its index.lock): the commit would land
    // but the real index could not follow it. Refuse before touching anything.
    {
        const dir_out = run(mem, io, &env, root, &.{ "rev-parse", "--absolute-git-dir" }, 5) catch return Outcome.failed(tr("Could not run git"));
        defer dir_out.deinit(mem);
        if (dir_out.ok) {
            const lock = std.fmt.allocPrintSentinel(mem, "{s}/index.lock", .{trimmed(dir_out.stdout)}, 0) catch return Outcome.failed(tr("Out of memory"));
            defer mem.free(lock);
            if (c.access(lock, c.F_OK) == 0) return Outcome.failed(tr("Another Git program is working in this repository; try again when it is done"));
        }
    }

    // Where HEAD is now; empty on an unborn branch.
    const head = run(mem, io, &env, root, &.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" }, 5) catch return Outcome.failed(tr("Could not run git"));
    defer head.deinit(mem);
    const old = if (head.ok) trimmed(head.stdout) else "";

    // A private temporary index. Leftovers of a commit that never finished
    // (Files was killed) go first.
    sweepStale(mem);
    const dir_template = std.fmt.allocPrintSentinel(mem, "{s}/rediwm-files-commit-XXXXXX", .{tempRoot()}, 0) catch return Outcome.failed(tr("Out of memory"));
    defer mem.free(dir_template);
    const temp_dir = c.mkdtemp(dir_template.ptr) orelse return Outcome.failed(tr("Could not create a temporary index"));
    const temp = std.mem.span(temp_dir);
    defer removeTemp(mem, temp);
    const index_path = std.fmt.allocPrint(mem, "{s}/index", .{temp}) catch return Outcome.failed(tr("Out of memory"));
    defer mem.free(index_path);
    // The selected paths, NUL-separated, for --pathspec-from-file: a long
    // selection could not fit on a command line.
    const spec_path = writePathspec(mem, temp, paths) catch return Outcome.failed(tr("Could not create a temporary index"));
    defer mem.free(spec_path);
    const spec_arg = std.fmt.allocPrint(mem, "--pathspec-from-file={s}", .{spec_path}) catch return Outcome.failed(tr("Out of memory"));
    defer mem.free(spec_arg);

    var temp_env = git.cleanEnv(mem, environ) catch return Outcome.failed(tr("Out of memory"));
    defer temp_env.deinit();
    temp_env.put("GIT_LITERAL_PATHSPECS", "1") catch return Outcome.failed(tr("Out of memory"));
    temp_env.put("GIT_INDEX_FILE", index_path) catch return Outcome.failed(tr("Out of memory"));

    {
        const read = run(mem, io, &temp_env, root, if (old.len > 0) &.{ "read-tree", old } else &.{ "read-tree", "--empty" }, 30) catch return Outcome.failed(tr("Could not run git"));
        defer read.deinit(mem);
        if (!read.ok) return Outcome.failed(read.failure(tr("Could not read the current commit")));
    }
    {
        // Hashing large files can take a while.
        const add = run(mem, io, &temp_env, root, &.{ "add", "--all", spec_arg, "--pathspec-file-nul" }, 120) catch return Outcome.failed(tr("Could not run git"));
        defer add.deinit(mem);
        if (!add.ok) return Outcome.failed(add.failure(tr("Could not stage the selected files")));
    }
    const tree_out = run(mem, io, &temp_env, root, &.{"write-tree"}, 30) catch return Outcome.failed(tr("Could not run git"));
    defer tree_out.deinit(mem);
    if (!tree_out.ok) return Outcome.failed(tree_out.failure(tr("Could not write the commit tree")));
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
    if (!commit_out.ok) return Outcome.failed(identityProblem(commit_out) orelse commit_out.failure(tr("Could not create the commit")));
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
        if (!update.ok) return Outcome.failed(if (std.mem.indexOf(u8, update.stderr, ".lock") != null and std.mem.indexOf(u8, update.stderr, "File exists") != null)
            update.failure("")
        else
            tr("The repository changed meanwhile; nothing was committed"));
    }

    var result: Outcome = .{ .ok = true };
    const short = new[0..@min(new.len, 7)];
    @memcpy(result.oid_buf[0..short.len], short);
    result.oid_len = short.len;

    // The real index: only the committed paths follow the new commit.
    const reset = run(mem, io, &env, root, &.{ "reset", "--quiet", new, spec_arg, "--pathspec-file-nul" }, 30) catch null;
    if (reset) |found| {
        defer found.deinit(mem);
        if (!found.ok) {
            log.warn("commit {s}: index not updated: {s}", .{ short, found.complaint() orelse "" });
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

pub fn tempRoot() []const u8 {
    if (std.c.getenv("XDG_RUNTIME_DIR")) |dir| {
        const path = std.mem.span(dir);
        if (path.len > 0 and path[0] == '/') return path;
    }
    return "/tmp";
}

/// A path relative to the repository root that stays inside it.
fn relativeInside(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".git")) return false;
    return true;
}

/// Largest old version the editor compares, as its own limit for a tab.
pub const max_compare = 8 * 1024 * 1024;

/// The committed version of `path` (relative to `root`; `orig` for a
/// rename's old name), written to a private file for the editor's compare
/// view: `Outcome.file()`, with HEAD's short id in `oid()`. A file HEAD does
/// not have (new, untracked, an unborn branch) compares with nothing.
/// Read-only: no claim, no index. `cat-file blob` applies no filters.
pub fn oldVersion(mem: Allocator, io: std.Io, environ: std.process.Environ, root: []const u8, path: []const u8, orig: ?[]const u8) Outcome {
    const committed = orig orelse path;
    if (!relativeInside(path) or !relativeInside(committed)) return Outcome.failed(tr("A selected file is outside the repository"));
    var env = prepare(mem, io, environ, root) catch |err| return prepareFailure(err);
    defer env.deinit();
    if (insideBoundary(mem, root, path)) |problem| return Outcome.failed(problem);

    var result: Outcome = .{ .ok = true };
    var text: []const u8 = "";
    var owned: ?Output = null;
    defer if (owned) |found| found.deinit(mem);
    const head = run(mem, io, &env, root, &.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" }, 5) catch return Outcome.failed(tr("Could not run git"));
    defer head.deinit(mem);
    if (head.ok) {
        const short = trimmed(head.stdout)[0..@min(7, trimmed(head.stdout).len)];
        @memcpy(result.oid_buf[0..short.len], short);
        result.oid_len = short.len;
        const spec = std.fmt.allocPrint(mem, "HEAD:{s}", .{committed}) catch return Outcome.failed(tr("Out of memory"));
        defer mem.free(spec);
        const present = run(mem, io, &env, root, &.{ "cat-file", "-e", spec }, 5) catch return Outcome.failed(tr("Could not run git"));
        defer present.deinit(mem);
        if (present.ok) {
            const blob = runLimited(mem, io, &env, root, &.{ "cat-file", "blob", spec }, 30, max_compare) catch |err| return Outcome.failed(switch (err) {
                error.StreamTooLong => tr("The file is too large to compare"),
                else => tr("Could not run git"),
            });
            owned = blob;
            if (!blob.ok) return Outcome.failed(blob.failure(tr("Could not read the committed version")));
            text = blob.stdout;
            // The editor's own rule for binary data.
            if (std.mem.indexOfScalar(u8, text[0..@min(text.len, 64 * 1024)], 0) != null) return Outcome.failed(tr("Binary files cannot be compared"));
        }
    }
    sweepStale(mem);
    const name = writeCompare(mem, text) catch return Outcome.failed(tr("Could not create a temporary file"));
    defer mem.free(name);
    if (name.len > result.file_buf.len) return Outcome.failed(tr("Could not create a temporary file"));
    @memcpy(result.file_buf[0..name.len], name);
    result.file_len = name.len;
    return result;
}

/// Prefix of the private files `oldVersion` hands the editor.
pub const compare_prefix = "rediwm-files-compare-";

fn writeCompare(mem: Allocator, text: []const u8) ![]u8 {
    const template = try std.fmt.allocPrintSentinel(mem, "{s}/{s}XXXXXX", .{ tempRoot(), compare_prefix }, 0);
    errdefer mem.free(template);
    const fd = c.mkstemp(template.ptr);
    if (fd < 0) return error.WriteFailed;
    defer _ = c.close(fd);
    _ = c.fchmod(fd, 0o600);
    var written: usize = 0;
    while (written < text.len) {
        const wrote = c.write(fd, text.ptr + written, text.len - written);
        if (wrote <= 0) {
            _ = c.unlink(template.ptr);
            return error.WriteFailed;
        }
        written += @intCast(wrote);
    }
    const name = try mem.dupe(u8, template);
    mem.free(template);
    return name;
}

/// Why `path` (relative to `root`) may not be committed from here, or null:
/// a folder on its way that is a symbolic link (Git would stage what it
/// points to, outside the repository), or a submodule or nested repository
/// (its files are not this repository's). A part that does not exist ends
/// the walk: deleted files are committed too.
fn insideBoundary(mem: Allocator, root: []const u8, path: []const u8) ?[]const u8 {
    var end: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, end, '/')) |slash| : (end = slash + 1) {
        const folder = std.fmt.allocPrintSentinel(mem, "{s}/{s}", .{ root, path[0..slash] }, 0) catch return tr("Out of memory");
        defer mem.free(folder);
        var stat: c.struct_stat = undefined;
        if (c.lstat(folder, &stat) != 0) return null;
        if (stat.st_mode & c.S_IFMT == c.S_IFLNK) return tr("A selected file is behind a symbolic link");
        const marker = std.fmt.allocPrintSentinel(mem, "{s}/.git", .{folder}, 0) catch return tr("Out of memory");
        defer mem.free(marker);
        if (c.lstat(marker, &stat) == 0) return tr("A selected file belongs to a submodule or another repository");
    }
    return null;
}

fn writePathspec(mem: Allocator, dir: []const u8, paths: []const []const u8) ![]u8 {
    const file = try std.fmt.allocPrint(mem, "{s}/paths", .{dir});
    errdefer mem.free(file);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(mem);
    for (paths) |path| {
        try data.appendSlice(mem, path);
        try data.append(mem, 0);
    }
    const zfile = try mem.dupeSentinel(u8, file, 0);
    defer mem.free(zfile);
    const fd = c.open(zfile, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (fd < 0) return error.WriteFailed;
    defer _ = c.close(fd);
    var written: usize = 0;
    while (written < data.items.len) {
        const wrote = c.write(fd, data.items.ptr + written, data.items.len - written);
        if (wrote <= 0) return error.WriteFailed;
        written += @intCast(wrote);
    }
    return file;
}

/// How old a commit's temporary folder must be before it counts as left over.
pub const stale_after_s: i64 = 3600;

/// Removes this user's commit folders and compare files that are over an
/// hour old: a commit takes minutes at most and the editor removes a compare
/// file once read, so these are from a run that did not finish.
fn sweepStale(mem: Allocator) void {
    const root = tempRoot();
    const zroot = mem.dupeSentinel(u8, root, 0) catch return;
    defer mem.free(zroot);
    const dir = c.opendir(zroot) orelse return;
    defer _ = c.closedir(dir);
    var now: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_REALTIME, &now);
    while (c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.*.d_name)), 0);
        const commit_dir = std.mem.startsWith(u8, name, "rediwm-files-commit-");
        if (!commit_dir and !std.mem.startsWith(u8, name, compare_prefix)) continue;
        const path = std.fmt.allocPrint(mem, "{s}/{s}", .{ root, name }) catch continue;
        defer mem.free(path);
        const zpath = mem.dupeSentinel(u8, path, 0) catch continue;
        defer mem.free(zpath);
        var stat: c.struct_stat = undefined;
        if (c.lstat(zpath, &stat) != 0 or stat.st_uid != c.getuid()) continue;
        if (stat.st_mode & c.S_IFMT != (if (commit_dir) c.S_IFDIR else c.S_IFREG)) continue;
        if (now.tv_sec - stat.st_mtim.tv_sec < stale_after_s) continue;
        // A compare file the editor never read (it removes those it reads).
        if (commit_dir) removeTemp(mem, path) else _ = c.unlink(zpath);
    }
}

fn removeTemp(mem: Allocator, dir: []const u8) void {
    for ([_][]const u8{ "index", "index.lock", "paths" }) |name| {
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
