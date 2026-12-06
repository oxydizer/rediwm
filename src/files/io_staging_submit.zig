//! The staging portion of a submit. Inspect on a worker, then validate and
//! reserve under the admission mutex while the command still owns its paths.
const std = @import("std");
const platform = @import("platform");
const commands = @import("io_service_commands.zig");
const admission = @import("io_staging_admission.zig");
const source = @import("io_staging_source.zig");
const ns = @import("io_staging_namespace.zig");

pub const Plan = struct {
    const Claim = struct { root: []const u8, identity: admission.ObjectIdentity };
    claims: std.AutoArrayHashMapUnmanaged(admission.ResourceId, Claim) = .empty,

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        self.claims.deinit(allocator);
    }

    fn add(self: *Plan, allocator: std.mem.Allocator, evidence: source.Evidence, supports_staging: bool) !void {
        switch (evidence) {
            .ordinary => {},
            .managed => |candidate| {
                if (!supports_staging) return error.StagingOperationUnsupported;
                const claim = try self.claims.getOrPut(allocator, candidate.id);
                if (!claim.found_existing) {
                    claim.value_ptr.* = .{ .root = candidate.root, .identity = candidate.identity };
                } else if (!std.mem.eql(u8, claim.value_ptr.root, candidate.root) or
                    !std.meta.eql(claim.value_ptr.identity, candidate.identity))
                {
                    return error.StagingIdentityChanged;
                }
            },
        }
    }

    pub fn reserve(self: *const Plan, registry: *admission.Registry, job_id: u64) !void {
        for (self.claims.keys(), self.claims.values()) |id, claim|
            try registry.validate(id, claim.root, claim.identity);
        try registry.reserve(job_id, self.claims.keys());
    }
};

pub const Inspector = struct {
    key: ?*const ns.Key,
    epoch: ns.Epoch,
    mounts: ?*const platform.mounts.Table = null,
    objects: ?source.ObjectLookup = null,
    protected_path: ?[]const u8 = null,
    protected_object: ?admission.ObjectIdentity = null,
    /// A live service must not silently ignore bind-mount alias evidence
    /// when reading the mount table failed. Unit-only inspectors can opt out.
    require_mount_evidence: bool = false,

    fn check(self: Inspector, path: []const u8, follow_leaf: bool) !source.Evidence {
        if (self.require_mount_evidence and self.mounts == null) return error.StagingEvidenceUnavailable;
        return source.inspect(path, self.key, self.epoch, self.mounts, self.objects, follow_leaf);
    }

    pub fn forbidMutation(self: Inspector, path: []const u8, follow_leaf: bool, recursive: bool) !void {
        if (self.require_mount_evidence and self.mounts == null) return error.StagingEvidenceUnavailable;
        var scope = self;
        const checked = try source.inspect(path, self.key, self.epoch, self.mounts, .{
            .context = &scope,
            .contains = matchesProtectedObject,
        }, follow_leaf);
        if (checked != .ordinary) return error.StagingOperationUnsupported;
        const vault = self.protected_path orelse return;
        if (within(path, vault) or (recursive and within(vault, path))) return error.StagingOperationUnsupported;

        // A recursive operation can reach the vault through an alias of an
        // ancestor without traversing the vault during the path walk above.
        if (recursive) {
            var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const name = try std.fmt.bufPrintSentinel(&name_buffer, "{s}", .{path}, 0);
            var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
            if (std.c.realpath(name, &resolved_buffer)) |resolved| {
                if (within(vault, std.mem.span(resolved))) return error.StagingOperationUnsupported;
            }
        }
    }

    fn matchesProtectedObject(raw: *anyopaque, identity: admission.ObjectIdentity) bool {
        const self: *const Inspector = @ptrCast(@alignCast(raw));
        if (self.protected_object) |protected| if (std.meta.eql(protected, identity)) return true;
        const lookup = self.objects orelse return false;
        return lookup.contains(lookup.context, identity);
    }
};

fn within(path: []const u8, parent: []const u8) bool {
    const prefix = std.mem.trimEnd(u8, parent, "/");
    return std.mem.startsWith(u8, path, prefix) and (path.len == prefix.len or path[prefix.len] == '/');
}

