//! Shared launch selection for the native desktop and its supervisor.
const std = @import("std");

pub const Mode = enum {
    off,
    shm,
    gl,

    pub fn fromFlag(arg: []const u8) Mode {
        if (std.mem.eql(u8, arg, "--xwayland")) return .shm;
        if (std.mem.eql(u8, arg, "--xwayland-gl")) return .gl;
        return .off;
    }

    pub fn fromSession(env: std.process.Environ) Mode {
        const value = env.getPosix("REDIWM_NATIVE_XWAYLAND") orelse return .off;
        if (std.mem.eql(u8, value, "1")) return .shm;
        if (std.mem.eql(u8, value, "gl")) return .gl;
        return .off;
    }

    pub fn setSession(self: Mode, env: *std.process.Environ.Map) !void {
        if (self == .off) {
            _ = env.swapRemove("REDIWM_NATIVE_XWAYLAND");
        } else try env.put("REDIWM_NATIVE_XWAYLAND", if (self == .gl) "gl" else "1");
    }
};
