//! Ordered taskbar sections. Hidden items keep their section and order.
const std = @import("std");

pub const Section = enum { left, center, right };
pub const Item = enum {
    battery,
    wifi,
    volume,
    clock,
    start,
    windows,
    tray,
    power,
    capture,
    wired,
    input_source,
    /// Switches between Canvas and the last tiled mode and shows the current mode.
    desktop_mode,
    /// File copies and other transfers: a progress ring and their panel.
    transfers,
    /// Native notification center and unread badge.
    notifications,

    pub fn label(item: Item) []const u8 {
        return switch (item) {
            .battery => "Battery",
            .wifi => "Wi-Fi",
            .volume => "Volume",
            .clock => "Clock",
            .start => "Start button",
            .windows => "Window list",
            .tray => "Application tray",
            .power => "Power",
            .capture => "Screen capture",
            .wired => "Ethernet",
            .input_source => "Keyboard layout",
            .desktop_mode => "Desktop mode",
            .transfers => "Transfers",
            .notifications => "Notifications",
        };
    }

    /// The network items can be automatic: shown while their hardware (a
    /// wireless adapter, a connected cable) is there. The input source item
    /// shows while there is more than one source to switch between, and
    /// Transfers while there are transfers or finished ones to clear.
    pub fn canAutomate(item: Item) bool {
        return item == .wifi or item == .wired or item == .input_source or item == .transfers;
    }
};
pub const count = @typeInfo(Item).@"enum".field_names.len;

/// What the network hardware offers right now; decides automatic items.
pub const Presence = struct {
    wifi: bool = false,
    wired: bool = false,
    /// More than one keyboard layout or input method to switch between.
    input_sources: bool = false,
    /// Files reports transfers, or finished ones wait to be cleared.
    transfers: bool = false,
};

