// Renderer, allocator and owned pass are selected as a unit. Nothing from a
// failed attempt is published to the display or retained across the retry.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const RenderingBackend = @import("config").types.RenderingBackend;
const OutputRenderer = @import("../scene_output.zig").Renderer;
const vendor = @import("../gl_vendor.zig");
const activation = @import("../session/activation.zig");
const Server = @import("../Server.zig");

extern "c" fn setenv([*:0]const u8, [*:0]const u8, c_int) c_int;
extern "c" fn unsetenv([*:0]const u8) c_int;
extern fn rediwm_owned_gles_create(backend: *wlr.Backend) ?*wlr.Renderer;
extern fn rediwm_owned_gles_allocator(renderer: *wlr.Renderer) ?*wlr.Allocator;
extern fn rediwm_renderer_is_owned_gles(renderer: *wlr.Renderer) bool;
extern fn rediwm_owned_vulkan_create(backend: *wlr.Backend) ?*wlr.Renderer;
extern fn rediwm_owned_vulkan_allocator(renderer: *wlr.Renderer) ?*wlr.Allocator;
extern fn rediwm_renderer_is_owned_vulkan(renderer: *wlr.Renderer) bool;
extern fn rediwm_renderer_is_vulkan(renderer: *wlr.Renderer) bool;
extern fn rediwm_vulkan_available(drm_fd: c_int, allocator: *wlr.Allocator) bool;
extern fn rediwm_vulkan_built() bool;
extern fn rediwm_vulkan_automatic_candidate() bool;
pub const DriverPolicy = extern struct {
    automatic: bool = false,
    hdr_cursor: bool = false,
    prefer_xb30: bool = false,
};
extern fn rediwm_driver_policy(renderer: *wlr.Renderer) DriverPolicy;

const owned_gles = "owned-gles2";
const owned_vulkan = "owned-vulkan";

pub fn usesVulkan(server: *const Server) bool {
    return rediwm_renderer_is_vulkan(server.renderer);
}

pub fn name(renderer: *wlr.Renderer) []const u8 {
    if (rediwm_renderer_is_owned_gles(renderer)) return owned_gles;
    if (renderer.isGles2()) return "gles2";
    if (rediwm_renderer_is_owned_vulkan(renderer)) return owned_vulkan;
    if (rediwm_renderer_is_vulkan(renderer)) return "vulkan";
    if (renderer.isPixman()) return "pixman";
    return "unknown";
}

pub const Selection = struct {
    renderer: *wlr.Renderer,
    allocator: *wlr.Allocator,
    output: *OutputRenderer,
    fallback: bool = false,
    policy: DriverPolicy = .{},

    pub fn vulkanAvailable(self: Selection, retry_gles: bool) ?bool {
        if (rediwm_renderer_is_vulkan(self.renderer)) return true;
        if (self.fallback or retry_gles) return false;
        return null;
    }

    pub fn deinit(self: Selection) void {
        self.output.shutdownPrompt();
        self.output.destroy();
        self.allocator.destroy();
        self.renderer.destroy();
    }
};

fn create(kind: RenderingBackend, backend: *wlr.Backend, loop: *wl.EventLoop, io: std.Io, kms: bool) !Selection {
    const candidate: RenderingBackend = if (kind == .auto) .vulkan else kind;
    if (candidate == .vulkan and !rediwm_vulkan_built()) return error.VulkanUnavailable;
    const key = "WLR_RENDERER";
    const previous = if (std.c.getenv(key)) |value| try std.heap.c_allocator.dupeSentinel(u8, std.mem.span(value), 0) else null;
    defer if (previous) |value| std.heap.c_allocator.free(value);
    if (setenv(key, @tagName(candidate), 1) != 0) return error.SetRendererFailed;
    defer if (previous) |value| {
        _ = setenv(key, value.ptr, 1);
    } else {
        _ = unsetenv(key);
    };
    const limit = if (candidate == .vulkan) vendor.limitForVulkan(io, backend.getDrmFd(), kms) else vendor.limitForRenderer(io, backend.getDrmFd(), kms);
    const renderer = wlr.Renderer.autocreate(backend) catch |err| {
        limit.end();
        return err;
    };
    limit.end();
    errdefer renderer.destroy();
    if (!std.mem.eql(u8, name(renderer), @tagName(candidate))) return error.UnexpectedRenderer;
    const policy = rediwm_driver_policy(renderer);
    if (kind == .auto and !policy.automatic) return error.UnqualifiedDriver;
    return finish(renderer, backend, loop, policy);
}

