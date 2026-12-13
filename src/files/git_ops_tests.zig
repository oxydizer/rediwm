//! `git_ops.zig` against real repositories in a temporary folder. Skipped
//! when `git` is not installed.

const std = @import("std");
const git_ops = @import("git_ops.zig");
const git_discovery = @import("git.zig");
const c = @import("c_gfx");

const mem = std.testing.allocator;
const io = std.testing.io;

const Repo = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Repo {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        const root = try mem.dupe(u8, buf[0..n]);
        var repo: Repo = .{ .tmp = tmp, .root = root };
        errdefer repo.deinit();
        if (!gitAvailable()) return error.SkipZigTest;
        try repo.git(&.{ "init", "--quiet", "-b", "main" });
        try repo.git(&.{ "config", "user.name", "Files Test" });
        try repo.git(&.{ "config", "user.email", "files@example.invalid" });
        try repo.git(&.{ "config", "commit.gpgsign", "false" });
        return repo;
    }

    fn deinit(self: *Repo) void {
        mem.free(self.root);
        self.tmp.cleanup();
    }

    fn run(self: *Repo, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(mem);
        try argv.appendSlice(mem, &.{ "git", "-C", self.root });
        try argv.appendSlice(mem, args);
        var env = try std.testing.environ.createMap(mem);
        defer env.deinit();
        const result = try std.process.run(mem, io, .{ .argv = argv.items, .environ_map = &env });
        defer mem.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) {
            std.debug.print("git {s} failed: {s}\n", .{ args[0], result.stderr });
            mem.free(result.stdout);
            return error.GitFailed;
        }
        return result.stdout;
    }

    fn git(self: *Repo, args: []const []const u8) !void {
        mem.free(try self.run(args));
    }

    fn write(self: *Repo, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try self.tmp.dir.createDirPath(io, parent);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn remove(self: *Repo, path: []const u8) !void {
        try self.tmp.dir.deleteFile(io, path);
    }

    /// `git status --porcelain` (v1), for comparing whole states.
    fn status(self: *Repo) ![]u8 {
        return self.run(&.{ "status", "--porcelain", "--untracked-files=all" });
    }

    fn expectStatus(self: *Repo, expected: []const u8) !void {
        const actual = try self.status();
        defer mem.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }

    /// Paths changed by HEAD, sorted.
    fn headFiles(self: *Repo) ![]u8 {
        return self.run(&.{ "show", "--name-status", "--format=", "--no-renames", "HEAD" });
    }

    fn expectHeadFiles(self: *Repo, expected: []const u8) !void {
        const actual = try self.headFiles();
        defer mem.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }

    fn headMessage(self: *Repo) ![]u8 {
        return self.run(&.{ "log", "-1", "--format=%B" });
    }

    fn commitCount(self: *Repo) !usize {
        const out = self.run(&.{ "rev-list", "--count", "HEAD" }) catch return 0;
        defer mem.free(out);
        return std.fmt.parseInt(usize, std.mem.trimEnd(u8, out, "\n"), 10);
    }

    fn commit(self: *Repo, paths: []const []const u8, message: []const u8) git_ops.Outcome {
        return git_ops.commitSelected(mem, io, std.testing.environ, self.root, "", paths, message);
    }
};

fn gitAvailable() bool {
    var env = std.testing.environ.createMap(mem) catch return false;
    defer env.deinit();
    const result = std.process.run(mem, io, .{ .argv = &.{ "git", "--version" }, .environ_map = &env }) catch return false;
    mem.free(result.stdout);
    mem.free(result.stderr);
    return result.term == .exited and result.term.exited == 0;
}

/// A repository with one commit holding `a.txt`, `b.txt`, `c.txt`.
fn seeded() !Repo {
    var repo = try Repo.init();
    errdefer repo.deinit();
    try repo.write("a.txt", "a\n");
    try repo.write("b.txt", "b\n");
    try repo.write("c.txt", "c\n");
    try repo.git(&.{ "add", "." });
    try repo.git(&.{ "commit", "--quiet", "-m", "initial" });
    return repo;
}

