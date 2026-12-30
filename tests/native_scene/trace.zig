// Socket-free Wayland resources and proxies for the replay fixtures. Every
// event, request and logged call updates one order-sensitive hash.
const std = @import("std");
const c = @import("native_scene");
const Interface = ?*const c.struct_wl_interface;
const Proxy = ?*c.struct_wl_proxy;
pub const Resource = [*c]c.struct_wl_resource;

pub var hash: u64 = 0;

pub fn mix(tag: []const u8, values: anytype) void {
    var state = std.hash.Wyhash.init(hash);
    state.update(tag);
    inline for (values) |value| {
        const word: i64 = switch (@typeInfo(@TypeOf(value))) {
            .bool => @intFromBool(value),
            .float => @bitCast(@as(f64, value)),
            else => @intCast(value),
        };
        state.update(std.mem.asBytes(&word));
    }
    hash = state.final();
}

/// Counts each call so that a replay can prove it reached everything.
pub fn Log(comptime Call: type) type {
    return struct {
        var calls: std.EnumArray(Call, usize) = .initFill(0);

        pub fn log(call: Call, values: anytype) void {
            calls.getPtr(call).* += 1;
            mix(@tagName(call), values);
        }

        pub fn count(call: Call) usize {
            return calls.get(call);
        }

        pub fn expectComplete() !void {
            for (std.enums.values(Call)) |call| if (calls.get(call) == 0) {
                std.debug.print("never reached: {t}\n", .{call});
                return error.IncompleteSession;
            };
        }
    };
}

pub const wire = Log(enum { event, post_error, serial, global, request, listen, destroy_proxy });
const log = wire.log;

/// How many leading integer arguments of an event or request to record.
pub var event_arguments: *const fn (slot: usize, opcode: u32) usize = none;
// Optional, fixture-only wire receipts for keyboard enter/key/modifier order.
// Capture held key identity synchronously while the enter array is valid.
pub const KeyboardReceipt = struct {
    slot: usize,
    opcode: u32,
    code: u32 = 0,
    state: u32 = 0,
    depressed: u32 = 0,
    alt: bool = false,
    shift: bool = false,
    tab: bool = false,
};
pub var keyboard_receipt: ?*const fn (KeyboardReceipt) void = null;

// DMA-BUF feedback carries arrays rather than integer arguments. Observe
// their copied contents synchronously in the focused fixture only.
pub const DmaFeedbackReceipt = struct {
    slot: usize,
    opcode: u32,
    flags: u32 = 0,
    device: u64 = 0,
    count: usize = 0,
    indices: [32]u16 = @splat(0),
};
pub var dmabuf_feedback_receipt: ?*const fn (DmaFeedbackReceipt) void = null;
pub var request_arguments: *const fn (proxy: usize, opcode: u32) usize = none;
fn none(_: usize, _: u32) usize {
    return 0;
}

pub const Slot = struct {
    resource: c.struct_wl_resource = .{},
    interface: Interface = null,
    requests: ?*const anyopaque = null,
    data: ?*anyopaque = null,
    gone: c.wl_resource_destroy_func_t = null,
    version: c_int = 0,
    listeners: c.struct_wl_list = .{},

    pub fn as(self: *const Slot, comptime Requests: type) *const Requests {
        return @ptrCast(@alignCast(self.requests.?));
    }

    pub fn destroyed(self: *Slot) void {
        if (self.listeners.next == null) return;
        while (c.wl_list_empty(&self.listeners) == 0) {
            const link: *c.struct_wl_list = self.listeners.next;
            const target: *c.struct_wl_listener = @fieldParentPtr("link", link);
            target.notify.?(target, &self.resource);
        }
    }
};
pub var slots: [32]Slot = @splat(.{});
pub const server_slot = slots.len - 1;

fn slotOf(resource: Resource) *Slot {
    const inner: *c.struct_wl_resource = resource;
    return @fieldParentPtr("resource", inner);
}
pub fn number(resource: Resource) usize {
    return (@intFromPtr(slotOf(resource)) - @intFromPtr(&slots)) / @sizeOf(Slot);
}