pub const Config = struct {
    order: [count]Item = .{ .start, .windows, .capture, .tray, .transfers, .battery, .wifi, .wired, .desktop_mode, .input_source, .volume, .clock, .power, .notifications },
    visible: [count]bool = .{ true, true, true, true, true, true, true, false, true, true, true, false, true, true },
    sections: [count]Section = .{ .right, .right, .right, .right, .left, .left, .right, .right, .right, .right, .right, .right, .right, .right },
    /// An automatic item follows `Presence` instead of `visible`. An explicit
    /// choice (a plain or `-` entry) clears it; it is written as `~`.
    auto: [count]bool = .{ false, true, false, false, false, false, false, false, false, true, true, false, true, false },

    /// One keyboard step: swap with the neighbor in the same section, or at
    /// a section's end step into the next section over (an empty one too).
    pub fn move(config: *Config, index: usize, right: bool) void {
        if (index >= count) return;
        const item = config.order[index];
        const other = if (right) index + 1 else index -% 1;
        if (other < count and config.section(config.order[other]) == config.section(item)) {
            std.mem.swap(Item, &config.order[index], &config.order[other]);
            return;
        }
        // The item is at its section's edge, so the order stays grouped.
        const zone = @backingInt(config.section(item));
        if (right and zone < 2) config.sections[@backingInt(item)] = @fromBackingInt(@intCast(zone + 1));
        if (!right and zone > 0) config.sections[@backingInt(item)] = @fromBackingInt(@intCast(zone - 1));
    }

    /// Puts the item at `from` into `zone` as its `slot`th item, counted
    /// without it (clamped to the end), and returns its new index.
    pub fn place(config: *Config, from: usize, zone: Section, slot: usize) usize {
        const item = config.order[from];
        var rest: [count - 1]Item = undefined;
        @memcpy(rest[0..from], config.order[0..from]);
        @memcpy(rest[from..], config.order[from + 1 ..]);
        var at: usize = 0;
        while (at < rest.len and @backingInt(config.section(rest[at])) < @backingInt(zone)) at += 1;
        var taken: usize = 0;
        while (at < rest.len and config.section(rest[at]) == zone and taken < slot) : (taken += 1) at += 1;
        config.sections[@backingInt(item)] = zone;
        @memcpy(config.order[0..at], rest[0..at]);
        config.order[at] = item;
        @memcpy(config.order[at + 1 ..], rest[at..]);
        return at;
    }

    pub fn section(config: Config, item: Item) Section {
        return config.sections[@backingInt(item)];
    }

    pub fn normalize(config: *Config) void {
        const previous = config.order;
        var index: usize = 0;
        for (std.enums.values(Section)) |zone| for (previous) |item| {
            if (config.section(item) != zone) continue;
            config.order[index] = item;
            index += 1;
        };
    }

    pub fn setSection(config: *Config, item: Item, zone: Section) void {
        config.sections[@backingInt(item)] = zone;
        config.normalize();
    }

    pub fn shown(config: Config, item: Item) bool {
        return config.visible[@backingInt(item)];
    }

    /// `shown`, with an automatic item following the hardware.
    pub fn resolved(config: Config, item: Item, presence: Presence) bool {
        const id = @backingInt(item);
        if (!config.auto[id]) return config.visible[id];
        return switch (item) {
            .wifi => presence.wifi,
            .wired => presence.wired,
            .input_source => presence.input_sources,
            .transfers => presence.transfers,
            else => config.visible[id],
        };
    }

    /// A copy whose `visible` is what is really shown, so layout code that
    /// reads `shown` needs no idea of automatic items.
    pub fn effective(config: Config, presence: Presence) Config {
        var result = config;
        for (std.enums.values(Item)) |item| result.visible[@backingInt(item)] = config.resolved(item, presence);
        result.auto = @splat(false);
        return result;
    }

    /// An explicit on/off choice, which ends automatic behavior for the item.
    pub fn setVisible(config: *Config, item: Item, on: bool) void {
        config.visible[@backingInt(item)] = on;
        config.auto[@backingInt(item)] = false;
    }

    /// New lists use section:item. The original four-item lists remain valid.
    /// A minus prefix hides an item without forgetting its placement; a tilde
    /// makes Wi-Fi or Ethernet follow the hardware. The old `network` entry
    /// is the Wi-Fi item: shown becomes automatic, hidden stays hidden.
    pub fn parse(value: []const u8) !Config {
        const raw = std.mem.trim(u8, value, " \t\r");
        if (raw.len < 2 or raw[0] != '[' or raw[raw.len - 1] != ']') return error.InvalidValue;
        var result: Config = .{};
        var order: [count]Item = undefined;
        var seen = @as([count]bool, @splat(false));
        var legacy = true;
        var removed_capture_folders = false;
        var tokens = std.mem.splitScalar(u8, raw[1 .. raw.len - 1], ',');
        var index: usize = 0;
        while (tokens.next()) |token| {
            const entry = std.mem.trim(u8, token, " \t\r");
            if (entry.len < 3 or entry[0] != '"' or entry[entry.len - 1] != '"') return error.InvalidValue;
            var name = entry[1 .. entry.len - 1];
            const visible = name[0] != '-';
            const automatic = name[0] == '~';
            if (!visible or automatic) name = name[1..];
            if (name.len == 0) return error.InvalidValue;
            var zone: ?Section = null;
            if (std.mem.indexOfScalar(u8, name, ':')) |colon| {
                zone = std.meta.stringToEnum(Section, name[0..colon]) orelse return error.InvalidValue;
                name = name[colon + 1 ..];
                legacy = false;
            }
            // The short-lived capture-folder tray item is now represented by
            // the existing Screen capture controls. Preserve other placements.
            if (std.mem.eql(u8, name, "capture_folders")) {
                if (removed_capture_folders or automatic) return error.InvalidValue;
                removed_capture_folders = true;
                continue;
            }
            if (index >= count) return error.InvalidValue;
            const renamed = std.mem.eql(u8, name, "network");
            const item = if (renamed) Item.wifi else std.meta.stringToEnum(Item, name) orelse return error.InvalidValue;
            const id = @backingInt(item);
            if (seen[id] or (automatic and !item.canAutomate())) return error.InvalidValue;
            if (id >= 4) legacy = false;
            seen[id] = true;
            order[index] = item;
            result.visible[id] = visible;
            if (item.canAutomate()) result.auto[id] = automatic or (renamed and visible);
            if (zone) |target| result.sections[id] = target;
            index += 1;
        }
        if (legacy and index == 4) {
            result.order = .{ .start, .windows, .tray, order[0], order[1], order[2], order[3], .power, .capture, .wired, .input_source, .desktop_mode, .transfers, .notifications };
        } else {
            // Older lists can omit Power, Screen capture, Ethernet, the
            // keyboard layout, the desktop mode and Transfers. Every other
            // item remains required, so incomplete lists still fail closed.
            for (std.enums.values(Item)) |item| {
                if (!optional(item) and !seen[@backingInt(item)]) return error.InvalidValue;
            }
            @memcpy(result.order[0..index], order[0..index]);
            for ([_]Item{ .power, .capture, .wired, .input_source, .desktop_mode, .transfers, .notifications }) |item| {
                if (seen[@backingInt(item)]) continue;
                result.order[index] = item;
                index += 1;
            }
        }
        result.normalize();
        if (!seen[@backingInt(Item.capture)]) {
            // Introduce the indicator at the start of the right section,
            // retaining the order, section and visibility of existing items.
            for (result.order, 0..) |item, i| {
                if (item == .capture) {
                    _ = result.place(i, .right, 0);
                    break;
                }
            }
        }
        if (!seen[@backingInt(Item.wired)]) {
            // Ethernet joins right after Wi-Fi, in its section, automatic.
            const zone = result.section(.wifi);
            var slot: usize = 0;
            for (result.order) |item| {
                if (item == .wired) continue;
                if (result.section(item) == zone) slot += 1;
                if (item == .wifi) break;
            }
            for (result.order, 0..) |item, i| {
                if (item == .wired) {
                    _ = result.place(i, zone, slot);
                    break;
                }
            }
        }
        if (!seen[@backingInt(Item.input_source)]) {
            // The keyboard layout joins right before Volume, in its section,
            // automatic: one layout shows nothing new.
            const zone = result.section(.volume);
            var slot: usize = 0;
            for (result.order) |item| {
                if (item == .input_source) continue;
                if (item == .volume) break;
                if (result.section(item) == zone) slot += 1;
            }
            for (result.order, 0..) |item, i| {
                if (item == .input_source) {
                    _ = result.place(i, zone, slot);
                    break;
                }
            }
            result.visible[@backingInt(Item.input_source)] = true;
            result.auto[@backingInt(Item.input_source)] = true;
        }
        if (!seen[@backingInt(Item.desktop_mode)]) {
            // The desktop mode joins hidden, right before the keyboard
            // layout in its section: nothing changes until it is turned on.
            const zone = result.section(.input_source);
            var slot: usize = 0;
            for (result.order) |item| {
                if (item == .desktop_mode) continue;
                if (item == .input_source) break;
                if (result.section(item) == zone) slot += 1;
            }
            for (result.order, 0..) |item, i| {
                if (item == .desktop_mode) {
                    _ = result.place(i, zone, slot);
                    break;
                }
            }
            result.visible[@backingInt(Item.desktop_mode)] = false;
        }
        if (!seen[@backingInt(Item.transfers)]) {
            // Transfers joins right before the battery in its section,
            // automatic: it shows only while there is something to show.
            const zone = result.section(.battery);
            var slot: usize = 0;
            for (result.order) |item| {
                if (item == .transfers) continue;
                if (item == .battery) break;
                if (result.section(item) == zone) slot += 1;
            }
            for (result.order, 0..) |item, i| {
                if (item == .transfers) {
                    _ = result.place(i, zone, slot);
                    break;
                }
            }
            result.visible[@backingInt(Item.transfers)] = true;
            result.auto[@backingInt(Item.transfers)] = true;
        }
        return result;
    }

    fn optional(item: Item) bool {
        return item == .power or item == .capture or item == .wired or item == .input_source or item == .desktop_mode or item == .transfers or item == .notifications;
    }

    pub fn serialize(config: Config, allocator: std.mem.Allocator) ![]u8 {
        var buffer: std.Io.Writer.Allocating = .init(allocator);
        errdefer buffer.deinit();
        try buffer.writer.writeByte('[');
        for (config.order, 0..) |item, i| {
            if (i > 0) try buffer.writer.writeAll(", ");
            try buffer.writer.print("\"{s}{s}:{s}\"", .{ if (config.auto[@backingInt(item)]) "~" else if (config.shown(item)) "" else "-", @tagName(config.section(item)), @tagName(item) });
        }
        try buffer.writer.writeByte(']');
        return buffer.toOwnedSlice();
    }
};

