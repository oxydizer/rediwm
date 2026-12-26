//! Shared opt-in native session launch selectors. A selector is not evidence
//! of a verified login: only the existing login manager may grant publication.
const std = @import("std");
const X11 = @import("native_x11.zig").Mode;

pub const Target = union(enum) {
    nested: [:0]const u8,
    seat_card: [:0]const u8,

    pub fn nestedSession(self: Target) bool {
        return self == .nested;
    }
};

pub const Selection = struct {
    target: Target,
    x11: X11 = .off,
};

pub const Failure = error{ InvalidArguments, UnsupportedKms, UnsupportedXwayland, InheritedWaylandSocket };

pub fn validParent(name: []const u8) bool {
    if (name.len == 0 or name.len > 108 or name[0] == '-' or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |ch| if (ch < 32 or ch == 127 or ch == '/') return false;
    return true;
}

pub fn validSeatCard(path: []const u8) bool {
    if (std.mem.startsWith(u8, path, "/dev/dri/card")) {
        const index = path["/dev/dri/card".len..];
        if (index.len == 0 or index.len > 10) return false;
        for (index) |ch| if (!std.ascii.isDigit(ch)) return false;
        return true;
    }
    const prefix = "/dev/dri/by-path/";
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    const name = path[prefix.len..];
    if (name.len <= "-card".len or name.len > 255 or !std.mem.endsWith(u8, name, "-card")) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "-_:.+@", ch) == null) return false;
    return true;
}

/// Interpret only explicit arguments to the supervisor. Never infer a target
/// from inherited desktop/session environment.
pub fn parse(args: []const [*:0]const u8, kms: bool, xwayland: bool, inherited_socket: bool) Failure!Selection {
    if (inherited_socket) return error.InheritedWaylandSocket;
    if (args.len == 0) return error.InvalidArguments;
    var remaining = args;
    const mode = X11.fromFlag(std.mem.span(remaining[0]));
    if (mode != .off) {
        if (!xwayland) return error.UnsupportedXwayland;
        remaining = remaining[1..];
        if (remaining.len == 0) return error.InvalidArguments;
    }
    if (std.mem.eql(u8, std.mem.span(remaining[0]), "--seat-card")) {
        if (!kms) return error.UnsupportedKms;
        if (remaining.len != 2) return error.InvalidArguments;
        const card = std.mem.span(remaining[1]);
        if (!validSeatCard(card)) return error.InvalidArguments;
        return .{ .target = .{ .seat_card = card }, .x11 = mode };
    }
    if (remaining.len != 1) return error.InvalidArguments;
    const name = std.mem.span(remaining[0]);
    if (!validParent(name)) return error.InvalidArguments;
    return .{ .target = .{ .nested = name }, .x11 = mode };
}

/// The compositor uses this only with the privately inherited supervisor
/// channel. Reject ambiguous, invalid and unavailable target selectors.
pub fn fromSelectors(parent: ?[:0]const u8, card: ?[:0]const u8, kms: bool) Failure!Target {
    if (parent) |name| {
        if (card != null or !validParent(name)) return error.InvalidArguments;
        return .{ .nested = name };
    }
    if (card) |path| {
        if (!kms) return error.UnsupportedKms;
        if (!validSeatCard(path)) return error.InvalidArguments;
        return .{ .seat_card = path };
    }
    return error.InvalidArguments;
}

/// Strip both target selectors before setting a new one, and before passing
/// an application environment to desktop children.
pub fn clearSelectors(env: *std.process.Environ.Map) void {
    _ = env.swapRemove("REDIWM_NATIVE_PARENT");
    _ = env.swapRemove("REDIWM_NATIVE_CARD");
    _ = env.swapRemove("REDIWM_NATIVE_XWAYLAND");
}

pub fn apply(selection: Selection, env: *std.process.Environ.Map) !void {
    clearSelectors(env);
    try selection.x11.setSession(env);
    switch (selection.target) {
        .nested => |name| try env.put("REDIWM_NATIVE_PARENT", name),
        .seat_card => |path| try env.put("REDIWM_NATIVE_CARD", path),
    }
}

