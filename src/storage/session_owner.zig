//! Session-owned manual storage operations. The event loop owns all admission
//! and completion state; the existing UDisks monitor performs the I/O.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Server = @import("../Server.zig");
const ipc = @import("../ipc/server.zig");
const protocol = @import("../ipc/protocol.zig");
const volumes = @import("volumes.zig");
const gpa = @import("../main.zig").gpa;

const Pending = struct {
    client_id: u64 = 0,
    id: ?protocol.RequestId = null,
    desktop: ?@import("../desktop/mounted_volumes.zig").Storage.Pending = null,
};

pub const Owner = struct {
    server: *Server,
    monitor: volumes.Monitor,
    source: ?*wl.EventSource = null,
    pending: ?Pending = null,

    fn create(server: *Server) !*Owner {
        const self = try gpa.create(Owner);
        errdefer gpa.destroy(self);
        const monitor = volumes.Monitor.start() orelse return error.StorageUnavailable;
        errdefer monitor.stop();
        self.* = .{ .server = server, .monitor = monitor };
        self.source = try server.wl_server.getEventLoop().addFd(*Owner, monitor.wakeFd(), .{ .readable = true }, ready, self);
        return self;
    }

    pub fn detachDesktop(self: *Owner) void {
        if (self.pending) |*pending| pending.desktop = null;
    }

    pub fn destroy(self: *Owner) void {
        if (self.source) |source| source.remove();
        if (self.pending) |pending| if (pending.id) |id| id.free(gpa);
        self.monitor.stop();
        gpa.destroy(self);
    }

    fn ready(_: c_int, _: wl.EventMask, self: *Owner) c_int {
        self.monitor.clearWake();
        if (self.monitor.takeRecords()) |records| volumes.freeRecords(records);
        while (self.monitor.nextResult()) |result| {
            const pending = self.pending orelse continue;
            self.pending = null;
            defer if (pending.id) |id| id.free(gpa);
            if (pending.desktop) |request| {
                if (self.server.desktop) |desktop| {
                    var buf: [256]u8 = undefined;
                    const i18n = @import("i18n");
                    const name = volumes.text(&request.name);
                    const message = if (result.ok == 0) volumes.failureMessage(&buf, &result, name) else i18n.fmt(&buf, i18n.tr("{name} can be safely removed"), .{ .name = name }) catch i18n.tr("Ejected");
                    desktop.worker.publishVolumeNotice(message);
                    desktop.worker.requestRefresh();
                }
                continue;
            }
            const endpoint = self.server.ipc orelse continue;
            const client = endpoint.findClientById(pending.client_id) orelse continue;
            const response: protocol.Response = .{ .ok = .{ .storage_result = .{
                .object = volumes.resultId(&result),
                .unmount = result.unmount != 0,
                .ok = result.ok != 0,
                .path = volumes.resultPath(&result),
                .code = volumes.text(&result.code),
            } } };
            const writer = protocol.BufferWriter{ .list = &client.write_buf, .allocator = endpoint.allocator };
            protocol.stringifyResponseWithId(pending.id, response, writer) catch {};
            client.updateFdInterest() catch {};
        }
        return 0;
    }
};

pub fn submit(server: *Server, maybe_client: ?*ipc.Client, id: ?protocol.RequestId, object: []const u8, unmount: bool) !protocol.Response {
    if (@import("builtin").os.tag != .linux or server.greeter_mode) return .{ .err = "StorageServiceUnavailable" };
    const client = maybe_client orelse return .{ .err = "ClientRequired" };
    if (client.sandbox != null) return .{ .err = "PermissionDenied" };
    const owner = server.storage_owner orelse blk: {
        const created = Owner.create(server) catch return .{ .err = "StorageServiceUnavailable" };
        server.storage_owner = created;
        break :blk created;
    };
    if (owner.pending != null) return .{ .err = "StorageBusy" };
    const owned_id = if (id) |rid| try rid.clone(gpa) else null;
    const accepted = if (unmount) owner.monitor.tryUnmount(object) else owner.monitor.tryMount(object);
    if (!accepted) {
        if (owned_id) |rid| rid.free(gpa);
        return .{ .err = "StorageRequestRefused" };
    }
    owner.pending = .{ .client_id = client.id, .id = owned_id };
    return .{ .ok = .async_pending };
}

pub fn submitDesktop(server: *Server, request: @import("../desktop/mounted_volumes.zig").Storage.Pending) void {
    const desktop = server.desktop orelse return;
    const i18n = @import("i18n");
    const refused = i18n.tr("Could not start device operation");
    if (@import("builtin").os.tag != .linux or server.greeter_mode or server.locker != null) {
        desktop.worker.publishVolumeNotice(refused);
        return;
    }
    const owner = server.storage_owner orelse blk: {
        const created = Owner.create(server) catch {
            desktop.worker.publishVolumeNotice(refused);
            return;
        };
        server.storage_owner = created;
        break :blk created;
    };
    if (owner.pending != null or !owner.monitor.tryUnmount(volumes.text(&request.object))) {
        desktop.worker.publishVolumeNotice(refused);
        return;
    }
    owner.pending = .{ .desktop = request };
}
