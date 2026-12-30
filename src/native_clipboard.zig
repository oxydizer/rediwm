// Client data travels directly through the recipient's descriptor.
const std = @import("std");
const alloc = std.heap.c_allocator;
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Client = wl.Client;
const R = wl.Resource;
const Clip = c.struct_clipboard;
const Source = c.struct_data_source;
const Mime = [*c]const u8;
extern fn close(c_int) c_int;

// The X selection bridge also supplies borrowed arrays in this layout.
fn types(source: *Source) []const [*c]u8 {
    if (source.types.size == 0) return &.{};
    const data: [*][*c]u8 = @ptrCast(@alignCast(source.types.data.?));
    return data[0 .. source.types.size / @sizeOf([*c]u8)];
}
export fn source_advertised(source: *Source, mime: Mime) bool {
    for (types(source)) |item| if (c.strcmp(item, mime) == 0) return true;
    return false;
}
export fn source_send(source: ?*Source, mime: Mime, fd: i32) void {
    if (source) |s| {
        if (source_advertised(s, mime)) {
            if (s.send_local) |send_local| return send_local(s, mime, fd);
            if (s.receive) |forward| return forward(s, fd);
            if (s.control) c.ext_data_control_source_v1_send_send(s.resource, mime, fd) else if (s.clipboard.*.primary) c.zwp_primary_selection_source_v1_send_send(s.resource, mime, fd) else c.wl_data_source_send_send(s.resource, mime, fd);
        }
    }
    _ = close(fd);
}
fn receive(client: Client, offer: R, mime: Mime, fd: i32) callconv(.c) void {
    const clip = wl.owner(Clip, offer);
    source_send(if (clip != null and clip.?.focus == client) clip.?.source else null, mime, fd);
}
fn accept(_: Client, _: R, _: u32, _: Mime) callconv(.c) void {}
fn finish(_: Client, r: R) callconv(.c) void {
    c.wl_resource_post_error(r, c.WL_DATA_OFFER_ERROR_INVALID_FINISH, "cannot finish a selection");
}
fn offerActions(_: Client, r: R, _: u32, _: u32) callconv(.c) void {
    c.wl_resource_post_error(r, c.WL_DATA_OFFER_ERROR_INVALID_OFFER, "selection has no drag actions");
}
fn unlink(r: R) callconv(.c) void {
    c.wl_list_remove(c.wl_resource_get_link(r));
}