test "commits only the selected file and leaves other staged work staged" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.write("a.txt", "a2\n");
    try repo.write("b.txt", "b2\n");
    try repo.git(&.{ "add", "b.txt" }); // unrelated, staged
    try repo.write("c.txt", "c2\n"); // unrelated, not staged

    const out = repo.commit(&.{"a.txt"}, "Change a");
    try std.testing.expect(out.ok);
    try std.testing.expectEqual(@as(usize, 7), out.oid().len);
    try repo.expectHeadFiles("M\ta.txt\n");
    // b.txt is still staged (M in the index column), c.txt still unstaged.
    try repo.expectStatus("M  b.txt\n M c.txt\n");
    const message = try repo.headMessage();
    defer mem.free(message);
    try std.testing.expectEqualStrings("Change a\n\n", message);
}

test "a partly staged file is committed as it is on disk, and ends up clean" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.write("a.txt", "a2\n");
    try repo.git(&.{ "add", "a.txt" });
    try repo.write("a.txt", "a3\n");
    try repo.expectStatus("MM a.txt\n");

    try std.testing.expect(repo.commit(&.{"a.txt"}, "Take a3").ok);
    const content = try repo.run(&.{ "show", "HEAD:a.txt" });
    defer mem.free(content);
    try std.testing.expectEqualStrings("a3\n", content);
    try repo.expectStatus("");
}

test "new, deleted, renamed and oddly named files in one commit" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.write("dir with space/naïve ünïcode.txt", "new\n");
    try repo.remove("b.txt");
    try repo.git(&.{ "mv", "c.txt", "moved.txt" });
    try repo.write("untouched-new.txt", "keep untracked\n");

    const out = repo.commit(&.{ "dir with space/naïve ünïcode.txt", "b.txt", "c.txt", "moved.txt" }, "Several");
    try std.testing.expect(out.ok);
    // Git quotes non-ASCII names in `show`; compare the tree instead.
    const tree = try repo.run(&.{ "ls-tree", "-r", "--name-only", "-z", "HEAD" });
    defer mem.free(tree);
    try std.testing.expectEqualStrings("a.txt\x00dir with space/naïve ünïcode.txt\x00moved.txt\x00", tree);
    try repo.expectStatus("?? untouched-new.txt\n");
}

test "the first commit on an unborn branch" {
    var repo = try Repo.init();
    defer repo.deinit();
    try repo.write("one.txt", "1\n");
    try repo.write("two.txt", "2\n");
    try repo.git(&.{ "add", "two.txt" });
    try std.testing.expect(repo.commit(&.{"one.txt"}, "First").ok);
    try std.testing.expectEqual(@as(usize, 1), try repo.commitCount());
    try repo.expectHeadFiles("A\tone.txt\n");
    // two.txt stays staged as an addition.
    try repo.expectStatus("A  two.txt\n");
}

test "nothing changes when the commit cannot be made" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.write("a.txt", "a2\n");
    try repo.write("b.txt", "b2\n");
    try repo.git(&.{ "add", "b.txt" });
    const before = try repo.status();
    defer mem.free(before);

    // An empty message, only whitespace, nothing selected, an unchanged
    // file, a path outside the repository.
    for ([_]git_ops.Outcome{
        repo.commit(&.{"a.txt"}, ""),
        repo.commit(&.{"a.txt"}, "  \n\t\n"),
        repo.commit(&.{}, "Message"),
        repo.commit(&.{"c.txt"}, "Message"),
        repo.commit(&.{"../outside.txt"}, "Message"),
        repo.commit(&.{".git/config"}, "Message"),
    }) |out| {
        try std.testing.expect(!out.ok);
        try std.testing.expect(out.message().len > 0);
    }
    try std.testing.expectEqual(@as(usize, 1), try repo.commitCount());
    try repo.expectStatus(before);
}

test "a repository whose configuration runs programs is refused" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.git(&.{ "config", "filter.evil.clean", "touch ran" });
    try repo.write("a.txt", "a2\n");
    const out = repo.commit(&.{"a.txt"}, "No");
    try std.testing.expect(!out.ok);
    try std.testing.expectEqual(@as(usize, 1), try repo.commitCount());
    try std.testing.expectError(error.FileNotFound, repo.tmp.dir.access(io, "ran", .{}));
}

test "hooks never run" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.write(".git/hooks/pre-commit", "#!/bin/sh\ntouch hook-ran\nexit 1\n");
    const hook = try std.fmt.allocPrintSentinel(mem, "{s}/.git/hooks/pre-commit", .{repo.root}, 0);
    defer mem.free(hook);
    _ = c.chmod(hook, 0o755);
    try repo.write("a.txt", "a2\n");
    try std.testing.expect(repo.commit(&.{"a.txt"}, "Hooks skipped").ok);
    try std.testing.expectError(error.FileNotFound, repo.tmp.dir.access(io, "hook-ran", .{}));
}

