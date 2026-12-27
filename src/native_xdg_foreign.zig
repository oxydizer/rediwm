//! xdg-foreign v1 and v2: a client names one of its windows with a handle, and
//! another client makes a dialog of its own the child of that window. File
//! dialogs of the desktop portal use it. Handles are valid in both versions.
//!
//! An export ends with its object or its window, and every import of it then
//! ends too. Ending an import takes back the parents it gave, unless the
//! window was given a parent again since, even the same one.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Surface = c.struct_surface;
const Listener = c.struct_wl_listener;
const List = c.struct_wl_list;

/// Objects of both versions, on one list, since handles cross versions.
var exports: List = .{};

const Export = struct {
    link: List = .{},
    imports: List = .{},
    window: *Surface,
    window_gone: Listener = .{ .notify = windowGone },
    resource: Resource = null,
    handle: [33]u8 = undefined,

    /// The object stays, without a window, until its client destroys it.
    fn end(self: *Export) void {
        c.wl_list_remove(&self.window_gone.link);
        c.wl_list_remove(&self.link);
        c.wl_resource_set_user_data(self.resource, null);
        var imports = Imports.init(&self.imports);
        while (imports.next()) |import| import.revoke();
        alloc.destroy(self);
    }
    fn windowGone(raw: [*c]Listener, _: ?*anyopaque) callconv(.c) void {
        const listener: *Listener = raw;
        const self: *Export = @fieldParentPtr("window_gone", listener);
        self.end();
    }
};
const Exports = wl.Iterator(Export, "link");

const Import = struct {
    link: List = .{},
    source: *Export,
    resource: Resource = null,
    version: Version,

    fn end(self: *Import) void {
        var windows = wl.Surfaces.init(&self.source.window.server.*.surfaces);
        while (windows.next()) |window| {
            if (window.foreign_parent == @as(?*anyopaque, self)) c.window_parent(null, window.top, null);
        }
        c.wl_list_remove(&self.link);
        c.wl_resource_set_user_data(self.resource, null);
        alloc.destroy(self);
    }
    fn revoke(self: *Import) void {
        const resource = self.resource;
        const version = self.version;
        self.end();
        version.sendDestroyed(resource);
    }
};
const Imports = wl.Iterator(Import, "link");

const Version = enum(u32) {
    v1 = 1,
    v2 = 2,

    fn sendDestroyed(self: Version, resource: Resource) void {
        switch (self) {
            .v1 => c.zxdg_imported_v1_send_destroyed(resource),
            .v2 => c.zxdg_imported_v2_send_destroyed(resource),
        }
    }
};

fn exportGone(resource: Resource) callconv(.c) void {
    if (wl.owner(Export, resource)) |self| self.end();
}
fn importGone(resource: Resource) callconv(.c) void {
    if (wl.owner(Import, resource)) |self| self.end();
}

fn newHandle(name: *[33]u8) bool {
    var random: [16]u8 = undefined;
    if (c.getrandom(&random, random.len, 0) != random.len) return false;
    const hex = std.fmt.bytesToHex(random, .lower);
    name[0..32].* = hex;
    name[32] = 0;
    return true;
}

/// The window behind a wl_surface, or an error on `blamed`.
fn toplevel(blamed: Resource, resource: Resource, code: u32) ?*Surface {
    const surface = wl.owner(Surface, resource).?;
    if (surface.top != null) return surface;
    c.wl_resource_post_error(blamed, code, "the surface is not an xdg_toplevel");
    return null;
}

