//! Which mount a path is on, for naming a filesystem Files waits on
//! ("Waiting for <mount>…"). Linux reads `/proc/self/mountinfo`, which the
//! kernel answers from memory: it never waits on the mounts it lists, so a dead
//! network mount cannot hang the reader. Other systems report no mount table.
//! `diskOf` finds the disk behind a filesystem in `/sys` (also in memory).
const std = @import("std");
const builtin = @import("builtin");

pub const Mount = struct {
    /// Owned by the caller.
    point: []u8,
    /// No block device behind it (device major 0): a network, FUSE or
    /// virtual filesystem, each of which has a device number of its own.
    /// Btrfs subvolumes are anonymous too, so this does not mean remote.
    anonymous: bool,
    /// A network or FUSE filesystem (`remoteType`): not a local disk.
    remote: bool = false,
};

/// The mount that contains `path` (absolute, no `..`), or null when there is
/// no mount table.
pub fn mountOf(allocator: std.mem.Allocator, path: []const u8) !?Mount {
    var table = Table.load(allocator) orelse return null;
    defer table.deinit();
    var scratch: [4096]u8 = undefined;
    const found = table.find(path, &scratch) orelse return null;
    return .{ .point = try allocator.dupe(u8, found.point), .anonymous = found.anonymous, .remote = found.remote };
}

/// The mount table as read once, for matching many paths against it.
pub const Table = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,

    /// Null when the system has no mount table or it cannot be read.
    pub fn load(allocator: std.mem.Allocator) ?Table {
        switch (builtin.os.tag) {
            .linux => {
                const bytes = readMountinfo(allocator) catch return null;
                return .{ .allocator = allocator, .bytes = bytes };
            },
            else => return null,
        }
    }

    pub fn deinit(self: *Table) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    /// The mount containing `path`; `point` lives in `scratch`, `fstype` in the table.
    pub fn find(self: *const Table, path: []const u8, scratch: []u8) ?Borrowed {
        const found = containingMount(self.bytes, path) orelse return null;
        return .{ .point = unescapeInto(scratch, found.point) orelse return null, .anonymous = found.anonymous, .remote = found.remote, .fstype = found.fstype };
    }
};

pub const Borrowed = struct { point: []const u8, anonymous: bool, remote: bool = false, fstype: []const u8 = "" };

/// The kernel signals changes to the mount namespace through this descriptor.
/// Poll for POLLPRI on Linux. Other systems use the storage provider's events.
pub fn openChanges() ?c_int {
    if (builtin.os.tag != .linux) return null;
    const fd = std.posix.system.open("/proc/self/mountinfo", .{ .CLOEXEC = true }, @as(std.posix.mode_t, 0));
    return if (fd >= 0) fd else null;
}

extern fn rediwm_mounted_root_freebsd([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8) u64;

/// Verify the provider's mount against the current kernel table without
/// opening the mounted filesystem. The returned identity is session-only.
pub fn rootId(table: ?*const Table, path: []const u8, source: []const u8, preferred: []const u8, fstype: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, source, "/dev/") or fstype.len == 0 or remoteType(fstype)) return null;
    switch (builtin.os.tag) {
        .linux => return linuxRootId((table orelse return null).bytes, path, source, preferred, fstype),
        .freebsd => {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            var source_buf: [std.fs.max_path_bytes]u8 = undefined;
            var preferred_buf: [std.fs.max_path_bytes]u8 = undefined;
            var type_buf: [64]u8 = undefined;
            const mount = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return null;
            const device = std.fmt.bufPrintSentinel(&source_buf, "{s}", .{source}, 0) catch return null;
            const alias = std.fmt.bufPrintSentinel(&preferred_buf, "{s}", .{preferred}, 0) catch return null;
            const kind = std.fmt.bufPrintSentinel(&type_buf, "{s}", .{fstype}, 0) catch return null;
            const id = rediwm_mounted_root_freebsd(mount, device, alias, kind);
            return if (id != 0) id else null;
        },
        else => return null,
    }
}

