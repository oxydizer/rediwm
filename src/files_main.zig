const std = @import("std");
const main_mod = @import("files/main.zig");
const c = @import("c_gfx");

fn printUsage() void {
    const usage =
        \\Usage: rediwm-files [DIRECTORY|FILE [FILE ...]]
        \\
        \\A lightweight, standalone file browser for Wayland. Files in one folder are selected.
        \\
        \\Options:
        \\  -h, --help    Show this help message and exit
        \\  --torrent URI Open a torrent file or magnet link
        \\  --open        Choose a file (JSON result on stdout)
        \\  --save        Choose a save destination
        \\  --folder      Choose a folder
        \\  --chooser-stdin  Read chooser options as JSON from stdin
        \\  --service     Serve file operations for other RediWM components,
        \\                with no window (exits when they are done)
        \\
        \\Keyboard shortcuts:
        \\  Alt+Left      Navigate Back
        \\  Alt+Right     Navigate Forward
        \\  Alt+Up        Navigate Up (Parent directory)
        \\  Ctrl+L        Focus location bar and clear search
        \\  Ctrl+F        Search filenames in this folder
        \\  Shift+F10     Open context menu
        \\  Ctrl+H        Toggle hidden files
        \\  F5            Refresh current directory
        \\  Ctrl+A        Select all files
        \\  Space         Browse archive or open selected image, PDF or text file
        \\  Enter         Open folder/archive or launch file with its application
        \\  Arrow keys    Navigate grid or list
        \\  PageUp/Down   Page up / down file list
        \\  Home / End    Jump to first / last item
        \\  Escape        Dismiss menu/search, cancel edit or clear selection
        \\
    ;
    std.debug.print("{s}", .{usage});
}

const Target = struct {
    path: []const u8,
    directory: []const u8,
    selected: ?[]const u8,
};

fn resolveTarget(allocator: std.mem.Allocator, environ: std.process.Environ, target: ?[]const u8, allow_file: bool) !Target {
    const home = environ.getPosix("HOME") orelse "/";

    if (allow_file and target != null and @import("files/recent.zig").isLocation(target.?)) {
        const path = try allocator.dupe(u8, target.?);
        return .{ .path = path, .directory = path, .selected = null };
    }

    var path_to_check: []const u8 = undefined;
    if (target) |wanted| {
        if (std.mem.startsWith(u8, wanted, "~")) {
            path_to_check = try std.fmt.allocPrint(allocator, "{s}{s}", .{ home, wanted[1..] });
        } else {
            path_to_check = try allocator.dupe(u8, wanted);
        }
    } else {
        path_to_check = try allocator.dupe(u8, home);
    }
    defer allocator.free(path_to_check);

    // Resolve before the launch can be handed to a process with a different cwd.
    var cwd_buf: [4096]u8 = undefined;
    const resolved = if (std.fs.path.isAbsolute(path_to_check))
        try std.fs.path.resolve(allocator, &.{path_to_check})
    else blk: {
        const cwd = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.CurrentDirectoryUnavailable;
        const cwd_path = std.mem.span(@as([*:0]const u8, @ptrCast(cwd)));
        break :blk try std.fs.path.resolve(allocator, &.{ cwd_path, path_to_check });
    };
    errdefer allocator.free(resolved);

    var zpath_buf: [4096]u8 = undefined;
    const zpath = std.fmt.bufPrintSentinel(&zpath_buf, "{s}", .{resolved}, 0) catch return error.NameTooLong;

    var stat_buf: c.struct_stat = undefined;
    if (c.stat(zpath, &stat_buf) != 0) {
        return error.FileNotFound;
    }

    if ((stat_buf.st_mode & c.S_IFMT) == c.S_IFDIR) return .{ .path = resolved, .directory = resolved, .selected = null };
    if (!allow_file) return error.NotADirectory;
    return .{ .path = resolved, .directory = std.fs.path.dirname(resolved) orelse "/", .selected = resolved };
}

