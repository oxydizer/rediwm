//! The private file-transfer global is visible only on a connection created
//! by the compositor for a managed endpoint.
const std = @import("std");
const c = @import("c");
const wl = @import("wayland").server.wl;
const rediwm = @import("wayland").server.rediwm;
const gpa = @import("../main.zig").gpa;

const ManagerResource = rediwm.FileTransferManagerV1;
const Prepared = rediwm.FileTransferPreparedV1;

pub const interface_name = "rediwm_file_transfer_manager_v1";

pub const Manager = struct {
    display: *wl.Server,
    global: *wl.Global,
    endpoint: ?*wl.Client = null,
    endpoint_destroy: wl.Listener(*wl.Client) = .init(endpointDestroyed),
    binding: ?*ManagerResource = null,
    preparation: ?*Prepared = null,

    pub fn create(display: *wl.Server) !*Manager {
        const self = try gpa.create(Manager);
        errdefer gpa.destroy(self);
        self.* = .{
            .display = display,
            .global = try wl.Global.create(display, ManagerResource, 1, *Manager, self, bind),
        };
        return self;
    }

    pub fn destroy(self: *Manager) void {
        self.global.destroy();
        if (self.endpoint) |client| client.destroy();
        gpa.destroy(self);
    }

    pub fn visible(self: *const Manager, client: *const wl.Client) bool {
        return self.endpoint == client;
    }

    /// The caller owns the returned CLOEXEC peer and may pass it only to the
    /// managed Files process. No public socket or Wayland request calls this.
    pub fn openEndpoint(self: *Manager) !std.posix.fd_t {
        if (self.endpoint != null) return error.EndpointBusy;
        var sockets: [2]c_int = undefined;
        if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &sockets) != 0)
            return error.SocketFailed;
        const client = wl.Client.create(self.display, sockets[0]) orelse {
            _ = c.close(sockets[0]);
            _ = c.close(sockets[1]);
            return error.ClientCreateFailed;
        };
        self.endpoint = client;
        client.addDestroyListener(&self.endpoint_destroy);
        return sockets[1];
    }

    fn endpointDestroyed(listener: *wl.Listener(*wl.Client), _: *wl.Client) void {
        const self: *Manager = @fieldParentPtr("endpoint_destroy", listener);
        listener.link.remove();
        self.endpoint = null;
    }

    fn bind(client: *wl.Client, self: *Manager, version: u32, id: u32) void {
        if (!self.visible(client) or self.binding != null) {
            client.postImplementationError("File transfer endpoint unavailable");
            return;
        }
        const resource = ManagerResource.create(client, version, id) catch {
            client.postNoMemory();
            return;
        };
        self.binding = resource;
        resource.setHandler(*Manager, request, bindingDestroyed, self);
    }

    fn bindingDestroyed(_: *ManagerResource, self: *Manager) void {
        self.binding = null;
    }

    fn request(resource: *ManagerResource, message: ManagerResource.Request, self: *Manager) void {
        const client = resource.getClient();
        if (!self.visible(client)) {
            client.postImplementationError("File transfer endpoint revoked");
            return;
        }
        switch (message) {
            .destroy => resource.destroy(),
            .prepare => |args| {
                if (self.preparation != null) {
                    client.postImplementationError("File transfer preparation limit reached");
                    return;
                }
                const preparation = Prepared.create(client, resource.getVersion(), args.id) catch {
                    client.postNoMemory();
                    return;
                };
                self.preparation = preparation;
                preparation.setHandler(*Manager, preparationRequest, preparationDestroyed, self);
                // The service has no approved channel for original evidence.
                preparation.sendRejected();
            },
            .get_receiver => client.postImplementationError("File transfer receiver unavailable"),
        }
    }

    fn preparationRequest(resource: *Prepared, message: Prepared.Request, _: *Manager) void {
        switch (message) {
            .destroy => resource.destroy(),
        }
    }

    fn preparationDestroyed(_: *Prepared, self: *Manager) void {
        self.preparation = null;
    }
};
