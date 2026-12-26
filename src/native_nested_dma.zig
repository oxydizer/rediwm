// A parent wl_buffer and a GPU target share each GBM allocation.
// Parent import is asynchronous. Until a slot is usable the SHM path
// remains available, including for parents that reject every modifier.
const c = @import("native_scene");
const std = @import("std");
const alloc = std.heap.c_allocator;
const Box = c.struct_rediwm_snap;
const Params = ?*c.struct_zwp_linux_buffer_params_v1;
const Buffer = ?*c.struct_wl_buffer;

const Target = struct {
    pending: Params = null,
    buffer: Buffer = null,
    bo: ?*c.struct_gbm_bo = null,
    image: ?*c.struct_gpu_image = null,
    repair: Box = .{},
    busy: bool = false,
    rejected: bool = false,

    fn from(data: ?*anyopaque) *Target {
        return @ptrCast(@alignCast(data.?));
    }

    fn discard(self: *Target) void {
        if (self.pending) |params| c.zwp_linux_buffer_params_v1_destroy(params);
        if (self.buffer) |buffer| c.wl_buffer_destroy(buffer);
        c.gpu_drop(self.image);
        if (self.bo) |bo| c.gbm_bo_destroy(bo);
        self.* = .{};
    }

    fn matches(self: *const Target, extent: Box) bool {
        return c.gbm_bo_get_width(self.bo) == extent.width and c.gbm_bo_get_height(self.bo) == extent.height;
    }
};

const release_events: c.struct_wl_buffer_listener = .{ .release = released };
const params_events: c.struct_zwp_linux_buffer_params_v1_listener = .{ .created = created, .failed = failed };
const manager_events: c.struct_zwp_linux_dmabuf_v1_listener = .{ .format = ignoreFormat, .modifier = offered };

fn released(data: ?*anyopaque, _: Buffer) callconv(.c) void {
    Target.from(data).busy = false;
}

fn created(data: ?*anyopaque, params: Params, buffer: Buffer) callconv(.c) void {
    const target = Target.from(data);
    c.zwp_linux_buffer_params_v1_destroy(params);
    target.pending = null;
    target.buffer = buffer;
    target.rejected = c.wl_buffer_add_listener(buffer, &release_events, target) != 0;
}

fn failed(data: ?*anyopaque, params: Params) callconv(.c) void {
    const target = Target.from(data);
    c.zwp_linux_buffer_params_v1_destroy(params);
    target.pending = null;
    target.rejected = true;
}

// Only explicit modifiers are eligible.
fn ignoreFormat(_: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_v1, _: u32) callconv(.c) void {}

fn offered(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_v1, format: u32, high: u32, low: u32) callconv(.c) void {
    const output: *Output = @ptrCast(@alignCast(data.?));
    const value = @as(u64, high) << 32 | low;
    if (format != c.DRM_FORMAT_XRGB8888 or value == c.NATIVE_MOD_INVALID) return;
    output.modifiers.append(alloc, value) catch {};
}

