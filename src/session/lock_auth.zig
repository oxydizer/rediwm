//! Local session unlock. Both backend hosts own their secret storage,
//! UI state and lock lifetime. Only a successful PAM result releases a lock.
const wl = @import("wayland").server.wl;
const i18n = @import("i18n");
const anim = @import("ui").anim;

pub const Auth = opaque {};
extern fn rediwm_auth_start([*:0]const u8) ?*Auth;
pub extern fn rediwm_auth_poll(*Auth) c_int;
extern fn rediwm_auth_fd(*Auth) c_int;
extern fn rediwm_auth_destroy(*Auth) void;

pub fn cancel(self: anytype) void {
    if (self.auth_source) |source| source.remove();
    self.auth_source = null;
    if (self.auth) |auth| rediwm_auth_destroy(auth);
    self.auth = null;
}

fn Completion(comptime Owner: type) type {
    return struct {
        /// The PAM worker finished: its eventfd became readable.
        fn ready(_: c_int, _: wl.EventMask, self: Owner) c_int {
            const auth = self.auth orelse return 0;
            const result = rediwm_auth_poll(auth);
            if (result == 0) return 0;
            // Removing a source inside its own callback is safe: libwayland defers the free.
            cancel(self);
            self.clear();
            if (result == 1) {
                self.release();
                return 0;
            }
            self.status = i18n.tr("Unable to unlock. Try again.");
            self.retry_at = anim.nowMs() + 1500;
            self.changed();
            return 0;
        }
    };
}

pub fn submit(self: anytype, loop: *wl.EventLoop) void {
    if (self.auth != null or self.input.len == 0 or anim.nowMs() < self.retry_at) return;
    self.auth = rediwm_auth_start(&self.password);
    self.clear();
    if (self.auth) |auth| {
        self.auth_source = loop.addFd(@TypeOf(self), rediwm_auth_fd(auth), .{ .readable = true }, Completion(@TypeOf(self)).ready, self) catch null;
        if (self.auth_source == null) {
            // Nothing would ever report the result. Joining waits for PAM
            // to finish, which is acceptable on this resource-exhaustion path.
            cancel(self);
        }
    }
    self.status = if (self.auth != null) i18n.tr("Checking password…") else i18n.tr("Authentication unavailable. Try again.");
    self.changed();
}