test "the commit message is cleaned like git commit does" {
    const cleaned = (try git_ops.cleanMessage(mem, "\n\n  Subject  \n\n\n\nBody line\t\n\n")).?;
    defer mem.free(cleaned);
    try std.testing.expectEqualStrings("  Subject\n\nBody line\n", cleaned);
    try std.testing.expectEqual(@as(?[]u8, null), try git_ops.cleanMessage(mem, " \n \n"));
}

test "branches: create, refuse bad and taken names, ask before carrying changes" {
    var repo = try seeded();
    defer repo.deinit();
    const env = std.testing.environ;

    try std.testing.expect(git_ops.createBranch(mem, io, env, repo.root, "topic").ok);
    const current = try repo.run(&.{ "branch", "--show-current" });
    defer mem.free(current);
    try std.testing.expectEqualStrings("topic\n", current);

    for ([_][]const u8{ "", "-x", "a..b", "with space", "end/", "topic" }) |name| {
        const out = git_ops.createBranch(mem, io, env, repo.root, name);
        try std.testing.expect(!out.ok and out.message().len > 0);
    }

    // A clean tree switches at once.
    try std.testing.expect(git_ops.switchBranch(mem, io, env, repo.root, "main", false).ok);
    // Changed tracked files: ask first, switch once confirmed.
    try repo.write("a.txt", "a2\n");
    try repo.write("b.txt", "b2\n");
    const asked = git_ops.switchBranch(mem, io, env, repo.root, "topic", false);
    try std.testing.expect(!asked.ok);
    try std.testing.expectEqual(@as(usize, 2), asked.needs_confirmation);
    const still = try repo.run(&.{ "branch", "--show-current" });
    defer mem.free(still);
    try std.testing.expectEqualStrings("main\n", still);
    try std.testing.expect(git_ops.switchBranch(mem, io, env, repo.root, "topic", true).ok);
    try repo.expectStatus(" M a.txt\n M b.txt\n");
    // A branch that is gone.
    try std.testing.expect(!git_ops.switchBranch(mem, io, env, repo.root, "gone", true).ok);
}

test "invalid Git ancestor markers do not capture a folder" {
    if (!gitAvailable()) return error.SkipZigTest;
    var template = "/tmp/rediwm-files-git-markers-XXXXXX".*;
    const made = c.mkdtemp(&template) orelse return error.SkipZigTest;
    const root = std.mem.span(made);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);

    try dir.createDirPath(io, "empty/.git");
    try dir.createDirPath(io, "empty/child");
    try dir.createDirPath(io, "malformed/child");
    try dir.writeFile(io, .{ .sub_path = "malformed/.git", .data = "not a gitdir\n" });

    const env = std.testing.environ;
    for ([_][]const u8{ "empty/child", "malformed/child" }) |relative| {
        const child = try std.fmt.allocPrint(mem, "{s}/{s}", .{ root, relative });
        defer mem.free(child);
        try std.testing.expect((try git_discovery.markerRoot(mem, child)) == null);
        try std.testing.expect(git_ops.init(mem, io, env, child).ok);
        try std.testing.expectEqualStrings(child, (try git_discovery.markerRoot(mem, child)).?);
    }
}

test "invalid nested marker falls back to the real ancestor repository" {
    var repo = try Repo.init();
    defer repo.deinit();

    try repo.tmp.dir.createDirPath(io, "nested/.git");
    try repo.tmp.dir.createDirPath(io, "nested/child");
    const child = try std.fmt.allocPrint(mem, "{s}/nested/child", .{repo.root});
    defer mem.free(child);

    try std.testing.expectEqualStrings(repo.root, (try git_discovery.markerRoot(mem, child)).?);
    try std.testing.expect(!git_ops.init(mem, io, std.testing.environ, child).ok);
}

test "linked worktree gitfile points to valid Git metadata" {
    var repo = try Repo.init();
    defer repo.deinit();
    try repo.write("tracked.txt", "example\n");
    try repo.git(&.{ "add", "tracked.txt" });
    try repo.git(&.{ "commit", "--quiet", "-m", "base" });

    const linked = try std.fmt.allocPrint(mem, "{s}/linked", .{repo.root});
    defer mem.free(linked);
    try repo.git(&.{ "worktree", "add", "--quiet", "--detach", linked });
    try std.testing.expectEqualStrings(linked, (try git_discovery.markerRoot(mem, linked)).?);
}

