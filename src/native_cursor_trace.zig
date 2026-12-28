//! Optional bounded receipt of cursor ownership and hardware operations after
//! a left click. This is diagnostic only; no extra redraw, timer or ioctl.
const std = @import("std");

const per_click_limit = 80;
const session_limit = 1024;

const Mark = struct { click: u16, sequence: u16 };
const Capture = struct {
    click: u16 = 0,
    sequence: u16 = 0,
    remaining: u16 = 0,

    fn begin(self: *Capture) void {
        if (self.sequence >= session_limit) return;
        self.click += 1;
        self.remaining = per_click_limit;
    }

    fn active(self: Capture) bool {
        return self.remaining != 0 and self.sequence < session_limit;
    }

    fn next(self: *Capture) ?Mark {
        if (!self.active()) return null;
        self.remaining -= 1;
        self.sequence += 1;
        return .{ .click = self.click, .sequence = self.sequence };
    }
};

// All callers are on the native compositor's dispatch thread. Test the
// opt-in once on a left press and leave pre-click operations unrecorded.
var capture: Capture = .{};
var opted_in: ?bool = null;

pub fn active() bool {
    return capture.active();
}

pub fn button(code: u32, pressed: bool, revision: u64, client_image: bool, hidden: bool, hotspot_x: i32, hotspot_y: i32) void {
    if (code != 0x110) return;
    if (pressed) {
        if (opted_in == null) {
            const value = std.c.getenv("REDIWM_NATIVE_CURSOR_TRACE");
            opted_in = if (value) |env| std.mem.eql(u8, std.mem.span(env), "1") else false;
        }
        if (!opted_in.?) return;
        capture.begin();
    }
    record("button", "pressed={d} revision={d} client_image={d} hidden={d} hotspot={d},{d}", .{
        @intFromBool(pressed), revision, @intFromBool(client_image), @intFromBool(hidden), hotspot_x, hotspot_y,
    });
}

pub fn record(comptime site: []const u8, comptime format: []const u8, args: anytype) void {
    const mark = capture.next() orelse return;
    std.debug.print("clint-cursor-trace click={d} seq={d} site=" ++ site ++ " " ++ format ++ "\n", .{ mark.click, mark.sequence } ++ args);
}

test "cursor trace is inactive before a click and bounded within each click" {
    var trace: Capture = .{};
    try std.testing.expect(!trace.active());
    try std.testing.expect(trace.next() == null);
    trace.begin();
    for (0..per_click_limit) |index| {
        const mark = trace.next().?;
        try std.testing.expectEqual(@as(u16, 1), mark.click);
        try std.testing.expectEqual(@as(u16, @intCast(index + 1)), mark.sequence);
    }
    try std.testing.expect(trace.next() == null);
    trace.begin();
    try std.testing.expectEqual(Mark{ .click = 2, .sequence = per_click_limit + 1 }, trace.next().?);
}

test "cursor trace repeated clicks cannot escape the session receipt limit" {
    var trace: Capture = .{};
    for (0..session_limit + 10) |_| {
        trace.begin();
        _ = trace.next();
    }
    try std.testing.expect(!trace.active());
    try std.testing.expectEqual(@as(u16, session_limit), trace.sequence);
    try std.testing.expectEqual(@as(u16, session_limit), trace.click);
    try std.testing.expect(trace.next() == null);
}
