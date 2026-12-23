//! One readiness listener per folder-size service, not one timer per scanner.
const std = @import("std");
const c = @import("c_gfx");
const wake = @import("platform").wake;
const tree = @import("sizetree.zig");

pub fn run(svc: *tree.Service) void {
    while (true) {
        svc.lockAt(@src());
        if (svc.stop) {
            svc.unlock();
            return;
        }
        svc.drainNotifications();
        // A worker may reset/close the original watch while poll is blocked.
        // Pin its open file description with a close-on-exec duplicate.
        // Reset and shutdown signal the control fd, so the old pin is released
        // promptly. Only drain the CURRENT watcher under the service mutex.
        const watched = if (svc.watcher) |watcher| c.fcntl(watcher.fd, c.F_DUPFD_CLOEXEC, @as(c_int, 0)) else -1;
        var timeout: c_int = -1;
        if (svc.notification_degraded) {
            timeout = @intCast(std.math.clamp(svc.notification_retry_ms - tree.nowMs(), 0, std.math.maxInt(c_int)));
        }
        // Descriptor exhaustion is exceptional; one listener retries instead
        // of losing notifications or waking the entire worker pool.
        if (svc.watcher != null and watched < 0)
            timeout = if (timeout < 0) 250 else @min(timeout, 250);
        // Drain control while holding the same mutex as every producer.
        // Subsequent reset/stop writes therefore cannot be lost before poll.
        wake.drain(svc.notification_wake_fd);
        svc.unlock();

        var fds = [_]c.struct_pollfd{
            .{ .fd = svc.notification_wake_fd, .events = c.POLLIN, .revents = 0 },
            .{ .fd = watched, .events = c.POLLIN, .revents = 0 },
        };
        const result = c.poll(&fds, fds.len, timeout);
        const err = if (result < 0) std.posix.errno(result) else .SUCCESS;
        if (watched >= 0) _ = c.close(watched);
        // Interrupted waits recalculate the deadline. Avoid a busy loop on
        // exceptional poll failure while leaving shutdown interruptible.
        if (result < 0 and err != .INTR) {
            _ = c.poll(&fds, 1, 250);
        }
    }
}