test "native session launch selects nested or explicit physical card independently" {
    const t = std.testing;
    const nested = try parse(&.{"wayland-1"}, false, false, false);
    try t.expect(nested.target.nestedSession());
    try t.expectEqualStrings("wayland-1", nested.target.nested);
    try t.expectEqual(X11.off, nested.x11);
    const card = try parse(&.{ "--xwayland-gl", "--seat-card", "/dev/dri/card1" }, true, true, false);
    try t.expect(!card.target.nestedSession());
    try t.expectEqualStrings("/dev/dri/card1", card.target.seat_card);
    try t.expectEqual(X11.gl, card.x11);
    const by_path = try parse(&.{ "--seat-card", "/dev/dri/by-path/pci-0000:03:00.0-card" }, true, false, false);
    try t.expectEqualStrings("/dev/dri/by-path/pci-0000:03:00.0-card", by_path.target.seat_card);
}

test "native session launch rejects unsupported, ambiguous and invalid targets" {
    const t = std.testing;
    try t.expectError(error.UnsupportedKms, parse(&.{ "--seat-card", "/dev/dri/card0" }, false, true, false));
    try t.expectError(error.UnsupportedXwayland, parse(&.{ "--xwayland", "wayland-0" }, true, false, false));
    try t.expectError(error.InheritedWaylandSocket, parse(&.{"wayland-0"}, true, true, true));
    try t.expectError(error.InvalidArguments, parse(&.{ "--seat-card", "/dev/dri/card0", "wayland-0" }, true, true, false));
    try t.expectError(error.InvalidArguments, parse(&.{"--seat-card"}, true, true, false));
    try t.expectError(error.InvalidArguments, parse(&.{"--xwayland"}, true, true, false));
    for ([_][]const u8{ "", "/dev/dri/card", "/dev/dri/card-1", "/dev/dri/renderD128", "/dev/dri/../dri/card1", "/dev/dri/by-path/foo-render", "/dev/dri/by-path/../card1-card", "/tmp/card0" }) |bad| try t.expect(!validSeatCard(bad));
    try t.expectError(error.InvalidArguments, fromSelectors("wayland-0", "/dev/dri/card0", true));
    try t.expectError(error.InvalidArguments, fromSelectors(null, null, true));
    try t.expectError(error.UnsupportedKms, fromSelectors(null, "/dev/dri/card0", false));
    try t.expectEqualStrings("/dev/dri/card0", (try fromSelectors(null, "/dev/dri/card0", true)).seat_card);
}

test "native session launch selectors never survive a target switch or child cleanup" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("REDIWM_NATIVE_CARD", "/dev/dri/card9");
    try env.put("REDIWM_NATIVE_XWAYLAND", "gl");
    try env.put("UNRELATED", "kept");
    try apply(try parse(&.{"wayland-0"}, true, true, false), &env);
    try t.expectEqualStrings("wayland-0", env.get("REDIWM_NATIVE_PARENT").?);
    try t.expect(env.get("REDIWM_NATIVE_CARD") == null and env.get("REDIWM_NATIVE_XWAYLAND") == null);
    try apply(try parse(&.{ "--xwayland", "--seat-card", "/dev/dri/card1" }, true, true, false), &env);
    try t.expect(env.get("REDIWM_NATIVE_PARENT") == null);
    try t.expectEqualStrings("/dev/dri/card1", env.get("REDIWM_NATIVE_CARD").?);
    try t.expectEqualStrings("1", env.get("REDIWM_NATIVE_XWAYLAND").?);
    clearSelectors(&env);
    try t.expect(env.get("REDIWM_NATIVE_CARD") == null and env.get("REDIWM_NATIVE_PARENT") == null and env.get("REDIWM_NATIVE_XWAYLAND") == null);
    try t.expectEqualStrings("kept", env.get("UNRELATED").?);
}
