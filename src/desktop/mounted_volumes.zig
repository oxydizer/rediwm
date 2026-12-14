//! The desktop consumes the same storage records as the Files sidebar.
const std = @import("std");
const volumes = @import("../storage/volumes.zig");
const mounts = @import("platform").mounts;
const icons = @import("../icon_cache.zig");
const theme = @import("../icon_theme.zig");
const layout = @import("config.zig");
const watcher = @import("watcher.zig");
const a = std.heap.c_allocator;

pub const Target = struct { mount_id: u64, revision: u64 };
pub const Entry = struct {
    target: Target,
    /// Empty for volumes without an unambiguous durable identity.
    layout_key: []const u8 = "",
};

/// Owned and polled by the desktop worker. The transport itself is detached.
pub const Storage = struct {
    revision: u64 = 0,
    monitor: ?volumes.Monitor = null,
    records: []const volumes.Record = &.{},
    mount_fd: c_int = -1,
    pending: ?Pending = null,

    pub const Pending = struct {
        object: [160]u8 = @splat(0),
        name: [160]u8 = @splat(0),
    };

    pub fn deinit(self: *Storage) void {
        if (self.monitor) |monitor| monitor.stop();
        volumes.freeRecords(self.records);
        if (self.mount_fd >= 0) _ = std.c.close(self.mount_fd);
        self.* = .{};
    }

    pub fn setRevision(self: *Storage, revision: u64, env: std.process.Environ) bool {
        if (self.pending != null) {
            const changed = self.revision != revision;
            self.revision = revision;
            return changed;
        }
        if (self.revision == revision and !(revision & 1 == 0 and self.monitor != null)) return false;
        self.deinit();
        self.revision = revision;
        if (revision & 1 != 0 and !volumes.disabled(env)) {
            self.monitor = volumes.Monitor.start();
            if (self.monitor != null) self.mount_fd = mounts.openChanges() orelse -1;
        }
        return true;
    }

    pub fn monitorFd(self: *const Storage) c_int {
        return if (self.monitor) |monitor| monitor.wakeFd() else -1;
    }

    pub fn drain(self: *Storage) bool {
        const monitor = self.monitor orelse return false;
        monitor.clearWake();
        const records = monitor.takeRecords() orelse return false;
        volumes.freeRecords(self.records);
        self.records = records;
        return true;
    }

    pub fn append(self: *const Storage, mem: std.mem.Allocator, list: *std.ArrayList(watcher.Item), saved: []const u8, cfg: theme.Config, io: std.Io, size: i32) !void {
        if (self.revision & 1 == 0 or self.records.len == 0) return;
        var table = mounts.Table.load(a);
        defer if (table) |*owned| owned.deinit();
        for (self.records) |*record| {
            const path = eligiblePath(record) orelse continue;
            const id = mountId(if (table) |*owned| owned else null, record, path) orelse continue;
            if (containsMount(list.items, id, path)) continue;
            const stable = try stableKey(mem, self.records, record);
            var label_buf: [160]u8 = undefined;
            const label = volumes.deviceLabel(volumes.nameOf(record), record.size, &label_buf);
            try list.append(mem, .{
                .path = try mem.dupe(u8, path),
                .name = try mem.dupe(u8, label),
                .icon = appearance(record, cfg, io, size),
                .volume = .{ .target = .{ .mount_id = id, .revision = self.revision }, .layout_key = stable },
                .cell = if (stable.len != 0) layout.lookup(mem, saved, .{ .volume = stable }) else null,
            });
        }
    }

    /// Validate the exact mount and retain the accepted request until completion.
    pub fn eject(self: *Storage, target: Target, path: []const u8, name: []const u8) !void {
        if (self.pending != null) return error.DeviceOperationPending;
        const monitor = self.monitor orelse return error.VolumeGone;
        const pending = try self.validateEject(target, path, name);
        if (!monitor.tryUnmount(volumes.text(&pending.object))) return error.DeviceSubmissionFailed;
        self.pending = pending;
    }

    pub fn validateEject(self: *Storage, target: Target, path: []const u8, name: []const u8) !Pending {
        if (self.monitor == null) return error.VolumeGone;
        if (target.revision != self.revision or self.revision & 1 == 0) return error.VolumeGone;
        _ = self.drain();
        var table = mounts.Table.load(a);
        defer if (table) |*owned| owned.deinit();
        for (self.records) |*record| {
            const current = eligiblePath(record) orelse continue;
            if (!std.mem.eql(u8, current, path) or mountId(if (table) |*owned| owned else null, record, current) != target.mount_id) continue;
            const id = volumes.text(&record.object);
            var pending: Pending = .{};
            if (id.len == 0 or id.len >= pending.object.len) return error.DeviceSubmissionFailed;
            @memcpy(pending.object[0..id.len], id);
            const len = @min(name.len, pending.name.len - 1);
            @memcpy(pending.name[0..len], name[0..len]);
            return pending;
        }
        return error.VolumeGone;
    }

    pub fn takeEjectNotice(self: *Storage, buf: []u8) ?[]const u8 {
        const monitor = self.monitor orelse return null;
        while (monitor.nextResult()) |result| {
            if (self.acceptEjectResult(&result, buf)) |message| return message;
        }
        return null;
    }

    fn acceptEjectResult(self: *Storage, result: *const volumes.Result, buf: []u8) ?[]const u8 {
        const pending = self.pending orelse return null;
        if (result.unmount == 0 or !std.mem.eql(u8, volumes.resultId(result), volumes.text(&pending.object))) return null;
        self.pending = null;
        const name = volumes.text(&pending.name);
        const i18n = @import("i18n");
        return if (result.ok == 0)
            volumes.failureMessage(buf, result, name)
        else
            i18n.fmt(buf, i18n.tr("{name} can be safely removed"), .{ .name = name }) catch i18n.tr("Ejected");
    }

    /// Filesystem type from the same verified provider record as the icon.
    /// Only the worker accesses this storage; the returned slice is borrowed.
    pub fn filesystemType(self: *Storage, target: Target, path: []const u8) ?[]const u8 {
        if (!self.isCurrent(target, path)) return null;
        for (self.records) |*record| {
            const mounted = eligiblePath(record) orelse continue;
            if (std.mem.eql(u8, mounted, path)) return volumes.text(&record.fstype);
        }
        return null;
    }

    pub fn isCurrent(self: *Storage, target: Target, path: []const u8) bool {
        if (self.monitor == null or target.revision != self.revision) return false;
        _ = self.drain();
        var table = mounts.Table.load(a);
        defer if (table) |*owned| owned.deinit();
        return hasMount(self.records, if (table) |*owned| owned else null, target.mount_id, path);
    }
};