export fn wl_resource_create(client: ?*c.struct_wl_client, interface: Interface, version: c_int, id: u32) Resource {
    // The server picks an id for objects that it creates itself.
    const slot = &slots[if (id == 0) server_slot else id];
    slot.* = .{ .interface = interface, .version = version };
    slot.resource.client = client;
    return &slot.resource;
}
export fn wl_resource_set_implementation(resource: Resource, requests: ?*const anyopaque, data: ?*anyopaque, gone: c.wl_resource_destroy_func_t) void {
    const slot = slotOf(resource);
    slot.requests = requests;
    slot.data = data;
    slot.gone = gone;
}
export fn wl_resource_get_user_data(resource: Resource) ?*anyopaque {
    return slotOf(resource).data;
}
export fn wl_resource_instance_of(resource: Resource, interface: Interface, requests: ?*const anyopaque) c_int {
    return @intFromBool(slotOf(resource).interface == interface and slotOf(resource).requests == requests);
}
export fn wl_resource_get_version(resource: Resource) c_int {
    return slotOf(resource).version;
}
export fn wl_resource_get_id(resource: Resource) u32 {
    return @intCast(number(resource));
}
export fn wl_resource_get_client(resource: Resource) ?*c.struct_wl_client {
    return resource.*.client;
}
export fn wl_resource_get_link(resource: Resource) [*c]c.struct_wl_list {
    return &resource.*.link;
}
export fn wl_resource_from_link(link: [*c]c.struct_wl_list) Resource {
    const inner: *c.struct_wl_list = link;
    const resource: *c.struct_wl_resource = @fieldParentPtr("link", inner);
    return resource;
}
export fn wl_resource_add_destroy_listener(resource: Resource, target: [*c]c.struct_wl_listener) void {
    const list = &slotOf(resource).listeners;
    if (list.next == null) c.wl_list_init(list);
    c.wl_list_insert(list.prev, &target.*.link);
}
pub export fn wl_resource_destroy(resource: Resource) void {
    if (slotOf(resource).gone) |gone| gone(resource);
    slotOf(resource).* = .{};
}
export fn wl_client_post_no_memory(_: ?*c.struct_wl_client) void {}
export fn wl_resource_post_no_memory(_: Resource) void {}
export fn wl_resource_post_event(resource: Resource, opcode: u32, ...) void {
    log(.event, .{ number(resource), opcode });
    if (keyboard_receipt) |observe_keyboard| if (slotOf(resource).interface == &c.wl_keyboard_interface) {
        var keys = @cVaStart();
        defer @cVaEnd(&keys);
        var receipt: KeyboardReceipt = .{ .slot = number(resource), .opcode = opcode };
        switch (opcode) {
            c.WL_KEYBOARD_ENTER => {
                _ = @cVaArg(&keys, c_uint); // serial
                _ = @cVaArg(&keys, [*c]c.struct_wl_resource); // surface
                const array = @cVaArg(&keys, [*c]const c.struct_wl_array);
                if (array != null and array.*.size != 0) {
                    const held: [*]const u32 = @ptrCast(@alignCast(array.*.data.?));
                    for (held[0 .. array.*.size / @sizeOf(u32)]) |code| {
                        receipt.alt = receipt.alt or code == 56 or code == 100;
                        receipt.shift = receipt.shift or code == 42 or code == 54;
                        receipt.tab = receipt.tab or code == 15;
                    }
                }
            },
            c.WL_KEYBOARD_KEY => {
                _ = @cVaArg(&keys, c_uint); // serial
                _ = @cVaArg(&keys, c_uint); // time
                receipt.code = @cVaArg(&keys, c_uint);
                receipt.state = @cVaArg(&keys, c_uint);
            },
            c.WL_KEYBOARD_MODIFIERS => {
                _ = @cVaArg(&keys, c_uint); // serial
                receipt.depressed = @cVaArg(&keys, c_uint);
            },
            c.WL_KEYBOARD_LEAVE => {},
            else => {},
        }
        if (opcode == c.WL_KEYBOARD_ENTER or opcode == c.WL_KEYBOARD_KEY or opcode == c.WL_KEYBOARD_MODIFIERS or opcode == c.WL_KEYBOARD_LEAVE)
            observe_keyboard(receipt);
    };
    if (comptime @hasDecl(c, "zwp_linux_dmabuf_feedback_v1_interface")) {
        if (dmabuf_feedback_receipt) |observe_feedback| if (slotOf(resource).interface == &c.zwp_linux_dmabuf_feedback_v1_interface) {
            var args = @cVaStart();
            defer @cVaEnd(&args);
            var receipt: DmaFeedbackReceipt = .{ .slot = number(resource), .opcode = opcode };
            switch (opcode) {
                c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS => receipt.flags = @cVaArg(&args, c_uint),
                c.ZWP_LINUX_DMABUF_FEEDBACK_V1_MAIN_DEVICE, c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_TARGET_DEVICE => {
                    const array = @cVaArg(&args, [*c]const c.struct_wl_array);
                    if (array != null and array.*.size == @sizeOf(c.dev_t)) {
                        const bytes: [*]const u8 = @ptrCast(array.*.data.?);
                        receipt.device = @intCast(std.mem.readInt(c.dev_t, bytes[0..@sizeOf(c.dev_t)], @import("builtin").cpu.arch.endian()));
                    }
                },
                c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FORMATS => {
                    const array = @cVaArg(&args, [*c]const c.struct_wl_array);
                    if (array != null and array.*.size != 0) {
                        const bytes: [*]const u8 = @ptrCast(array.*.data.?);
                        receipt.count = array.*.size / @sizeOf(u16);
                        for (0..@min(receipt.count, receipt.indices.len)) |i|
                            receipt.indices[i] = std.mem.readInt(u16, bytes[i * 2 ..][0..2], @import("builtin").cpu.arch.endian());
                    }
                },
                else => {},
            }
            observe_feedback(receipt);
        };
    }
    var arguments = @cVaStart();
    defer @cVaEnd(&arguments);
    for (0..event_arguments(number(resource), opcode)) |_| mix("argument", .{@cVaArg(&arguments, c_int)});
}
export fn wl_resource_post_error(resource: Resource, code: u32, _: [*c]const u8, ...) void {
    log(.post_error, .{ number(resource), code });
}

