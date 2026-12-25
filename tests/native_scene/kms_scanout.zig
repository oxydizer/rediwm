// Scanout buffers, the cursor plane and client bypass without a GPU. A step
// counter fails each allocation in turn; every object must still be released.
const std = @import("std");
const c = @import("native_scene");
const expect = std.testing.expect;
const Graphics = @FieldType(c.struct_server, "graphics");
const Bo = c.struct_gbm_bo;

var live: isize = 0;
var step: usize = 0;
var fail_at: usize = 0;
fn fails() bool {
    step += 1;
    return step == fail_at;
}
fn object(comptime T: type) ?*T {
    if (fails()) return null;
    live += 1;
    return @ptrCast(&handles[step % handles.len]);
}
var handles: [64]u64 align(16) = @splat(0);
var stride: u32 = 64 * 4;
var modifier: u64 = 0;
var allow_linear = false;
var linear_result: u64 = c.NATIVE_MOD_LINEAR;
var linear_attempts: usize = 0;
var cursors: usize = 0;
var moves: usize = 0;
var refuse_hide = false;
var refuse_move = false;
var next_fb: u32 = 0;
var rendered: usize = 0;
var last_draw: c.struct_scene_draw = .{};
var layout: c.struct_dma_layout = .{ .planes = 1, .width = 100, .height = 80 };
var converted = false;
var importable = true;

