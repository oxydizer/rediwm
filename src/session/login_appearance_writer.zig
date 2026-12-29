//! Publish the desktop's login appearance without disk I/O on the event loop.
const std = @import("std");
const appearance = @import("login_appearance.zig");
const hdr = @import("../output/hdr_login.zig");
const png = @import("../png.zig");
const OutputConfig = @import("config").loader.OutputConfig;
const Io = std.Io;
const a = std.heap.c_allocator;
const log = std.log.scoped(.compositor);
const testing_build = @import("builtin").is_test;
const Gate = if (testing_build) struct {
    entered: Io.Event = .unset,
    released: Io.Event = .unset,
} else void;

pub const HdrSnapshot = struct {
    arena: std.heap.ArenaAllocator = .init(a),
    present: std.ArrayList(hdr.Present) = .empty,
    configs: []const OutputConfig = &.{},
    // Superseded snapshots may have turned off HDR for a connector with
    // no fresh observation. Intersection across their configured intents.
    carried_hdr_allowed: ?[]const []const u8 = null,

    pub fn addOutput(self: *HdrSnapshot, name: []const u8, evidence: ?hdr.Observed) !void {
        const alloc = self.arena.allocator();
        try self.present.append(alloc, .{ .name = try alloc.dupe(u8, name), .evidence = evidence });
    }

    pub fn setConfigs(self: *HdrSnapshot, configs: []const OutputConfig) !void {
        const alloc = self.arena.allocator();
        const copy = try alloc.alloc(OutputConfig, configs.len);
        for (copy, configs) |*out, config| out.* = .{
            .name = try alloc.dupe(u8, config.name),
            .hdr = config.hdr,
            .sdr_white = config.sdr_white,
        };
        self.configs = copy;
    }

    fn wantsHdr(self: HdrSnapshot, name: []const u8) bool {
        for (self.configs) |config| {
            if (std.mem.eql(u8, config.name, name)) return config.hdr == .on;
        }
        return false;
    }

    fn allowsCarry(self: HdrSnapshot, name: []const u8) bool {
        const allowed = self.carried_hdr_allowed orelse return true;
        for (allowed) |found| if (std.mem.eql(u8, found, name)) return true;
        return false;
    }

    /// Keep observations made before a connector disappeared while the
    /// worker was busy. A newer confirmed observation always wins.
    fn keepPendingEvidence(self: *HdrSnapshot, previous: HdrSnapshot) !void {
        const alloc = self.arena.allocator();
        var allowed: std.ArrayList([]const u8) = .empty;
        for (previous.configs) |config| {
            if (previous.wantsHdr(config.name) and previous.allowsCarry(config.name))
                try allowed.append(alloc, try alloc.dupe(u8, config.name));
        }
        self.carried_hdr_allowed = try allowed.toOwnedSlice(alloc);

        var kept: usize = 0;
        // Current outputs lead the file, so they win if it reaches its cap.
        next: for (previous.present.items) |old| {
            var observed = old.evidence orelse continue;
            observed.on = observed.on and previous.wantsHdr(old.name);
            for (self.present.items) |*new| {
                if (!std.mem.eql(u8, new.name, old.name)) continue;
                if (new.evidence == null) new.evidence = observed;
                continue :next;
            }
            // Only carry as much disconnected evidence as the file can store.
            if (kept < appearance.max_hdr_outputs) {
                try self.addOutput(old.name, observed);
                kept += 1;
            }
        }
    }

    pub fn deinit(self: *HdrSnapshot) void {
        self.arena.deinit();
    }
};

