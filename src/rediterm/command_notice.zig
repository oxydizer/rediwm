//! OSC 133 command timing and background completion notices.
const std = @import("std");
const App = @import("app.zig").App;
const tc = @import("../files/terminal/model.zig").c;
const i18n = @import("i18n");
const tr = i18n.tr;
const gpa = @import("memory").gpa;
const nowMs = @import("ui").key_repeat.nowMs;
const minimum_ms = 10_000;

const Completion = struct {
    seconds: i64,
    status: ?u8 = null,
};

pub const Tracker = struct {
    started: ?i64 = null,
    // Only the marker and optional status are needed; ignore trailing shell
    // metadata, which can contain the typed command.
    prefix: [8]u8 = undefined,
    len: usize = 0,

    fn marker(self: *Tracker, bytes: [*c]const u8, len: usize, initial: bool, final: bool, now: i64) ?Completion {
        if (initial) self.len = 0;
        const take = @min(len, self.prefix.len - self.len);
        if (take > 0) @memcpy(self.prefix[self.len..][0..take], bytes[0..take]);
        self.len += take;
        if (!final or self.len == 0 or (self.len > 1 and self.prefix[1] != ';')) return null;
        switch (self.prefix[0]) {
            'A' => self.started = null,
            'C' => self.started = now,
            'D' => {
                const started = self.started orelse return null;
                self.started = null;
                const elapsed = now - started;
                if (elapsed < minimum_ms) return null;
                var completion: Completion = .{ .seconds = @divTrunc(elapsed, 1000) };
                if (self.len > 2) {
                    const status, _ = std.mem.cutScalar(u8, self.prefix[2..self.len], ';') orelse .{ self.prefix[2..self.len], "" };
                    completion.status = std.fmt.parseInt(u8, status, 10) catch null;
                }
                return completion;
            },
            else => {},
        }
        return null;
    }
};

pub fn receive(terminal: ?*tc.FT, context: ?*anyopaque, bytes: [*c]const u8, len: usize, initial: bool, final: bool) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    for (app.tabs.items, 0..) |*tab, i| {
        if (tab.session != terminal) continue;
        const completion = tab.command_notice.marker(bytes, len, initial, final, nowMs()) orelse return;
        if (app.closing or tab.hangup_at != null or (app.focused and i == app.selected)) return;
        tab.completion_attention = true;
        tab.completion_result = if (completion.status) |status| if (status == 0) .success else .failure else .neutral;
        app.dirty = true;
        app.damageStrip();
        notify(app, i + 1, completion);
        return;
    }
}

fn notify(app: *App, tab: usize, completion: Completion) void {
    const address = app.environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return;
    if (address.len == 0) return;
    const title = if ((completion.status orelse 0) == 0) tr("Command finished") else tr("Command failed");
    var buffer: [240]u8 = undefined;
    const body = if (completion.status) |status|
        i18n.fmt(&buffer, tr("Tab {tab} · {seconds} s · Exit status {status}"), .{ .tab = tab, .seconds = completion.seconds, .status = status }) catch return
    else
        i18n.fmt(&buffer, tr("Tab {tab} · {seconds} s"), .{ .tab = tab, .seconds = completion.seconds }) catch return;
    var child = std.process.spawn(app.io, .{
        .argv = &.{ "notify-send", "--app-name=RediTerm", "--icon=rediwm-terminal", "--", title, body },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    app.children.add(gpa, child.id.?) catch child.kill(app.io);
}
