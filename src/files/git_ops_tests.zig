//! `git_ops.zig` against real repositories in a temporary folder. Skipped
//! when `git` is not installed.

const std = @import("std");
const git_ops = @import("git_ops.zig");
const c = @import("c.zig").api;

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
        return git_ops.commitSelected(mem, io, std.testing.environ, self.root, paths, message);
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
