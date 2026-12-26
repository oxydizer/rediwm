//! Which modes a display refused, and what to show instead. A saved mode can
//! stop working while nobody is there to choose another one: after a new cable
//! or driver, or behind a dock. The config file is left alone.
const std = @import("std");
const c = @import("native_scene");
const Settings = c.struct_monitor_settings;
pub const Mode = c.struct_desktop_output_mode;

/// Every attempt can turn the displays dark for a moment.
const max_attempts = 5;
/// 60 Hz, and what displays round it to.
const calm_mhz = 61_000;

pub const Refused = struct {
    connector: u32,
    /// The saved mode this began with. Another one is tried as it is.
    width: c_int,
    height: c_int,
    refresh_mhz: c_int,
    modes: [max_attempts]Mode = undefined,
    count: usize = 0,
    /// Nothing left to try: the other displays do without it.
    off: bool = false,

    fn has(self: *const Refused, mode: Mode) bool {
        for (self.modes[0..self.count]) |known| if (std.meta.eql(known, mode)) return true;
        return false;
    }

    fn concerns(self: *const Refused, settings: *const Settings) bool {
        return self.width == settings.width and self.height == settings.height and self.refresh_mhz == settings.refresh_mhz;
    }

    /// The next mode to try: the same size at a calmer rate, the display's
    /// own choice, then something nearly every cable carries.
    pub fn choose(self: *const Refused, modes: []const Mode, preferred: ?usize) ?usize {
        if (self.count == 1) if (self.best(modes, sameSize)) |index| return index;
        if (self.count <= 2) if (preferred) |index| if (!self.has(modes[index])) return index;
        return self.best(modes, modest) orelse self.best(modes, any);
    }

    fn best(self: *const Refused, modes: []const Mode, comptime allowed: fn (*const Refused, Mode) bool) ?usize {
        var found: ?usize = null;
        for (modes, 0..) |mode, i| {
            if (mode.width <= 0 or mode.height <= 0 or self.has(mode) or !allowed(self, mode)) continue;
            const other = modes[
                found orelse {
                    found = i;
                    continue;
                }
            ];
            const size = @as(i64, mode.width) * mode.height;
            const other_size = @as(i64, other.width) * other.height;
            if (size > other_size or (size == other_size and mode.refresh_mhz > other.refresh_mhz)) found = i;
        }
        return found;
    }

    fn sameSize(self: *const Refused, mode: Mode) bool {
        return mode.width == self.modes[0].width and mode.height == self.modes[0].height and mode.refresh_mhz <= calm_mhz;
    }
    fn modest(_: *const Refused, mode: Mode) bool {
        return mode.width <= 1920 and mode.height <= 1080 and mode.refresh_mhz <= calm_mhz;
    }
    fn any(_: *const Refused, _: Mode) bool {
        return true;
    }
};

pub const List = struct {
    items: [c.MAX_HEADS]Refused = undefined,
    count: usize = 0,

    /// Null: nothing was refused with these settings.
    pub fn find(self: *List, connector: u32, settings: *const Settings) ?*Refused {
        for (self.items[0..self.count]) |*item| if (item.connector == connector) return if (item.concerns(settings)) item else null;
        return null;
    }

    /// `present`: every connector the card has now. A dock takes its
    /// connectors with it, and gets new ones when it comes back.
    pub fn retain(self: *List, present: []const u32) void {
        var i: usize = 0;
        while (i < self.count) {
            const connector = self.items[i].connector;
            if (std.mem.findScalar(u32, present, connector) == null) self.forget(connector) else i += 1;
        }
    }

    pub fn isOff(self: *const List, connector: u32) bool {
        for (self.items[0..self.count]) |*item| if (item.connector == connector) return item.off;
        return false;
    }

    /// Unplugged, or its settings changed and work: next time is a new start.
    pub fn forget(self: *List, connector: u32) void {
        for (self.items[0..self.count], 0..) |*item, i| {
            if (item.connector != connector) continue;
            self.count -= 1;
            self.items[i] = self.items[self.count];
            return;
        }
    }

    pub const Next = enum {
        another_mode,
        stays_off,
        /// Not remembered: the next attempt would be the same one again.
        no_room,
    };

    /// `offered`: all modes of the display.
    pub fn add(self: *List, connector: u32, settings: *const Settings, mode: Mode, offered: []const Mode) Next {
        const item = self.find(connector, settings) orelse new: {
            self.forget(connector);
            if (self.count == self.items.len) return .no_room;
            self.items[self.count] = .{ .connector = connector, .width = settings.width, .height = settings.height, .refresh_mhz = settings.refresh_mhz };
            self.count += 1;
            break :new &self.items[self.count - 1];
        };
        if (item.count < item.modes.len and !item.has(mode)) {
            item.modes[item.count] = mode;
            item.count += 1;
        }
        item.off = item.count == item.modes.len or item.best(offered, Refused.any) == null;
        return if (item.off) .stays_off else .another_mode;
    }
};