pub fn inspect(allocator: std.mem.Allocator, payload: *const commands.OwnedPayload, inspector: Inspector) !Plan {
    var plan: Plan = .{};
    errdefer plan.deinit(allocator);
    switch (payload.data) {
        .transfer => |request| {
            try inspector.forbidMutation(request.destination_path, true, false);
            for (request.sources) |item| {
                const evidence = try inspector.check(item.path, false);
                if (evidence == .ordinary) try inspector.forbidMutation(item.path, false, true);
                try plan.add(allocator, evidence, request.mode == .copy);
                if (inspector.protected_path != null) {
                    const target = try std.fs.path.join(allocator, &.{ request.destination_path, std.fs.path.basename(item.path) });
                    defer allocator.free(target);
                    try inspector.forbidMutation(target, false, true);
                }
            }
        },
        .deletion => |request| {
            if (request.trash_dir) |path| try inspector.forbidMutation(path, true, true);
            for (request.paths) |path| try inspector.forbidMutation(path, false, true);
        },
        .archive => |request| {
            try inspector.forbidMutation(request.source, true, false);
            if (request.purpose == .extract) try inspector.forbidMutation(request.destination, true, true);
        },
        .archive_create => |request| {
            try inspector.forbidMutation(request.destination, true, false);
            for (request.sources) |path| try inspector.forbidMutation(path, false, true);
        },
        else => return error.NotASubmit,
    }
    return plan;
}

test "a submit plan rejects destructive staging access and revalidates all resources at admission" {
    const allocator = std.testing.allocator;
    var registry = admission.Registry.init(allocator);
    defer registry.deinit();
    const first: source.Evidence = .{ .managed = .{ .root = "/stage/first", .id = 1, .identity = .{ .device = 1, .inode = 10 } } };
    const second: source.Evidence = .{ .managed = .{ .root = "/stage/second", .id = 2, .identity = .{ .device = 1, .inode = 11 } } };
    for ([_]source.Evidence{ first, second }) |evidence| {
        const claim = evidence.managed;
        try registry.register(claim.id, claim.root);
        try registry.publish(claim.id, claim.identity);
    }

    var plan: Plan = .{};
    defer plan.deinit(allocator);
    try std.testing.expectError(error.StagingOperationUnsupported, plan.add(allocator, first, false));
    try plan.add(allocator, first, true);
    try plan.add(allocator, first, true);
    try plan.add(allocator, second, true);
    try std.testing.expectEqual(@as(usize, 2), plan.claims.count());
    try registry.requestDisposal(2);
    try std.testing.expect(try registry.trySeal(2));
    try std.testing.expectError(error.StagingUnavailable, plan.reserve(&registry, 7));
    try std.testing.expect(!registry.hasReservations(1));
}

test "unmanaged copy move and Trash need no staging claims" {
    const allocator = std.testing.allocator;
    const inspector: Inspector = .{ .key = null, .epoch = @splat(0) };
    const paths = &.{"/tmp/rediwm-unmanaged-source"};
    for ([_]commands.TransferMode{ .copy, .move }) |mode| {
        const payload = try commands.OwnedPayload.createTransfer(allocator, mode, "/tmp", paths);
        defer payload.deinit();
        var plan = try inspect(allocator, payload, inspector);
        defer plan.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), plan.claims.count());
    }
    const payload = try commands.OwnedPayload.createDeletion(allocator, .trash, paths, null);
    defer payload.deinit();
    var plan = try inspect(allocator, payload, inspector);
    defer plan.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), plan.claims.count());
}

test "production preflight fails closed if mount evidence cannot be loaded" {
    const allocator = std.testing.allocator;
    const inspector: Inspector = .{
        .key = null,
        .epoch = @splat(0),
        .require_mount_evidence = true,
    };
    try std.testing.expectError(
        error.StagingEvidenceUnavailable,
        inspector.forbidMutation("/tmp/ordinary-destination", true, false),
    );
    const payload = try commands.OwnedPayload.createTransfer(
        allocator, .copy, "/tmp", &.{"/tmp/ordinary-source"},
    );
    defer payload.deinit();
    try std.testing.expectError(
        error.StagingEvidenceUnavailable,
        inspect(allocator, payload, inspector),
    );
}
