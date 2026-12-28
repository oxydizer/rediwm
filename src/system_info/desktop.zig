//! Distinguish RediWM's current renderer and outputs from capabilities
//! reported by separate driver utilities.
const std = @import("std");
const Context = @import("context.zig");
const protocol = @import("protocol.zig");
const Inventory = @import("hardware.zig");
const Text = Context.Text;
const Rows = Context.Rows;
const row = Context.row;
const field = Context.field;

pub fn acceleration(renderer: Text, gl: Text, drm: ?u64) Text {
    if (std.mem.eql(u8, renderer, "pixman")) return "Software";
    for ([_]Text{ "llvmpipe", "softpipe", "swrast", "swiftshader" }) |software| {
        if (std.ascii.findIgnoreCase(gl, software) != null) return "Software";
    }
    return if (drm != null) "Hardware" else "Unknown";
}

pub fn dmaBuf(supported: ?bool) Text {
    return if (supported) |enabled| (if (enabled) "Supported" else "Unsupported") else "Unknown";
}

fn backend(ctx: Context) !Text {
    const request = ctx.request;
    if (request.displays.len == 0 or !std.mem.eql(u8, request.backend, "multi")) return request.backend;
    const first = request.displays[0].backend;
    for (request.displays) |display| if (!std.mem.eql(u8, display.backend, first)) return request.backend;
    return ctx.fmt("{s} (multi)", .{first});
}

fn mode(ctx: Context, output: protocol.Display) !Text {
    if (!output.enabled) return "Disabled";
    if (output.refresh <= 0) return ctx.fmt("{d} × {d}", .{ output.width, output.height });
    return ctx.fmt("{d} × {d} · {d:.2} Hz", .{ output.width, output.height, @as(f64, @floatFromInt(output.refresh)) / 1000 });
}

pub fn outputs(ctx: Context) !protocol.Group {
    var rows: Rows = .empty;
    for (ctx.request.displays, 1..) |output, index| {
        try rows.appendSlice(ctx.a, &.{
            row(try ctx.fmt("Display {d}", .{index}), try mode(ctx, output)),
            row("Scale", try ctx.fmt("{d:.0}%", .{output.scale * 100})),
            row("Output backend", output.backend),
            row("VRR", if (output.adaptive) "Active" else if (output.vrr) |supported| (if (supported) "Supported, inactive" else "Unsupported") else "Unknown"),
            row("Direct scanout", if (output.scanout) "Active" else if (output.allowed) |allowed| (if (allowed) "Allowed, inactive" else "Blocked") else "Unknown"),
        });
    }
    if (rows.items.len == 0) try rows.append(ctx.a, row("Outputs", ""));
    return .{ .title = "Connected displays", .rows = rows.items };
}

fn operatingSystem(ctx: Context) !protocol.Group {
    const host = try ctx.a.create(std.c.utsname);
    const ok = std.c.uname(host) == 0;
    const release = try ctx.read("/etc/os-release");
    const distribution = field(if (release.len > 0) release else try ctx.read("/usr/lib/os-release"), "PRETTY_NAME", '=');
    const boot = if (@import("builtin").os.tag != .linux) "" else if (std.Io.Dir.accessAbsolute(ctx.io, "/sys/firmware/efi", .{})) |_| "UEFI" else |_| "Legacy or unknown";
    return ctx.group("Operating system", &.{
        row("Distribution", if (distribution.len != 0) distribution else if (ok) std.mem.sliceTo(&host.sysname, 0) else ""),
        row("Kernel", if (ok) std.mem.sliceTo(&host.release, 0) else ""),
        row("Architecture", if (ok) std.mem.sliceTo(&host.machine, 0) else ""),
        row("Boot mode", boot),
    });
}

fn hardware(ctx: Context, inv: Inventory) !protocol.Group {
    const cpu = try ctx.run("lscpu", &.{});
    const model = field(cpu, "Model name", ':');
    const cores = Context.number(field(cpu, "Core(s) per socket", ':')) *| Context.number(field(cpu, "Socket(s)", ':'));
    const threads = std.Thread.getCpuCount() catch 0;
    const topology = if (cores != 0)
        try ctx.fmt("{d} cores / {d} threads", .{ cores, threads })
    else if (threads != 0) try ctx.fmt("{d} threads", .{threads}) else "";
    const capacities = try ctx.a.alloc(Text, inv.drives.len);
    for (inv.drives, capacities) |disk, *description| description.* = disk.value;
    return ctx.group("Hardware", &.{
        row("CPU", if (model.len != 0) model else @tagName(@import("builtin").cpu.arch)),
        row("Cores", topology),
        row("Memory", if (ctx.request.ram) |bytes| try ctx.fmt("{d:.1} GiB", .{@as(f64, @floatFromInt(bytes)) / (1 << 30)}) else ""),
        row("Storage", try std.mem.join(ctx.a, " · ", capacities)),
    });
}