const Global = struct { interface: Interface, bind: c.wl_global_bind_func_t, data: ?*anyopaque };
var globals: [8]Global = undefined;
var global_count: usize = 0;
export fn wl_global_create(_: ?*c.struct_wl_display, interface: Interface, version: c_int, data: ?*anyopaque, bind: c.wl_global_bind_func_t) ?*c.struct_wl_global {
    log(.global, .{version});
    globals[global_count] = .{ .interface = interface, .bind = bind, .data = data };
    global_count += 1;
    return @ptrCast(&global_count);
}
pub fn dropGlobals() void {
    global_count = 0;
}
pub fn globalData(interface: Interface) ?*anyopaque {
    for (globals[0..global_count]) |global| if (global.interface == interface) return global.data;
    unreachable;
}
pub fn bindGlobal(interface: Interface, client: ?*anyopaque, data: ?*anyopaque, version: u32, id: u32) void {
    for (globals[0..global_count]) |global| {
        if (global.interface == interface) return global.bind.?(@ptrCast(client), data, version, id);
    }
    unreachable;
}

var serial: u32 = 0;
export fn wl_display_next_serial(_: ?*c.struct_wl_display) u32 {
    serial += 1;
    log(.serial, .{serial});
    return serial;
}

/// Parent objects by index. Creating an object of `interfaces[i]` returns proxy i.
pub var interfaces: [16]Interface = @splat(null);
pub var proxies: [64]struct { word: u64 = 0, alive: bool = false, interface: Interface = null, events: ?*const anyopaque = null, data: ?*anyopaque = null } = @splat(.{});
/// Give every created object its own proxy instead of one for each interface.
pub var instances = false;
/// Creating an object of this interface fails.
pub var refused: Interface = null;
/// Sees each request with its arguments, after any new object exists.
pub var observe: ?*const fn (index: usize, opcode: u32, created: ?usize, arguments: [7]usize) void = null;
pub var proxy_version: u32 = 9;

/// The parent side creates an object, or a request does.
pub fn create(interface: Interface) ?usize {
    for (proxies[1..], 1..) |*object, i| if (!object.alive) {
        object.* = .{ .alive = true, .interface = interface };
        return i;
    };
    unreachable;
}
pub fn proxy(comptime T: type, index: usize) *T {
    return @ptrCast(&proxies[index]);
}
pub fn indexOf(object: Proxy) usize {
    return (@intFromPtr(object) - @intFromPtr(&proxies)) / @sizeOf(@TypeOf(proxies[0]));
}
export fn wl_proxy_marshal_flags(object: Proxy, opcode: u32, interface: Interface, version: u32, flags: u32, ...) Proxy {
    log(.request, .{ indexOf(object), opcode, version, flags });
    var arguments = @cVaStart();
    defer @cVaEnd(&arguments);
    for (0..request_arguments(indexOf(object), opcode)) |_| mix("argument", .{@cVaArg(&arguments, c_int)});
    if (instances) {
        const created = if (interface == null or interface == refused) null else create(interface);
        // Words past the last argument are arbitrary. The observer knows the count.
        var words: [7]usize = undefined;
        for (&words) |*word| word.* = @cVaArg(&arguments, usize);
        if (observe) |see| see(indexOf(object), opcode, created, words);
        if (flags & c.WL_MARSHAL_FLAG_DESTROY != 0) proxies[indexOf(object)].alive = false;
        return if (created) |i| @ptrCast(&proxies[i]) else null;
    }
    if (flags & c.WL_MARSHAL_FLAG_DESTROY != 0) proxies[indexOf(object)].alive = false;
    if (interface) |wanted| for (interfaces, 0..) |known, i| if (known == wanted) {
        proxies[i].alive = true;
        return @ptrCast(&proxies[i]);
    };
    return null;
}
export fn wl_proxy_add_listener(object: Proxy, events: ?*const anyopaque, data: ?*anyopaque) c_int {
    log(.listen, .{indexOf(object)});
    proxies[indexOf(object)].events = events;
    proxies[indexOf(object)].data = data;
    return 0;
}
export fn wl_proxy_destroy(object: Proxy) void {
    log(.destroy_proxy, .{indexOf(object)});
    proxies[indexOf(object)].alive = false;
}
export fn wl_proxy_get_version(_: Proxy) u32 {
    return proxy_version;
}
pub fn listener(comptime T: type, index: usize) *const T {
    return @ptrCast(@alignCast(proxies[index].events.?));
}

pub fn reset() void {
    hash = 0;
    serial = 0;
    global_count = 0;
    slots = @splat(.{});
    proxies = @splat(.{});
}