pub const Layout = struct {
    x: [count]?f32 = @splat(null),
    widths: [count]f32 = @splat(0),
};

fn spacing(first: Item, second: Item, gap: f32, clock_gap: f32) f32 {
    return if (first == .clock or second == .clock) clock_gap else gap;
}

/// Center the middle group on the output, moving it only to avoid the edges.
/// The window list gives up width before any fixed control does.
pub fn arrange(config: Config, left: f32, right: f32, center: f32, widths: [count]f32, gap: f32, clock_gap: f32) Layout {
    var result: Layout = .{};
    var totals: [3]f32 = @splat(0);
    var previous: [3]?Item = @splat(null);
    for (config.order) |item| {
        const id = @backingInt(item);
        if (!config.shown(item) or widths[id] <= 0) continue;
        const zone = @backingInt(config.section(item));
        if (previous[zone]) |earlier| totals[zone] += spacing(earlier, item, gap, clock_gap);
        totals[zone] += widths[id];
        result.widths[id] = widths[id];
        previous[zone] = item;
    }
    var groups: usize = 0;
    for (totals) |total| if (total > 0) {
        groups += 1;
    };
    const zones_gap = @as(f32, @floatFromInt(groups -| 1)) * clock_gap;
    const overflow = @max(0, totals[0] + totals[1] + totals[2] + zones_gap - (right - left));
    const wid = @backingInt(Item.windows);
    const shrink = @min(result.widths[wid], overflow);
    result.widths[wid] -= shrink;
    totals[@backingInt(config.section(.windows))] -= shrink;
    const middle_min = left + totals[0] + (if (totals[0] > 0) clock_gap else @as(f32, 0));
    const middle_max = right - totals[2] - (if (totals[2] > 0) clock_gap else @as(f32, 0)) - totals[1];
    var cursor = [3]f32{ left, std.math.clamp(center - totals[1] / 2, middle_min, @max(middle_min, middle_max)), right - totals[2] };
    previous = @splat(null);
    for (config.order) |item| {
        const id = @backingInt(item);
        if (!config.shown(item) or widths[id] <= 0) continue;
        const zone = @backingInt(config.section(item));
        if (previous[zone]) |earlier| cursor[zone] += spacing(earlier, item, gap, clock_gap);
        result.x[id] = cursor[zone];
        cursor[zone] += result.widths[id];
        previous[zone] = item;
    }
    return result;
}

