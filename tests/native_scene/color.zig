const std = @import("std");
const expect = std.testing.expect;
const c = @import("native_scene");
const h = @import("protocols.zig");

const Fixture = struct {
    server: c.struct_server = .{ .head_count = 2 },
    surface: c.struct_surface = .{},

    fn manager(self: *Fixture, version: u32) !*const c.struct_wp_color_manager_v1_interface {
        h.entries = @splat(.{});
        h.globals = 0;
        h.errors = 0;
        h.last_error = 0;
        h.events = @splat(0);
        c.wl_list_init(&self.server.surfaces);
        c.wl_list_init(&self.server.output_bindings);
        for (self.server.heads[0..2]) |*head| {
            head.server = &self.server;
            head.color_id = 1;
            c.wl_list_init(&head.color_outputs);
        }
        self.surface.server = &self.server;
        c.wl_list_init(&self.surface.color_feedback);
        c.wl_list_insert(&self.server.surfaces, &self.surface.link);
        h.entries[0].data = &self.surface;
        h.entries[7].data = &self.server.heads[1];
        try expect(c.color_init(&self.server) and self.server.description_id == 1);
        h.bindings[0].?(null, &self.server, version, 1);
        return h.entries[1].requests(c.struct_wp_color_manager_v1_interface);
    }
};
const Creator = c.struct_wp_image_description_creator_params_v1_interface;
const srgb = c.WP_COLOR_MANAGER_V1_PRIMARIES_SRGB;
const pq = c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ;
const gamma = c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_GAMMA22;

fn failed(code: anytype) bool {
    defer h.errors = 0;
    return h.errors == 1 and h.last_error == code;
}

test "color parameters reject repeats, version mismatches and invalid light levels" {
    for ([_]u32{ 1, 2 }) |version| {
        var fixture: Fixture = .{};
        const manager = try fixture.manager(version);
        const m = h.entries[1].handle();
        const r = h.entries[2].handle();
        manager.create_parametric_creator.?(null, m, 2);
        const ops = h.entries[2].requests(Creator);
        ops.create.?(null, r, 3);
        try expect(failed(c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INCOMPLETE_SET));
        const wrong: u32 = if (version == 1) c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_COMPOUND_POWER_2_4 else c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_SRGB;
        ops.set_tf_named.?(null, r, wrong);
        try expect(failed(c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INVALID_TF));
        ops.set_tf_named.?(null, r, gamma);
        ops.set_tf_named.?(null, r, pq);
        try expect(failed(c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_ALREADY_SET));
        ops.set_primaries_named.?(null, r, 99);
        try expect(failed(c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INVALID_PRIMARIES_NAMED));
        ops.set_primaries_named.?(null, r, srgb);
        ops.set_primaries_named.?(null, r, srgb);
        try expect(failed(c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_ALREADY_SET));
        ops.set_luminances.?(null, r, 0, 1, 1);
        try expect(failed(c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_UNSUPPORTED_FEATURE));
        // Only version 1 bounds a level by the transfer function.
        ops.set_max_cll.?(null, r, 81);
        ops.set_max_cll.?(null, r, 1);
        try expect(failed(c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_ALREADY_SET));
        ops.create.?(null, r, 3);
        if (version == 1) {
            try expect(failed(c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INVALID_LUMINANCE));
            c.wl_resource_destroy(r);
            continue;
        }
        // Success consumes the creator and reports the wide identity.
        try expect(h.errors == 0 and h.entries[2].data == null and h.events[2] == 1 and h.events[1] == 0);
        h.entries[3].requests(c.struct_wp_image_description_v1_interface).get_information.?(null, h.entries[3].handle(), 4);
        try expect(failed(c.WP_IMAGE_DESCRIPTION_V1_ERROR_NO_INFORMATION));
        c.wl_resource_destroy(h.entries[3].handle());
        manager.create_parametric_creator.?(null, m, 2);
        ops.set_max_cll.?(null, r, 10);
        ops.set_max_fall.?(null, r, 11);
        ops.set_tf_named.?(null, r, gamma);
        ops.set_primaries_named.?(null, r, srgb);
        ops.create.?(null, r, 3);
        try expect(failed(c.WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INVALID_LUMINANCE));
        c.wl_resource_destroy(r);
    }
    // A version 1 client cannot receive an identity above 32 bits.
    var fixture: Fixture = .{};
    const manager = try fixture.manager(1);
    fixture.server.description_id = std.math.maxInt(u32);
    manager.create_parametric_creator.?(null, h.entries[1].handle(), 2);
    const r = h.entries[2].handle();
    const ops = h.entries[2].requests(Creator);
    ops.set_tf_named.?(null, r, pq);
    ops.set_primaries_named.?(null, r, srgb);
    ops.create.?(null, r, 3);
    try expect(h.errors == 1 and h.entries[2].data != null and h.entries[3].implementation == null);
    c.wl_resource_destroy(r);
}