fn Protocol(comptime version: Version) type {
    const exporter_interface = if (version == .v1) &c.zxdg_exporter_v1_interface else &c.zxdg_exporter_v2_interface;
    const importer_interface = if (version == .v1) &c.zxdg_importer_v1_interface else &c.zxdg_importer_v2_interface;
    const exported_interface = if (version == .v1) &c.zxdg_exported_v1_interface else &c.zxdg_exported_v2_interface;
    const imported_interface = if (version == .v1) &c.zxdg_imported_v1_interface else &c.zxdg_imported_v2_interface;
    // Version 1 defines no error of its own.
    const export_error: u32 = if (version == .v1) 0 else c.ZXDG_EXPORTER_V2_ERROR_INVALID_SURFACE;
    const import_error: u32 = if (version == .v1) 0 else c.ZXDG_IMPORTED_V2_ERROR_INVALID_SURFACE;

    return struct {
        const exported = if (version == .v1)
            c.struct_zxdg_exported_v1_interface{ .destroy = wl.destroy_request }
        else
            c.struct_zxdg_exported_v2_interface{ .destroy = wl.destroy_request };
        const imported = if (version == .v1)
            c.struct_zxdg_imported_v1_interface{ .destroy = wl.destroy_request, .set_parent_of = setParent }
        else
            c.struct_zxdg_imported_v2_interface{ .destroy = wl.destroy_request, .set_parent_of = setParent };
        const exporter = if (version == .v1)
            c.struct_zxdg_exporter_v1_interface{ .destroy = wl.destroy_request, .@"export" = exportWindow }
        else
            c.struct_zxdg_exporter_v2_interface{ .destroy = wl.destroy_request, .export_toplevel = exportWindow };
        const importer = if (version == .v1)
            c.struct_zxdg_importer_v1_interface{ .destroy = wl.destroy_request, .import = importWindow }
        else
            c.struct_zxdg_importer_v2_interface{ .destroy = wl.destroy_request, .import_toplevel = importWindow };

        fn exportWindow(client: Client, manager: Resource, id: u32, surface_resource: Resource) callconv(.c) void {
            const surface = toplevel(manager, surface_resource, export_error) orelse return;
            const self = alloc.create(Export) catch return c.wl_client_post_no_memory(client);
            self.* = .{ .window = surface };
            if (!newHandle(&self.handle)) {
                alloc.destroy(self);
                return c.wl_client_post_no_memory(client);
            }
            self.resource = wl.create_resource(client, id, exported_interface, &exported, self, exportGone);
            if (self.resource == null) return alloc.destroy(self);
            c.wl_list_init(&self.imports);
            c.wl_list_insert(&exports, &self.link);
            c.wl_resource_add_destroy_listener(surface.top, &self.window_gone);
            if (version == .v1) c.zxdg_exported_v1_send_handle(self.resource, &self.handle) else c.zxdg_exported_v2_send_handle(self.resource, &self.handle);
        }

        fn importWindow(client: Client, _: Resource, id: u32, handle: [*c]const u8) callconv(.c) void {
            const resource = wl.create_resource(client, id, imported_interface, &imported, null, importGone);
            if (resource == null) return;
            const source = find(std.mem.span(handle)) orelse return version.sendDestroyed(resource);
            const self = alloc.create(Import) catch return c.wl_client_post_no_memory(client);
            self.* = .{ .source = source, .resource = resource, .version = version };
            c.wl_list_insert(&source.imports, &self.link);
            c.wl_resource_set_user_data(resource, self);
        }

        fn setParent(client: Client, resource: Resource, surface_resource: Resource) callconv(.c) void {
            // Already revoked: the client has not read the event yet.
            const self = wl.owner(Import, resource) orelse return;
            const surface = toplevel(resource, surface_resource, import_error) orelse return;
            // Refuses a cycle with an error on the window, like set_parent.
            const parent = self.source.window;
            c.window_parent(client, surface.top, parent.top);
            if (surface.owner == @as([*c]Surface, parent)) surface.foreign_parent = self;
        }

        fn bindExporter(client: Client, _: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
            _ = wl.create_resource(client, id, exporter_interface, &exporter, null, null);
        }
        fn bindImporter(client: Client, _: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
            _ = wl.create_resource(client, id, importer_interface, &importer, null, null);
        }
        fn init(server: *c.struct_server) bool {
            return c.wl_global_create(server.display, exporter_interface, 1, null, bindExporter) != null and
                c.wl_global_create(server.display, importer_interface, 1, null, bindImporter) != null;
        }
    };
}

fn find(handle: []const u8) ?*Export {
    var all = Exports.init(&exports);
    while (all.next()) |item| if (std.mem.eql(u8, item.handle[0..32], handle)) return item;
    return null;
}

pub export fn init_xdg_foreign(server: *c.struct_server) bool {
    c.wl_list_init(&exports);
    return Protocol(.v1).init(server) and Protocol(.v2).init(server);
}
