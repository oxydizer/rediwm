//! Shared storage discovery, classification and operations for Files and Desktop.
//! names them, over the GLib thread in volumes.c (which only transports).
//!
//! A volume stays listed while its device is attached, mounted or not, so
//! ejecting (unmounting) one leaves it there to mount again.
const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("c_volumes");
pub const Record = c.vol_record;

pub const Kind = enum {
    /// Flash media: USB sticks and memory cards.
    stick,
    /// Everything else, including an SSD in a USB enclosure.
    drive,
};

pub const Volume = struct {
    /// UDisks2 object path: what `Monitor.mount` and `unmount` take.
    id: []const u8,
    /// The filesystem label or the device's own name; empty when it has neither.
    label: []const u8,
    /// Where it is mounted, or null.
    mount: ?[]const u8,
    size: u64,
    kind: Kind,
};

/// The mount points a user's own mounts land in. System volumes mounted
/// anywhere else (/, /home, /boot) are not the user's to browse as devices.
const user_roots = [_][]const u8{ "/run/media/", "/media/", "/mnt/" };

pub fn text(field: []const u8) []const u8 {
    return std.mem.sliceTo(field, 0);
}

pub fn inUserRoot(path: []const u8) bool {
    for (user_roots) |root| if (std.mem.startsWith(u8, path, root)) return true;
    return false;
}

/// Whether the sidebar lists this volume. UDisks2's own `HintIgnore` already
/// covers EFI system partitions, loop helpers and the like.
pub fn shown(record: *const c.vol_record) bool {
    if (record.hint_ignore != 0) return false;
    const mount = text(&record.mount);
    return !(record.hint_system != 0 and mount.len > 0 and !inUserRoot(mount));
}

/// Desktop and automatic-mount policy, independent of the Files sidebar.
pub fn eligibleRemovable(record: *const Record) bool {
    if (record.policy_flags_known == 0 or record.hint_ignore != 0 or record.hint_system != 0 or record.optical != 0) return false;
    const bus = text(&record.bus);
    const media = text(&record.media);
    return std.mem.eql(u8, bus, "usb") or
        std.mem.eql(u8, bus, "sdio") or
        std.mem.eql(u8, media, "flash_sd") or
        std.mem.eql(u8, media, "flash_sdhc") or
        std.mem.eql(u8, media, "flash_sdxc");
}

/// Automatic admission requires affirmative evidence of an empty MountPoints array.
pub fn eligibleUnmounted(record: *const Record) bool {
    return eligibleRemovable(record) and record.mount_state == 1 and
        text(&record.mount).len == 0 and text(&record.fstype).len != 0;
}

pub fn kindOf(record: *const c.vol_record) Kind {
    if (record.optical != 0) return .drive;
    return if (record.removable != 0 or std.mem.startsWith(u8, text(&record.media), "flash")) .stick else .drive;
}

pub fn nameOf(record: *const Record) []const u8 {
    const label = text(&record.label);
    return if (label.len > 0) label else text(&record.hint_name);
}

pub fn deviceLabel(label: []const u8, bytes: u64, buf: []u8) []const u8 {
    if (label.len > 0) return label;
    var size: [32]u8 = undefined;
    const formatted = @import("ui").value_format.formatSize(@intCast(@min(bytes, std.math.maxInt(i64))), &size);
    return i18n.fmt(buf, tr("{size} Volume"), .{ .size = formatted }) catch tr("Volume");
}

/// Null for volumes that are not listed. Strings are copied into `arena`.
pub fn classify(arena: std.mem.Allocator, record: *const c.vol_record) !?Volume {
    if (!shown(record)) return null;
    const label = nameOf(record);
    const mount = text(&record.mount);
    return .{
        .id = try arena.dupe(u8, text(&record.object)),
        .label = try arena.dupe(u8, label),
        .mount = if (mount.len > 0) try arena.dupe(u8, mount) else null,
        .size = record.size,
        .kind = kindOf(record),
    };
}

/// Whether `path` is the mount point or inside it.
pub fn contains(mount: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, mount)) return false;
    return path.len == mount.len or path[mount.len] == '/' or std.mem.endsWith(u8, mount, "/");
}

/// More than this is not a sidebar's worth (and the hover keys stop at 100).
const max_listed = 32;

