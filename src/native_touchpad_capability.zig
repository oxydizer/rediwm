//! Read-only Wayland marker for the optional physical ABI1 client path. Its
//! only request destroys that client's marker resource. No input authority.
const wl = @import("wayland").server.wl;
const Resource = @import("wayland").server.rediwm.TouchpadMomentumV1;
const c = @import("native_scene");

pub const Global = wl.Global;
// Static inert context: already bound resources may outlive global removal.
var context: u8 = 0;

pub fn create(display: ?*c.struct_wl_display) !*Global {
    const server: *wl.Server = @ptrCast(display orelse return error.NoDisplay);
    return wl.Global.create(server, Resource, 1, *u8, &context, bind);
}

fn bind(client: *wl.Client, ctx: *u8, version: u32, id: u32) void {
    const resource = Resource.create(client, version, id) catch {
        client.postNoMemory();
        return;
    };
    resource.setHandler(*u8, request, null, ctx);
}

fn request(resource: *Resource, _: Resource.Request, _: *u8) void {
    resource.destroy();
}