export fn source_offer(source: *Source, device: R, requests: ?*const anyopaque, owner: ?*anyopaque, gone: c.wl_resource_destroy_func_t) R {
    const primary = source.clipboard.*.primary;
    const interface = if (primary) &c.zwp_primary_selection_offer_v1_interface else &c.wl_data_offer_interface;
    const offer = wl.create_version(c.wl_resource_get_client(device), 0, @intCast(c.wl_resource_get_version(device)), interface, requests, owner, gone);
    if (offer == null) return null;
    if (primary) c.zwp_primary_selection_device_v1_send_data_offer(device, offer) else c.wl_data_device_send_data_offer(device, offer);
    for (types(source)) |mime| {
        if (primary) c.zwp_primary_selection_offer_v1_send_offer(offer, mime) else c.wl_data_offer_send_offer(offer, mime);
    }
    return offer;
}
const offers = c.struct_wl_data_offer_interface{ .accept = accept, .receive = receive, .destroy = wl.destroy_request, .finish = finish, .set_actions = offerActions };
const primary_offers = c.struct_zwp_primary_selection_offer_v1_interface{ .receive = receive, .destroy = wl.destroy_request };
fn send(clip: *Clip, device: R) void {
    if (c.wl_resource_get_client(device) != clip.focus) return;
    var offer: R = null;
    if (clip.source != null) {
        offer = source_offer(clip.source, device, if (clip.primary) @ptrCast(&primary_offers) else @ptrCast(&offers), clip, unlink);
        if (offer == null) return;
        c.wl_list_insert(&clip.offers, c.wl_resource_get_link(offer));
    }
    if (clip.primary) c.zwp_primary_selection_device_v1_send_selection(device, offer) else c.wl_data_device_send_selection(device, offer);
}
const Resources = struct {
    end: *c.struct_wl_list,
    link: [*c]c.struct_wl_list,
    fn init(list: *c.struct_wl_list) Resources {
        return .{ .end = list, .link = list.next };
    }
    fn next(self: *Resources) ?*c.struct_wl_resource {
        if (self.link == self.end) return null;
        const resource = c.wl_resource_from_link(self.link);
        self.link = self.link.*.next;
        return resource;
    }
};
fn publish(clip: *Clip) void {
    // Retained offers cannot regain authority on focus recovery or replacement.
    var old = Resources.init(&clip.offers);
    while (old.next()) |offer| {
        unlink(offer);
        c.wl_list_init(c.wl_resource_get_link(offer));
        c.wl_resource_set_user_data(offer, null);
    }
    var devices = Resources.init(&clip.devices);
    while (devices.next()) |device| send(clip, device);
}
export fn clipboard_focus(seat: *c.struct_seat, client: Client) void {
    if (client == seat.clipboard.focus) return;
    seat.selection_enter_serial = 0;
    var devices = Resources.init(&seat.primary.devices);
    while (devices.next()) |device| {
        if (c.wl_resource_get_client(device) == seat.primary.focus) c.zwp_primary_selection_device_v1_send_selection(device, null);
    }
    seat.clipboard.focus = client;
    seat.primary.focus = client;
    seat.primary.owner_serial = 0;
    if (seat.clipboard.focus_changed) |notify| notify(&seat.clipboard);
    if (seat.primary.focus_changed) |notify| notify(&seat.primary);
    publish(&seat.clipboard);
    publish(&seat.primary);
}
fn changed(clip: *Clip) void {
    if (!clip.primary) clip.seat.*.selection_enter_serial = 0;
    clip.revision +%= 1;
    if (clip.changed) |notify| notify(clip);
    publish(clip);
    controlPublish(clip);
}
fn sourceGone(r: R) callconv(.c) void {
    const source = wl.owner(Source, r).?;
    const clip: *Clip = source.clipboard;
    if (!clip.primary and !source.control) c.drag_source_gone(source);
    if (clip.source == source) {
        clip.source = null;
        changed(clip);
    }
    for (types(source)) |mime| c.free(mime);
    c.wl_array_release(&source.types);
    alloc.destroy(source);
}
fn addType(client: Client, r: R, mime: Mime) callconv(.c) void {
    const source = wl.owner(Source, r).?;
    if (source.used or source_advertised(source, mime)) return;
    const copy = c.strdup(mime);
    if (copy == null) return c.wl_client_post_no_memory(client);
    const slot = c.wl_array_add(&source.types, @sizeOf([*c]u8)) orelse {
        c.free(copy);
        return c.wl_client_post_no_memory(client);
    };
    const ptr: *[*c]u8 = @ptrCast(@alignCast(slot));
    ptr.* = copy;
}
fn actions(_: Client, r: R, mask: u32) callconv(.c) void {
    const source = wl.owner(Source, r).?;
    const supported: u32 = c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY | c.WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE | c.WL_DATA_DEVICE_MANAGER_DND_ACTION_ASK;
    if (mask & ~supported != 0) return c.wl_resource_post_error(r, c.WL_DATA_SOURCE_ERROR_INVALID_ACTION_MASK, "unknown drag action");
    if (source.used or source.actions_set) return c.wl_resource_post_error(r, c.WL_DATA_SOURCE_ERROR_INVALID_SOURCE, "source already configured");
    source.actions_set = true;
    source.actions = mask;
}
const sources = c.struct_wl_data_source_interface{ .offer = addType, .destroy = wl.destroy_request, .set_actions = actions };
const primary_sources = c.struct_zwp_primary_selection_source_v1_interface{ .offer = addType, .destroy = wl.destroy_request };
fn createSource(client: Client, manager: R, id: u32) callconv(.c) void {
    const source = alloc.create(Source) catch return c.wl_client_post_no_memory(client);
    const clip = wl.owner(Clip, manager).?;
    source.* = .{ .clipboard = clip, .actions = c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY };
    c.wl_array_init(&source.types);
    const interface = if (clip.primary) &c.zwp_primary_selection_source_v1_interface else &c.wl_data_source_interface;
    source.resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), interface, if (clip.primary) @ptrCast(&primary_sources) else @ptrCast(&sources), source, sourceGone);
    if (source.resource == null) alloc.destroy(source);
}
fn cancel(source: *Source) void {
    if (source.control) c.ext_data_control_source_v1_send_cancelled(source.resource) else if (source.clipboard.*.primary) c.zwp_primary_selection_source_v1_send_cancelled(source.resource) else c.wl_data_source_send_cancelled(source.resource);
}
export fn clipboard_replace(clip: *Clip, source: [*c]Source) void {
    const old: ?*Source = clip.source;
    if (old) |previous| if (previous.resource != null) cancel(previous);
    clip.source = source;
    changed(clip);
    if (old != source) if (old) |previous| if (previous.retire_local) |retire| retire(previous);
}
fn select(client: Client, device: R, r: R, serial: u32) callconv(.c) void {
    const clip = wl.owner(Clip, device).?;
    const source = if (r != null) wl.owner(Source, r) else null;
    if (source) |s| {
        // GTK can repeat the same source after announcing SAVE_TARGETS.
        if (clip.source == s) return;
        // GTK clients can reassert an already-cancelled ordinary selection.
        // It is inert: never replace the current owner, send another cancel,
        // or consume a new input serial. Drag and control sources stay strict.
        if (!clip.primary and s.ordinary_selection_used) return;
        if (clip.primary and s.used) return cancel(s);
        if (s.used or s.actions_set) return c.wl_resource_post_error(r, c.WL_DATA_SOURCE_ERROR_INVALID_SOURCE, "selection source already used");
        s.used = true;
        s.ordinary_selection_used = !clip.primary;
    }
    // Only a live primary owner may reuse its serial within a focus interval.
    const replace = clip.primary and clip.source != null and clip.source.*.resource != null and serial != 0 and serial == clip.owner_serial and c.wl_resource_get_client(clip.source.*.resource) == client;
    const authorized = client == clip.focus and (replace or
        c.seat_take_serial(clip.seat, client, serial, if (clip.primary) c.PRIMARY_SELECTION else c.INPUT_ACTION) or
        (!clip.primary and source != null and c.seat_take_selection_enter(clip.seat, client, serial)));
    if (!authorized) {
        if (source) |s| cancel(s);
        return;
    }
    clip.owner_serial = serial;
    clipboard_replace(clip, source);
}
fn deviceGone(device: R) callconv(.c) void {
    const clip = wl.owner(Clip, device).?;
    if (!clip.primary) c.drag_device_gone(clip, device);
    unlink(device);
}
const devices_table = c.struct_wl_data_device_interface{ .start_drag = c.start_drag, .set_selection = select, .release = wl.destroy_request };
const primary_devices = c.struct_zwp_primary_selection_device_v1_interface{ .set_selection = select, .destroy = wl.destroy_request };
fn getDevice(client: Client, manager: R, id: u32, _: R) callconv(.c) void {
    const clip = wl.owner(Clip, manager).?;
    const interface = if (clip.primary) &c.zwp_primary_selection_device_v1_interface else &c.wl_data_device_interface;
    const device = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), interface, if (clip.primary) @ptrCast(&primary_devices) else @ptrCast(&devices_table), clip, deviceGone);
    if (device == null) return;
    c.wl_list_insert(&clip.devices, c.wl_resource_get_link(device));
    send(clip, device);
}
const managers = c.struct_wl_data_device_manager_interface{ .create_data_source = createSource, .get_data_device = getDevice };
const primary_managers = c.struct_zwp_primary_selection_device_manager_v1_interface{ .create_source = createSource, .get_device = getDevice, .destroy = wl.destroy_request };
fn bind(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const clip: *Clip = @ptrCast(@alignCast(data.?));
    if (clip.primary) {
        _ = wl.create_version(client, id, version, &c.zwp_primary_selection_device_manager_v1_interface, &primary_managers, data, null);
    } else {
        _ = wl.create_version(client, id, version, &c.wl_data_device_manager_interface, &managers, data, null);
    }
}
export fn clipboard_init(seat: *c.struct_seat, display: ?*c.struct_wl_display) bool {
    for ([_]*Clip{ &seat.clipboard, &seat.primary }) |clip| {
        clip.seat = seat;
        clip.primary = clip == &seat.primary;
        c.wl_list_init(&clip.devices);
        c.wl_list_init(&clip.offers);
        c.wl_list_init(&clip.control_devices);
        c.wl_list_init(&clip.control_offers);
    }
    if (seat.server != null) seat.server.*.clipboard_access_changed = controlRefresh;
    return c.wl_global_create(display, &c.wl_data_device_manager_interface, 3, &seat.clipboard, bind) != null and c.wl_global_create(display, &c.zwp_primary_selection_device_manager_v1_interface, 1, &seat.primary, bind) != null and c.wl_global_create(display, &c.ext_data_control_manager_v1_interface, 1, seat, controlBind) != null;
}