test "surface color outlives its image and inert controls report the lost surface" {
    var fixture: Fixture = .{};
    const surface = &fixture.surface;
    const manager = try fixture.manager(2);
    const m = h.entries[1].handle();
    manager.create_parametric_creator.?(null, m, 2);
    const creator = h.entries[2].requests(Creator);
    creator.set_tf_named.?(null, h.entries[2].handle(), pq);
    creator.set_primaries_named.?(null, h.entries[2].handle(), c.WP_COLOR_MANAGER_V1_PRIMARIES_BT2020);
    creator.create.?(null, h.entries[2].handle(), 3);
    manager.get_surface.?(null, m, 4, h.entries[0].handle());
    manager.get_surface.?(null, m, 5, h.entries[0].handle());
    try expect(failed(c.WP_COLOR_MANAGER_V1_ERROR_SURFACE_EXISTS));
    const control = h.entries[4].handle();
    const ops = h.entries[4].requests(c.struct_wp_color_management_surface_v1_interface);
    const image = h.entries[3].handle();
    ops.set_image_description.?(null, control, image, c.WP_COLOR_MANAGER_V1_RENDER_INTENT_RELATIVE);
    try expect(failed(c.WP_COLOR_MANAGEMENT_SURFACE_V1_ERROR_RENDER_INTENT));
    ops.set_image_description.?(null, control, image, c.WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL);
    c.wl_resource_destroy(image);
    try expect(surface.pending_color.transfer == c.TRANSFER_PQ and surface.pending_color.wide);
    ops.unset_image_description.?(null, control);
    try expect(surface.pending_color.transfer == c.TRANSFER_GAMMA22 and !surface.pending_color.wide);
    c.wl_resource_destroy(control);
    try expect(surface.color_control == null);

    // An image from a removed output never becomes ready.
    manager.get_output.?(null, m, 5, h.entries[7].handle());
    c.color_output_gone(&fixture.server.heads[1]);
    h.entries[5].requests(c.struct_wp_color_management_output_v1_interface).get_image_description.?(null, h.entries[5].handle(), 3);
    try expect(h.events[0] == 1 and h.events[2] == 1);
    manager.get_surface.?(null, m, 4, h.entries[0].handle());
    ops.set_image_description.?(null, control, image, c.WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL);
    try expect(failed(c.WP_COLOR_MANAGEMENT_SURFACE_V1_ERROR_IMAGE_DESCRIPTION));
    manager.get_surface_feedback.?(null, m, 6, h.entries[0].handle());
    surface.converted = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0);
    c.color_forget(surface);
    try expect(surface.converted == null);
    ops.unset_image_description.?(null, control);
    try expect(failed(c.WP_COLOR_MANAGEMENT_SURFACE_V1_ERROR_INERT));
    h.entries[6].requests(c.struct_wp_color_management_surface_feedback_v1_interface).get_preferred.?(null, h.entries[6].handle(), 3);
    try expect(failed(c.WP_COLOR_MANAGEMENT_SURFACE_FEEDBACK_V1_ERROR_INERT));
    // Every proxy may still be destroyed after its target.
    for (3..7) |i| c.wl_resource_destroy(h.entries[i].handle());
}

test "HDR changes notify outputs and preferred feedback once with fresh identities" {
    for ([_]u32{ 1, 2 }) |version| {
        var fixture: Fixture = .{};
        const surface = &fixture.surface;
        const head = &fixture.server.heads[1];
        const manager = try fixture.manager(version);
        const m = h.entries[1].handle();
        surface.visual.outputs = 3;
        surface.visual.primary = 1;
        manager.get_surface_feedback.?(null, m, 3, h.entries[0].handle());
        manager.get_output.?(null, m, 6, h.entries[7].handle());
        h.late_events = 0;
        try expect(surface.preferred_color_id == 1);
        c.color_output_hdr(head, 203, 1000);
        c.color_output_hdr(head, 203, 1000);
        try expect(head.color_id == 2 and surface.preferred_color_id == 2 and h.late_events == 1);
        try expect(h.events[0] == @intFromBool(version == 1) and h.events[1] == @intFromBool(version == 2));
        c.color_output_hdr(head, 203, 600);
        try expect(head.color_id == 3 and surface.preferred_color_id == 3 and h.late_events == 2);
        // The primary may lag membership; the first covered output then decides.
        surface.visual.outputs = 1;
        c.color_membership(surface);
        c.color_membership(surface);
        try expect(surface.preferred_color_id == 1 and h.events[0] + h.events[1] == 3);
        c.color_output_hdr(head, 0, 0);
        try expect(head.color_id == 1 and fixture.server.description_id == 3 and h.late_events == 3);
        h.entries[6].requests(c.struct_wp_color_management_output_v1_interface).get_image_description.?(null, h.entries[6].handle(), 4);
        h.entries[4].requests(c.struct_wp_image_description_v1_interface).get_information.?(null, h.entries[4].handle(), 5);
        try expect(h.errors == 0 and h.entries[5].implementation == null);
        c.wl_resource_destroy(h.entries[4].handle());
        c.wl_resource_destroy(h.entries[3].handle());
        c.wl_resource_destroy(h.entries[6].handle());
        try expect(c.wl_list_empty(&surface.color_feedback) != 0 and c.wl_list_empty(&head.color_outputs) != 0);
    }
}