test "taskbar sections and hidden state round trip, migrate old lists and reject malformed lists" {
    var config: Config = .{};
    try std.testing.expect(!config.shown(.power));
    try std.testing.expect(config.shown(.capture));
    try std.testing.expectEqual(Section.right, config.section(.capture));
    try std.testing.expectEqual(Item.capture, config.order[2]);
    try std.testing.expectEqual(Section.right, config.section(.power));
    const previous = try Config.parse("[\"left:start\", \"left:windows\", \"right:tray\", \"right:battery\", \"right:network\", \"right:volume\", \"right:clock\"]");
    try std.testing.expectEqualDeep(config, previous);
    const previous_eight = try Config.parse("[\"left:start\", \"left:windows\", \"right:tray\", \"right:battery\", \"right:network\", \"right:volume\", \"right:clock\", \"-right:power\"]");
    try std.testing.expectEqualDeep(config, previous_eight);
    try std.testing.expectEqual(Item.wired, config.order[7]);
    config.visible[@backingInt(Item.power)] = true;
    config.visible[@backingInt(Item.capture)] = false;
    config.setSection(.capture, .center);
    config.setSection(.volume, .left);
    config.move(1, false);
    config.setVisible(.volume, false);
    config.setVisible(.wired, false);
    const encoded = try config.serialize(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualDeep(config, try Config.parse(encoded));
    const legacy = try Config.parse("[\"clock\", \"-network\", \"battery\", \"volume\"]");
    try std.testing.expectEqual(Section.left, legacy.section(.start));
    try std.testing.expectEqual(Section.left, legacy.section(.windows));
    try std.testing.expectEqual(Item.clock, legacy.order[4]);
    try std.testing.expect(legacy.shown(.capture));
    try std.testing.expectEqual(Item.capture, legacy.order[2]);
    try std.testing.expect(!legacy.shown(.wifi));
    try std.testing.expect(!legacy.auto[@backingInt(Item.wifi)]);
    try std.testing.expect(legacy.auto[@backingInt(Item.wired)]);
    try std.testing.expect(!legacy.shown(.power));
    // Drops land anywhere; keyboard steps cross into the next section at an edge.
    var moved: Config = .{};
    try std.testing.expectEqual(@as(usize, 1), moved.place(11, .left, 1));
    try std.testing.expectEqualSlices(Item, &.{ .start, .clock, .windows, .capture, .tray, .transfers, .battery, .wifi, .wired, .desktop_mode, .input_source, .volume, .power, .notifications }, &moved.order);
    try std.testing.expectEqual(Section.left, moved.section(.clock));
    moved.move(2, true);
    try std.testing.expectEqual(Section.center, moved.section(.windows));
    try std.testing.expectEqual(@as(usize, 13), moved.place(2, .right, 13));
    try std.testing.expectEqual(Item.windows, moved.order[13]);
    for ([_][]const u8{ "[]", "[\"battery\", \"network\", \"volume\", \"volume\"]", "[\"battery\", \"network\", \"volume\", \"chevron\"]", "[\"left:battery\", \"network\", \"volume\", \"clock\"]", "[\"~battery\", \"network\", \"volume\", \"clock\"]" }) |bad| {
        try std.testing.expectError(error.InvalidValue, Config.parse(bad));
    }
}

test "the keyboard layout item joins old lists before Volume and follows the source count" {
    const old = try Config.parse("[\"left:start\", \"left:windows\", \"right:tray\", \"right:battery\", \"~right:wifi\", \"~right:wired\", \"center:volume\", \"right:clock\"]");
    const at = std.mem.indexOfScalar(Item, &old.order, .input_source).?;
    try std.testing.expectEqual(Item.volume, old.order[at + 1]);
    try std.testing.expectEqual(Section.center, old.section(.input_source));
    try std.testing.expect(old.auto[@backingInt(Item.input_source)]);
    try std.testing.expect(!old.resolved(.input_source, .{}));
    try std.testing.expect(old.resolved(.input_source, .{ .input_sources = true }));
    var config: Config = .{};
    config.setVisible(.input_source, false);
    try std.testing.expect(!config.resolved(.input_source, .{ .input_sources = true }));
    const encoded = try config.serialize(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualDeep(config, try Config.parse(encoded));
}

test "the desktop mode item joins old lists hidden, before the keyboard layout" {
    const old = try Config.parse("[\"left:start\", \"left:windows\", \"right:tray\", \"right:battery\", \"~right:wifi\", \"~right:wired\", \"~center:input_source\", \"center:volume\", \"right:clock\"]");
    const at = std.mem.indexOfScalar(Item, &old.order, .desktop_mode).?;
    try std.testing.expectEqual(Item.input_source, old.order[at + 1]);
    try std.testing.expectEqual(Section.center, old.section(.desktop_mode));
    try std.testing.expect(!old.shown(.desktop_mode));
    try std.testing.expect(!old.resolved(.desktop_mode, .{ .wifi = true, .wired = true, .input_sources = true }));
    try std.testing.expect(!Item.desktop_mode.canAutomate());
    var config: Config = .{};
    try std.testing.expect(!config.shown(.desktop_mode));
    config.setVisible(.desktop_mode, true);
    const encoded = try config.serialize(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"right:desktop_mode\"") != null);
    try std.testing.expectEqualDeep(config, try Config.parse(encoded));
    try std.testing.expectError(error.InvalidValue, Config.parse("[\"left:start\", \"left:windows\", \"right:tray\", \"right:battery\", \"right:wifi\", \"right:volume\", \"right:clock\", \"~right:desktop_mode\"]"));
}

test "Transfers joins old lists automatic, before the battery" {
    const old = try Config.parse("[\"left:start\", \"left:windows\", \"right:tray\", \"center:battery\", \"~right:wifi\", \"right:volume\", \"right:clock\"]");
    const at = std.mem.indexOfScalar(Item, &old.order, .transfers).?;
    try std.testing.expectEqual(Item.battery, old.order[at + 1]);
    try std.testing.expectEqual(Section.center, old.section(.transfers));
    try std.testing.expect(!old.resolved(.transfers, .{}));
    try std.testing.expect(old.resolved(.transfers, .{ .transfers = true }));
    var config: Config = .{};
    config.setVisible(.transfers, false);
    try std.testing.expect(!config.resolved(.transfers, .{ .transfers = true }));
    const encoded = try config.serialize(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"-right:transfers\"") != null);
    try std.testing.expectEqualDeep(config, try Config.parse(encoded));
}

