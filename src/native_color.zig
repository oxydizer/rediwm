// Named color descriptions for SDR and HDR10 outputs. The surface stores values
// independently of the description proxy and latches them at commit.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const alloc = std.heap.c_allocator;
const Client = wl.Client;
const Resource = wl.Resource;
const Server = c.struct_server;
const Surface = c.struct_surface;
const Head = c.struct_output_head;
const Signal = c.struct_color_signal;
const Resources = wl.Iterator(c.struct_wl_resource, "link");

const sdr: Signal = .{ .transfer = c.TRANSFER_GAMMA22 };
const pq: Signal = .{ .transfer = c.TRANSFER_PQ, .wide = true };

const Description = struct {
    signal: Signal,
    information: bool,
    white: u32 = 0,
    peak: u32 = 0,

    fn gone(resource: Resource) callconv(.c) void {
        if (wl.owner(Description, resource)) |self| alloc.destroy(self);
    }

    fn sendInformation(client: Client, image: Resource, id: u32) callconv(.c) void {
        const self = wl.owner(Description, image);
        if (self == null or !self.?.information)
            return c.wl_resource_post_error(image, c.WP_IMAGE_DESCRIPTION_V1_ERROR_NO_INFORMATION, "information unavailable");
        const info = wl.create_version(client, id, @intCast(c.wl_resource_get_version(image)), &c.wp_image_description_info_v1_interface, null, null, null);
        if (info == null) return;
        const hdr = self.?.signal.transfer == c.TRANSFER_PQ;
        // Named RGB primary coordinates and D65 in protocol millionths.
        const rgb: [6]i32 = if (hdr)
            .{ 708000, 292000, 170000, 797000, 131000, 46000 }
        else
            .{ 640000, 330000, 300000, 600000, 150000, 60000 };
        const white_x = 312700;
        const white_y = 329000;
        const minimum: u32 = if (hdr) 0 else 2000;
        const white: u32 = if (hdr) self.?.white else 80;
        c.wp_image_description_info_v1_send_primaries(info, rgb[0], rgb[1], rgb[2], rgb[3], rgb[4], rgb[5], white_x, white_y);
        c.wp_image_description_info_v1_send_primaries_named(info, if (hdr) c.WP_COLOR_MANAGER_V1_PRIMARIES_BT2020 else c.WP_COLOR_MANAGER_V1_PRIMARIES_SRGB);
        c.wp_image_description_info_v1_send_tf_named(info, if (hdr) c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ else c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_GAMMA22);
        c.wp_image_description_info_v1_send_luminances(info, minimum, if (hdr) 10000 else white, white);
        c.wp_image_description_info_v1_send_target_primaries(info, rgb[0], rgb[1], rgb[2], rgb[3], rgb[4], rgb[5], white_x, white_y);
        c.wp_image_description_info_v1_send_target_luminance(info, minimum, if (hdr) self.?.peak else white);
        c.wp_image_description_info_v1_send_done(info);
        c.wl_resource_destroy(info);
    }
};

const image_requests: c.struct_wp_image_description_v1_interface = .{
    .destroy = wl.destroy_request,
    .get_information = Description.sendInformation,
};

// Without a signal the output is gone and the image reports failure.
fn describe(client: Client, resource: Resource, id: u32, signal: ?Signal, identity: u64, information: bool, head: ?*const Head) void {
    const version = c.wl_resource_get_version(resource);
    const image = wl.create_version(client, id, @intCast(version), &c.wp_image_description_v1_interface, &image_requests, null, Description.gone);
    if (image == null) return;
    const value = signal orelse
        return c.wp_image_description_v1_send_failed(image, c.WP_IMAGE_DESCRIPTION_V1_CAUSE_NO_OUTPUT, "output disconnected");
    const data = alloc.create(Description) catch return c.wl_client_post_no_memory(client);
    data.* = .{ .signal = value, .information = information };
    if (head) |output| if (output.hdr_white != 0) {
        data.white = @trunc(output.hdr_white + 0.5);
        data.peak = if (output.hdr_peak != 0) output.hdr_peak else 10000;
    };
    c.wl_resource_set_user_data(image, data);
    if (version >= c.WP_IMAGE_DESCRIPTION_V1_READY2_SINCE_VERSION)
        c.wp_image_description_v1_send_ready2(image, @intCast(identity >> 32), @truncate(identity))
    else
        c.wp_image_description_v1_send_ready(image, @truncate(identity));
}

