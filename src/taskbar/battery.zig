//! Linux power-supply snapshots, never read during paint.
//!
//! A read is not free: the battery's `uevent` evaluates ACPI `_BST` and the AC
//! adapter's `_PSR`, measured at 1-1.5 ms of kernel CPU charged to the
//! compositor.
//! Kernel power_supply uevents (plug, unplug, charge state) trigger an
//! immediate read; capacity and time estimates are re-read on the session power policy's
//! minute tick, because many firmwares never announce percentage changes.
//! A snapshot's own time is one instantaneous reading; the power policy
//! replaces it with `battery_rate`'s estimate over recent snapshots.
const i18n = @import("i18n");
const std = @import("std");

pub const State = struct {
    valid: bool = false,
    present: bool = false,
    external_power: ?bool = null,
    percent: ?u8 = null,
    plugged: bool = false,
    charging: bool = false,
    discharging: bool = false,
    full: bool = false,
    health: ?u8 = null,
    full_wh: ?f64 = null,
    cycles: ?u32 = null,
    remaining_minutes: ?u32 = null,

    pub fn estimate(self: State, buf: []u8) ?[]const u8 {
        const minutes = self.remaining_minutes orelse return null;
        var duration_buf: [96]u8 = undefined;
        const duration = if (minutes < 60)
            i18n.fmt(&duration_buf, i18n.tr("{minutes}min"), .{ .minutes = minutes }) catch return null
        else
            i18n.fmt(&duration_buf, i18n.tr("{hours}h {minutes}min"), .{ .hours = minutes / 60, .minutes = minutes % 60 }) catch return null;
        return i18n.fmt(buf, i18n.tr("~{time} left"), .{ .time = duration }) catch null;
    }

    pub fn status(self: State) []const u8 {
        if (self.charging) return i18n.tr("Charging");
        if (self.full) return i18n.tr("Fully Charged");
        if (self.plugged) return i18n.tr("Plugged In");
        return i18n.tr("On Battery");
    }
};

/// One warning per low-battery episode, shared by every output. Missing
/// snapshots do not rearm it; only a real recovery or end of discharge does.
pub const Warning = struct {
    notified: bool = false,
    threshold: u32 = 10,

    pub const Action = enum { none, show, clear };

    pub fn update(self: *Warning, state: State) Action {
        const percent = state.percent orelse return .none;
        if (self.threshold == 0 or percent > self.threshold or !state.discharging or state.charging or state.full) {
            self.notified = false;
            return .clear;
        }
        if (self.notified) return .none;
        self.notified = true;
        return .show;
    }
};

/// How full the system's batteries are, in the units the driver reports:
/// micro-Wh with a micro-W rate, or micro-Ah with a micro-A rate.
pub const Level = struct {
    pub const Unit = enum { energy, charge };

    unit: Unit,
    now: f64,
    full: ?f64,
    /// The firmware's present rate; null when missing or zero.
    rate: ?f64,

    pub fn parse(contents: []const u8) ?Level {
        if (number(contents, "POWER_SUPPLY_ENERGY_NOW")) |now| return .{
            .unit = .energy,
            .now = now,
            .full = number(contents, "POWER_SUPPLY_ENERGY_FULL"),
            .rate = rateValue(contents, "POWER_SUPPLY_POWER_NOW"),
        };
        if (number(contents, "POWER_SUPPLY_CHARGE_NOW")) |now| return .{
            .unit = .charge,
            .now = now,
            .full = number(contents, "POWER_SUPPLY_CHARGE_FULL"),
            .rate = rateValue(contents, "POWER_SUPPLY_CURRENT_NOW"),
        };
        return null;
    }
};

fn field(contents: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, key) and line.len > key.len and line[key.len] == '=')
            return line[key.len + 1 ..];
    }
    return null;
}