test "initialize: a plain folder, never inside a repository" {
    if (!gitAvailable()) return error.SkipZigTest;
    // Not under the checkout's .zig-cache: that is inside a repository.
    var template = "/tmp/rediwm-files-git-init-XXXXXX".*;
    const made = c.mkdtemp(&template) orelse return error.SkipZigTest;
    const root = std.mem.span(made);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    const env = std.testing.environ;

    try std.testing.expect(git_ops.init(mem, io, env, root).ok);
    try dir.access(io, ".git/HEAD", .{});
    const head = try git(root, &.{ "rev-parse", "--verify", "--quiet", "HEAD" });
    defer mem.free(head);
    try std.testing.expectEqualStrings("", head); // no commit
    const remotes = try git(root, &.{"remote"});
    defer mem.free(remotes);
    try std.testing.expectEqualStrings("", remotes); // no remote

    // Again, or in a subfolder: refused.
    try dir.createDirPath(io, "sub/deeper");
    const sub = try std.fmt.allocPrint(mem, "{s}/sub/deeper", .{root});
    defer mem.free(sub);
    try std.testing.expect(!git_ops.init(mem, io, env, root).ok);
    try std.testing.expect(!git_ops.init(mem, io, env, sub).ok);
    try std.testing.expectError(error.FileNotFound, dir.access(io, "sub/deeper/.git", .{}));
}

/// Runs git in `dir` and returns its output, whatever the exit status.
fn git(dir: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(mem);
    try argv.appendSlice(mem, &.{ "git", "-C", dir });
    try argv.appendSlice(mem, args);
    var env = try std.testing.environ.createMap(mem);
    defer env.deinit();
    const result = try std.process.run(mem, io, .{ .argv = argv.items, .environ_map = &env });
    mem.free(result.stderr);
    return result.stdout;
}

fn exists(repo: *Repo, path: []const u8) bool {
    repo.tmp.dir.access(io, path, .{}) catch return false;
    return true;
}

fn script(repo: *Repo, path: []const u8, marker: []const u8) !void {
    const body = try std.fmt.allocPrint(mem, "#!/bin/sh\ntouch '{s}/{s}'\n", .{ repo.root, marker });
    defer mem.free(body);
    try repo.write(path, body);
    const full = try std.fmt.allocPrintSentinel(mem, "{s}/{s}", .{ repo.root, path }, 0);
    defer mem.free(full);
    _ = c.chmod(full, 0o755);
}

test "a commit stays on the branch the dialog showed" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.write("a.txt", "a2\n");
    try repo.git(&.{ "switch", "--quiet", "-c", "elsewhere" });
    const out = git_ops.commitSelected(mem, io, std.testing.environ, repo.root, "main", &.{"a.txt"}, "Meant for main");
    try std.testing.expect(!out.ok);
    try std.testing.expectEqual(@as(usize, 1), try repo.commitCount());
    // On the branch it names, it commits.
    try std.testing.expect(git_ops.commitSelected(mem, io, std.testing.environ, repo.root, "elsewhere", &.{"a.txt"}, "Here").ok);
}

test "a selected path may not lead through a link, a submodule or another repository" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.write("real/file.txt", "x\n");
    try repo.tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
    try repo.write("nested/.git/HEAD", "ref: refs/heads/main\n");
    try repo.write("nested/inner.txt", "y\n");
    const before = try repo.status();
    defer mem.free(before);
    for ([_][]const u8{ "link/file.txt", "nested/inner.txt" }) |path| {
        const out = repo.commit(&.{path}, "No");
        try std.testing.expect(!out.ok);
    }
    try std.testing.expectEqual(@as(usize, 1), try repo.commitCount());
    try repo.expectStatus(before);
    // The folder the link points to is fine.
    try std.testing.expect(repo.commit(&.{"real/file.txt"}, "Real").ok);
}