const Parameters = struct {
    server: *Server,
    transfer: u32 = 0,
    primaries: u32 = 0,
    cll: ?u32 = null,
    fall: ?u32 = null,

    fn gone(resource: Resource) callconv(.c) void {
        alloc.destroy(wl.owner(Parameters, resource).?);
    }

    fn signalValue(self: *const Parameters) Signal {
        return .{
            .wide = self.primaries == c.WP_COLOR_MANAGER_V1_PRIMARIES_BT2020,
            .transfer = switch (self.transfer) {
                c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_COMPOUND_POWER_2_4, c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_SRGB => c.TRANSFER_SRGB,
                c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ => c.TRANSFER_PQ,
                c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_EXT_LINEAR => c.TRANSFER_LINEAR,
                else => c.TRANSFER_GAMMA22,
            },
        };
    }

    // Version 1 also bounds each level by the transfer function's maximum.
    fn validLevels(self: *const Parameters, version: c_int) bool {
        if (self.cll != null and self.fall != null and self.fall.? > self.cll.?) return false;
        if (version != 1) return true;
        const maximum: u32 = if (self.transfer == c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ) 10000 else 80;
        for ([_]?u32{ self.cll, self.fall }) |level| if (level) |value| {
            if (value == 0 or value > maximum) return false;
        };
        return true;
    }

    fn create(client: Client, creator: Resource, id: u32) callconv(.c) void {
        const self = wl.owner(Parameters, creator).?;
        const version = c.wl_resource_get_version(creator);
        if (self.transfer == 0 or self.primaries == 0)
            return c.wl_resource_post_error(creator, c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INCOMPLETE_SET, "missing transfer function or primaries");
        if (!self.validLevels(version))
            return c.wl_resource_post_error(creator, c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INVALID_LUMINANCE, "invalid content light levels");
        // Identity 1 is reserved for the default SDR description.
        self.server.description_id += 1;
        const identity = self.server.description_id;
        if (identity > std.math.maxInt(u32) and version == 1) return c.wl_client_post_no_memory(client);
        describe(client, creator, id, self.signalValue(), identity, false, null);
        c.wl_resource_destroy(creator);
    }

    fn repeated(creator: Resource) void {
        c.wl_resource_post_error(creator, c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_ALREADY_SET, "parameter already set");
    }

    fn setTransfer(_: Client, creator: Resource, value: u32) callconv(.c) void {
        const self = wl.owner(Parameters, creator).?;
        if (self.transfer != 0) return repeated(creator);
        const version = c.wl_resource_get_version(creator);
        const supported = switch (value) {
            c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_GAMMA22,
            c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_EXT_LINEAR,
            c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ,
            => true,
            c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_SRGB => version == 1,
            c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_COMPOUND_POWER_2_4 => version >= 2,
            else => false,
        };
        if (!supported)
            return c.wl_resource_post_error(creator, c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INVALID_TF, "unsupported transfer function");
        self.transfer = value;
    }

    fn setPrimaries(_: Client, creator: Resource, value: u32) callconv(.c) void {
        const self = wl.owner(Parameters, creator).?;
        if (self.primaries != 0) return repeated(creator);
        if (value != c.WP_COLOR_MANAGER_V1_PRIMARIES_SRGB and value != c.WP_COLOR_MANAGER_V1_PRIMARIES_BT2020)
            return c.wl_resource_post_error(creator, c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INVALID_PRIMARIES_NAMED, "unsupported primaries");
        self.primaries = value;
    }

    fn setCll(_: Client, creator: Resource, value: u32) callconv(.c) void {
        const self = wl.owner(Parameters, creator).?;
        if (self.cll != null) return repeated(creator);
        self.cll = value;
    }

    fn setFall(_: Client, creator: Resource, value: u32) callconv(.c) void {
        const self = wl.owner(Parameters, creator).?;
        if (self.fall != null) return repeated(creator);
        self.fall = value;
    }

    fn unsupported(_: Client, creator: Resource, _: u32) callconv(.c) void {
        c.wl_resource_post_error(creator, c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_UNSUPPORTED_FEATURE, "only named parameters supported");
    }

    fn coordinates(client: Client, creator: Resource, _: i32, _: i32, _: i32, _: i32, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {
        unsupported(client, creator, 0);
    }

    fn luminance(client: Client, creator: Resource, _: u32, _: u32, _: u32) callconv(.c) void {
        unsupported(client, creator, 0);
    }

    fn mastering(client: Client, creator: Resource, _: u32, _: u32) callconv(.c) void {
        unsupported(client, creator, 0);
    }

    const requests: c.struct_wp_image_description_creator_params_v1_interface = .{
        .create = create,
        .set_tf_named = setTransfer,
        .set_tf_power = unsupported,
        .set_primaries_named = setPrimaries,
        .set_primaries = coordinates,
        .set_luminances = luminance,
        .set_mastering_display_primaries = coordinates,
        .set_mastering_luminance = mastering,
        .set_max_cll = setCll,
        .set_max_fall = setFall,
    };

    fn begin(client: Client, manager: Resource, id: u32) callconv(.c) void {
        const self = alloc.create(Parameters) catch return c.wl_client_post_no_memory(client);
        self.* = .{ .server = wl.owner(Server, manager).? };
        if (wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.wp_image_description_creator_params_v1_interface, &requests, self, gone) == null) alloc.destroy(self);
    }
};