pub const Writer = struct {
    io: Io,
    path: []const u8,
    thread: std.Thread,
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    pending_theme: ?[]u8 = null,
    pending_hdr: ?HdrSnapshot = null,
    pending_wallpaper: ?png.Image = null,
    busy: bool = false,
    closing: bool = false,
    test_gate: if (testing_build) ?*Gate else void,

    pub fn create(io: Io, path: []const u8) !*Writer {
        return createGated(io, path, if (testing_build) null else {});
    }

    fn createGated(io: Io, path: []const u8, gate: if (testing_build) ?*Gate else void) !*Writer {
        const stable_path = try a.dupe(u8, path);
        errdefer a.free(stable_path);
        const self = try a.create(Writer);
        errdefer a.destroy(self);
        self.* = .{ .io = io, .path = stable_path, .thread = undefined, .test_gate = gate };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn queueTheme(self: *Writer, chosen: @import("ui").theme.Theme) !void {
        const snapshot = try appearance.themeBytes(a, chosen);
        self.mutex.lockUncancelable(self.io);
        const old = self.pending_theme;
        self.pending_theme = snapshot;
        self.mutex.unlock(self.io);
        self.ready.signal(self.io);
        if (old) |bytes| a.free(bytes);
    }

    /// For a desktop whose decoder does not write it itself. Copies `shown`.
    pub fn queueWallpaper(self: *Writer, shown: png.Image) !void {
        var copy = shown;
        copy.pixels = try a.dupe(u32, shown.pixels);
        self.mutex.lockUncancelable(self.io);
        const old = self.pending_wallpaper;
        self.pending_wallpaper = copy;
        self.mutex.unlock(self.io);
        self.ready.signal(self.io);
        if (old) |image| image.deinit(a);
    }

    fn idle(self: *const Writer) bool {
        return self.pending_theme == null and self.pending_hdr == null and self.pending_wallpaper == null;
    }

    /// Ownership transfers on success only.
    pub fn queueHdr(self: *Writer, snapshot: *HdrSnapshot) !void {
        self.mutex.lockUncancelable(self.io);
        errdefer self.mutex.unlock(self.io);
        var old = self.pending_hdr;
        if (old) |pending| try snapshot.keepPendingEvidence(pending);
        self.pending_hdr = snapshot.*;
        self.mutex.unlock(self.io);
        self.ready.signal(self.io);
        if (old) |*pending| pending.deinit();
    }

    pub fn drained(self: *Writer) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return !self.busy and self.idle();
    }

    /// Only after the event loop has stopped.
    pub fn destroy(self: *Writer) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.mutex.unlock(self.io);
        self.ready.signal(self.io);
        self.thread.join();
        a.free(self.path);
        a.destroy(self);
    }

    const Batch = struct {
        theme: ?[]u8,
        hdr: ?HdrSnapshot,
        wallpaper: ?png.Image,
    };

    fn take(self: *Writer) ?Batch {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.busy = false;
        while (self.idle() and !self.closing)
            self.ready.waitUncancelable(self.io, &self.mutex);
        if (self.idle()) return null;
        const batch: Batch = .{ .theme = self.pending_theme, .hdr = self.pending_hdr, .wallpaper = self.pending_wallpaper };
        self.pending_wallpaper = null;
        self.pending_theme = null;
        self.pending_hdr = null;
        self.busy = true;
        return batch;
    }

    fn run(self: *Writer) void {
        // The worker alone owns the last successful publication. Unplugged
        // connectors carry forward only from an actually published state.
        var carried = appearance.loadOutputs(a, self.path);
        defer if (carried) |*saved| saved.deinit();
        while (self.take()) |taken| {
            if (testing_build) if (self.test_gate) |gate| {
                gate.entered.set(self.io);
                gate.released.waitUncancelable(self.io);
            };
            if (taken.theme) |bytes| {
                defer a.free(bytes);
                appearance.saveThemeBytes(self.path, bytes) catch |err|
                    log.warn("could not save login appearance: {s}", .{@errorName(err)});
            }
            if (taken.wallpaper) |image| {
                defer image.deinit(a);
                appearance.saveWallpaper(a, self.path, image) catch |err|
                    log.warn("could not save login wallpaper: {s}", .{@errorName(err)});
            }
            if (taken.hdr) |snapshot| {
                var job = snapshot;
                defer job.deinit();
                const updated = writeHdr(self.path, job, if (carried) |saved| saved.entries else &.{}) catch |err| {
                    log.warn("could not save login display settings: {s}", .{@errorName(err)});
                    continue;
                };
                if (carried) |*old| old.deinit();
                carried = updated;
            }
        }
    }
};

fn writeHdr(path: []const u8, job: HdrSnapshot, previous: []const hdr.LoginOutput) !appearance.OutputList {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const carried = if (job.carried_hdr_allowed == null) previous else blk: {
        var list: std.ArrayList(hdr.LoginOutput) = .empty;
        for (previous) |entry| {
            var current = entry;
            if (!job.allowsCarry(entry.name)) {
                if (entry.scale == null) continue;
                current.hdr = false;
            }
            try list.append(alloc, current);
        }
        break :blk list.items;
    };
    const entries = try hdr.collect(alloc, job.present.items, carried, job.configs);
    for (entries) |*entry| entry.name = try alloc.dupe(u8, entry.name);
    try appearance.saveOutputs(alloc, path, entries);
    return .{ .arena = arena, .entries = entries };
}