// Privileged data-control peers share the ordinary selection sources but not
// their focus-scoped offers. A retained control offer loses authority on any
// replacement or protected-seat transition, including one followed by unlock.
const Seat = c.struct_seat;
const ControlOffer = struct {
    clip: ?*Clip,
    device: R,
};
fn controlAccess(seat: *Seat) bool {
    const server: *Server = seat.server orelse return false;
    return seat.active and server.locker == null and !server.capture_suspended and server.publish != null;
}
fn controlAllowed(client: Client) bool {
    return @import("native_security.zig").allowsGlobal(client, "ext_data_control_manager_v1");
}
fn controlReceive(client: Client, resource: R, mime: Mime, fd: i32) callconv(.c) void {
    const offer = wl.owner(ControlOffer, resource).?;
    const clip = offer.clip orelse return source_send(null, mime, fd);
    if (!controlAccess(clip.seat) or !controlAllowed(client)) return source_send(null, mime, fd);
    source_send(clip.source, mime, fd);
}
fn controlOfferGone(resource: R) callconv(.c) void {
    const offer = wl.owner(ControlOffer, resource).?;
    unlink(resource);
    alloc.destroy(offer);
}
const control_offers = c.struct_ext_data_control_offer_v1_interface{ .receive = controlReceive, .destroy = wl.destroy_request };
fn controlInvalidate(resource: R) void {
    const offer = wl.owner(ControlOffer, resource).?;
    unlink(resource);
    c.wl_list_init(c.wl_resource_get_link(resource));
    offer.clip = null;
    offer.device = null;
}
fn controlSend(clip: *Clip, device: R) void {
    const client = c.wl_resource_get_client(device);
    var offer: R = null;
    if (controlAccess(clip.seat) and controlAllowed(client)) if (clip.source) |source| {
        const state = alloc.create(ControlOffer) catch return c.wl_client_post_no_memory(client);
        state.* = .{ .clip = clip, .device = device };
        offer = wl.create_resource(client, 0, &c.ext_data_control_offer_v1_interface, &control_offers, state, controlOfferGone);
        if (offer == null) {
            alloc.destroy(state);
            return;
        }
        c.wl_list_insert(&clip.control_offers, c.wl_resource_get_link(offer));
        c.ext_data_control_device_v1_send_data_offer(device, offer);
        for (types(source)) |mime| c.ext_data_control_offer_v1_send_offer(offer, mime);
    };
    if (clip.primary) c.ext_data_control_device_v1_send_primary_selection(device, offer) else c.ext_data_control_device_v1_send_selection(device, offer);
}
fn controlPublish(clip: *Clip) void {
    var old = Resources.init(&clip.control_offers);
    while (old.next()) |offer| controlInvalidate(offer);
    var devices = Resources.init(&clip.seat.*.clipboard.control_devices);
    while (devices.next()) |device| controlSend(clip, device);
}
fn controlRefresh(seat_ptr: [*c]Seat) callconv(.c) void {
    const seat: *Seat = seat_ptr;
    const current = controlAccess(seat);
    if (!current) seat.selection_enter_serial = 0;
    if (seat.clipboard.control_available == current) return;
    seat.clipboard.control_available = current;
    controlPublish(&seat.clipboard);
    controlPublish(&seat.primary);
}
fn controlAddType(client: Client, resource: R, mime: Mime) callconv(.c) void {
    if (wl.owner(Source, resource).?.used) return c.wl_resource_post_error(resource, c.EXT_DATA_CONTROL_SOURCE_V1_ERROR_INVALID_OFFER, "source already used");
    addType(client, resource, mime);
}
const control_sources = c.struct_ext_data_control_source_v1_interface{ .offer = controlAddType, .destroy = wl.destroy_request };
fn controlCreateSource(client: Client, manager: R, id: u32) callconv(.c) void {
    const seat = wl.owner(Seat, manager).?;
    const source = alloc.create(Source) catch return c.wl_client_post_no_memory(client);
    source.* = .{ .clipboard = &seat.clipboard, .control = true };
    c.wl_array_init(&source.types);
    source.resource = wl.create_resource(client, id, &c.ext_data_control_source_v1_interface, &control_sources, source, sourceGone);
    if (source.resource == null) alloc.destroy(source);
}
fn controlSelect(client: Client, device: R, resource: R, primary: bool) void {
    const seat = wl.owner(Seat, device).?;
    const clip = if (primary) &seat.primary else &seat.clipboard;
    const source = if (resource != null) wl.owner(Source, resource) else null;
    if (source) |s| {
        if (s.used) return c.wl_resource_post_error(device, c.EXT_DATA_CONTROL_DEVICE_V1_ERROR_USED_SOURCE, "source already used");
        s.used = true;
        s.clipboard = clip;
    }
    if (!controlAccess(seat) or !controlAllowed(client)) {
        if (source) |s| cancel(s);
        return;
    }
    // No input serial belongs to a privileged asynchronous selection.
    clip.owner_serial = 0;
    clipboard_replace(clip, source);
}
fn controlSelectClipboard(client: Client, device: R, source: R) callconv(.c) void {
    controlSelect(client, device, source, false);
}
fn controlSelectPrimary(client: Client, device: R, source: R) callconv(.c) void {
    controlSelect(client, device, source, true);
}
fn controlDeviceGone(device: R) callconv(.c) void {
    const seat = wl.owner(Seat, device).?;
    for ([_]*Clip{ &seat.clipboard, &seat.primary }) |clip| {
        var offers_iter = Resources.init(&clip.control_offers);
        while (offers_iter.next()) |offer| {
            if (wl.owner(ControlOffer, offer).?.device == device) controlInvalidate(offer);
        }
    }
    unlink(device);
}
const control_devices = c.struct_ext_data_control_device_v1_interface{
    .set_selection = controlSelectClipboard,
    .set_primary_selection = controlSelectPrimary,
    .destroy = wl.destroy_request,
};
fn controlGetDevice(client: Client, manager: R, id: u32, resource: R) callconv(.c) void {
    const seat = wl.owner(Seat, manager).?;
    if (wl.owner(Seat, resource) != seat) return c.wl_resource_post_error(manager, 0, "foreign seat");
    controlRefresh(seat);
    const device = wl.create_resource(client, id, &c.ext_data_control_device_v1_interface, &control_devices, seat, controlDeviceGone);
    if (device == null) return;
    c.wl_list_insert(&seat.clipboard.control_devices, c.wl_resource_get_link(device));
    controlSend(&seat.clipboard, device);
    controlSend(&seat.primary, device);
}
const control_managers = c.struct_ext_data_control_manager_v1_interface{
    .create_data_source = controlCreateSource,
    .get_data_device = controlGetDevice,
    .destroy = wl.destroy_request,
};
fn controlBind(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = wl.create_version(client, id, version, &c.ext_data_control_manager_v1_interface, &control_managers, data, null);
}