/// What the sidebar draws, replaced wholesale on every change.
pub const List = struct {
    arena: ?std.heap.ArenaAllocator = null,
    items: []const Volume = &.{},

    pub fn deinit(self: *List) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    pub fn replace(self: *List, allocator: std.mem.Allocator, records: []const c.vol_record) !void {
        var next = std.heap.ArenaAllocator.init(allocator);
        errdefer next.deinit();
        var items: std.ArrayList(Volume) = .empty;
        for (records) |*record| {
            if (items.items.len == max_listed) break;
            if (try classify(next.allocator(), record)) |volume| try items.append(next.allocator(), volume);
        }
        // `/dev` order, so rows keep their place as others come and go.
        std.mem.sort(Volume, items.items, {}, struct {
            fn less(_: void, first: Volume, second: Volume) bool {
                return std.mem.lessThan(u8, first.id, second.id);
            }
        }.less);
        if (self.arena) |*old| old.deinit();
        self.arena = next;
        self.items = items.items;
    }

    pub fn find(self: *const List, id: []const u8) ?*const Volume {
        for (self.items) |*volume| if (std.mem.eql(u8, volume.id, id)) return volume;
        return null;
    }
};

/// Whether the environment turns the device list off, as the tests do so a
/// host's own disks never appear in a screenshot.
pub fn disabled(environ: std.process.Environ) bool {
    const value = environ.getPosix("REDIWM_FILES_DEVICES") orelse return false;
    return std.mem.eql(u8, value, "0") or std.ascii.eqlIgnoreCase(value, "off") or std.ascii.eqlIgnoreCase(value, "false");
}

pub const Result = c.vol_result;

pub fn resultId(result: *const Result) []const u8 {
    return text(&result.object);
}

pub fn resultPath(result: *const Result) []const u8 {
    return text(&result.path);
}

/// The status line for a failed mount or unmount of `name`.
pub fn failureMessage(buf: []u8, result: *const Result, name: []const u8) []const u8 {
    const code = text(&result.code);
    const unmount = result.unmount != 0;
    const pattern = if (std.mem.endsWith(u8, code, ".DeviceBusy"))
        tr("{name} is busy")
    else if (std.mem.endsWith(u8, code, ".NotAuthorizedDismissed") or std.mem.endsWith(u8, code, ".Cancelled"))
        tr("Cancelled")
    else if (std.mem.indexOf(u8, code, ".NotAuthorized") != null)
        (if (unmount) tr("Not authorized to eject {name}") else tr("Not authorized to mount {name}"))
    else if (std.mem.endsWith(u8, code, ".Gone"))
        tr("{name} is no longer available")
    else if (std.mem.endsWith(u8, code, ".AlreadyMounted"))
        tr("{name} is already mounted")
    else
        (if (unmount) tr("Could not eject {name}") else tr("Could not mount {name}"));
    return i18n.fmt(buf, pattern, .{ .name = name }) catch tr("Could not use the device");
}

/// The GLib thread. Created once, after the window exists.
pub const AttachmentSource = struct {
    fd: c_int,
    baseline: u64,

    pub const Event = union(enum) {
        added: @import("automount_insertion.zig").Attachment,
        removed: @import("automount_insertion.zig").Attachment,
        ignored,
        drained,
        lost,
    };

    pub fn open() ?AttachmentSource {
        if (@import("builtin").os.tag != .linux) return null;
        var baseline: u64 = 0;
        const fd = c.vol_attachment_open(&baseline);
        return if (fd < 0) null else .{ .fd = fd, .baseline = baseline };
    }

    pub fn close(self: AttachmentSource) void {
        _ = std.c.close(self.fd);
    }

    pub fn next(self: AttachmentSource) Event {
        var event: @import("automount_insertion.zig").Attachment = undefined;
        var added: c_int = 0;
        return switch (c.vol_attachment_next(self.fd, &event.event_sequence, &event.disk_sequence, &added)) {
            1 => if (event.event_sequence <= self.baseline) .ignored else if (added != 0) .{ .added = event } else .{ .removed = event },
            0 => .ignored,
            -2 => .drained,
            else => .lost,
        };
    }
};