fn hasMount(records: []const volumes.Record, table: ?*const mounts.Table, id: u64, path: []const u8) bool {
    for (records) |*record| {
        const current = eligiblePath(record) orelse continue;
        if (std.mem.eql(u8, current, path) and mountId(table, record, path) == id) return true;
    }
    return false;
}

fn containsMount(items: []const watcher.Item, id: u64, path: []const u8) bool {
    for (items) |item| if (item.volume) |volume| {
        if (volume.target.mount_id == id or std.mem.eql(u8, item.path, path)) return true;
    };
    return false;
}

fn eligiblePath(record: *const volumes.Record) ?[]const u8 {
    const path = volumes.text(&record.mount);
    if (!volumes.eligibleRemovable(record) or !volumes.inUserRoot(path)) return null;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
    }
    return path;
}

fn mountId(table: ?*const mounts.Table, record: *const volumes.Record, path: []const u8) ?u64 {
    return mounts.rootId(table, path, volumes.text(&record.device), volumes.text(&record.preferred_device), volumes.text(&record.fstype));
}

fn stableKey(mem: std.mem.Allocator, records: []const volumes.Record, record: *const volumes.Record) ![]const u8 {
    const uuid = volumes.text(&record.uuid);
    const hardware = volumes.text(&record.hardware);
    if (uuid.len == 0) return "";
    for (records) |*other| {
        if (other == record or !std.mem.eql(u8, uuid, volumes.text(&other.uuid))) continue;
        if (hardware.len == 0 or std.mem.eql(u8, hardware, volumes.text(&other.hardware))) return "";
    }
    return std.fmt.allocPrint(mem, "{d}:{s}{s}", .{ uuid.len, uuid, hardware });
}

fn appearance(record: *const volumes.Record, cfg: theme.Config, io: std.Io, size: i32) ?icons.Entry {
    if (record.optical != 0)
        return icons.get(cfg, io, "media-optical", size) orelse watcher.builtinIcon(.drive, size);
    if (volumes.kindOf(record) == .drive)
        return icons.get(cfg, io, "drive-harddisk", size) orelse watcher.builtinIcon(.drive, size);
    if (std.mem.eql(u8, volumes.text(&record.bus), "usb")) {
        if (icons.get(cfg, io, "drive-removable-media-usb", size)) |icon| return icon;
    }
    return icons.get(cfg, io, "drive-removable-media", size) orelse watcher.builtinIcon(.usb_stick, size);
}

fn fixture(field: []u8, value: []const u8) void {
    @memset(field, 0);
    @memcpy(field[0..value.len], value);
}