const Server = c.struct_server;
var file_mimes = [_][*:0]const u8{ "text/uri-list", "x-special/gnome-copied-files" };
const FileSelection = struct {
    source: Source,
    uris: []u8,
    gnome: []u8,

    fn from(source: [*c]Source) *FileSelection {
        return @fieldParentPtr("source", @as(*Source, @ptrCast(source)));
    }

    fn send(source: [*c]Source, mime: Mime, fd: c_int) callconv(.c) void {
        const self = from(source);
        const bytes = if (c.strcmp(mime, file_mimes[0]) == 0) self.uris else self.gnome;
        deliverLocal(source, bytes, fd);
    }

    fn retire(source: [*c]Source) callconv(.c) void {
        const self = from(source);
        alloc.free(self.uris);
        alloc.free(self.gnome);
        alloc.destroy(self);
    }

    fn create(clip: *Clip, uris: []const u8, cut: bool) !*FileSelection {
        const instance = try alloc.create(FileSelection);
        errdefer alloc.destroy(instance);
        const owned = try alloc.dupe(u8, uris);
        errdefer alloc.free(owned);
        const gnome = try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ if (cut) "cut" else "copy", uris });
        instance.* = .{
            .source = .{
                .clipboard = clip,
                .types = .{ .size = @sizeOf(@TypeOf(file_mimes)), .data = &file_mimes },
                .send_local = FileSelection.send,
                .retire_local = retire,
                .used = true,
            },
            .uris = owned,
            .gnome = gnome,
        };
        return instance;
    }
};