test "native KMS refusals step down to a mode that works" {
    const t = std.testing;
    const modes = [_]Mode{
        .{ .width = 3840, .height = 2160, .refresh_mhz = 143_999 },
        .{ .width = 3840, .height = 2160, .refresh_mhz = 119_880 },
        .{ .width = 3840, .height = 2160, .refresh_mhz = 59_997 },
        .{ .width = 2560, .height = 1440, .refresh_mhz = 59_951 },
        .{ .width = 1920, .height = 1080, .refresh_mhz = 119_880 },
        .{ .width = 1920, .height = 1080, .refresh_mhz = 60_000 },
        .{ .width = 640, .height = 480, .refresh_mhz = 59_940 },
    };
    const settings: Settings = .{ .width = 3840, .height = 2160, .refresh_mhz = 143_999, .enabled = true };
    var list: List = .{};
    try t.expect(list.find(7, &settings) == null);
    const steps = [_]usize{ 0, 2, 1, 5, 6 };
    for (steps, 0..) |refused, i| {
        const next: List.Next = if (i + 1 < steps.len) .another_mode else .stays_off;
        try t.expectEqual(next, list.add(7, &settings, modes[refused], &modes));
        const item = list.find(7, &settings).?;
        // Preferred is 4K at 120 Hz: not modest, but the display's own choice.
        if (i + 1 < steps.len) try t.expectEqual(steps[i + 1], item.choose(&modes, 1).?);
    }
    try t.expect(list.find(7, &settings).?.off);
    // Another saved mode is tried as it is, and refused on its own account.
    var other = settings;
    other.refresh_mhz = 119_880;
    try t.expect(list.find(7, &other) == null);
    try t.expect(list.add(7, &other, modes[1], &modes) == .another_mode and list.count == 1);
    // Position, scale and brightness say nothing about the mode.
    other.x = 50;
    other.hdr_white = 200;
    try t.expect(list.find(7, &other) != null);
    list.forget(7);
    try t.expect(list.find(7, &other) == null and list.count == 0);
}

test "native KMS refusals end when a display has nothing else" {
    const t = std.testing;
    const modes = [_]Mode{ .{ .width = 800, .height = 600, .refresh_mhz = 60_000 }, .{ .width = 640, .height = 480, .refresh_mhz = 60_000 } };
    const settings: Settings = .{ .enabled = true };
    var list: List = .{};
    try t.expectEqual(.another_mode, list.add(1, &settings, modes[0], &modes));
    try t.expectEqual(1, list.find(1, &settings).?.choose(&modes, 0).?);
    try t.expectEqual(.stays_off, list.add(1, &settings, modes[1], &modes));
    try t.expect(list.isOff(1) and !list.isOff(2));
}

test "native KMS refusals make room when connectors are gone" {
    const t = std.testing;
    const modes = [_]Mode{.{ .width = 800, .height = 600, .refresh_mhz = 60_000 }};
    const settings: Settings = .{ .enabled = true };
    var list: List = .{};
    for (0..c.MAX_HEADS) |i| try t.expectEqual(.stays_off, list.add(@intCast(10 + i), &settings, modes[0], &modes));
    // Full is not "off": nothing was remembered, so it must not be retried.
    try t.expectEqual(.no_room, list.add(99, &settings, modes[0], &modes));
    try t.expect(!list.isOff(99));
    // The dock came back with other connectors; one display stayed.
    list.retain(&.{ 12, 99 });
    try t.expect(list.count == 1 and list.isOff(12));
    try t.expectEqual(.stays_off, list.add(99, &settings, modes[0], &modes));
}