test "an operation names the repository's top level, and one runs at a time" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.write("sub/a.txt", "x\n");
    try repo.write("a.txt", "a2\n");
    const sub = try std.fmt.allocPrint(mem, "{s}/sub", .{repo.root});
    defer mem.free(sub);
    try std.testing.expect(!git_ops.commitSelected(mem, io, std.testing.environ, sub, "", &.{"a.txt"}, "Wrong root").ok);
    try std.testing.expect(!git_ops.createBranch(mem, io, std.testing.environ, sub, "topic").ok);

    const claim = git_ops.Claim.take(repo.root).?;
    try std.testing.expect(!repo.commit(&.{"a.txt"}, "Busy").ok);
    try std.testing.expect(!git_ops.createBranch(mem, io, std.testing.environ, repo.root, "topic").ok);
    claim.release();
    try std.testing.expectEqual(@as(usize, 1), try repo.commitCount());
    try std.testing.expect(git_ops.createBranch(mem, io, std.testing.environ, repo.root, "topic").ok);
}

test "another Git program's lock stops an operation before anything changes" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.git(&.{ "branch", "topic" });
    try repo.write("a.txt", "a2\n");
    try repo.write(".git/index.lock", "");
    const before = try repo.status();
    defer mem.free(before);
    const out = repo.commit(&.{"a.txt"}, "Locked");
    try std.testing.expect(!out.ok);
    try std.testing.expect(std.mem.indexOf(u8, out.message(), "Another Git program") != null);
    try std.testing.expectEqual(@as(usize, 1), try repo.commitCount());
    const switched = git_ops.switchBranch(mem, io, std.testing.environ, repo.root, "topic", true);
    try std.testing.expect(!switched.ok);
    try std.testing.expect(std.mem.indexOf(u8, switched.message(), "Another Git program") != null);
    try repo.remove(".git/index.lock");
    try repo.expectStatus(before);
}

test "a long selection reaches Git through a file, not the command line" {
    var repo = try seeded();
    defer repo.deinit();
    // More bytes of paths than a command line holds (2 MiB on Linux).
    const folder_bytes: [200]u8 = @splat('f');
    const folder: []const u8 = &folder_bytes;
    try repo.tmp.dir.createDirPath(io, folder);
    var paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (paths.items) |p| mem.free(p);
        paths.deinit(mem);
    }
    var name_buf: [32]u8 = undefined;
    for (0..git_ops.max_paths) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "file-{d:0>5}.txt", .{i});
        const path = try std.fmt.allocPrint(mem, "{s}/{s}", .{ folder, name });
        try repo.tmp.dir.writeFile(io, .{ .sub_path = path, .data = "x" });
        try paths.append(mem, path);
    }
    const out = repo.commit(paths.items, "Many files");
    try std.testing.expect(out.ok);
    try std.testing.expectEqual(@as(usize, 2), try repo.commitCount());
    try repo.expectStatus("");
}

test "a repository's own settings run nothing during any operation" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.git(&.{ "branch", "topic" });
    // A hooks folder of its own, signing through its own program and an
    // fsmonitor of its own: each would run a program.
    try script(&repo, "own-hooks/post-checkout", "ran-hook");
    try script(&repo, "own-hooks/pre-commit", "ran-hook");
    try script(&repo, "sign.sh", "ran-gpg");
    try script(&repo, "monitor.sh", "ran-fsmonitor");
    try repo.git(&.{ "config", "core.hooksPath", "own-hooks" });
    try repo.git(&.{ "config", "commit.gpgsign", "true" });
    const sign = try std.fmt.allocPrint(mem, "{s}/sign.sh", .{repo.root});
    defer mem.free(sign);
    try repo.git(&.{ "config", "gpg.format", "openpgp" });
    try repo.git(&.{ "config", "gpg.program", sign });
    try repo.git(&.{ "config", "gpg.ssh.program", sign });
    const monitor = try std.fmt.allocPrint(mem, "{s}/monitor.sh", .{repo.root});
    defer mem.free(monitor);
    try repo.git(&.{ "config", "core.fsmonitor", monitor });

    try repo.write("a.txt", "a2\n");
    try std.testing.expect(repo.commit(&.{"a.txt"}, "Plain commit").ok);
    try std.testing.expect(git_ops.switchBranch(mem, io, std.testing.environ, repo.root, "topic", true).ok);
    try std.testing.expect(git_ops.createBranch(mem, io, std.testing.environ, repo.root, "fresh").ok);
    for ([_][]const u8{ "ran-hook", "ran-gpg", "ran-fsmonitor" }) |marker| {
        try std.testing.expect(!exists(&repo, marker));
    }
}