export fn drmGetCap(_: c_int, capability: u64, value: *u64) c_int {
    value.* = if (capability == c.DRM_CAP_ADDFB2_MODIFIERS) 1 else 64;
    return 0;
}
export fn gbm_create_device(_: c_int) ?*c.struct_gbm_device {
    return object(c.struct_gbm_device);
}
export fn gbm_device_destroy(_: ?*c.struct_gbm_device) void {
    live -= 1;
}
fn boModifier(bo: ?*Bo) *u64 {
    return @ptrCast(@alignCast(bo.?));
}
export fn gbm_bo_create(_: ?*c.struct_gbm_device, _: u32, _: u32, _: u32, _: u32) ?*Bo {
    const bo = object(Bo) orelse return null;
    boModifier(bo).* = modifier;
    return bo;
}
export fn gbm_bo_create_with_modifiers2(_: ?*c.struct_gbm_device, width: u32, height: u32, format: u32, requested: [*]const u64, count: c_uint, flags: u32) ?*Bo {
    std.debug.assert(width == 100 and height == 80 and format == c.DRM_FORMAT_XRGB8888);
    std.debug.assert(count == 1 and requested[0] == c.NATIVE_MOD_LINEAR);
    std.debug.assert(flags == c.GBM_BO_USE_SCANOUT | c.GBM_BO_USE_RENDERING);
    linear_attempts += 1;
    if (!allow_linear) return null;
    const bo = object(Bo) orelse return null;
    boModifier(bo).* = linear_result;
    return bo;
}
export fn gbm_bo_import(_: ?*c.struct_gbm_device, _: u32, raw: *const c.struct_gbm_import_fd_modifier_data, _: u32) ?*Bo {
    std.debug.assert(raw.num_fds == 1 and raw.width == 100 and raw.fds[0] == layout.fd[0]);
    const bo = object(Bo) orelse return null;
    boModifier(bo).* = raw.modifier;
    return bo;
}
export fn gbm_bo_destroy(_: ?*Bo) void {
    live -= 1;
}
// The device-free fixture never exports a real DMA-BUF descriptor.
export fn gbm_bo_get_fd_for_plane(_: ?*Bo, _: c_int) c_int {
    return -1;
}
export fn gbm_bo_get_plane_count(_: ?*Bo) c_int {
    return 1;
}
export fn gbm_bo_get_modifier(bo: ?*Bo) u64 {
    return boModifier(bo).*;
}
export fn gbm_bo_get_handle(_: ?*Bo) c.union_gbm_bo_handle {
    return .{ .u32 = 5 };
}
export fn gbm_bo_get_handle_for_plane(_: ?*Bo, _: c_int) c.union_gbm_bo_handle {
    return .{ .u32 = 5 };
}
export fn gbm_bo_get_stride_for_plane(_: ?*Bo, _: c_int) u32 {
    return stride;
}
export fn gbm_bo_get_stride(_: ?*Bo) u32 {
    return stride;
}
export fn gbm_bo_get_offset(_: ?*Bo, _: c_int) u32 {
    return 0;
}
export fn gbm_bo_get_width(_: ?*Bo) u32 {
    return 100;
}
export fn gbm_bo_get_height(_: ?*Bo) u32 {
    return 80;
}
export fn gbm_bo_get_format(_: ?*Bo) u32 {
    return 0;
}
export fn gbm_bo_write(_: ?*Bo, _: ?*const anyopaque, size: usize) c_int {
    std.debug.assert(size == 64 * 64 * 4);
    return if (fails()) -1 else 0;
}
export fn drmModeAddFB2WithModifiers(_: c_int, _: u32, _: u32, _: u32, ids: [*]const u32, _: [*]const u32, _: [*]const u32, modifiers: [*]const u64, id: *u32, flags: u32) c_int {
    std.debug.assert(ids[0] == 5 and ids[1] == 0 and modifiers[0] != c.NATIVE_MOD_INVALID and modifiers[1] == 0 and flags == c.DRM_MODE_FB_MODIFIERS);
    if (fails()) return -1;
    live += 1;
    next_fb += 1;
    id.* = next_fb;
    return 0;
}
export fn drmModeRmFB(_: c_int, _: u32) c_int {
    live -= 1;
    return 0;
}
export fn drmModeSetCursor(_: c_int, _: u32, handle: u32, _: u32, _: u32) c_int {
    if (handle == 0) return if (refuse_hide) -1 else 0;
    if (fails()) return -1;
    cursors += 1;
    return 0;
}
export fn drmModeMoveCursor(_: c_int, _: u32, _: c_int, _: c_int) c_int {
    if (refuse_move) return -1;
    moves += 1;
    return 0;
}
export fn gpu_formats(_: Graphics) ?*c.struct_dma_formats {
    return @ptrCast(&handles);
}
export fn gpu_import(_: Graphics, _: *const c.struct_dma_layout, target: bool) ?*c.struct_gpu_image {
    std.debug.assert(target);
    return object(c.struct_gpu_image);
}
export fn gpu_drop(image: ?*c.struct_gpu_image) void {
    if (image != null) live -= 1;
}
export fn dma_export(bo: ?*Bo, out: *c.struct_dma_layout) bool {
    if (fails()) return false;
    out.* = .{ .modifier = boModifier(bo).* };
    std.debug.assert(out.modifier != c.NATIVE_MOD_INVALID);
    live += 1;
    return true;
}
export fn dma_close(_: *c.struct_dma_layout) void {
    live -= 1;
}
export fn dma_scanout(_: ?*c.pixman_image_t) ?*const c.struct_dma_layout {
    return if (importable) &layout else null;
}
export fn color_uniforms(_: *const c.struct_scene_view, _: [*]f32, _: f32) bool {
    return converted;
}
export fn direct_cursor_paint(cursor: *const c.struct_direct_cursor, _: ?*c.pixman_image_t) bool {
    std.debug.assert(cursor.stamp.position.x == 0 and cursor.stamp.position.y == 0);
    return !fails();
}
var partial_allowed = false;
var repair_area: c.struct_rediwm_snap = .{};
export fn gpu_render(server: *c.struct_server, _: ?*c.struct_gpu_image, _: c_uint, area: c.struct_rediwm_snap, _: f32) bool {
    std.debug.assert(partial_allowed or (area.x == 0 and area.width == 100));
    repair_area = area;
    const count = server.draws.size / @sizeOf(c.struct_scene_draw);
    if (count != 0) last_draw = @as([*]c.struct_scene_draw, @ptrCast(@alignCast(server.draws.data.?)))[count - 1];
    rendered = count;
    return !fails();
}