test "blocked appearance writer accepts snapshots and drains the last appearance" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(path);
    try appearance.saveOutputs(alloc, path, &.{.{
        .name = "DP-3",
        .identity = 9,
        .width = 1920,
        .height = 1080,
        .refresh_mhz = 59997,
        .scale = 1.25,
        .hdr = true,
        .sdr_white = 220,
    }});
    var gate: Gate = .{};
    const writer = try Writer.createGated(io, path, &gate);
    var destroyed = false;
    defer if (!destroyed) writer.destroy();
    defer gate.released.set(io);
    try writer.queueTheme(.{ .font = "First Theme" });
    gate.entered.waitUncancelable(io);
    try writer.queueTheme(.{ .font = "Last Theme" });
    // The caller's pixels are free to change at once.
    var pixels = [_]u32{ 0xff102030, 0xff405060 };
    for (0..2) |round| {
        try writer.queueWallpaper(.{ .pixels = pixels[round..], .width = @intCast(2 - round), .height = 1, .has_alpha = true });
    }
    pixels = @splat(0);

    const observed: hdr.Observed = .{
        .on = true,
        .width = 1920,
        .height = 1080,
        .refresh_mhz = 59997,
        .scale = 1.25,
        .identity = 9,
    };
    {
        var old: HdrSnapshot = .{};
        errdefer old.deinit();
        try old.addOutput("DP-1", observed);
        try old.setConfigs(&.{
            .{ .name = "DP-1", .hdr = .on, .sdr_white = 220 },
            .{ .name = "DP-3", .hdr = .on, .sdr_white = 220 },
        });
        try writer.queueHdr(&old);
    }
    {
        var disabled: HdrSnapshot = .{};
        errdefer disabled.deinit();
        try disabled.setConfigs(&.{
            .{ .name = "DP-1", .hdr = .off },
            .{ .name = "DP-3", .hdr = .off },
        });
        try writer.queueHdr(&disabled);
    }
    {
        var newer: HdrSnapshot = .{};
        errdefer newer.deinit();
        // DP-1 was unplugged before the worker got to its first snapshot.
        try newer.addOutput("DP-2", observed);
        // Turning HDR back on while DP-1 and DP-3 are absent is not fresh
        // monitor evidence, even though their "off" snapshot coalesced.
        try newer.setConfigs(&.{
            .{ .name = "DP-1", .hdr = .on },
            .{ .name = "DP-3", .hdr = .on },
        });
        try writer.queueHdr(&newer);
    }
    try std.testing.expect(!writer.drained());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "theme.toml", .{}));
    var unchanged = appearance.loadOutputs(alloc, path) orelse return error.MissingHdrPublication;
    defer unchanged.deinit();
    try std.testing.expectEqual(@as(usize, 1), unchanged.entries.len);
    try std.testing.expect(unchanged.entries[0].hdr);

    gate.released.set(io);
    writer.destroy();
    destroyed = true;
    const theme_data = try tmp.dir.readFileAlloc(io, "theme.toml", alloc, .limited(64 * 1024));
    defer alloc.free(theme_data);
    try std.testing.expect(std.mem.indexOf(u8, theme_data, "Last Theme") != null);
    const wallpaper = try tmp.dir.readFileAlloc(io, "wallpaper.argb", alloc, .limited(64));
    defer alloc.free(wallpaper);
    try std.testing.expectEqualSlices(u8, "RWA1\x01\x00\x00\x00\x01\x00\x00\x00\x60\x50\x40\xff", wallpaper);
    var stored = appearance.loadOutputs(alloc, path) orelse return error.MissingHdrPublication;
    defer stored.deinit();
    try std.testing.expectEqual(@as(usize, 3), stored.entries.len);
    const dp_1 = hdr.monitorSetting(stored.entries, "DP-1", observed.identity).?;
    try std.testing.expectEqual(observed.scale, dp_1.scale.?);
    try std.testing.expect(!dp_1.hdr);
    try std.testing.expect(!hdr.monitorSetting(stored.entries, "DP-3", observed.identity).?.hdr);
    try std.testing.expect(hdr.monitorSetting(stored.entries, "DP-2", observed.identity) != null);
}