fn linuxRootId(mountinfo: []const u8, path: []const u8, source: []const u8, preferred: []const u8, wanted_type: []const u8) ?u64 {
    var id: ?u64 = null;
    var lines = std.mem.splitScalar(u8, mountinfo, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        const mount_id = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const device = fields.next() orelse continue;
        const root = fields.next() orelse continue;
        const point = fields.next() orelse continue;
        var scratch: [4096]u8 = undefined;
        const decoded = unescapeInto(&scratch, point) orelse continue;
        if (!std.mem.eql(u8, path, decoded)) continue;
        // Stacked mounts cannot be attributed safely from a pathname.
        if (id != null) return null;
        const separator = std.mem.indexOf(u8, line, " - ") orelse return null;
        var tail = std.mem.splitScalar(u8, line[separator + 3 ..], ' ');
        const fstype = tail.next() orelse return null;
        const backing = unescapeInto(&scratch, tail.next() orelse return null) orelse return null;
        if (!std.mem.eql(u8, source, backing) and !std.mem.eql(u8, preferred, backing)) return null;
        const btrfs = std.mem.eql(u8, fstype, "btrfs");
        const fuse_block = std.mem.eql(u8, fstype, "fuseblk") and
            (std.mem.eql(u8, wanted_type, "ntfs") or std.mem.eql(u8, wanted_type, "exfat"));
        const ntfs = std.mem.eql(u8, fstype, "ntfs3") and std.mem.eql(u8, wanted_type, "ntfs");
        if (!fuse_block and !ntfs and !std.mem.eql(u8, fstype, wanted_type)) return null;
        if (std.mem.startsWith(u8, device, "0:") and !btrfs and !fuse_block) return null;
        if (!std.mem.eql(u8, root, "/") and !btrfs) return null;
        id = std.fmt.parseInt(u64, mount_id, 10) catch return null;
    }
    return id;
}

test "volume mount identity requires an exact, unstacked filesystem root" {
    const table =
        \\42 0 8:1 / /media/My\040Disk rw - ext4 /dev/sdb1 rw
        \\43 0 8:1 /folder /media/Bind rw - ext4 /dev/sdb1 rw
        \\44 0 0:12 / /media/Fake rw - tmpfs /dev/sdb1 rw
        \\45 0 0:31 /subvolume /mnt/Backup rw - btrfs /dev/sdc1 rw
        \\46 0 8:2 / /media/Stack rw - ext4 /dev/sdb2 rw
        \\47 0 8:3 / /media/Stack rw - ext4 /dev/sdb3 rw
    ;
    try std.testing.expectEqual(@as(?u64, 42), linuxRootId(table, "/media/My Disk", "/dev/sdb1", "", "ext4"));
    try std.testing.expectEqual(null, linuxRootId(table, "/media/My Disk/inside", "/dev/sdb1", "", "ext4"));
    try std.testing.expectEqual(null, linuxRootId(table, "/media/My Disk", "/dev/sdc1", "", "ext4"));
    try std.testing.expectEqual(null, linuxRootId(table, "/media/Bind", "/dev/sdb1", "", "ext4"));
    try std.testing.expectEqual(null, linuxRootId(table, "/media/Fake", "/dev/sdb1", "", "tmpfs"));
    try std.testing.expectEqual(@as(?u64, 45), linuxRootId(table, "/mnt/Backup", "/dev/sdc1", "", "btrfs"));
    try std.testing.expectEqual(null, linuxRootId(table, "/media/Stack", "/dev/sdb2", "", "ext4"));
}

/// The disk a filesystem lives on, for limiting how much runs on it at once
/// (worker-pools §4.4).
pub const Disk = struct {
    /// The whole disk's device number (`major << 32 | minor`): partitions,
    /// btrfs subvolumes and a FUSE filesystem on the disk share it.
    key: u64,
    /// Spinning or attached over USB: parallel writes make it slower. A
    /// virtio disk's rotational flag says nothing about what backs it, so it
    /// is not taken as spinning.
    serial: bool,
};