pub const Output = struct {
    manager: ?*c.struct_zwp_linux_dmabuf_v1 = null,
    modifiers: std.ArrayList(u64) = .empty,
    device: ?*c.struct_gbm_device = null,
    fd: c_int = -1,
    targets: [3]Target = @splat(.{}),
    disabled: bool = false,
    announced: bool = false,

    pub fn bind(registry: ?*c.struct_wl_registry, name: u32) ?*Output {
        const self = alloc.create(Output) catch return null;
        self.* = .{ .manager = @ptrCast(c.wl_registry_bind(registry, name, &c.zwp_linux_dmabuf_v1_interface, 3)) };
        if (self.manager == null or c.zwp_linux_dmabuf_v1_add_listener(self.manager, &manager_events, self) != 0) {
            self.destroy();
            return null;
        }
        return self;
    }

    pub fn destroy(self: *Output) void {
        for (&self.targets) |*target| target.discard();
        if (self.device) |device| c.gbm_device_destroy(device);
        if (self.fd >= 0) _ = std.c.close(self.fd);
        if (self.manager) |manager| c.zwp_linux_dmabuf_v1_destroy(manager);
        self.modifiers.deinit(alloc);
        alloc.destroy(self);
    }

    // An attachment replaced before wl_surface.commit never gets a release.
    pub fn cancel(self: *Output, buffer: Buffer) void {
        for (&self.targets) |*target| {
            if (target.buffer == buffer) target.busy = false;
        }
    }

    fn open(self: *Output, formats: *c.struct_dma_formats) bool {
        if (self.device != null) return true;
        self.fd = std.c.open(c.dma_node(formats), .{ .ACCMODE = .RDWR, .CLOEXEC = true });
        if (self.fd < 0) return false;
        self.device = c.gbm_create_device(self.fd);
        return self.device != null;
    }

    // Parent sampling support alone does not guarantee that the local
    // renderer can import the allocator's preferred layout as a target.
    fn importTarget(self: *Output, target: *Target, gpu: ?*c.struct_graphics, extent: Box, layout: *c.struct_dma_layout) bool {
        while (self.modifiers.items.len != 0) {
            const modifiers = self.modifiers.items;
            const bo = c.gbm_bo_create_with_modifiers2(self.device, @intCast(extent.width), @intCast(extent.height), c.DRM_FORMAT_XRGB8888, modifiers.ptr, @intCast(modifiers.len), c.GBM_BO_USE_RENDERING) orelse return false;
            if (c.dma_export(bo, layout)) {
                target.image = c.gpu_import(gpu, layout, true);
                if (target.image != null) {
                    target.bo = bo;
                    return true;
                }
                c.dma_close(layout);
            }
            const rejected = c.gbm_bo_get_modifier(bo);
            c.gbm_bo_destroy(bo);
            _ = self.modifiers.swapRemove(std.mem.findScalar(u64, modifiers, rejected) orelse return false);
        }
        return false;
    }

    fn allocate(self: *Output, target: *Target, gpu: ?*c.struct_graphics, extent: Box) bool {
        var layout: c.struct_dma_layout = undefined;
        if (!self.importTarget(target, gpu, extent, &layout)) return false;
        defer c.dma_close(&layout);
        target.repair = extent;
        target.pending = c.zwp_linux_dmabuf_v1_create_params(self.manager);
        if (target.pending == null or c.zwp_linux_buffer_params_v1_add_listener(target.pending, &params_events, target) != 0) return false;
        for (0..layout.planes) |i| {
            c.zwp_linux_buffer_params_v1_add(target.pending, layout.fd[i], @intCast(i), layout.offset[i], layout.stride[i], @intCast(layout.modifier >> 32), @truncate(layout.modifier));
        }
        c.zwp_linux_buffer_params_v1_create(target.pending, extent.width, extent.height, c.DRM_FORMAT_XRGB8888, 0);
        return true;
    }

    // The buffer to attach, or null while the SHM path has to serve.
    pub fn draw(self: *Output, server: *c.struct_server) Buffer {
        const formats = c.gpu_formats(server.graphics);
        if (self.disabled or formats == null or self.modifiers.items.len == 0) return null;
        return self.render(server, formats.?) catch {
            std.debug.print("native nested output: using shared memory\n", .{});
            self.disabled = true;
            for (&self.targets) |*target| target.discard();
            return null;
        };
    }

    fn render(self: *Output, server: *c.struct_server, formats: *c.struct_dma_formats) error{Unusable}!Buffer {
        if (!self.open(formats)) return error.Unusable;
        const extent = c.full_frame(server);
        const everything = server.damage.width == extent.width and server.damage.height == extent.height;
        var next: ?*Target = null;
        for (&self.targets) |*target| {
            if (target.rejected) return error.Unusable;
            // A busy buffer can survive a resize and then return to its original
            // dimensions. Never retain a repair rectangle outside today's extent.
            if (everything) target.repair = extent else c.damage_include(&target.repair, server.damage);
            if (target.busy or target.pending != null) continue;
            if (target.bo != null and !target.matches(extent)) target.discard();
            if (target.bo == null) {
                if (!self.allocate(target, server.graphics, extent)) return error.Unusable;
            } else if (next == null) next = target;
        }
        const target = next orelse return null;
        if (!c.gpu_render(server, target.image, 0, target.repair, 0)) return error.Unusable;
        target.busy = true;
        target.repair = .{};
        if (!self.announced) {
            std.debug.print("native nested DMA-BUF output: XRGB8888\n", .{});
            self.announced = true;
        }
        return target.buffer;
    }
};
