//! Session-owned manual storage operations. The event loop owns all admission
//! and completion state; the existing UDisks monitor performs the I/O.
const std = @import("std");
const wl = @import("wayland").server.wl;
const Server = @import("../Server.zig");
const ipc = @import("../ipc/server.zig");
const protocol = @import("../ipc/protocol.zig");
const volumes = @import("volumes.zig");
const coordinator = @import("automount_coordinator.zig");
const gpa = @import("../main.zig").gpa;

const Pending = struct {
    automatic: ?coordinator.Key = null,
    client_id: u64 = 0,
    id: ?protocol.RequestId = null,
    desktop: ?@import("../desktop/mounted_volumes.zig").Storage.Pending = null,
};

const Deferred = struct {
    pending: Pending,
    object: [160]u8,
    evidence: coordinator.Key,
    unmount: bool,
};

pub const Owner = struct {
    server: *Server,
    monitor: volumes.Monitor,
    source: ?*wl.EventSource = null,
    pending: ?Pending = null,
    deferred: ?Deferred = null,
    attachments: ?volumes.AttachmentSource = null,
    attachment_source: ?*wl.EventSource = null,
    records: []const volumes.Record = &.{},
    admission: coordinator.Coordinator = .{},
    enabled: bool = false,

    fn create(server: *Server) !*Owner {
        const self = try gpa.create(Owner);
        errdefer gpa.destroy(self);
        const monitor = volumes.Monitor.start() orelse return error.StorageUnavailable;
        errdefer monitor.stop();
        self.* = .{ .server = server, .monitor = monitor };
        self.source = try server.wl_server.getEventLoop().addFd(*Owner, monitor.wakeFd(), .{ .readable = true }, ready, self);
        return self;
    }

    // B.3 owns enabling and baselining this source at session transitions.
    pub fn startAttachments(self: *Owner) void {
        if (self.attachments != null) return;
        const source = volumes.AttachmentSource.open() orelse return;
        self.attachment_source = self.server.wl_server.getEventLoop().addFd(*Owner, source.fd, .{ .readable = true }, attachmentReady, self) catch {
            source.close();
            return;
        };
        self.attachments = source;
        self.monitor.setAutomatic(true);
        self.admission.baseline(.{ .enabled = true, .ready = true, .active = true, .unlocked = true, .linux = true }, self.admission.provider, source.baseline);
    }

    pub fn stopAttachments(self: *Owner) void {
        self.monitor.setAutomatic(false);
        if (self.attachment_source) |source| source.remove();
        self.attachment_source = null;
        if (self.attachments) |source| source.close();
        self.attachments = null;
        self.admission.invalidate();
    }

    fn attachmentReady(_: c_int, _: wl.EventMask, self: *Owner) c_int {
        const source = self.attachments orelse return 0;
        var drained = false;
        for (0..256) |_| switch (source.next()) {
            .added => |event| { _ = self.admission.tracker.attached(event); },
            .removed => |event| self.admission.removed(event.disk_sequence),
            .ignored => {},
            .drained => { drained = true; break; },
            .lost => { self.stopAttachments(); if (self.enabled and self.admission.provider != 0) self.startAttachments(); return 0; },
        };
        if (!drained) return 0;
        self.refreshRecords();
        self.dispatchAutomatic();
        return 0;
    }

    fn key(record: *const volumes.Record) coordinator.Key {
        return .{ .provider = record.provider_generation, .disk = record.disk_sequence, .object = record.object_incarnation };
    }

    fn refreshRecords(self: *Owner) void {
        if (self.monitor.takeRecords()) |records| {
            volumes.freeRecords(self.records);
            self.records = records;
        }
        const generation = self.monitor.readyGeneration();
            if (generation != self.admission.provider) {
                self.admission.invalidate();
                self.admission.provider = generation;
                self.stopAttachments();
                if (self.enabled and generation != 0) self.startAttachments();
            }
    }

    fn suppressManual(self: *Owner, object: []const u8) void {
        self.refreshRecords();
        for (self.records) |*record| {
            if (std.mem.eql(u8, volumes.text(&record.object), object)) {
                self.admission.suppress(key(record));
                return;
            }
        }
        // Unknown manual target: do not retain uncertain insertion evidence.
        self.admission.invalidate();
    }

    fn deferManual(self: *Owner, pending: Pending, object: []const u8, unmount: bool) bool {
        if (self.deferred != null or object.len >= 160) return false;
        if (self.pending == null or self.pending.?.automatic == null) return false;
        for (self.records) |*record| {
            if (!std.mem.eql(u8, volumes.text(&record.object), object)) continue;
            const evidence = key(record);
            if (evidence.provider == 0 or evidence.disk == 0 or evidence.object == 0) return false;
            self.deferred = .{ .pending = pending, .object = record.object, .evidence = evidence, .unmount = unmount };
            return true;
        }
        return false;
    }

    fn refuseDeferred(self: *Owner, request: Deferred) void {
        defer if (request.pending.id) |id| id.free(gpa);
        if (request.pending.desktop != null) {
            if (self.server.desktop) |desktop| desktop.worker.publishVolumeNotice(@import("i18n").tr("Could not start device operation"));
            return;
        }
        const endpoint = self.server.ipc orelse return;
        const client = endpoint.findClientById(request.pending.client_id) orelse return;
        const writer = protocol.BufferWriter{ .list = &client.write_buf, .allocator = endpoint.allocator };
        protocol.stringifyResponseWithId(request.pending.id, .{ .err = "StorageRequestRefused" }, writer) catch {};
        client.updateFdInterest() catch {};
    }

    fn dispatchDeferred(self: *Owner) void {
        if (self.pending != null) return;
        const request = self.deferred orelse return;
        self.deferred = null;
        if (!sessionAllowed(self.server)) return self.refuseDeferred(request);
        if (request.pending.desktop == null) {
            const endpoint = self.server.ipc orelse return self.refuseDeferred(request);
            if (endpoint.findClientById(request.pending.client_id) == null) return self.refuseDeferred(request);
        }
        const object = volumes.text(&request.object);
        for (self.records) |*record| {
            if (!std.mem.eql(u8, volumes.text(&record.object), object) or !std.meta.eql(key(record), request.evidence)) continue;
            const accepted = if (request.unmount) self.monitor.tryUnmount(object) else self.monitor.tryMount(object);
            if (!accepted) break;
            self.pending = request.pending;
            return;
        }
        self.refuseDeferred(request);
    }

    fn dispatchAutomatic(self: *Owner) void {
        self.dispatchDeferred();
        if (self.pending != null or !self.enabled or !self.admission.gate.open() or !sessionAllowed(self.server)) return;
        for (self.records) |*record| {
            const evidence = key(record);
            if (!self.admission.admit(evidence, volumes.eligibleUnmounted(record))) continue;
            if (self.monitor.tryAutoMount(record)) {
                self.pending = .{ .automatic = evidence };
                return;
            }
            self.admission.completed(evidence);
        }
    }

    pub fn detachDesktop(self: *Owner) void {
        if (self.pending) |*pending| pending.desktop = null;
        if (self.deferred) |request| {
            if (request.pending.desktop != null) self.deferred = null;
        }
    }

    pub fn destroy(self: *Owner) void {
        self.stopAttachments();
        volumes.freeRecords(self.records);
        if (self.source) |source| source.remove();
        if (self.pending) |pending| if (pending.id) |id| id.free(gpa);
        if (self.deferred) |request| if (request.pending.id) |id| id.free(gpa);
        self.monitor.stop();
        gpa.destroy(self);
    }

    fn ready(_: c_int, _: wl.EventMask, self: *Owner) c_int {
        self.monitor.clearWake();
        self.refreshRecords();
        while (self.monitor.nextResult()) |result| {
            const pending = self.pending orelse continue;
            self.pending = null;
            defer if (pending.id) |id| id.free(gpa);
            if (pending.automatic) |evidence| {
                self.admission.completed(evidence);
                continue;
            }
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
        self.dispatchAutomatic();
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
    owner.suppressManual(object);
    const owned_id = if (id) |rid| try rid.clone(gpa) else null;
    if (owner.pending != null) {
        if (owner.deferManual(.{ .client_id = client.id, .id = owned_id }, object, unmount)) return .{ .ok = .async_pending };
        if (owned_id) |rid| rid.free(gpa);
        return .{ .err = "StorageBusy" };
    }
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
    owner.suppressManual(volumes.text(&request.object));
    if (owner.pending != null) {
        if (!owner.deferManual(.{ .desktop = request }, volumes.text(&request.object), true)) desktop.worker.publishVolumeNotice(refused);
        return;
    }
    if (!owner.monitor.tryUnmount(volumes.text(&request.object))) {
        desktop.worker.publishVolumeNotice(refused);
        return;
    }
    owner.pending = .{ .desktop = request };
}

fn sessionAllowed(server: *Server) bool {
    if (@import("builtin").os.tag != .linux or server.greeter_mode or server.shutting_down or server.locker != null) return false;
    return if (server.session) |session| session.active else false;
}

pub fn configure(server: *Server, enabled: bool) void {
    const allowed = enabled and sessionAllowed(server);
    const owner = server.storage_owner orelse blk: {
        if (!allowed) return;
        const created = Owner.create(server) catch return;
        server.storage_owner = created;
        break :blk created;
    };
    if (owner.deferred != null and !sessionAllowed(server)) {
        if (owner.deferred) |request| {
            owner.deferred = null;
            owner.refuseDeferred(request);
        }
    }
    if (owner.enabled == allowed) return;
    owner.enabled = allowed;
    owner.stopAttachments();
    if (allowed) {
        owner.refreshRecords();
        if (owner.admission.provider != 0) owner.startAttachments();
    }
}