/// Mountinfo identity of an already-open descriptor, when the kernel supplies it.
pub fn idOfFd(fd: c_int) ?u64 {
    if (builtin.os.tag != .linux) return null;
    const linux = std.os.linux;
    var info: linux.Statx = undefined;
    const result = linux.statx(fd, "", linux.AT.EMPTY_PATH | linux.AT.STATX_DONT_SYNC, .{ .MNT_ID = true }, &info);
    if (linux.errno(result) != .SUCCESS or !info.mask.MNT_ID) return null;
    return info.mnt_id;
}

/// Use the mountinfo entry for the opened mount. A Btrfs subvolume's device
/// number can differ from the one on this entry.
pub fn diskOfMount(mount_id: u64) ?Disk {
    var table = Table.load(std.heap.page_allocator) orelse return null;
    defer table.deinit();
    var want: [32]u8 = undefined;
    const id = std.fmt.bufPrint(&want, "{d}", .{mount_id}) catch return null;
    const block = mountBlockDevice(table.bytes, .{ .id = id }, sourceDevice) orelse return null;
    return blockDisk(block.major, block.minor);
}

/// The disk behind the filesystem with device number `st_dev` (as `stat`
/// returns it), or null for a network or virtual filesystem, or when the
/// system has no such table (Linux reads `/proc/self/mountinfo` and `/sys`,
/// both answered from memory).
pub fn diskOf(st_dev: u64) ?Disk {
    switch (builtin.os.tag) {
        .linux => {},
        else => return null,
    }
    const major = ((st_dev >> 8) & 0xfff) | ((st_dev >> 32) & ~@as(u64, 0xfff));
    const minor = (st_dev & 0xff) | ((st_dev >> 12) & ~@as(u64, 0xff));
    if (major != 0) return blockDisk(major, minor);
    var table = Table.load(std.heap.page_allocator) orelse return null;
    defer table.deinit();
    var want: [32]u8 = undefined;
    const device = std.fmt.bufPrint(&want, "{d}:{d}", .{ major, minor }) catch return null;
    const block = mountBlockDevice(table.bytes, .{ .device = device }, sourceDevice) orelse return null;
    return blockDisk(block.major, block.minor);
}

const BlockDevice = struct { major: u64, minor: u64 };

fn sourceDevice(source: []const u8) ?BlockDevice {
    if (builtin.os.tag != .linux) return null;
    var path: [4096]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&path, "{s}", .{source}, 0) catch return null;
    const linux = std.os.linux;
    var info: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, text, 0, .{ .TYPE = true }, &info)) != .SUCCESS) return null;
    if (!info.mask.TYPE or info.mode & linux.S.IFMT != linux.S.IFBLK) return null;
    return .{ .major = info.rdev_major, .minor = info.rdev_minor };
}

fn blockDisk(block_major: u64, block_minor: u64) ?Disk {
    var link: [64]u8 = undefined;
    const sys = std.fmt.bufPrintSentinel(&link, "/sys/dev/block/{d}:{d}", .{ block_major, block_minor }, 0) catch return null;
    var real_buf: [4096]u8 = undefined;
    const real_z = std.c.realpath(sys, &real_buf) orelse return null;
    var real: []const u8 = std.mem.span(real_z);
    // A partition's directory sits inside its disk's.
    var probe: [4200]u8 = undefined;
    const partition = std.fmt.bufPrintSentinel(&probe, "{s}/partition", .{real}, 0) catch return null;
    if (std.c.access(partition, 0) == 0) real = std.fs.path.dirname(real) orelse return null;

    var text: [32]u8 = undefined;
    const dev_text = readSmall(&probe, real, "dev", &text) orelse return null;
    const colon = std.mem.indexOfScalar(u8, dev_text, ':') orelse return null;
    const disk_major = std.fmt.parseInt(u64, dev_text[0..colon], 10) catch return null;
    const disk_minor = std.fmt.parseInt(u64, dev_text[colon + 1 ..], 10) catch return null;
    var rot: [8]u8 = undefined;
    const rotational = if (readSmall(&probe, real, "queue/rotational", &rot)) |value| std.mem.eql(u8, value, "1") else false;
    return .{ .key = disk_major << 32 | disk_minor, .serial = serialDisk(real, rotational) };
}