fn finish(renderer: *wlr.Renderer, backend: *wlr.Backend, loop: *wl.EventLoop, policy: DriverPolicy) !Selection {
    const allocator = if (rediwm_renderer_is_owned_gles(renderer))
        rediwm_owned_gles_allocator(renderer) orelse return error.AllocatorCreateFailed
    else if (rediwm_renderer_is_owned_vulkan(renderer))
        rediwm_owned_vulkan_allocator(renderer) orelse return error.AllocatorCreateFailed
    else
        try wlr.Allocator.autocreate(backend, renderer);
    errdefer allocator.destroy();
    const output = OutputRenderer.create(renderer, allocator, loop) orelse return error.PassUnavailable;
    return .{ .renderer = renderer, .allocator = allocator, .output = output, .policy = policy };
}

pub fn select(setting: RenderingBackend, force_gles: bool, backend: *wlr.Backend, loop: *wl.EventLoop, io: std.Io, environ: std.process.Environ, kms: bool) !Selection {
    const override = if (force_gles) null else environ.getPosix("WLR_RENDERER");
    // Owned renderers are explicit overrides. A supervised recovery or the
    // greeter still forces the normal GLES2 path.
    if (override != null and std.mem.eql(u8, override.?, owned_vulkan)) {
        if (!rediwm_vulkan_built()) return error.VulkanUnavailable;
        activation.reportRenderer(environ, true);
        const limit = vendor.limitForVulkan(io, backend.getDrmFd(), kms);
        defer limit.end();
        const renderer = rediwm_owned_vulkan_create(backend) orelse return error.OwnedVulkanUnavailable;
        errdefer renderer.destroy();
        return finish(renderer, backend, loop, rediwm_driver_policy(renderer));
    }
    if (override != null and std.mem.eql(u8, override.?, owned_gles)) {
        const limit = vendor.limitForRenderer(io, backend.getDrmFd(), kms);
        defer limit.end();
        const renderer = rediwm_owned_gles_create(backend) orelse return error.OwnedGlesUnavailable;
        errdefer renderer.destroy();
        return finish(renderer, backend, loop, .{});
    }
    const desired: RenderingBackend = if (force_gles) .gles2 else if (override) |value|
        std.meta.stringToEnum(RenderingBackend, value) orelse return error.UnexpectedRenderer
    else
        setting;
    if (desired == .vulkan or (desired == .auto and rediwm_vulkan_automatic_candidate())) {
        activation.reportRenderer(environ, true);
        if (create(desired, backend, loop, io, kms)) |selection| return selection else |err| {
            if (err == error.UnqualifiedDriver) {
                activation.reportRenderer(environ, false);
                return create(.gles2, backend, loop, io, kms);
            }
            std.log.warn("Vulkan renderer unavailable ({}), retrying with GLES2", .{err});
        }
        activation.reportRenderer(environ, false);
        var selection = try create(.gles2, backend, loop, io, kms);
        selection.fallback = true;
        return selection;
    }
    return create(.gles2, backend, loop, io, kms);
}

pub fn available(server: *Server) bool {
    if (server.vulkan_available) |supported| return supported;
    server.vulkan_available = rediwm_vulkan_available(server.renderer.getDrmFd(), server.allocator);
    return server.vulkan_available.?;
}

pub fn deviceLost(listener: *wl.Listener(void)) void {
    const server: *Server = @fieldParentPtr("renderer_lost", listener);
    if (server.renderer_device_lost) return;
    server.renderer_device_lost = true;
    // Terminating the display loop does not synchronously detach a prompt.
    // Latch renderer loss first so cancellation cannot re-enter this path.
    server.prompt_capture.lose(.end);
    activation.reportRendererLost(server.environ);
    server.wl_server.terminate();
}