// The surface's one color control. Its user data is cleared with the surface.
const Control = struct {
    fn owner(resource: Resource) ?*Surface {
        const surface = wl.owner(Surface, resource);
        if (surface == null) c.wl_resource_post_error(resource, c.WP_COLOR_MANAGEMENT_SURFACE_V1_ERROR_INERT, "surface gone");
        return surface;
    }

    fn set(_: Client, resource: Resource, image: Resource, intent: u32) callconv(.c) void {
        const surface = owner(resource) orelse return;
        const description = wl.owner(Description, image) orelse
            return c.wl_resource_post_error(resource, c.WP_COLOR_MANAGEMENT_SURFACE_V1_ERROR_IMAGE_DESCRIPTION, "image not ready");
        if (intent != c.WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL)
            return c.wl_resource_post_error(resource, c.WP_COLOR_MANAGEMENT_SURFACE_V1_ERROR_RENDER_INTENT, "unsupported intent");
        surface.pending_color = description.signal;
        surface.pending_color.tagged = true;
    }

    fn unset(_: Client, resource: Resource) callconv(.c) void {
        if (owner(resource)) |surface| surface.pending_color = .{};
    }

    fn gone(resource: Resource) callconv(.c) void {
        const surface = wl.owner(Surface, resource) orelse return;
        surface.pending_color = .{};
        surface.color_control = null;
    }

    const requests: c.struct_wp_color_management_surface_v1_interface = .{
        .destroy = wl.destroy_request,
        .set_image_description = set,
        .unset_image_description = unset,
    };

    fn get(client: Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
        const surface = wl.owner(Surface, base).?;
        if (surface.color_control != null)
            return c.wl_resource_post_error(manager, c.WP_COLOR_MANAGER_V1_ERROR_SURFACE_EXISTS, "duplicate color control");
        surface.color_control = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.wp_color_management_surface_v1_interface, &requests, surface, gone);
    }
};

fn preferredHead(surface: *Surface) ?*Head {
    const view = &surface.visual;
    if (view.outputs == 0) return null;
    const primary = view.primary;
    const covered = primary < 32 and view.outputs & (@as(u32, 1) << @intCast(primary)) != 0;
    return &surface.server.*.heads[if (covered) primary else @ctz(view.outputs)];
}

fn identityFor(head: ?*const Head) u64 {
    const output = head orelse return 1;
    return if (output.hdr_white != 0) output.color_id else 1;
}

fn signalFor(head: ?*const Head) Signal {
    const output = head orelse return sdr;
    return if (output.hdr_white != 0) pq else sdr;
}

export fn color_membership(surface: *Surface) void {
    const identity = identityFor(preferredHead(surface));
    if (surface.preferred_color_id == identity) return;
    surface.preferred_color_id = identity;
    var resources = Resources.init(&surface.color_feedback);
    while (resources.next()) |resource| {
        if (c.wl_resource_get_version(resource) >= c.WP_COLOR_MANAGEMENT_SURFACE_FEEDBACK_V1_PREFERRED_CHANGED2_SINCE_VERSION)
            c.wp_color_management_surface_feedback_v1_send_preferred_changed2(resource, @intCast(identity >> 32), @truncate(identity))
        else
            c.wp_color_management_surface_feedback_v1_send_preferred_changed(resource, @truncate(identity));
    }
}

export fn color_output_hdr(head: *Head, white: f32, peak: u16) void {
    if (head.hdr_white == white and head.hdr_peak == peak) return;
    const server: *Server = head.server;
    head.hdr_white = white;
    head.hdr_peak = peak;
    head.color_id = 1;
    if (white != 0) {
        server.description_id += 1;
        head.color_id = server.description_id;
    }
    var outputs = Resources.init(&head.color_outputs);
    while (outputs.next()) |resource| c.wp_color_management_output_v1_send_image_description_changed(resource);
    var bound = Resources.init(&server.output_bindings);
    while (bound.next()) |resource| {
        if (wl.owner(Head, resource) == head and c.wl_resource_get_version(resource) >= c.WL_OUTPUT_DONE_SINCE_VERSION)
            c.wl_output_send_done(resource);
    }
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| color_membership(surface);
}

