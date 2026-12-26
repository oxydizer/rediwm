//! Validate the private socket inherited from the native session supervisor.
//! This is launch provenance, not permission to publish global activation.
const std = @import("std");
const peer = @import("platform").peer;

pub fn matches(fd: std.posix.fd_t, parent: std.posix.pid_t, uid: std.posix.uid_t) bool {
    if (fd < 3 or parent <= 0) return false;
    const identity = peer.of(fd) orelse return false;
    if (identity.uid != uid or identity.pid != parent) return false;
    var kind: c_int = 0;
    var len: std.c.socklen_t = @sizeOf(c_int);
    return std.c.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.TYPE, &kind, &len) == 0 and len == @sizeOf(c_int) and
        kind == @as(c_int, @intCast(std.posix.SOCK.SEQPACKET));
}

test "native supervisor channel rejects a wrong peer and ordinary streams" {
    const t = std.testing;
    const sys = std.posix.system;
    const uid = std.c.getuid();
    const pid = std.c.getpid();
    var pair: [2]std.posix.fd_t = undefined;
    try t.expectEqual(std.posix.E.SUCCESS, std.posix.errno(sys.socketpair(std.posix.AF.UNIX, std.posix.SOCK.SEQPACKET, 0, &pair)));
    defer for (pair) |fd| {
        _ = sys.close(fd);
    };
    try t.expect(matches(pair[0], pid, uid));
    try t.expect(!matches(pair[0], pid + 1, uid));
    try t.expect(!matches(pair[0], pid, uid +% 1));
    try t.expect(!matches(-1, pid, uid));
    var stream: [2]std.posix.fd_t = undefined;
    try t.expectEqual(std.posix.E.SUCCESS, std.posix.errno(sys.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &stream)));
    defer for (stream) |fd| {
        _ = sys.close(fd);
    };
    try t.expect(!matches(stream[0], pid, uid));
}

test "native supervisor channel proves the actual parent after fork" {
    const t = std.testing;
    var pair: [2]std.posix.fd_t = undefined;
    try t.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.SEQPACKET, 0, &pair));
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    const pid = std.c.fork();
    if (pid == 0) {
        _ = std.c.close(pair[0]);
        const valid = matches(pair[1], std.c.getppid(), std.c.getuid());
        std.c._exit(if (valid) 0 else 1);
    }
    try t.expect(pid > 0);
    var status: c_int = undefined;
    try t.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    try t.expectEqual(@as(c_int, 0), status);
}
