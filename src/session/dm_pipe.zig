//! The pipe on which a session tells rediwm-dm how far it is. What each byte
//! means for the login, and when it may be written, is in `dm_handoff.zig`.
const std = @import("std");

pub const Message = enum(u8) {
    /// This session holds its VT in graphics mode: bring it to the front.
    show = 'V',
    /// The first frame is on screen.
    ready = 'R',
    /// Logging out, with the last frame still on screen.
    leaving = 'L',
};

pub const Error = error{ NotADescriptor, NotOpen };

/// The write end, closed for the programs that this session starts. Null
/// without rediwm-dm.
pub fn take(environ: std.process.Environ) Error!?i32 {
    const text = environ.getPosix("REDIWM_DM_READY_FD") orelse return null;
    const fd = std.fmt.parseInt(i32, text, 10) catch return error.NotADescriptor;
    if (fd < 3 or std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) != 0) return error.NotOpen;
    return fd;
}

pub fn send(fd: i32, message: Message) bool {
    return std.posix.system.write(fd, &[_]u8{@backingInt(message)}, 1) == 1;
}
