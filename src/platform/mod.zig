//! Everything that differs between operating systems, behind one interface:
//! child processes, file-change notification, the program's own path, where
//! the system's helper programs live, who is on the other end of a unix socket,
//! renaming without replacing, reading and examining directories,
//! process attributes (no core dumps, no new privileges), wake descriptors,
//! syscall filters and the monotonic clock.
//! Callers never test the OS; `std.os.linux` is used only in here (see
//! `AGENTS.md` beside this file). No compositor imports.
pub const login_io = @import("login_io.zig");
pub const login_process = @import("login_process.zig");
pub const child = @import("child.zig");
pub const clock = @import("clock.zig");
pub const dmabuf_sync = @import("dmabuf_sync.zig");
pub const dirwalk = @import("dirwalk.zig");
pub const exe = @import("exe.zig");
pub const fs = @import("fs.zig");
pub const mounts = @import("mounts.zig");
pub const peer = @import("peer.zig");
pub const process = @import("process.zig");
pub const replace = @import("replace.zig");
pub const followed = @import("followed.zig");
pub const wake = @import("wake.zig");
pub const power_supply = @import("power_supply.zig");
pub const rfkill = @import("rfkill.zig");
pub const backlight = @import("backlight.zig");
pub const charge_limit = @import("charge_limit.zig");
pub const watch = @import("watch.zig");
pub const seccomp = @import("seccomp.zig");
pub const system = @import("system.zig");
pub const tool = @import("tool.zig");
pub const user_dirs = @import("user_dirs.zig");
pub const redinit = @import("redinit.zig");
pub const key_scan = @import("key_scan.zig");
pub const scheduling = @import("scheduling.zig");

test {
    _ = login_process;
    _ = backlight;
    _ = child;
    _ = dirwalk;
    _ = exe;
    _ = fs;
    _ = mounts;
    _ = peer;
    _ = process;
    _ = replace;
    _ = @import("replace_tests.zig");
    _ = followed;
    _ = rfkill;
    _ = wake;
    _ = system;
    _ = tool;
    _ = user_dirs;
    _ = key_scan;
    _ = scheduling;
    _ = watch;
    _ = @import("seccomp_tests.zig");
}