fn serialDisk(real: []const u8, rotational: bool) bool {
    const usb = std.mem.indexOf(u8, real, "/usb") != null;
    // A virtual machine's virtio disk reports rotational whatever backs it.
    const virtio = std.mem.indexOf(u8, real, "/virtio") != null;
    return usb or (rotational and !virtio);
}

const MountMatch = union(enum) { id: []const u8, device: []const u8 };

/// Whether the opened filesystem is RAM-backed tmpfs. Use the mount ID
/// when available; otherwise match its device number in the kernel table.
/// Do not infer eligibility from a pathname, an anonymous device, or a
/// mount source name. Other virtual and remote filesystems remain excluded.
pub fn isTmpfs(dev_major: u32, dev_minor: u32, mount_id: ?u64) bool {
    var table = Table.load(std.heap.page_allocator) orelse return false;
    defer table.deinit();
    var want: [32]u8 = undefined;
    if (mount_id) |id| {
        const text = std.fmt.bufPrint(&want, "{d}", .{id}) catch return false;
        return mountIsTmpfs(table.bytes, .{ .id = text });
    }
    const device = std.fmt.bufPrint(&want, "{d}:{d}", .{ dev_major, dev_minor }) catch return false;
    return mountIsTmpfs(table.bytes, .{ .device = device });
}

fn mountIsTmpfs(mountinfo: []const u8, match: MountMatch) bool {
    var found = false;
    var lines = std.mem.splitScalar(u8, mountinfo, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        const id = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const device = fields.next() orelse continue;
        const matches = switch (match) {
            .id => |want| std.mem.eql(u8, id, want),
            .device => |want| std.mem.eql(u8, device, want),
        };
        if (!matches) continue;
        if (!std.mem.eql(u8, fstypeOf(line), "tmpfs")) return false;
        found = true;
        // Bind mounts can share a device. Reject an ambiguous device match
        // if any matching entry is not tmpfs.
        if (match == .id) return true;
    }
    return found;
}

fn mountBlockDevice(mountinfo: []const u8, match: MountMatch, comptime probe: fn ([]const u8) ?BlockDevice) ?BlockDevice {
    var lines = std.mem.splitScalar(u8, mountinfo, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        const id = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const device = fields.next() orelse continue;
        const matches = switch (match) {
            .id => |want| std.mem.eql(u8, id, want),
            .device => |want| std.mem.eql(u8, device, want),
        };
        if (!matches) continue;
        const colon = std.mem.indexOfScalar(u8, device, ':') orelse return null;
        const major = std.fmt.parseInt(u64, device[0..colon], 10) catch return null;
        if (major != 0) {
            const minor = std.fmt.parseInt(u64, device[colon + 1 ..], 10) catch return null;
            return .{ .major = major, .minor = minor };
        }
        // Anonymous Btrfs and FUSE mounts can still name a block device.
        const dash = std.mem.indexOf(u8, line, " - ") orelse return null;
        var tail = std.mem.splitScalar(u8, line[dash + 3 ..], ' ');
        _ = tail.next() orelse return null; // filesystem type
        const source = tail.next() orelse return null;
        if (!std.mem.startsWith(u8, source, "/dev/")) return null;
        return probe(source);
    }
    return null;
}

/// A short sysfs attribute, trimmed.
fn readSmall(path_buf: []u8, dir: []const u8, name: []const u8, out: []u8) ?[]const u8 {
    const path = std.fmt.bufPrintSentinel(path_buf, "{s}/{s}", .{ dir, name }, 0) catch return null;
    const system = std.posix.system;
    const fd = system.open(path, .{ .CLOEXEC = true }, @as(std.posix.mode_t, 0));
    if (fd < 0) return null;
    defer _ = system.close(fd);
    const result = system.read(fd, out.ptr, out.len);
    if (std.posix.errno(result) != .SUCCESS) return null;
    return std.mem.trim(u8, out[0..@intCast(result)], " \n");
}