pub const Monitor = struct {
    handle: *c.vol_monitor,

    pub fn start() ?Monitor {
        return .{ .handle = c.vol_start() orelse return null };
    }

    /// Ends the thread without waiting for it; the monitor is unusable after.
    pub fn stop(self: Monitor) void {
        c.vol_stop(self.handle);
    }

    /// Readable when `take` or `nextResult` has something.
    pub fn wakeFd(self: Monitor) c_int {
        return c.vol_wake_fd(self.handle);
    }

    pub fn clearWake(self: Monitor) void {
        c.vol_clear_wake(self.handle);
    }

    /// Updates `list` if the volumes changed since the last call; true if so.
    pub fn take(self: Monitor, allocator: std.mem.Allocator, list: *List) !bool {
        const records = self.takeRecords() orelse return false;
        defer freeRecords(records);
        try list.replace(allocator, records);
        return true;
    }

    pub fn takeRecords(self: Monitor) ?[]const Record {
        var records: [*c]c.vol_record = null;
        var count: usize = 0;
        if (c.vol_take(self.handle, &records, &count) == 0) return null;
        return if (count == 0) &.{} else records[0..count];
    }

    /// True means the request was accepted, not that it succeeded.
    pub fn tryMount(self: Monitor, id: []const u8) bool {
        if (id.len == 0 or id.len >= 160 or std.mem.indexOfScalar(u8, id, 0) != null) return false;
        var buf: [160]u8 = @splat(0);
        @memcpy(buf[0..id.len], id);
        return c.vol_try_mount(self.handle, &buf) != 0;
    }

    pub fn tryUnmount(self: Monitor, id: []const u8) bool {
        if (id.len == 0 or id.len >= 160 or std.mem.indexOfScalar(u8, id, 0) != null) return false;
        var buf: [160]u8 = @splat(0);
        @memcpy(buf[0..id.len], id);
        return c.vol_try_unmount(self.handle, &buf) != 0;
    }

    pub fn readyGeneration(self: Monitor) u64 {
        return c.vol_ready_generation(self.handle);
    }

    pub fn setAutomatic(self: Monitor, enabled: bool) void {
        c.vol_set_automatic(self.handle, @intFromBool(enabled));
    }

    pub fn tryAutoMount(self: Monitor, record: *const Record) bool {
        if (!eligibleUnmounted(record)) return false;
        return c.vol_try_auto_mount(self.handle, &record.object, record.provider_generation, record.object_incarnation, record.disk_sequence) != 0;
    }

    pub fn nextResult(self: Monitor) ?Result {
        var result: Result = undefined;
        return if (c.vol_next_result(self.handle, &result) != 0) result else null;
    }
};

pub fn freeRecords(records: []const Record) void {
    if (records.len != 0) std.c.free(@constCast(records.ptr));
}

fn testRecord(object: []const u8) c.vol_record {
    var record = std.mem.zeroes(c.vol_record);
    set(&record.object, object);
    return record;
}

fn set(field: []u8, value: []const u8) void {
    @memcpy(field[0..value.len], value);
}

test "volumes: UDisks2's ignore hint and system mounts are not listed" {
    var record = testRecord("/org/freedesktop/UDisks2/block_devices/nvme0n1p1");
    try std.testing.expect(shown(&record));
    record.hint_ignore = 1;
    try std.testing.expect(!shown(&record));

    record.hint_ignore = 0;
    record.hint_system = 1;
    // An internal partition nobody mounted is still a place to go.
    try std.testing.expect(shown(&record));
    set(&record.mount, "/home");
    try std.testing.expect(!shown(&record));
    set(&record.mount, "/run/media/user/DATA");
    try std.testing.expect(shown(&record));
    record.hint_system = 0;
    set(&record.mount, "/home");
    try std.testing.expect(shown(&record));
}

test "volumes: flash media get the stick, everything else the drive" {
    var record = testRecord("/org/freedesktop/UDisks2/block_devices/sdb1");
    try std.testing.expectEqual(Kind.drive, kindOf(&record));
    record.removable = 1;
    try std.testing.expectEqual(Kind.stick, kindOf(&record));
    record.optical = 1;
    try std.testing.expectEqual(Kind.drive, kindOf(&record));
    record.optical = 0;
    record.removable = 0;
    set(&record.bus, "usb");
    try std.testing.expectEqual(Kind.drive, kindOf(&record)); // A USB SSD.
    set(&record.media, "flash_sd");
    try std.testing.expectEqual(Kind.stick, kindOf(&record));
}