fn deliverLocal(source: [*c]Source, bytes: []const u8, fd: c_int) void {
    const server: *Server = source.*.clipboard.*.seat.*.server;
    // Refuse to disclose internal selection contents during lock or teardown.
    if (server.locker == null) if (server.desktop_input) |host| {
        if (host.*.clipboard_send) |deliver| return deliver(host.*.context, bytes.ptr, bytes.len, fd);
    };
    _ = close(fd);
}

const formats = @import("clipboard_formats.zig");
var text_mimes: [formats.text_mime_types.len][*:0]const u8 = blk: {
    var names: [formats.text_mime_types.len][*:0]const u8 = undefined;
    for (formats.text_mime_types, 0..) |name, index| names[index] = name.ptr;
    break :blk names;
};

fn ByteSelection(comptime mimes: anytype) type {
    return struct {
        const Selection = @This();
        source: Source,
        bytes: []u8,

        fn from(source: [*c]Source) *Selection {
            return @fieldParentPtr("source", @as(*Source, @ptrCast(source)));
        }

        fn send(source: [*c]Source, _: Mime, fd: c_int) callconv(.c) void {
            deliverLocal(source, from(source).bytes, fd);
        }

        fn retire(source: [*c]Source) callconv(.c) void {
            const self = from(source);
            alloc.free(self.bytes);
            alloc.destroy(self);
        }

        fn create(clip: *Clip, bytes: []const u8) !*Selection {
            const instance = try alloc.create(Selection);
            errdefer alloc.destroy(instance);
            instance.* = .{
                .source = .{
                    .clipboard = clip,
                    .types = .{ .size = @sizeOf(@TypeOf(mimes.*)), .data = mimes },
                    .send_local = Selection.send,
                    .retire_local = retire,
                    .used = true,
                },
                .bytes = try alloc.dupe(u8, bytes),
            };
            return instance;
        }
    };
}

