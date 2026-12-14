//! One nonblocking connection per manual device operation.
const std = @import("std");
const c = @import("c_gfx");
const wire = @import("storage_ipc_wire.zig");

pub const Connection = struct {
    fd: c_int = -1,
    outgoing: []const u8 = "",
    offset: usize = 0,
    incoming: std.ArrayList(u8) = .empty,
    phase: enum { capability, operation } = .capability,
    operation: []u8,
    started: u64 = 0,

    pub fn connect(a: std.mem.Allocator, path: []const u8, object: []const u8, unmount: bool) !Connection {
        var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
        if (path.len == 0 or path.len >= addr.sun_path.len) return error.InvalidSocketPath;
        addr.sun_family = c.AF_UNIX;
        @memcpy(@as([*]u8, @ptrCast(&addr.sun_path))[0..path.len], path);
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_NONBLOCK | c.SOCK_CLOEXEC, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = c.close(fd);
        const rc = std.c.connect(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr)));
        if (rc < 0) return switch (std.posix.errno(rc)) {
            .NOENT => error.SocketAbsent,
            else => error.ConnectFailed,
        };
        return .{ .fd = fd, .outgoing = wire.capability_request, .operation = try wire.request(a, object, unmount) };
    }

    pub fn deinit(self: *Connection, a: std.mem.Allocator) void {
        _ = c.close(self.fd);
        a.free(self.operation);
        self.incoming.deinit(a);
    }

    pub fn wantsWrite(self: *const Connection) bool {
        return self.offset < self.outgoing.len;
    }

    pub fn flush(self: *Connection) !void {
        while (self.wantsWrite()) {
            const remaining = self.outgoing[self.offset..];
            const n = c.send(self.fd, remaining.ptr, remaining.len, c.MSG_NOSIGNAL);
            if (n < 0) switch (std.posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return,
                else => return error.Disconnected,
            };
            if (n == 0) return error.Disconnected;
            self.offset += @intCast(n);
        }
    }

    pub const Event = union(enum) { waiting, unsupported, completed: wire.Completion };

    pub fn receive(self: *Connection, a: std.mem.Allocator, object: []const u8, unmount: bool) !Event {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = c.read(self.fd, &buf, buf.len);
            if (n < 0) switch (std.posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return .waiting,
                else => return error.Disconnected,
            };
            if (n == 0) return error.Disconnected;
            const bytes = buf[0..@intCast(n)];
            if (self.incoming.items.len + bytes.len > 65536) return error.ReplyTooLarge;
            try self.incoming.appendSlice(a, bytes);
            const end = std.mem.indexOfScalar(u8, self.incoming.items, '\n') orelse continue;
            if (end + 1 != self.incoming.items.len or self.wantsWrite()) return error.InvalidReply;
            const parsed = try std.json.parseFromSlice(std.json.Value, a, self.incoming.items[0..end], .{});
            defer parsed.deinit();
            if (self.phase == .capability) {
                if (!try wire.supported(parsed.value)) return .unsupported;
                self.incoming.clearRetainingCapacity();
                self.phase = .operation;
                self.outgoing = self.operation;
                self.offset = 0;
                return .waiting;
            }
            return .{ .completed = try wire.completion(a, parsed.value, object, unmount) };
        }
    }
};
