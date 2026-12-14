//! Wire codec for a dedicated Files storage IPC connection.
const std = @import("std");

pub const capability_request = "{\"version\":1,\"command\":\"capabilities\",\"params\":{},\"id\":1}\n";

pub fn request(a: std.mem.Allocator, object: []const u8, unmount: bool) ![]u8 {
    return std.fmt.allocPrint(a, "{f}\n", .{std.json.fmt(.{
        .version = @as(u32, 1),
        .command = if (unmount) @as([]const u8, "storage.unmount") else "storage.mount",
        .params = .{ .object = object },
        .id = @as(u32, 2),
    }, .{})});
}

fn payload(value: std.json.Value, id: i64) !std.json.Value {
    if (value != .object) return error.InvalidReply;
    const reply_id = value.object.get("id") orelse return error.InvalidReply;
    if (reply_id != .integer or reply_id.integer != id) return error.InvalidReply;
    return value.object.get("Ok") orelse error.Refused;
}

pub fn supported(value: std.json.Value) !bool {
    const ok = try payload(value, 1);
    if (ok != .object) return error.InvalidReply;
    const caps = ok.object.get("Capabilities") orelse return error.InvalidReply;
    if (caps != .array) return error.InvalidReply;
    var mount = false;
    var unmount = false;
    for (caps.array.items) |cap| {
        if (cap != .string) return error.InvalidReply;
        mount = mount or std.mem.eql(u8, cap.string, "storage.mount");
        unmount = unmount or std.mem.eql(u8, cap.string, "storage.unmount");
    }
    if (mount != unmount) return error.InvalidReply;
    return mount;
}

pub const Completion = struct {
    object: []const u8,
    unmount: bool,
    ok: bool,
    path: []const u8,
    code: []const u8,
};

pub fn completion(a: std.mem.Allocator, value: std.json.Value, object: []const u8, unmount: bool) !Completion {
    const ok = try payload(value, 2);
    if (ok != .object) return error.InvalidReply;
    const result = ok.object.get("StorageResult") orelse return error.InvalidReply;
    const parsed = try std.json.parseFromValue(Completion, a, result, .{ .allocate = .alloc_if_needed });
    defer parsed.deinit();
    const v = parsed.value;
    if (!std.mem.eql(u8, v.object, object) or v.unmount != unmount) return error.InvalidReply;
    // Strings in the reply must remain valid until the caller consumes them.
    const path = try a.dupe(u8, v.path);
    errdefer a.free(path);
    return .{
        .object = object,
        .unmount = unmount,
        .ok = v.ok,
        .path = path,
        .code = try a.dupe(u8, v.code),
    };
}

test "capability negotiation requires both commands" {
    const a = std.testing.allocator;
    const p = try std.json.parseFromSlice(std.json.Value, a, "{\"id\":1,\"Ok\":{\"Capabilities\":[\"storage.mount\"]}}", .{});
    defer p.deinit();
    try std.testing.expectError(error.InvalidReply, supported(p.value));
}

test "request preserves object and operation" {
    const a = std.testing.allocator;
    const wire = try request(a, "/org/freedesktop/UDisks2/block_devices/sdb1", true);
    defer a.free(wire);
    const p = try std.json.parseFromSlice(std.json.Value, a, wire, .{});
    defer p.deinit();
    try std.testing.expectEqualStrings("storage.unmount", p.value.object.get("command").?.string);
}


test "legacy capabilities allow fallback but malformed or refused replies do not" {
    const a = std.testing.allocator;
    const legacy = try std.json.parseFromSlice(std.json.Value, a, "{\"id\":1,\"Ok\":{\"Capabilities\":[\"ping\"]}}", .{});
    defer legacy.deinit();
    try std.testing.expect(!try supported(legacy.value));
    const current = try std.json.parseFromSlice(std.json.Value, a, "{\"id\":1,\"Ok\":{\"Capabilities\":[\"storage.mount\",\"storage.unmount\"]}}", .{});
    defer current.deinit();
    try std.testing.expect(try supported(current.value));
    const refused = try std.json.parseFromSlice(std.json.Value, a, "{\"id\":1,\"Err\":\"PermissionDenied\"}", .{});
    defer refused.deinit();
    try std.testing.expectError(error.Refused, supported(refused.value));
}

test "completion rejects unrelated target and operation" {
    const a = std.testing.allocator;
    const reply = try std.json.parseFromSlice(std.json.Value, a, "{\"id\":2,\"Ok\":{\"StorageResult\":{\"object\":\"/device/a\",\"unmount\":true,\"ok\":true,\"path\":\"\",\"code\":\"\"}}}", .{});
    defer reply.deinit();
    try std.testing.expectError(error.InvalidReply, completion(a, reply.value, "/device/b", true));
    try std.testing.expectError(error.InvalidReply, completion(a, reply.value, "/device/a", false));
    const result = try completion(a, reply.value, "/device/a", true);
    defer a.free(result.path);
    defer a.free(result.code);
    try std.testing.expect(result.ok);
}