pub fn overview(ctx: Context, inv: Inventory) ![]const protocol.Group {
    const request = ctx.request;
    var graphics_rows: Rows = .empty;
    const active = for (inv.gpus) |gpu| {
        if (gpu.active) break gpu;
    } else null;
    try graphics_rows.appendSlice(ctx.a, &.{
        row("Active GPU", if (active) |gpu| gpu.model else request.gl_renderer),
        row("Driver", if (active) |gpu| gpu.driver else ""),
    });
    if (request.displays.len > 0) {
        const display = request.displays[0];
        try graphics_rows.append(ctx.a, row("Display", try mode(ctx, display)));
        try graphics_rows.append(ctx.a, row("Scale", try ctx.fmt("{d:.0}%", .{display.scale * 100})));
    }
    return ctx.a.dupe(protocol.Group, &.{
        try operatingSystem(ctx),
        try ctx.group("Desktop session", &.{
            row("Desktop", try ctx.fmt("RediWM {s}", .{request.version})),
            row("Session", "Wayland"),
            row("Backend", try backend(ctx)),
            row("Renderer", request.renderer),
            row("Acceleration", acceleration(request.renderer, request.gl_renderer, request.drm)),
        }),
        try hardware(ctx, inv),
        try ctx.group("Graphics & display", graphics_rows.items),
    });
}

fn capabilities(ctx: Context) !protocol.Group {
    const egl = try ctx.run("eglinfo", &.{"-B"});
    const vulkan = try ctx.run("vulkaninfo", &.{"--summary"});
    var names: std.ArrayList(Text) = .empty;
    var lines = std.mem.tokenizeScalar(u8, vulkan, '\n');
    while (lines.next()) |line| {
        const name = field(line, "deviceName", '=');
        if (name.len > 0) try names.append(ctx.a, name);
    }
    var nodes: std.ArrayList(Text) = .empty;
    for (try ctx.entries("/dev/dri")) |node| {
        if (std.mem.startsWith(u8, node, "card") or std.mem.startsWith(u8, node, "renderD")) try nodes.append(ctx.a, node);
    }
    var es = ctx.request.gl_version;
    if (es.len == 0) es = field(egl, "OpenGL ES profile version", ':');
    if (es.len == 0) es = field(try ctx.run("es2_info", &.{}), "GL_VERSION", '=');
    return ctx.group("Driver capabilities", &.{
        row("OpenGL ES", es),                                              row("GL renderer", ctx.request.gl_renderer),
        row("EGL", field(egl, "EGL API version", ':')),                    row("Vulkan loader", field(vulkan, "Vulkan Instance Version", ':')),
        row("Vulkan devices", try std.mem.join(ctx.a, ", ", names.items)), row("DRM", try std.mem.join(ctx.a, ", ", nodes.items)),
    });
}

pub fn graphics(ctx: Context, inv: Inventory) ![]const protocol.Group {
    const request = ctx.request;
    var devices: Rows = .empty;
    for (inv.gpus) |gpu| {
        try devices.append(ctx.a, row(if (gpu.active) "Active GPU" else "GPU", gpu.model));
        try devices.append(ctx.a, row("Kernel driver", gpu.driver));
    }
    if (devices.items.len == 0) try devices.append(ctx.a, row("GPU", request.gl_renderer));
    return ctx.a.dupe(protocol.Group, &.{
        try ctx.group("Graphics processors", devices.items),
        try ctx.group("Compositor", &.{
            row("Backend", try backend(ctx)),
            row("Renderer", request.renderer),
            row("Acceleration", acceleration(request.renderer, request.gl_renderer, request.drm)),
            row("DMA-BUF", dmaBuf(request.dmabuf)),
            row("Fractional scaling", if (request.backend.len != 0) "Supported" else "Unknown"),
        }),
        try capabilities(ctx),
        try outputs(ctx),
    });
}

test "software GL devices override a render node" {
    try std.testing.expectEqualStrings("Software", acceleration("gles2", "llvmpipe (LLVM)", 10));
    try std.testing.expectEqualStrings("Software", acceleration("pixman", "", null));
    try std.testing.expectEqualStrings("Hardware", acceleration("vulkan", "", 10));
    try std.testing.expectEqualStrings("Unknown", acceleration("gles2", "", null));
}