fn reset(failure: usize) void {
    step = 0;
    fail_at = failure;
}
fn picture(width: c_int, height: c_int, format: c.pixman_format_code_t) *c.pixman_image_t {
    return c.pixman_image_create_bits(format, width, height, null, 0).?;
}

test "scanout creation unwinds every step and the cursor plane reuses unchanged images" {
    var server: c.struct_server = .{ .head_count = 1 };
    defer c.wl_array_release(&server.draws);
    server.heads[0].pixels = .{ .x = 300, .y = 10, .width = 100, .height = 80 };
    var path: c.struct_kms_path = .{ .crtc = 41 };
    path.mode.width = 100;
    path.mode.height = 80;
    // One device, then a buffer, framebuffer, export and import per slot.
    for (1..10) |failure| {
        reset(failure);
        try expect(c.kms_gpu_create(&server, 3, &path, 0) == null and live == 0);
    }
    path.mode.transform = 1;
    try expect(c.kms_gpu_create(&server, 3, &path, 0) == null);
    path.mode.transform = 0;
    modifier = c.NATIVE_MOD_INVALID;
    reset(0);
    try expect(c.kms_gpu_create(&server, 3, &path, 0) == null and live == 0);
    modifier = 0;
    const gpu = c.kms_gpu_create(&server, 3, &path, 0).?;
    const idle = live;

    const image = picture(16, 16, c.PIXMAN_a8r8g8b8);
    defer _ = c.pixman_image_unref(image);
    var cursor: c.struct_direct_cursor = .{ .image = image };
    cursor.stamp = .{ .position = .{ .x = 7, .y = 9, .width = 16, .height = 16 }, .revision = 1 };
    // Buffer, paint, upload and plane update may each fail before first use.
    for (1..5) |failure| {
        reset(failure);
        try expect(!c.kms_cursor_update(gpu, &cursor) and live == idle);
    }
    reset(0);
    try expect(c.kms_cursor_update(gpu, &cursor) and cursors == 1 and moves == 1 and live == idle + 1);
    cursor.stamp.position.x = 20;
    try expect(c.kms_cursor_update(gpu, &cursor) and cursors == 1 and moves == 2);
    // The independent position path does not allocate or upload a cursor.
    cursor.stamp.position.x = 21;
    try expect(c.kms_cursor_move_only(gpu, &cursor) and cursors == 1 and moves == 3 and live == idle + 1);
    try expect(c.kms_cursor_move_only(gpu, &cursor) and moves == 3);
    cursor.stamp.position.x = 22;
    refuse_move = true;
    try expect(!c.kms_cursor_move_only(gpu, &cursor) and moves == 3);
    refuse_move = false;
    try expect(c.kms_cursor_move_only(gpu, &cursor) and moves == 4);
    cursor.stamp.revision = 2;
    try expect(!c.kms_cursor_move_only(gpu, &cursor) and cursors == 1 and moves == 4);
    try expect(!c.kms_cursor_move_only(gpu, &.{}) and live == idle + 1);
    try expect(c.kms_cursor_update(gpu, &cursor) and cursors == 2 and live == idle + 1);
    cursor.stamp.position.width = 65;
    try expect(!c.kms_cursor_update(gpu, &cursor) and cursors == 2);
    refuse_hide = true;
    try expect(!c.kms_cursor_hide(gpu) and live == idle + 1);
    refuse_hide = false;
    try expect(c.kms_cursor_update(gpu, &.{}) and live == idle and c.kms_cursor_hide(gpu) and c.kms_cursor_hide(null));

    // A composed cursor is one extra draw in this output's packed area.
    cursor.stamp.position = .{ .x = 7, .y = 9, .width = 16, .height = 16 };
    const first = c.kms_gpu_frame(gpu, 0, &cursor);
    try expect(first != 0 and rendered == 1 and server.draws.size == 0);
    try expect(last_draw.target.x == 307 and last_draw.target.y == 19 and last_draw.source.dest_width == 16);
    try expect(c.kms_gpu_frame(gpu, 1, null) == first + 1 and rendered == 0);
    for (1..3) |failure| {
        reset(failure);
        try expect(c.kms_gpu_frame(gpu, 0, &cursor) == 0 and server.draws.size == 0 and live == idle);
    }
    reset(0);
    cursor.stamp.position.width = c.MAX_SIDE + 1;
    try expect(c.kms_gpu_frame(gpu, 0, &cursor) == 0);

    // Teardown releases the cursor buffer even if the plane cannot be hidden.
    cursor.stamp.position.width = 16;
    try expect(c.kms_cursor_update(gpu, &cursor));
    refuse_hide = true;
    c.kms_gpu_destroy(gpu);
    refuse_hide = false;
    c.kms_gpu_destroy(null);
    try expect(live == 0);
}