fn unlink(resource: Resource) callconv(.c) void {
    c.wl_list_remove(c.wl_resource_get_link(resource));
}

fn outputImage(client: Client, output: Resource, id: u32) callconv(.c) void {
    const head = wl.owner(Head, output);
    describe(client, output, id, if (head == null) null else signalFor(head), identityFor(head), true, head);
}

const output_requests: c.struct_wp_color_management_output_v1_interface = .{
    .destroy = wl.destroy_request,
    .get_image_description = outputImage,
};

fn getOutput(client: Client, manager: Resource, id: u32, output: Resource) callconv(.c) void {
    const head = wl.owner(Head, output);
    const resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.wp_color_management_output_v1_interface, &output_requests, head, unlink);
    if (resource == null) return;
    const link = c.wl_resource_get_link(resource);
    if (head) |live| c.wl_list_insert(&live.color_outputs, link) else c.wl_list_init(link);
}

fn getPreferred(client: Client, feedback: Resource, id: u32) callconv(.c) void {
    const surface = wl.owner(Surface, feedback) orelse
        return c.wl_resource_post_error(feedback, c.WP_COLOR_MANAGEMENT_SURFACE_FEEDBACK_V1_ERROR_INERT, "surface gone");
    const head = preferredHead(surface);
    describe(client, feedback, id, signalFor(head), identityFor(head), true, head);
}

const feedback_requests: c.struct_wp_color_management_surface_feedback_v1_interface = .{
    .destroy = wl.destroy_request,
    .get_preferred = getPreferred,
    .get_preferred_parametric = getPreferred,
};

fn getFeedback(client: Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    const resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.wp_color_management_surface_feedback_v1_interface, &feedback_requests, surface, unlink);
    if (resource == null) return;
    surface.preferred_color_id = identityFor(preferredHead(surface));
    c.wl_list_insert(&surface.color_feedback, c.wl_resource_get_link(resource));
}

// Proxies outlive their target. Leave each one inert but still unlinkable.
fn disconnect(list: *c.struct_wl_list) void {
    var resources = Resources.init(list);
    while (resources.next()) |resource| {
        c.wl_list_remove(&resource.link);
        c.wl_list_init(&resource.link);
        c.wl_resource_set_user_data(resource, null);
    }
}

export fn color_output_gone(head: *Head) void {
    disconnect(&head.color_outputs);
}

export fn color_forget(surface: *Surface) void {
    if (surface.color_control != null) c.wl_resource_set_user_data(surface.color_control, null);
    disconnect(&surface.color_feedback);
    if (surface.converted) |image| _ = c.pixman_image_unref(image);
    surface.converted = null;
}

fn unavailable(_: Client, manager: Resource, _: u32) callconv(.c) void {
    c.wl_resource_post_error(manager, c.WP_COLOR_MANAGER_V1_ERROR_UNSUPPORTED_FEATURE, "unsupported color feature");
}

// No protocol in this backend creates image description references.
fn fromReference(client: Client, manager: Resource, id: u32, _: Resource) callconv(.c) void {
    unavailable(client, manager, id);
}

const manager_requests: c.struct_wp_color_manager_v1_interface = .{
    .destroy = wl.destroy_request,
    .get_surface = Control.get,
    .get_output = getOutput,
    .get_surface_feedback = getFeedback,
    .create_parametric_creator = Parameters.begin,
    .create_icc_creator = unavailable,
    .create_windows_scrgb = unavailable,
    .get_image_description = fromReference,
};

fn bind(client: Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    const manager = wl.create_version(client, id, version, &c.wp_color_manager_v1_interface, &manager_requests, data, null);
    if (manager == null) return;
    c.wp_color_manager_v1_send_supported_intent(manager, c.WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL);
    c.wp_color_manager_v1_send_supported_feature(manager, c.WP_COLOR_MANAGER_V1_FEATURE_PARAMETRIC);
    const srgb: u32 = if (version >= 2) c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_COMPOUND_POWER_2_4 else c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_SRGB;
    for ([_]u32{
        c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_GAMMA22,
        c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_EXT_LINEAR,
        c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ,
        srgb,
    }) |function| c.wp_color_manager_v1_send_supported_tf_named(manager, function);
    c.wp_color_manager_v1_send_supported_primaries_named(manager, c.WP_COLOR_MANAGER_V1_PRIMARIES_SRGB);
    c.wp_color_manager_v1_send_supported_primaries_named(manager, c.WP_COLOR_MANAGER_V1_PRIMARIES_BT2020);
    c.wp_color_manager_v1_send_done(manager);
}

export fn color_init(server: *Server) bool {
    server.description_id = 1;
    return c.wl_global_create(server.display, &c.wp_color_manager_v1_interface, 2, server, bind) != null;
}
