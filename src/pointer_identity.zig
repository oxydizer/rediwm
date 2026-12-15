//! Persistent input device identity, independent of libinput and the event
//! loop. Hardware uniq/serial survives port changes. Without one, ID_PATH
//! identifies the physical connection: identical unnumbered peripherals
//! swapped between ports cannot be distinguished. Callers must reject
//! duplicate live keys. The prefix keeps record key spaces disjoint per
//! device kind, so a pointer record never matches a touchscreen.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const pointer_prefix = "pointer-v1:";
pub const touch_prefix = "touch-v1:";
const max_prefix = pointer_prefix.len;

pub const Identity = struct {
    key: [max_prefix + Sha256.digest_length * 2]u8,
    len: usize,
    basis: enum { unique, path },

    pub fn text(self: *const Identity) []const u8 {
        return self.key[0..self.len];
    }
};

pub const Facts = struct {
    bus: u32,
    vendor: u32,
    product: u32,
    name: []const u8,
    uniq: ?[]const u8 = null,
    serial: ?[]const u8 = null,
    interface: ?[]const u8 = null,
    path: ?[]const u8 = null,
};

pub fn build(comptime prefix: []const u8, facts: Facts) ?Identity {
    comptime if (prefix.len == 0 or prefix.len > max_prefix) @compileError("identity prefix must fit the key");
    const source: []const u8, const stable: []const u8 = if (nonempty(facts.uniq)) |value|
        .{ "uniq", value }
    else if (nonempty(facts.serial)) |value|
        .{ "serial", value }
    else if (nonempty(facts.path)) |value|
        .{ "path", value }
    else
        return null;
    var hash = Sha256.init(.{});
    hash.update(prefix);
    var ids: [12]u8 = undefined;
    std.mem.writeInt(u32, ids[0..4], facts.bus, .little);
    std.mem.writeInt(u32, ids[4..8], facts.vendor, .little);
    std.mem.writeInt(u32, ids[8..12], facts.product, .little);
    hash.update(&ids);
    // Length framing prevents hardware strings containing separators from
    // accidentally identifying a different combination of fields.
    for ([_][]const u8{ facts.name, source, stable, nonempty(facts.interface) orelse "" }) |field| {
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, @intCast(field.len), .little);
        hash.update(&len);
        hash.update(field);
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    var identity = Identity{
        .key = undefined,
        .len = prefix.len + digest.len * 2,
        .basis = if (std.mem.eql(u8, source, "path")) .path else .unique,
    };
    @memcpy(identity.key[0..prefix.len], prefix);
    _ = std.fmt.bufPrint(identity.key[prefix.len..], "{s}", .{std.fmt.bytesToHex(digest, .lower)}) catch unreachable;
    return identity;
}

test {
    _ = @import("pointer_identity_tests.zig");
}

fn nonempty(value: ?[]const u8) ?[]const u8 {
    const bytes = value orelse return null;
    return if (bytes.len != 0) bytes else null;
}

test {
    _ = @import("pointer_identity_tests.zig");
}