test "wifi and ethernet follow the hardware until the user decides" {
    var config: Config = .{};
    try std.testing.expect(!config.resolved(.wifi, .{}));
    try std.testing.expect(config.resolved(.wifi, .{ .wifi = true }));
    try std.testing.expect(config.resolved(.wired, .{ .wired = true }));
    try std.testing.expect(!config.resolved(.wired, .{ .wifi = true }));
    // Other items ignore the hardware.
    try std.testing.expect(config.resolved(.volume, .{}));
    try std.testing.expect(!config.resolved(.power, .{ .wifi = true, .wired = true }));
    config.setVisible(.wifi, true);
    try std.testing.expect(config.resolved(.wifi, .{}));
    config.setVisible(.wired, false);
    try std.testing.expect(!config.resolved(.wired, .{ .wired = true }));
    // Automatic and explicit entries survive a round trip; the old name migrates.
    const text = "[\"left:start\", \"left:windows\", \"right:tray\", \"right:battery\", \"~right:wifi\", \"-right:wired\", \"right:volume\", \"right:clock\"]";
    const parsed = try Config.parse(text);
    try std.testing.expect(parsed.auto[@backingInt(Item.wifi)] and !parsed.auto[@backingInt(Item.wired)] and !parsed.shown(.wired));
    const encoded = try parsed.serialize(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualDeep(parsed, try Config.parse(encoded));
    const old = try Config.parse("[\"left:start\", \"left:windows\", \"right:tray\", \"right:battery\", \"center:network\", \"right:volume\", \"right:clock\"]");
    try std.testing.expect(old.auto[@backingInt(Item.wifi)] and old.auto[@backingInt(Item.wired)]);
    try std.testing.expectEqual(Section.center, old.section(.wired));
    const wifi_at = std.mem.indexOfScalar(Item, &old.order, .wifi).?;
    try std.testing.expectEqual(Item.wired, old.order[wifi_at + 1]);
}

test "taskbar defaults windows left, supports centering and shrinks windows before fixed items" {
    var config: Config = .{};
    const widths = [count]f32{ 0, 34, 34, 96, 42, 200, 0, 34, 120, 0, 0, 0, 0, 0 };
    const defaults = arrange(config, 4, 980, 500, widths, 6, 16);
    try std.testing.expectEqual(@as(?f32, 52), defaults.x[@backingInt(Item.windows)]);
    try std.testing.expect(defaults.x[@backingInt(Item.capture)].? + 120 <= defaults.x[@backingInt(Item.wifi)].?);
    config.setSection(.windows, .center);
    const full = arrange(config, 4, 980, 500, widths, 6, 16);
    try std.testing.expectEqual(@as(?f32, 400), full.x[@backingInt(Item.windows)]);
    try std.testing.expectEqual(@as(?f32, 884), full.x[@backingInt(Item.clock)]);
    config.setSection(.clock, .center);
    config.setSection(.wifi, .left);
    const moved = arrange(config, 4, 980, 500, widths, 6, 16);
    try std.testing.expectEqual(@as(?f32, 52), moved.x[@backingInt(Item.wifi)]);
    const crowded = arrange(config, 4, 400, 200, .{ 0, 34, 34, 96, 42, 1000, 0, 34, 120, 0, 0, 0, 0, 0 }, 6, 16);
    try std.testing.expect(crowded.widths[@backingInt(Item.windows)] < 1000);
    try std.testing.expect(crowded.x[@backingInt(Item.clock)].? + 96 <= crowded.x[@backingInt(Item.volume)].? - 16);
    config.visible = @splat(false);
    try std.testing.expectEqualDeep(Layout{}, arrange(config, 4, 980, 500, widths, 6, 16));
}

test "notification center is shown on migration and can be hidden" {
    const old = try Config.parse("[\"left:start\", \"left:windows\", \"right:tray\", \"right:battery\", \"right:wifi\", \"right:volume\", \"right:clock\"]");
    try std.testing.expect(old.shown(.notifications));
    try std.testing.expectEqual(Section.right, old.section(.notifications));
    var config = old;
    config.setVisible(.notifications, false);
    const encoded = try config.serialize(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualDeep(config, try Config.parse(encoded));
}

test "obsolete capture folder item does not discard the saved layout" {
    const old = try Config.parse("[\"left:start\", \"left:windows\", \"right:tray\", \"center:battery\", \"~right:wifi\", \"right:volume\", \"right:clock\", \"right:capture_folders\"]");
    try std.testing.expectEqual(Section.center, old.section(.battery));
    const encoded = try old.serialize(std.testing.allocator);
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "capture_folders") == null);
}
