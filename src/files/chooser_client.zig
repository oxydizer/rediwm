//! Event-driven Files chooser shared by app clients. Poll handle.fd and
//! take the result once the chooser exits. Closing the owner cancels it.
const std = @import("std");
const c = @import("c");
const platform = @import("platform");
const contract = @import("chooser.zig");
const a = std.heap.c_allocator;

pub const Chooser = struct {
    child: std.process.Child,
    handle: platform.child.Handle,
    result: std.Io.File,

    pub fn open(io: std.Io, options: contract.Options) !Chooser {
        const json = try std.json.Stringify.valueAlloc(a, options, .{});
        defer a.free(json);
        const input = try memFile("files-chooser-options");
        defer input.close(io);
        try input.writeStreamingAll(io, json);
        if (c.lseek(input.handle, 0, c.SEEK_SET) < 0) return error.SeekFailed;
        const result = try memFile("files-chooser-result");
        errdefer result.close(io);
        var buf: [platform.exe.max_path]u8 = undefined;
        var child = try std.process.spawn(io, .{
            .argv = &.{ platform.exe.siblingOrName(&buf, "rediwm-files"), "--chooser-stdin" },
            .stdin = .{ .file = input },
            .stdout = .{ .file = result },
        });
        errdefer child.kill(io);
        return .{ .child = child, .handle = try platform.child.Handle.open(child.id.?), .result = result };
    }

    pub fn deinit(self: *Chooser, io: std.Io) void {
        if (self.child.id != null) self.child.kill(io);
        self.result.close(io);
        self.handle.close();
    }

    pub fn take(self: *Chooser, io: std.Io) !std.json.Parsed(contract.Result) {
        const term = try self.child.wait(io);
        if (term != .exited or term.exited != 0) return error.ChooserFailed;
        const size = try self.result.length(io);
        if (size > 1024 * 1024) return error.InvalidResult;
        const bytes = try a.alloc(u8, @intCast(size));
        defer a.free(bytes);
        if (try self.result.readPositionalAll(io, bytes, 0) != size) return error.InvalidResult;
        const result = try std.json.parseFromSlice(contract.Result, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        errdefer result.deinit();
        for (result.value.paths) |path| {
            if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        }
        return result;
    }
};

fn memFile(name: [*:0]const u8) !std.Io.File {
    const fd = c.memfd_create(name, c.MFD_CLOEXEC);
    if (fd < 0) return error.CreateFailed;
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}