test "implicit scanout modifiers retry explicit linear and release both slots on every failure" {
    var server: c.struct_server = .{ .head_count = 1 };
    defer c.wl_array_release(&server.draws);
    server.heads[0].pixels = .{ .width = 100, .height = 80 };
    var path: c.struct_kms_path = .{};
    path.mode.width = 100;
    path.mode.height = 80;
    allow_linear = true;
    defer {
        modifier = 0;
        allow_linear = false;
        linear_result = c.NATIVE_MOD_LINEAR;
        reset(0);
    }

    // An explicit driver-preferred layout stays on the original path.
    modifier = 42;
    reset(0);
    linear_attempts = 0;
    const preferred = c.kms_gpu_create(&server, 3, &path, 0).?;
    try expect(linear_attempts == 0);
    c.kms_gpu_destroy(preferred);
    try expect(live == 0);

    modifier = c.NATIVE_MOD_INVALID;
    // Never relabel an implicit buffer or trust a refused explicit request.
    for ([_]u64{ c.NATIVE_MOD_INVALID, 42 }) |wrong| {
        linear_result = wrong;
        reset(0);
        try expect(c.kms_gpu_create(&server, 3, &path, 0) == null and live == 0);
    }
    linear_result = c.NATIVE_MOD_LINEAR;
    // One device, then implicit buffer, explicit buffer, FB, export and
    // import per slot. All partial acquisitions must unwind.
    for (1..12) |failure| {
        reset(failure);
        try expect(c.kms_gpu_create(&server, 3, &path, 0) == null and live == 0);
    }
    reset(0);
    linear_attempts = 0;
    const gpu = c.kms_gpu_create(&server, 3, &path, 0).?;
    try expect(linear_attempts == 2 and live == 7);
    try expect(c.kms_gpu_frame(gpu, 0, null) != 0 and c.kms_gpu_frame(gpu, 1, null) != 0);
    c.kms_gpu_destroy(gpu);
    try expect(live == 0);
}