pub const Snapshot = struct {
    sum: u32 = 0,
    count: u32 = 0,
    online: bool = false,
    online_known: bool = false,
    battery_count: u32 = 0,
    charging: bool = false,
    discharging: bool = false,
    full_count: u32 = 0,
    health_sum: u32 = 0,
    health_count: u32 = 0,
    energy_sum: f64 = 0,
    energy_count: u32 = 0,
    cycles: ?u32 = null,
    remaining_minutes: ?u32 = null,
    /// A pack reported its own time (fuel gauges average it themselves).
    driver_time: bool = false,
    level_sum: ?Level = null,
    level_ok: bool = true,

    pub fn add(self: *Snapshot, contents: []const u8) void {
        const kind = field(contents, "POWER_SUPPLY_TYPE") orelse return;
        // Ignore peripheral batteries (mice, keyboards, etc.).
        if (std.mem.eql(u8, field(contents, "POWER_SUPPLY_SCOPE") orelse "", "Device")) return;
        if (!std.mem.eql(u8, kind, "Battery")) {
            if (field(contents, "POWER_SUPPLY_ONLINE")) |online| {
                if (std.mem.eql(u8, online, "0") or std.mem.eql(u8, online, "1")) self.online_known = true;
                if (std.mem.eql(u8, online, "1")) self.online = true;
            }
            return;
        }
        if (std.mem.eql(u8, field(contents, "POWER_SUPPLY_PRESENT") orelse "1", "0")) return;
        self.battery_count += 1;
        const raw = std.fmt.parseInt(u32, field(contents, "POWER_SUPPLY_CAPACITY") orelse return, 10) catch return;
        // ACPI computes capacity from ENERGY_NOW / ENERGY_FULL; on a worn pack
        // the firmware's stale "full" estimate makes this read 101% or more.
        // Clamp instead of rejecting, or the battery icon disappears.
        const percent = @min(raw, 100);
        self.sum += percent;
        self.count += 1;
        self.remaining_minutes = estimateMinutes(contents);
        if (driverMinutes(contents) != null) self.driver_time = true;
        self.addLevel(contents);
        if (std.mem.eql(u8, field(contents, "POWER_SUPPLY_STATUS") orelse "", "Charging")) self.charging = true;
        if (std.mem.eql(u8, field(contents, "POWER_SUPPLY_STATUS") orelse "", "Discharging")) self.discharging = true;
        if (std.mem.eql(u8, field(contents, "POWER_SUPPLY_STATUS") orelse "", "Full")) self.full_count += 1;
        const energy = number(contents, "POWER_SUPPLY_ENERGY_FULL");
        const charge = number(contents, "POWER_SUPPLY_CHARGE_FULL");
        const full = energy orelse charge;
        const design = number(contents, if (energy != null) "POWER_SUPPLY_ENERGY_FULL_DESIGN" else "POWER_SUPPLY_CHARGE_FULL_DESIGN");
        if (full) |full_value| if (design) |design_value| {
            if (design_value > 0 and full_value > 0) {
                self.health_sum += @intFromFloat(@round(@min(100, full_value / design_value * 100)));
                self.health_count += 1;
            }
        };
        // Charge-only drivers need the nominal voltage to express Wh.
        const capacity_wh = if (energy) |value| value / 1_000_000 else if (charge) |coulombs| blk: {
            const voltage = number(contents, "POWER_SUPPLY_VOLTAGE_MIN_DESIGN") orelse break :blk null;
            break :blk @as(?f64, coulombs * voltage / 1_000_000_000_000);
        } else null;
        if (capacity_wh) |value| if (value > 0) {
            self.energy_sum += value;
            self.energy_count += 1;
        };
        self.cycles = std.fmt.parseInt(u32, field(contents, "POWER_SUPPLY_CYCLE_COUNT") orelse "", 10) catch null;
    }

    fn addLevel(self: *Snapshot, contents: []const u8) void {
        const reading = Level.parse(contents) orelse {
            self.level_ok = false;
            return;
        };
        const sum = self.level_sum orelse {
            self.level_sum = reading;
            return;
        };
        if (sum.unit != reading.unit) {
            self.level_ok = false;
            return;
        }
        self.level_sum = .{
            .unit = sum.unit,
            .now = sum.now + reading.now,
            .full = if (sum.full != null and reading.full != null) sum.full.? + reading.full.? else null,
            .rate = if (sum.rate != null and reading.rate != null) sum.rate.? + reading.rate.? else null,
        };
    }

    /// The level of every system battery together, when they share units.
    pub fn level(self: Snapshot) ?Level {
        return if (self.level_ok) self.level_sum else null;
    }

    pub fn state(self: Snapshot) State {
        return .{
            .valid = true,
            .present = self.battery_count > 0,
            .external_power = if (self.online_known) self.online else if (self.charging) true else if (self.discharging) false else null,
            // Equal-pack average when more than one system battery is present.
            .percent = if (self.count == 0) null else @intCast((self.sum + self.count / 2) / self.count),
            .plugged = self.online or self.charging,
            .charging = self.charging,
            .discharging = self.discharging and !self.charging,
            .full = self.count > 0 and self.full_count == self.count,
            .health = if (self.count > 0 and self.health_count == self.count) @intCast((self.health_sum + self.count / 2) / self.count) else null,
            .full_wh = if (self.count > 0 and self.energy_count == self.count) self.energy_sum else null,
            // Cycle counts belong to a pack; summing them is misleading.
            .cycles = if (self.count == 1) self.cycles else null,
            // A pack's time is not a system estimate with multiple batteries.
            .remaining_minutes = if (self.count == 1) self.remaining_minutes else null,
        };
    }
};