test "volumes: the list is sorted, labelled and replaced whole" {
    var list: List = .{};
    defer list.deinit();
    var b = testRecord("/org/freedesktop/UDisks2/block_devices/sdb1");
    set(&b.label, "BACKUP");
    set(&b.mount, "/run/media/user/BACKUP");
    b.size = 1 << 30;
    var a = testRecord("/org/freedesktop/UDisks2/block_devices/sda1");
    set(&a.hint_name, "Scratch");
    var hidden = testRecord("/org/freedesktop/UDisks2/block_devices/sdc1");
    hidden.hint_ignore = 1;
    try list.replace(std.testing.allocator, &.{ b, hidden, a });
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("Scratch", list.items[0].label);
    try std.testing.expectEqual(@as(?[]const u8, null), list.items[0].mount);
    try std.testing.expectEqualStrings("BACKUP", list.items[1].label);
    try std.testing.expectEqualStrings("/run/media/user/BACKUP", list.items[1].mount.?);
    try std.testing.expect(list.find("/org/freedesktop/UDisks2/block_devices/sdb1") != null);
    try std.testing.expect(list.find("/org/freedesktop/UDisks2/block_devices/sdc1") == null);

    try list.replace(std.testing.allocator, &.{});
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
}

test "volumes: a path is inside a mount only at a directory boundary" {
    try std.testing.expect(contains("/run/media/user/A", "/run/media/user/A"));
    try std.testing.expect(contains("/run/media/user/A", "/run/media/user/A/photos"));
    try std.testing.expect(!contains("/run/media/user/A", "/run/media/user/AB"));
    try std.testing.expect(!contains("/run/media/user/A", "/run/media/alex"));
}

test "volumes: failures read as sentences" {
    var buf: [128]u8 = undefined;
    var result = std.mem.zeroes(Result);
    set(&result.code, "org.freedesktop.UDisks2.Error.DeviceBusy");
    result.unmount = 1;
    try std.testing.expectEqualStrings("BACKUP is busy", failureMessage(&buf, &result, "BACKUP"));
    set(&result.code, "org.freedesktop.UDisks2.Error.NotAuthorized");
    try std.testing.expectEqualStrings("Not authorized to eject BACKUP", failureMessage(&buf, &result, "BACKUP"));
    result.code = std.mem.zeroes(@TypeOf(result.code));
    result.unmount = 0;
    try std.testing.expectEqualStrings("Could not mount BACKUP", failureMessage(&buf, &result, "BACKUP"));
}

test "volumes: invalid request IDs never reach the transport" {
    const monitor: Monitor = .{ .handle = undefined };
    const oversized = @as([160]u8, @splat('a'));
    for ([_][]const u8{ "", &oversized, "/bad\x00id" }) |id| {
        try std.testing.expect(!monitor.tryMount(id));
        try std.testing.expect(!monitor.tryUnmount(id));
    }
}

test "removable policy requires positive transport and known exclusion flags" {
    var record = testRecord("/block/sdb1");
    set(&record.bus, "usb");
    try std.testing.expect(!eligibleRemovable(&record));
    record.policy_flags_known = 1;
    try std.testing.expect(eligibleRemovable(&record)); // USB HDD or SSD, Removable=false.
    record.hint_system = 1;
    try std.testing.expect(!eligibleRemovable(&record));
    record.hint_system = 0;
    record.hint_ignore = 1;
    try std.testing.expect(!eligibleRemovable(&record));
    record.hint_ignore = 0;
    record.optical = 1;
    try std.testing.expect(!eligibleRemovable(&record));
    record.optical = 0;
    @memset(&record.bus, 0);
    set(&record.bus, "ata");
    record.removable = 1;
    set(&record.mount, "/mnt/internal");
    try std.testing.expect(!eligibleRemovable(&record));
    try std.testing.expect(shown(&record));
    @memset(&record.bus, 0);
    set(&record.bus, "sdio");
    try std.testing.expect(eligibleRemovable(&record));
    @memset(&record.bus, 0);
    set(&record.media, "flash_sd");
    try std.testing.expect(eligibleRemovable(&record));
}

test "automatic eligibility requires known empty mount points" {
    var record = testRecord("/block/sdb1");
    record.policy_flags_known = 1;
    set(&record.bus, "usb");
    set(&record.fstype, "ext4");
    try std.testing.expect(!eligibleUnmounted(&record));
    record.mount_state = 1;
    try std.testing.expect(eligibleUnmounted(&record));
    record.mount_state = 2;
    try std.testing.expect(!eligibleUnmounted(&record));
    record.mount_state = 1;
    set(&record.mount, "/mnt/backup");
    try std.testing.expect(!eligibleUnmounted(&record));
}