test "client bypass needs one exact opaque fullscreen draw and holds its image until release" {
    var server: c.struct_server = .{ .head_count = 1 };
    defer c.wl_array_release(&server.draws);
    server.heads[0].pixels = .{ .width = 100, .height = 80 };
    var path: c.struct_kms_path = .{};
    path.mode.width = 100;
    path.mode.height = 80;
    reset(0);
    const gpu = c.kms_gpu_create(&server, 3, &path, 0).?;
    defer c.kms_gpu_destroy(gpu);
    const idle = live;
    const opaque_image = picture(100, 80, c.PIXMAN_x8r8g8b8);
    const alpha = picture(100, 80, c.PIXMAN_a8r8g8b8);
    const small = picture(50, 80, c.PIXMAN_x8r8g8b8);
    defer for ([_]*c.pixman_image_t{ opaque_image, alpha, small }) |image| {
        _ = c.pixman_image_unref(image);
    };
    var surface: c.struct_surface = .{ .fullscreen = true };
    var buffer: c.struct_rediwm_buffer = .{ .image = opaque_image };
    var view: c.struct_scene_view = .{ .surface = &surface, .buffer = &buffer };
    view.item.width = 100;
    view.item.height = 80;
    view.item.content.opacity = 1;
    view.item.content.src_box = .{ .width = 100, .height = 80 };
    const draws: *[2]c.struct_scene_draw = @ptrCast(@alignCast(c.wl_array_add(&server.draws, 2 * @sizeOf(c.struct_scene_draw)).?));
    const exact: c.struct_scene_draw = .{ .view = &view, .target = server.heads[0].pixels, .source = .{ .width = 100, .height = 80, .dest_width = 100, .dest_height = 80 } };
    draws.* = .{ exact, exact };
    // The second draw belongs to another output.
    draws[1].head = 1;
    try expect(c.kms_client_frame(gpu, 1) != 0 and live == idle + 2);
    c.kms_gpu_release(gpu, 1);
    try expect(live == idle);
    c.kms_gpu_release(null, 1);

    const Reject = enum { overlap, target, windowed, mask, opacity, transform, color, crop, source, format, size, unexportable, modifier };
    for (std.meta.tags(Reject)) |reason| {
        const mode = view;
        switch (reason) {
            .overlap => draws[1].head = 0,
            .target => draws[0].target.x = 1,
            .windowed => surface.fullscreen = false,
            .mask => view.mask = alpha,
            .opacity => view.item.content.opacity = 0.5,
            .transform => view.item.content.transform = 1,
            .color => converted = true,
            .crop => view.item.content.src_box.x = 1,
            .source => draws[0].source.width = 99,
            .format => buffer.image = alpha,
            .size => buffer.image = small,
            .unexportable => importable = false,
            .modifier => layout.modifier = c.NATIVE_MOD_INVALID,
        }
        try expect(c.kms_client_frame(gpu, 1) == 0 and live == idle);
        view = mode;
        draws[0] = exact;
        draws[1].head = 1;
        surface.fullscreen = true;
        converted = false;
        buffer.image = opaque_image;
        importable = true;
        layout.modifier = 0;
    }
    // Import and framebuffer registration may both be refused.
    for (1..3) |failure| {
        reset(failure);
        try expect(c.kms_client_frame(gpu, 0) == 0 and live == idle);
    }
}


test "physical primary repairs alternate slots and invalidate after overlay or direct scanout" {
    var server: c.struct_server = .{ .head_count = 1 };
    defer c.wl_array_release(&server.draws);
    server.heads[0].pixels = .{ .width = 100, .height = 80 };
    var path: c.struct_kms_path = .{};
    path.mode.width = 100;
    path.mode.height = 80;
    reset(0);
    const gpu = c.kms_gpu_create(&server, 3, &path, 0) orelse return error.NoGpu;
    defer c.kms_gpu_destroy(gpu);
    partial_allowed = true;
    defer partial_allowed = false;
    const whole: c.struct_rediwm_snap = .{ .width = 100, .height = 80 };
    const first: c.struct_rediwm_snap = .{ .x = 5, .y = 7, .width = 10, .height = 12 };
    const second: c.struct_rediwm_snap = .{ .x = 10, .y = 9, .width = 20, .height = 14 };
    const third: c.struct_rediwm_snap = .{ .x = 30, .y = 10, .width = 8, .height = 15 };
    try expect(c.kms_gpu_repair_frame(gpu, 0, null, first) != 0);
    try std.testing.expectEqualDeep(whole, repair_area);
    try expect(c.kms_gpu_repair_frame(gpu, 1, null, second) != 0);
    try std.testing.expectEqualDeep(whole, repair_area);
    try expect(c.kms_gpu_repair_frame(gpu, 0, null, third) != 0);
    try std.testing.expectEqualDeep(c.struct_rediwm_snap{ .x = 10, .y = 9, .width = 28, .height = 16 }, repair_area);
    try expect(c.kms_gpu_repair_frame(gpu, 1, null, .{}) != 0);
    try std.testing.expectEqualDeep(third, repair_area);
    const previous = step;
    try expect(c.kms_gpu_repair_frame(gpu, 0, null, .{}) != 0);
    try std.testing.expectEqual(previous, step);
    c.kms_gpu_invalidate_repair(gpu);
    try expect(c.kms_gpu_repair_frame(gpu, 1, null, .{}) != 0);
    try std.testing.expectEqualDeep(whole, repair_area);
}