fn number(contents: []const u8, key: []const u8) ?f64 {
    const value = std.fmt.parseInt(u64, field(contents, key) orelse return null, 10) catch return null;
    return @floatFromInt(value);
}

/// Some drivers sign the present rate (negative while discharging).
fn rateValue(contents: []const u8, key: []const u8) ?f64 {
    const value = std.fmt.parseInt(i64, field(contents, key) orelse return null, 10) catch return null;
    if (value == 0) return null;
    return @floatFromInt(@abs(value));
}

fn driverMinutes(contents: []const u8) ?u32 {
    const status = field(contents, "POWER_SUPPLY_STATUS") orelse return null;
    const time_keys = if (std.mem.eql(u8, status, "Charging"))
        [_][]const u8{ "POWER_SUPPLY_TIME_TO_FULL_NOW", "POWER_SUPPLY_TIME_TO_FULL_AVG" }
    else if (std.mem.eql(u8, status, "Discharging"))
        [_][]const u8{ "POWER_SUPPLY_TIME_TO_EMPTY_NOW", "POWER_SUPPLY_TIME_TO_EMPTY_AVG" }
    else
        return null;
    for (time_keys) |key| {
        if (number(contents, key)) |seconds| {
            if (minutesFromHours(seconds / 3600)) |minutes| return minutes;
        }
    }
    return null;
}

// Driver times are seconds; capacity/rate pairs are micro-Wh/micro-W or
// micro-Ah/micro-A. Keep pairs in the same units, with no voltage guesswork.
fn estimateMinutes(contents: []const u8) ?u32 {
    const status = field(contents, "POWER_SUPPLY_STATUS") orelse return null;
    const charging = std.mem.eql(u8, status, "Charging");
    if (!charging and !std.mem.eql(u8, status, "Discharging")) return null;
    if (driverMinutes(contents)) |minutes| return minutes;
    const pairs = [_][3][]const u8{
        .{ "POWER_SUPPLY_ENERGY_NOW", "POWER_SUPPLY_ENERGY_FULL", "POWER_SUPPLY_POWER_NOW" },
        .{ "POWER_SUPPLY_CHARGE_NOW", "POWER_SUPPLY_CHARGE_FULL", "POWER_SUPPLY_CURRENT_NOW" },
    };
    for (pairs) |keys| {
        const now = number(contents, keys[0]) orelse continue;
        const rate = rateValue(contents, keys[2]) orelse continue;
        if (rate <= 0) continue;
        const remaining = if (charging) (number(contents, keys[1]) orelse continue) - now else now;
        if (minutesFromHours(remaining / rate)) |minutes| return minutes;
    }
    return null;
}

pub fn minutesFromHours(hours: f64) ?u32 {
    // Reject missing/invalid rates and avoid overflowing on broken firmware.
    const minutes = @ceil(hours * 60);
    if (!std.math.isFinite(minutes) or minutes <= 0 or minutes > std.math.maxInt(u32)) return null;
    return @intFromFloat(minutes);
}

pub fn scan(io: std.Io, allocator: std.mem.Allocator) ?Snapshot {
    var dir = std.Io.Dir.cwd().openDir(io, "/sys/class/power_supply", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var snapshot: Snapshot = .{};
    var entries = dir.iterate();
    while (entries.next(io) catch return null) |entry| {
        var path_buf: [512]u8 = undefined;
        // A HID peripheral battery's uevent can send a synchronous GET_REPORT
        // to the device; `scope` is static, so check it before reading that.
        const scope_path = std.fmt.bufPrint(&path_buf, "{s}/scope", .{entry.name}) catch continue;
        var scope_buf: [16]u8 = undefined;
        if (dir.readFile(io, scope_path, &scope_buf)) |scope| {
            if (std.mem.eql(u8, std.mem.trimEnd(u8, scope, "\n"), "Device")) continue;
        } else |_| {}
        const path = std.fmt.bufPrint(&path_buf, "{s}/uevent", .{entry.name}) catch continue;
        const contents = dir.readFileAlloc(io, path, allocator, .limited(16384)) catch return null;
        defer allocator.free(contents);
        snapshot.add(contents);
    }
    return snapshot;
}

pub const openUeventSocket = @import("platform").power_supply.openUeventSocket;
pub const drainUevents = @import("platform").power_supply.drainUevents;
pub const isSystemPowerSupplyUevent = @import("platform").power_supply.isSystemPowerSupplyUevent;

test {
    _ = @import("battery_tests.zig");
    _ = @import("battery_rate.zig");
}
