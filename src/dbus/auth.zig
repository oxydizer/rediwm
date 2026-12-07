//! Socket-independent EXTERNAL authentication. The driver owns the socket,
//! deadline and readiness sources. Never consume bytes beyond the auth line.
const std = @import("std");

pub const Auth = struct {
    pub const State = enum { send_auth, read_ok, send_negotiate, read_agree, send_begin, done, failed };
    state: State = .send_auth,
    output: [80]u8 = undefined,
    output_len: usize = 0,
    offset: usize = 0,
    line: [37]u8 = undefined,
    line_len: usize = 0,
    guid: ?[32]u8,
    receive_fds: bool,

    pub fn init(uid: u32, guid: ?[32]u8, receive_fds: bool) Auth {
        var self: Auth = .{ .guid = guid, .receive_fds = receive_fds };
        var digits: [10]u8 = undefined;
        const decimal = std.fmt.bufPrint(&digits, "{d}", .{uid}) catch unreachable;
        const prefix = "\x00AUTH EXTERNAL ";
        const hex = "0123456789abcdef";
        @memcpy(self.output[0..prefix.len], prefix);
        for (decimal, 0..) |char, i| {
            self.output[prefix.len + i * 2] = hex[char >> 4];
            self.output[prefix.len + i * 2 + 1] = hex[char & 15];
        }
        const end = prefix.len + decimal.len * 2;
        @memcpy(self.output[end..][0..2], "\r\n");
        self.output_len = end + 2;
        return self;
    }

    pub fn pending(self: *const Auth) []const u8 {
        return switch (self.state) {
            .send_auth, .send_negotiate, .send_begin => self.output[self.offset..self.output_len],
            else => "",
        };
    }

    pub fn wantsRead(self: *const Auth) bool {
        return self.state == .read_ok or self.state == .read_agree;
    }

    fn prepare(self: *Auth, state: State, bytes: []const u8) void {
        @memcpy(self.output[0..bytes.len], bytes);
        self.output_len = bytes.len;
        self.offset = 0;
        self.state = state;
    }

    pub fn written(self: *Auth, count: usize) !void {
        if (self.pending().len == 0 or count > self.pending().len) return error.InvalidAuthProgress;
        self.offset += count;
        if (self.offset != self.output_len) return;
        self.state = switch (self.state) {
            .send_auth => .read_ok,
            .send_negotiate => .read_agree,
            .send_begin => .done,
            else => unreachable,
        };
        self.line_len = 0;
    }

    /// Feed only bytes actually read. Returns the consumed prefix, leaving
    /// any trailing bytes with the driver. On error the exchange is terminal.
    pub fn received(self: *Auth, bytes: []const u8) !usize {
        if (!self.wantsRead()) return error.InvalidAuthProgress;
        errdefer self.state = .failed;
        for (bytes, 0..) |byte, i| {
            const limit: usize = if (self.state == .read_ok) 37 else "AGREE_UNIX_FD\r\n".len;
            self.line[self.line_len] = byte;
            self.line_len += 1;
            if (self.line_len == limit or byte == '\n') {
                const line = self.line[0..self.line_len];
                if (self.state == .read_ok) {
                    if (line.len != 37 or !std.mem.eql(u8, line[0..3], "OK ") or !std.mem.eql(u8, line[35..37], "\r\n")) return error.AuthFailed;
                    for (line[3..35]) |char| if (!std.ascii.isHex(char)) return error.AuthFailed;
                    if (self.guid) |guid| if (!std.ascii.eqlIgnoreCase(&guid, line[3..35])) return error.GuidMismatch;
                    if (self.receive_fds) {
                        self.prepare(.send_negotiate, "NEGOTIATE_UNIX_FD\r\n");
                    } else {
                        self.prepare(.send_begin, "BEGIN\r\n");
                    }
                } else {
                    if (!std.mem.eql(u8, line, "AGREE_UNIX_FD\r\n")) return error.AuthFailed;
                    self.prepare(.send_begin, "BEGIN\r\n");
                }
                return i + 1;
            }
        }
        return bytes.len;
    }
};

const ok = "OK 0123456789abcdef0123456789abcdef\r\n";

test "fragmented writes and reads preserve authentication progress" {
    var auth = Auth.init(1000, null, false);
    try std.testing.expectEqualStrings("\x00AUTH EXTERNAL 31303030\r\n", auth.pending());
    while (auth.pending().len != 0) try auth.written(1);
    for (ok) |byte| {
        try std.testing.expect(auth.wantsRead());
        try std.testing.expectEqual(@as(usize, 1), try auth.received(&.{byte}));
    }
    try std.testing.expectEqualStrings("BEGIN\r\n", auth.pending());
    try auth.written(2);
    try std.testing.expectEqualStrings("GIN\r\n", auth.pending());
    try auth.written(5);
    try std.testing.expectEqual(Auth.State.done, auth.state);
}

test "fd negotiation and trailing bytes" {
    var auth = Auth.init(0, null, true);
    try auth.written(auth.pending().len);
    try std.testing.expectEqual(ok.len, try auth.received(ok ++ "tail"));
    try std.testing.expectEqualStrings("NEGOTIATE_UNIX_FD\r\n", auth.pending());
    try auth.written(auth.pending().len);
    _ = try auth.received("AGREE_");
    _ = try auth.received("UNIX_FD\r\n");
    try auth.written(auth.pending().len);
    try std.testing.expectEqual(Auth.State.done, auth.state);
}

test "invalid response and mismatched guid fail terminally" {
    for ([_][]const u8{ "REJECTED EXTERNAL\r\n", "OK z123456789abcdef0123456789abcdef\r\n", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" }) |reply| {
        var auth = Auth.init(0, null, false);
        try auth.written(auth.pending().len);
        try std.testing.expectError(error.AuthFailed, auth.received(reply));
        try std.testing.expectEqual(Auth.State.failed, auth.state);
    }
    var auth = Auth.init(0, "ffffffffffffffffffffffffffffffff".*, false);
    try auth.written(auth.pending().len);
    try std.testing.expectError(error.GuidMismatch, auth.received(ok));
    try std.testing.expectEqual(Auth.State.failed, auth.state);
}

test "invalid progress cannot advance state" {
    var auth = Auth.init(0, null, false);
    try std.testing.expectError(error.InvalidAuthProgress, auth.received(ok));
    try std.testing.expectError(error.InvalidAuthProgress, auth.written(auth.pending().len + 1));
    try std.testing.expectEqual(Auth.State.send_auth, auth.state);
}
