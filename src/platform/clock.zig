//! The monotonic clock, for timeouts, intervals and measurements. It never jumps
//! when the wall clock is set, and it stops while the machine sleeps
//! (`system.boot_clock` is the one that does not).
const std = @import("std");

pub fn monotonicNs() u64 {
    var ts: std.posix.timespec = undefined;
    // `CLOCK.MONOTONIC` and not a number: 1 is it on Linux, but CLOCK_VIRTUAL
    // (process CPU time) on FreeBSD. It cannot fail with a valid pointer; 0
    // rather than a panic if a sandbox ever refuses the call.
    if (std.posix.errno(std.posix.system.clock_gettime(std.posix.CLOCK.MONOTONIC, &ts)) != .SUCCESS) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn monotonicMs() i64 {
    return @intCast(monotonicNs() / std.time.ns_per_ms);
}