fn readMountinfo(allocator: std.mem.Allocator) ![]u8 {
    const system = std.posix.system;
    const fd = system.open("/proc/self/mountinfo", .{ .CLOEXEC = true }, @as(std.posix.mode_t, 0));
    if (fd < 0) return error.Unavailable;
    defer _ = system.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [16 * 1024]u8 = undefined;
    while (out.items.len < 4 << 20) {
        const result = system.read(fd, &buf, buf.len);
        switch (std.posix.errno(result)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.Unavailable,
        }
        if (result == 0) break;
        try out.appendSlice(allocator, buf[0..@intCast(result)]);
    }
    return out.toOwnedSlice(allocator);
}

const Found = struct { point: []const u8, anonymous: bool, remote: bool, fstype: []const u8 };

/// Filesystem types that are not a local disk: network filesystems and FUSE
/// mounts (`fuse.sshfs`, `fuse.rclone`, GVfs). `fuseblk` (NTFS and exFAT
/// drivers on a block device) is local.
pub fn remoteType(fstype: []const u8) bool {
    if (std.mem.startsWith(u8, fstype, "fuse.") or std.mem.eql(u8, fstype, "fuse")) return true;
    const network = [_][]const u8{ "nfs", "nfs4", "cifs", "smb3", "smbfs", "9p", "ceph", "glusterfs", "afs", "davfs", "ncpfs", "lustre", "gfs2", "ocfs2", "virtiofs" };
    for (network) |name| {
        if (std.mem.eql(u8, fstype, name)) return true;
    }
    return false;
}

/// The filesystem type of a mountinfo line: the first field after " - ".
fn fstypeOf(line: []const u8) []const u8 {
    const dash = std.mem.indexOf(u8, line, " - ") orelse return "";
    var fields = std.mem.splitScalar(u8, line[dash + 3 ..], ' ');
    return fields.next() orelse "";
}

/// The longest mount point in `mountinfo` (still escaped) that contains
/// `path` at a component boundary.
fn containingMount(mountinfo: []const u8, path: []const u8) ?Found {
    var best: ?Found = null;
    var best_len: usize = 0;
    var lines = std.mem.splitScalar(u8, mountinfo, '\n');
    while (lines.next()) |line| {
        // id parent major:minor root mount-point ...
        var fields = std.mem.splitScalar(u8, line, ' ');
        _ = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const device = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const point = fields.next() orelse continue;
        if (point.len == 0 or point[0] != '/') continue;
        var scratch: [4096]u8 = undefined;
        const plain = unescapeInto(&scratch, point) orelse continue;
        if (!contains(plain, path) or plain.len < best_len) continue;
        best = .{ .point = point, .anonymous = std.mem.startsWith(u8, device, "0:"), .remote = remoteType(fstypeOf(line)), .fstype = fstypeOf(line) };
        best_len = plain.len;
    }
    return best;
}

fn contains(mount: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, mount, "/")) return path.len > 0 and path[0] == '/';
    return std.mem.startsWith(u8, path, mount) and (path.len == mount.len or path[mount.len] == '/');
}

/// mountinfo escapes space, tab, newline and backslash as `\ooo`.
fn unescapeInto(out: []u8, text: []const u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (len += 1) {
        if (len == out.len) return null;
        if (text[i] == '\\' and i + 4 <= text.len) {
            if (std.fmt.parseInt(u8, text[i + 1 .. i + 4], 8)) |byte| {
                out[len] = byte;
                i += 4;
                continue;
            } else |_| {}
        }
        out[len] = text[i];
        i += 1;
    }
    return out[0..len];
}

fn unescape(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var scratch: [4096]u8 = undefined;
    return allocator.dupe(u8, unescapeInto(&scratch, text) orelse return error.NameTooLong);
}