test "desktop volume policy requires a usable mount in a shared user root" {
    var record = std.mem.zeroes(volumes.Record);
    record.policy_flags_known = 1;
    fixture(&record.bus, "usb");
    try std.testing.expectEqual(null, eligiblePath(&record));
    for ([_][]const u8{ "/home/user", "/run/media", "/mnt/../boot", "/media//volume" }) |path| {
        fixture(&record.mount, path);
        try std.testing.expectEqual(null, eligiblePath(&record));
    }
    fixture(&record.mount, "/run/media/user/Backup");
    try std.testing.expectEqualStrings("/run/media/user/Backup", eligiblePath(&record).?);
    record.hint_ignore = 1;
    try std.testing.expectEqual(null, eligiblePath(&record));
}

test "desktop volume placement keys follow durable storage and reject ambiguous clones" {
    const mem = std.testing.allocator;
    var records: [2]volumes.Record = @splat(std.mem.zeroes(volumes.Record));
    try std.testing.expectEqualStrings("", try stableKey(mem, &records, &records[0]));
    fixture(&records[0].uuid, "backup-fs");
    const initial = try stableKey(mem, &records, &records[0]);
    defer mem.free(initial);
    fixture(&records[0].label, "New label");
    fixture(&records[0].mount, "/mnt/backup");
    const renamed = try stableKey(mem, &records, &records[0]);
    defer mem.free(renamed);
    try std.testing.expectEqualStrings(initial, renamed);
    fixture(&records[1].uuid, "backup-fs");
    try std.testing.expectEqualStrings("", try stableKey(mem, &records, &records[0]));
    fixture(&records[0].hardware, "first-dev");
    fixture(&records[1].hardware, "second-dev");
    const first = try stableKey(mem, &records, &records[0]);
    defer mem.free(first);
    const second = try stableKey(mem, &records, &records[1]);
    defer mem.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
}

test "desktop volume Open rejects removed records and mounts replaced at the same path" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const mem = std.testing.allocator;
    const path = "/mnt/backup";
    var record = std.mem.zeroes(volumes.Record);
    record.policy_flags_known = 1;
    fixture(&record.bus, "usb");
    fixture(&record.mount, path);
    fixture(&record.device, "/dev/sdb1");
    fixture(&record.fstype, "ext4");
    var table: mounts.Table = .{ .allocator = mem, .bytes = try mem.dupe(u8, "64 2 8:17 / " ++ path ++ " rw - ext4 /dev/sdb1 rw\n") };
    defer table.deinit();
    try std.testing.expect(hasMount(&.{record}, &table, 64, path));
    try std.testing.expect(!hasMount(&.{}, &table, 64, path));
    table.bytes[1] = '5';
    try std.testing.expect(!hasMount(&.{record}, &table, 64, path));
    try std.testing.expect(hasMount(&.{record}, &table, 65, path));

    const item: watcher.Item = .{ .path = path, .name = "Backup", .icon = null, .volume = .{ .target = .{ .mount_id = 65, .revision = 1 } } };
    try std.testing.expect(containsMount(&.{item}, 65, "/mnt/alias"));
    try std.testing.expect(containsMount(&.{item}, 66, path));
    try std.testing.expect(!containsMount(&.{item}, 66, "/mnt/other"));
}

test "desktop eject retains ownership across visibility changes and rejects unrelated results" {
    var storage: Storage = .{ .revision = 1, .pending = .{} };
    fixture(&storage.pending.?.object, "/b/sdb1");
    fixture(&storage.pending.?.name, "BACKUP");
    try std.testing.expect(storage.setRevision(2, undefined));
    try std.testing.expect(storage.pending != null);
    try std.testing.expect(storage.setRevision(3, undefined));
    try std.testing.expectError(error.DeviceOperationPending, storage.eject(.{ .revision = 3, .mount_id = 1 }, "/mnt/backup", "BACKUP"));
    var result = std.mem.zeroes(volumes.Result);
    fixture(&result.object, "/b/sdb1");
    var buf: [256]u8 = undefined;
    try std.testing.expect(storage.acceptEjectResult(&result, &buf) == null);
    result.unmount = 1;
    fixture(&result.object, "/b/sdc1");
    try std.testing.expect(storage.acceptEjectResult(&result, &buf) == null);
    try std.testing.expect(storage.pending != null);
    fixture(&result.object, "/b/sdb1");
    fixture(&result.code, "org.freedesktop.UDisks2.Error.DeviceBusy");
    try std.testing.expectEqualStrings("BACKUP is busy", storage.acceptEjectResult(&result, &buf).?);
    try std.testing.expect(storage.pending == null);
    try std.testing.expect(storage.acceptEjectResult(&result, &buf) == null);
    try std.testing.expectError(error.VolumeGone, storage.eject(.{ .revision = 3, .mount_id = 1 }, "/mnt/backup", "BACKUP"));
}