var png_mimes = [_][*:0]const u8{"image/png"};
const TextSelection = ByteSelection(&text_mimes);
const ImageSelection = ByteSelection(&png_mimes);

fn ownFiles(source: *const Source) bool {
    return source.send_local == FileSelection.send;
}

export fn desktop_clipboard_files(server_ptr: ?*anyopaque, bytes: [*c]const u8, len: usize, cut: bool) bool {
    const server: *Server = @ptrCast(@alignCast(server_ptr orelse return false));
    if (server.locker != null or server.seat == null or server.desktop_input == null or !server.desktop_selected) return false;
    const host = server.desktop_input;
    if (len == 0 or len > host.*.clipboard_limit -| 5 or host.*.clipboard_send == null or bytes == null) return false;
    const instance = FileSelection.create(&server.seat.*.clipboard, bytes[0..len], cut) catch return false;
    clipboard_replace(&server.seat.*.clipboard, &instance.source);
    return true;
}

export fn desktop_clipboard_paste_files(server_ptr: ?*anyopaque) c_int {
    const server: *Server = @ptrCast(@alignCast(server_ptr orelse return -1));
    if (server.locker != null or server.seat == null or !server.desktop_selected) return -1;
    const source: *Source = server.seat.*.clipboard.source orelse return -2;
    if (ownFiles(source)) return -2;
    const mime = if (source_advertised(source, file_mimes[1])) file_mimes[1] else if (source_advertised(source, file_mimes[0])) file_mimes[0] else return -1;
    return receivePipe(source, mime);
}

fn receivePipe(source: *Source, mime: Mime) c_int {
    var pipes: [2]c_int = undefined;
    if (std.c.pipe2(&pipes, .{ .CLOEXEC = true }) < 0) return -1;
    source_send(source, mime, pipes[1]);
    return pipes[0];
}