test "configuration a repository includes counts as its own" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.write("extra.config", "[filter \"x\"]\n\tclean = touch ran-filter\n");
    try repo.git(&.{ "config", "include.path", "../extra.config" });
    try repo.write("a.txt", "a2\n");
    try std.testing.expect(!repo.commit(&.{"a.txt"}, "No").ok);
    try std.testing.expect(!git_ops.createBranch(mem, io, std.testing.environ, repo.root, "topic").ok);
    try std.testing.expect(!exists(&repo, "ran-filter"));
}

test "a commit sweeps away commit folders a killed Files left behind" {
    var repo = try seeded();
    defer repo.deinit();
    const root = git_ops.tempRoot();
    var paths: [2][:0]u8 = undefined;
    for ([_][]const u8{ "old", "new" }, 0..) |age, i| {
        paths[i] = try std.fmt.allocPrintSentinel(mem, "{s}/rediwm-files-commit-test-{s}-{d}", .{ root, age, c.getpid() }, 0);
        _ = c.mkdir(paths[i], 0o700);
    }
    defer for (paths) |p| {
        _ = c.rmdir(p);
        mem.free(p);
    };
    var times = [2]c.struct_timespec{ .{ .tv_sec = 0, .tv_nsec = 0 }, .{ .tv_sec = 0, .tv_nsec = 0 } };
    var now: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_REALTIME, &now);
    times[0].tv_sec = now.tv_sec - git_ops.stale_after_s - 60;
    times[1] = times[0];
    _ = c.utimensat(c.AT_FDCWD, paths[0], &times, 0);

    try repo.write("a.txt", "a2\n");
    try std.testing.expect(repo.commit(&.{"a.txt"}, "Sweep").ok);
    try std.testing.expect(c.access(paths[0], c.F_OK) != 0);
    try std.testing.expect(c.access(paths[1], c.F_OK) == 0);
}

fn readCompare(out: git_ops.Outcome) ![]u8 {
    const file = try mem.dupeSentinel(u8, out.file(), 0);
    defer mem.free(file);
    defer _ = c.unlink(file);
    var st: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.stat(file, &st));
    try std.testing.expectEqual(@as(c.mode_t, 0o600), st.st_mode & 0o777);
    return std.Io.Dir.cwd().readFileAlloc(io, out.file(), mem, .limited(git_ops.max_compare + 1));
}

test "the committed version of a file, for the editor's compare" {
    var repo = try seeded();
    defer repo.deinit();
    try repo.write("a.txt", "a changed\n");
    try repo.write("new.txt", "brand new\n");
    try repo.git(&.{ "mv", "b.txt", "moved.txt" });

    // Changed: the text HEAD has, and HEAD's id.
    const changed = git_ops.oldVersion(mem, io, std.testing.environ, repo.root, "a.txt", null);
    try std.testing.expect(changed.ok);
    try std.testing.expectEqual(@as(usize, 7), changed.oid().len);
    const old = try readCompare(changed);
    defer mem.free(old);
    try std.testing.expectEqualStrings("a\n", old);

    // New: compared with nothing.
    const fresh = git_ops.oldVersion(mem, io, std.testing.environ, repo.root, "new.txt", null);
    try std.testing.expect(fresh.ok);
    const empty = try readCompare(fresh);
    defer mem.free(empty);
    try std.testing.expectEqualStrings("", empty);

    // Renamed: read under its old name.
    const moved = git_ops.oldVersion(mem, io, std.testing.environ, repo.root, "moved.txt", "b.txt");
    try std.testing.expect(moved.ok);
    const before = try readCompare(moved);
    defer mem.free(before);
    try std.testing.expectEqualStrings("b\n", before);

    // Outside the repository, or binary: refused, and no file is left.
    try std.testing.expect(!git_ops.oldVersion(mem, io, std.testing.environ, repo.root, "../x", null).ok);
    try repo.write("blob.bin", "a\x00b");
    try repo.git(&.{ "add", "blob.bin" });
    try repo.git(&.{ "commit", "--quiet", "-m", "binary" });
    try repo.write("blob.bin", "changed\x00");
    const binary = git_ops.oldVersion(mem, io, std.testing.environ, repo.root, "blob.bin", null);
    try std.testing.expect(!binary.ok);
    try std.testing.expectEqual(@as(usize, 0), binary.file().len);
}
