// Shared by migrated requests and the remaining native protocol handlers.
const c = @import("native_scene");
pub const Client = ?*c.struct_wl_client;
pub const Resource = [*c]c.struct_wl_resource;
const Interface = [*c]const c.struct_wl_interface;
const Destructor = c.wl_resource_destroy_func_t;

pub fn owner(comptime T: type, resource: Resource) ?*T {
    return @ptrCast(@alignCast(c.wl_resource_get_user_data(resource)));
}

pub export fn create_version(client: Client, id: u32, version: u32, interface: Interface, requests: ?*const anyopaque, data: ?*anyopaque, gone: Destructor) Resource {
    const resource = c.wl_resource_create(client, interface, @intCast(version), id);
    if (resource == null) {
        c.wl_client_post_no_memory(client);
        return null;
    }
    c.wl_resource_set_implementation(resource, requests, data, gone);
    return resource;
}

pub export fn create_resource(client: Client, id: u32, interface: Interface, requests: ?*const anyopaque, data: ?*anyopaque, gone: Destructor) Resource {
    return create_version(client, id, 1, interface, requests, data, gone);
}

pub export fn destroy_request(_: Client, resource: Resource) void {
    c.wl_resource_destroy(resource);
}

// Advance before returning the item so the caller may unlink it.
pub fn Iterator(comptime T: type, comptime field: []const u8) type {
    return struct {
        end: *c.struct_wl_list,
        cursor: [*c]c.struct_wl_list,

        pub fn init(list: *c.struct_wl_list) @This() {
            return .{ .end = list, .cursor = list.next };
        }

        pub fn next(self: *@This()) ?*T {
            if (self.cursor == self.end) return null;
            const link: *c.struct_wl_list = self.cursor;
            self.cursor = link.next;
            return @fieldParentPtr(field, link);
        }
    };
}

pub const Surfaces = Iterator(c.struct_surface, "link");
pub const Resources = Iterator(c.struct_wl_resource, "link");

/// A client's bindings of one display: it may have several, or none.
pub const Outputs = struct {
    bindings: Resources,
    client: Client,
    head: *const c.struct_output_head,

    pub fn init(server: *c.struct_server, client: Client, head: *const c.struct_output_head) Outputs {
        return .{ .bindings = .init(&server.output_bindings), .client = client, .head = head };
    }

    pub fn next(self: *Outputs) Resource {
        while (self.bindings.next()) |resource| {
            if (owner(c.struct_output_head, resource) == @as(?*c.struct_output_head, @constCast(self.head)) and c.wl_resource_get_client(resource) == self.client) return resource;
        }
        return null;
    }
};

// Whether this input object belongs to the client behind a mapped surface.
pub fn owns(device: Resource, candidate: ?*const c.struct_surface) bool {
    const target = candidate orelse return false;
    return target.base != null and c.wl_resource_get_client(device) == c.wl_resource_get_client(target.base);
}
