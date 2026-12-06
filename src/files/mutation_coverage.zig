//! Typed observation dependencies and mutation effects.
//! Pure, allocation-free conflict checks. A caller must establish namespace
//! comparability (including aliases) before claiming lexical independence.
const std = @import("std");

pub const Kind = enum { entry, directory, subtree };
pub const Effect = enum { entry_changed, subtree_changed, unknown };
pub const Dependency = struct {
    path: []const u8,
    kind: Kind,
    namespace_verified: bool = false,
};
pub const Mutation = struct {
    path: []const u8,
    effect: Effect,
    namespace_verified: bool = false,
};
pub const Conflict = enum { disjoint, conflict, unknown };

pub fn canonical(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    if (path.len == 1) return true;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn covers(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b) or std.mem.eql(u8, a, "/") or
        (b.len > a.len and std.mem.startsWith(u8, b, a) and b[a.len] == '/');
}

fn directChild(parent: []const u8, child: []const u8) bool {
    if (!covers(parent, child) or parent.len == child.len) return false;
    const offset = if (parent.len == 1) @as(usize, 1) else parent.len + 1;
    return std.mem.indexOfScalar(u8, child[offset..], '/') == null;
}

/// entry_changed includes replacement of the named entry, hence may invalidate
/// descendants. subtree_changed additionally covers all entries below the path.
/// Unknown effects never establish disjointness.
pub fn compare(dep: Dependency, mutation: Mutation) Conflict {
    if (mutation.effect == .unknown or !canonical(dep.path) or !canonical(mutation.path)) return .unknown;
    if (covers(mutation.path, dep.path)) return .conflict;
    if (dep.kind == .subtree and covers(dep.path, mutation.path)) return .conflict;
    if (dep.kind == .directory and directChild(dep.path, mutation.path)) return .conflict;
    if (!dep.namespace_verified or !mutation.namespace_verified) return .unknown;
    return .disjoint;
}

/// All dependencies and effects are checked as a union. A definite conflict
/// dominates unknown; an empty set cannot prove independence.
pub fn compareAll(deps: []const Dependency, mutations: []const Mutation) Conflict {
    if (deps.len == 0 or mutations.len == 0) return .unknown;
    var result: Conflict = .disjoint;
    for (deps) |dep| {
        for (mutations) |mutation| {
            switch (compare(dep, mutation)) {
                .conflict => return .conflict,
                .unknown => result = .unknown,
                .disjoint => {},
            }
        }
    }
    return result;
}

test "mutation coverage distinguishes direct enumeration and subtree" {
    const change: Mutation = .{ .path = "/a/b/c", .effect = .entry_changed, .namespace_verified = true };
    try std.testing.expectEqual(Conflict.disjoint, compare(.{ .path = "/a", .kind = .directory, .namespace_verified = true }, change));
    try std.testing.expectEqual(Conflict.conflict, compare(.{ .path = "/a/b", .kind = .directory, .namespace_verified = true }, change));
    try std.testing.expectEqual(Conflict.conflict, compare(.{ .path = "/a", .kind = .subtree, .namespace_verified = true }, change));
    try std.testing.expectEqual(Conflict.disjoint, compare(.{ .path = "/a/b/cat", .kind = .entry, .namespace_verified = true }, change));
    try std.testing.expectEqual(Conflict.conflict, compare(.{ .path = "/a/b/c/d", .kind = .entry, .namespace_verified = true }, change));
}

test "mutation coverage rejects ambiguous namespaces and malformed paths" {
    const change: Mutation = .{ .path = "/downloads/a", .effect = .entry_changed };
    try std.testing.expectEqual(Conflict.unknown, compare(.{ .path = "/documents", .kind = .directory }, change));
    try std.testing.expectEqual(Conflict.unknown, compare(.{ .path = "/a/../b", .kind = .entry, .namespace_verified = true }, change));
    try std.testing.expectEqual(Conflict.conflict, compare(.{ .path = "/", .kind = .subtree }, change));
}

test "mutation coverage checks union of rename endpoints and dependencies" {
    const changes = [_]Mutation{
        .{ .path = "/a/source", .effect = .entry_changed, .namespace_verified = true },
        .{ .path = "/b/destination", .effect = .entry_changed, .namespace_verified = true },
    };
    const deps = [_]Dependency{
        .{ .path = "/c", .kind = .directory, .namespace_verified = true },
        .{ .path = "/b", .kind = .directory, .namespace_verified = true },
    };
    try std.testing.expectEqual(Conflict.conflict, compareAll(&deps, &changes));
    try std.testing.expectEqual(Conflict.disjoint, compareAll(deps[0..1], &changes));
    try std.testing.expectEqual(Conflict.unknown, compareAll(&.{}, &changes));
}