test "btrfs subvolumes and fuseblk drives are local, FUSE and network mounts are not" {
    const table =
        \\22 1 0:27 /@ / rw - btrfs /dev/nvme0n1p2 rw
        \\23 22 0:31 /@home /home rw - btrfs /dev/nvme0n1p2 rw
        \\40 22 8:33 / /run/media/u/WIN rw - fuseblk /dev/sdc1 rw
        \\41 22 0:52 / /run/user/1000/gvfs rw - fuse.gvfsd-fuse gvfsd-fuse rw
        \\42 22 0:53 / /mnt/box rw - cifs //box/share rw
    ;
    const home = containingMount(table, "/home/u").?;
    try std.testing.expect(home.anonymous and !home.remote);
    try std.testing.expect(!containingMount(table, "/run/media/u/WIN/x").?.remote);
    try std.testing.expect(containingMount(table, "/run/user/1000/gvfs/smb").?.remote);
    try std.testing.expect(containingMount(table, "/mnt/box/a").?.remote);
}

test "a table finds what the one-shot lookup finds" {
    const bytes = try std.testing.allocator.dupe(u8, "22 1 8:2 / / rw - ext4 /dev/sda2 rw\n30 22 0:40 / /mnt/nas rw - nfs4 s:/ rw\n");
    var table: Table = .{ .allocator = std.testing.allocator, .bytes = bytes };
    defer table.deinit();
    var scratch: [64]u8 = undefined;
    const nas = table.find("/mnt/nas/x", &scratch).?;
    try std.testing.expectEqualStrings("/mnt/nas", nas.point);
    try std.testing.expect(nas.anonymous);
}

test "the longest containing mount wins, at component boundaries, escapes undone" {
    const table =
        \\22 1 8:2 / / rw - ext4 /dev/sda2 rw
        \\30 22 0:40 / /mnt/net rw - nfs4 server:/ rw
        \\31 22 8:17 / /run/media/u/USB\040STICK rw - vfat /dev/sdb1 rw
        \\32 22 0:41 / /mnt/netbook rw - fuse.sshfs h: rw
    ;
    const net = containingMount(table, "/mnt/net/a/b").?;
    try std.testing.expectEqualStrings("/mnt/net", net.point);
    try std.testing.expect(net.anonymous);
    try std.testing.expectEqualStrings("/mnt/net", containingMount(table, "/mnt/net").?.point);
    try std.testing.expectEqualStrings("/mnt/netbook", containingMount(table, "/mnt/netbook/x").?.point);
    try std.testing.expect(!containingMount(table, "/home/u").?.anonymous);
    try std.testing.expect(net.remote);
    try std.testing.expect(containingMount(table, "/mnt/netbook/x").?.remote);
    try std.testing.expect(!containingMount(table, "/home/u").?.remote);
    try std.testing.expect(!containingMount(table, "/run/media/u/USB STICK/x").?.remote);
    try std.testing.expectEqualStrings("/", containingMount(table, "/home/u").?.point);
    const usb = containingMount(table, "/run/media/u/USB STICK/photos").?.point;
    const name = try unescape(std.testing.allocator, usb);
    defer std.testing.allocator.free(name);
    try std.testing.expectEqualStrings("/run/media/u/USB STICK", name);
}

fn fixtureSource(source: []const u8) ?BlockDevice {
    if (std.mem.eql(u8, source, "/dev/sda1")) return .{ .major = 8, .minor = 1 };
    if (std.mem.eql(u8, source, "/dev/sdb1")) return .{ .major = 8, .minor = 17 };
    return null;
}