export fn desktop_clipboard_text_access(server_ptr: ?*anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(server_ptr orelse return false));
    if (server.locker != null or server.seat == null or !server.seat.*.desktop_focus or !server.seat.*.active) return false;
    if (server.desktop_selected) return true;
    // Start can own the internal keyboard focus over a selected client.
    // The compositor host alone determines whether its menu is open.
    const host: *const c.struct_desktop_host = server.desktop_input orelse return false;
    return if (host.menu_open) |open| open(host.context) else false;
}

export fn desktop_clipboard_text(server_ptr: ?*anyopaque, bytes: [*c]const u8, len: usize) bool {
    if (!desktop_clipboard_text_access(server_ptr)) return false;
    const server: *Server = @ptrCast(@alignCast(server_ptr.?));
    const host = server.desktop_input;
    if (host == null or host.*.clipboard_send == null or bytes == null or len == 0 or
        len > @min(host.*.clipboard_limit, formats.max_text_bytes)) return false;
    if (!std.unicode.utf8ValidateSlice(bytes[0..len])) return false;
    const instance = TextSelection.create(&server.seat.*.clipboard, bytes[0..len]) catch return false;
    clipboard_replace(&server.seat.*.clipboard, &instance.source);
    return true;
}

const grants = @import("capture/clipboard_grant.zig");

fn captureClipboardActive(server: *Server) bool {
    const seat = server.seat orelse return false;
    const host = server.desktop_input orelse return false;
    return seat.*.active and server.locker == null and !server.capture_suspended and server.publish != null and host.*.clipboard_send != null;
}

fn currentGrant(server: *Server) grants.Grant {
    const seat = server.seat orelse unreachable;
    return .{ .capture_epoch = server.capture_epoch, .selection_revision = seat.*.clipboard.revision, .sequence = server.capture_clipboard_sequence };
}

/// Only trusted native shell code can issue a capture grant. It is not a
/// Wayland protocol request or a general clipboard write endpoint.
export fn desktop_clipboard_capture_grant(server_ptr: ?*anyopaque, output: ?*c.struct_capture_clipboard_grant) bool {
    const server: *Server = @ptrCast(@alignCast(server_ptr orelse return false));
    const grant = output orelse return false;
    if (!captureClipboardActive(server)) return false;
    server.capture_clipboard_sequence = grants.nextSequence(server.capture_clipboard_sequence);
    const current = currentGrant(server);
    grant.* = .{ .capture_epoch = current.capture_epoch, .selection_revision = current.selection_revision, .sequence = current.sequence };
    return true;
}

export fn desktop_clipboard_capture_png(server_ptr: ?*anyopaque, approved: ?*const c.struct_capture_clipboard_grant, bytes: [*c]const u8, len: usize) bool {
    const server: *Server = @ptrCast(@alignCast(server_ptr orelse return false));
    const grant = approved orelse return false;
    if (bytes == null or len > grants.max_image_bytes or !captureClipboardActive(server)) return false;
    const expected: grants.Grant = .{ .capture_epoch = grant.capture_epoch, .selection_revision = grant.selection_revision, .sequence = grant.sequence };
    if (!expected.matches(currentGrant(server), true) or !grants.boundedPng(bytes[0..len])) return false;
    const seat = server.seat orelse return false;
    const instance = ImageSelection.create(&seat.*.clipboard, bytes[0..len]) catch return false;
    clipboard_replace(&seat.*.clipboard, &instance.source);
    return true;
}

export fn desktop_clipboard_paste_text(server_ptr: ?*anyopaque) c_int {
    if (!desktop_clipboard_text_access(server_ptr)) return -1;
    const server: *Server = @ptrCast(@alignCast(server_ptr.?));
    const source: *Source = server.seat.*.clipboard.source orelse return -1;
    for (text_mimes) |mime| if (source_advertised(source, mime)) return receivePipe(source, mime);
    return -1;
}

export fn desktop_clipboard_clear_owned(server_ptr: ?*anyopaque) void {
    const server: *Server = @ptrCast(@alignCast(server_ptr orelse return));
    if (server.seat) |seat| {
        const source: *Source = seat.*.clipboard.source orelse return;
        if (source.retire_local != null) clipboard_replace(&seat.*.clipboard, null);
    }
}