pub fn main(init: std.process.Init) void {
    @import("i18n").init(init.minimal.environ, &@import("ui").text.canDraw);
    const raw_args = init.minimal.args.vector;
    var target_arg: ?[]const u8 = null;
    var torrent_source: ?[]const u8 = null;
    var service_only = false;
    var chooser: ?@import("files/chooser.zig").Options = null;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var extra_targets: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < raw_args.len) : (i += 1) {
        const arg = std.mem.span(raw_args[i]);
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printUsage();
            return;
        } else if (std.mem.eql(u8, arg, "--torrent") and i + 1 < raw_args.len) {
            i += 1;
            torrent_source = std.mem.span(raw_args[i]);
        } else if (std.mem.eql(u8, arg, "--service")) {
            service_only = true;
        } else if (std.mem.eql(u8, arg, "--chooser-stdin")) {
            var bytes: std.ArrayList(u8) = .empty;
            while (true) {
                var buf: [4096]u8 = undefined;
                const got = c.read(0, &buf, buf.len);
                if (got == 0) break;
                if (got < 0 or bytes.items.len + @as(usize, @intCast(got)) > 1024 * 1024) std.process.exit(1);
                bytes.appendSlice(a, buf[0..@intCast(got)]) catch std.process.exit(1);
            }
            const parsed = std.json.parseFromSlice(@import("files/chooser.zig").Options, a, bytes.items, .{ .allocate = .alloc_always }) catch std.process.exit(1);
            chooser = parsed.value;
            if (chooser.?.choices.len > 8) std.process.exit(1);
            if (chooser.?.current_folder.len > 0) target_arg = chooser.?.current_folder;
        } else if (std.mem.eql(u8, arg, "--open") or std.mem.eql(u8, arg, "--save") or std.mem.eql(u8, arg, "--folder")) {
            chooser = .{ .mode = if (std.mem.eql(u8, arg, "--save")) .save else if (std.mem.eql(u8, arg, "--folder")) .folder else .open };
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            if (target_arg == null) {
                target_arg = arg;
            } else {
                if (extra_targets.items.len >= 15) {
                    std.debug.print("rediwm-files: at most 16 files per launch\n", .{});
                    std.process.exit(1);
                }
                extra_targets.append(a, arg) catch std.process.exit(1);
            }
        } else {
            std.debug.print("rediwm-files: unrecognized argument '{s}'\n\n", .{arg});
            printUsage();
            std.process.exit(1);
        }
    }

    if (torrent_source) |source| {
        if (std.mem.startsWith(u8, source, "file://")) {
            const Gio = struct {
                extern fn g_filename_from_uri([*:0]const u8, ?*?[*:0]u8, ?*anyopaque) ?[*:0]u8;
                extern fn g_free(?*anyopaque) void;
            };
            const raw = Gio.g_filename_from_uri(a.dupeSentinel(u8, source, 0) catch return, null, null) orelse return;
            defer Gio.g_free(raw);
            torrent_source = a.dupe(u8, std.mem.span(raw)) catch return;
        } else if (!std.mem.startsWith(u8, source, "magnet:?")) torrent_source = std.fs.path.resolve(a, &.{source}) catch return;
    }
    const allocator = std.heap.c_allocator;
    const target = resolveTarget(allocator, init.minimal.environ, target_arg, chooser == null) catch |err| blk: {
        if (chooser != null) break :blk resolveTarget(allocator, init.minimal.environ, null, false) catch resolveTarget(allocator, init.minimal.environ, "/", false) catch std.process.exit(1);
        switch (err) {
            error.FileNotFound => {
                std.debug.print("rediwm-files: '{s}': No such file or directory\n", .{target_arg.?});
            },
            else => {
                std.debug.print("rediwm-files: cannot access '{s}': {}\n", .{ target_arg orelse "", err });
            },
        }
        std.process.exit(1);
    };
    defer allocator.free(target.path);

    if (service_only and (chooser != null or torrent_source != null or target_arg != null)) {
        std.debug.print("rediwm-files: --service takes no other arguments\n", .{});
        std.process.exit(1);
    }
    var selected_files: std.ArrayList([]const u8) = .empty;
    if (extra_targets.items.len > 0) {
        if (chooser != null or torrent_source != null or target.selected == null) {
            std.debug.print("rediwm-files: multiple targets must be files in one folder\n", .{});
            std.process.exit(1);
        }
        selected_files.append(a, target.selected.?) catch std.process.exit(1);
        for (extra_targets.items) |extra| {
            const next = resolveTarget(a, init.minimal.environ, extra, true) catch |err| {
                std.debug.print("rediwm-files: cannot access '{s}': {}\n", .{ extra, err });
                std.process.exit(1);
            };
            if (next.selected == null or !std.mem.eql(u8, next.directory, target.directory)) {
                std.debug.print("rediwm-files: all selected files must have the same parent\n", .{});
                std.process.exit(1);
            }
            selected_files.append(a, next.selected.?) catch std.process.exit(1);
        }
    }
    main_mod.run(init, target.directory, if (selected_files.items.len > 0 or chooser != null) null else target.selected, selected_files.items, chooser, torrent_source, service_only) catch |err| {
        std.log.err("rediwm-files: {}", .{err});
        std.process.exit(1);
    };
}