test "mount identity locates a Btrfs disk when the descriptor device is absent from mountinfo" {
    const table =
        \\22 1 8:2 / / rw - ext4 /dev/sda2 rw
        \\223 22 0:60 / /mnt/other rw - btrfs /dev/sdb1 rw
        \\224 22 0:60 /@home /home rw - btrfs /dev/sda1 rw
        \\225 22 0:42 / /mnt/nas rw - nfs4 server:/share rw
        \\226 22 0:43 / /mnt/unknown rw - btrfs /dev/missing rw
    ;
    try std.testing.expectEqual(null, mountBlockDevice(table, .{ .device = "0:61" }, fixtureSource));
    try std.testing.expectEqual(BlockDevice{ .major = 8, .minor = 1 }, mountBlockDevice(table, .{ .id = "224" }, fixtureSource).?);
    try std.testing.expectEqual(BlockDevice{ .major = 8, .minor = 17 }, mountBlockDevice(table, .{ .id = "223" }, fixtureSource).?);
    try std.testing.expectEqual(BlockDevice{ .major = 8, .minor = 17 }, mountBlockDevice(table, .{ .device = "0:60" }, fixtureSource).?);
    try std.testing.expectEqual(BlockDevice{ .major = 8, .minor = 2 }, mountBlockDevice(table, .{ .id = "22" }, fixtureSource).?);
    for ([_][]const u8{ "225", "226", "227" }) |id|
        try std.testing.expectEqual(null, mountBlockDevice(table, .{ .id = id }, fixtureSource));
}

test "tmpfs eligibility uses the filesystem type and exact mount identity" {
    const table =
        \\30 22 0:40 / /tmp rw - tmpfs tmpfs rw
        \\31 22 0:40 /scratch /mnt/ram rw - tmpfs none rw
        \\32 22 0:41 / /proc rw - proc proc rw
        \\33 22 0:42 / /sys rw - sysfs sysfs rw
        \\34 22 0:43 / /mnt/nas rw - nfs4 server:/ rw
        \\35 22 0:44 / /mnt/fuse rw - fuse.sshfs tmpfs rw
        \\36 22 0:45 / /mnt/overlay rw - overlay overlay rw
        \\37 22 0:46 / /mnt/ambiguous rw - tmpfs tmpfs rw
        \\38 22 0:46 / /mnt/other rw - proc proc rw
        \\39 22 8:1 / /mnt/disk rw - ext4 /dev/sda1 rw
    ;
    for ([_][]const u8{ "30", "31", "37" }) |id|
        try std.testing.expect(mountIsTmpfs(table, .{ .id = id }));
    for ([_][]const u8{ "3", "32", "33", "34", "35", "36", "38", "39", "300" }) |id|
        try std.testing.expect(!mountIsTmpfs(table, .{ .id = id }));
    try std.testing.expect(mountIsTmpfs(table, .{ .device = "0:40" }));
    for ([_][]const u8{ "0:4", "0:41", "0:42", "0:43", "0:44", "0:45", "0:46", "8:1", "0:400" }) |device|
        try std.testing.expect(!mountIsTmpfs(table, .{ .device = device }));
}

test "rotational and USB disk paths are serial while SATA SSDs and virtio are not" {
    const sata = "/sys/devices/pci0000:00/ata1/block/sda";
    try std.testing.expect(!serialDisk(sata, false));
    try std.testing.expect(serialDisk(sata, true));
    try std.testing.expect(serialDisk("/sys/devices/pci0000:00/usb2/block/sdb", false));
    try std.testing.expect(!serialDisk("/sys/devices/pci0000:00/virtio0/block/vda", true));
}

/// `st_dev` as glibc encodes it, from a major and minor number.
fn makedev(major: u64, minor: u64) u64 {
    return ((major & 0xfffff000) << 32) | ((major & 0xfff) << 8) | ((minor & 0xffffff00) << 12) | (minor & 0xff);
}

test "the root filesystem's disk is found without failing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const info = @import("fs.zig").stat("/") orelse return error.SkipZigTest;
    // Containers may have no block device behind `/`: then null.
    if (diskOf(makedev(info.dev >> 32, info.dev & 0xffffffff))) |disk| try std.testing.expect(disk.key != 0);
    // A network-like anonymous device with no line resolves to nothing.
    try std.testing.expect(diskOf(makedev(0, 999_999)) == null);
}
