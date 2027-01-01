const std = @import("std");
const Context = @import("context.zig");
const protocol = @import("protocol.zig");
const Inventory = @import("hardware.zig");
const Text = Context.Text;
const Rows = Context.Rows;
const row = Context.row;

pub fn versions(ctx: Context) !protocol.Group {
    const request = ctx.request;
    return ctx.group("RediWM build", &.{
        row("Version", request.version), row("Git commit", request.commit),
        row("Build date", request.date), row("Zig compiler", request.zig),
    });
}

pub fn portal(ctx: Context) !Text {
    const result = try ctx.run("busctl", &.{ "--user", "call", "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner", "s", "org.freedesktop.portal.Desktop" });
    if (std.mem.eql(u8, result, "b true")) return "Running";
    if (std.mem.eql(u8, result, "b false")) return "Inactive";
    return Context.unknown;
}

fn configured(ctx: Context, key: []const u8) Text {
    const value = ctx.env.getPosix(key) orelse "";
    return if (value.len != 0) "Configured" else "Toolkit default";
}

pub fn integration(ctx: Context, status: Text) !protocol.Group {
    return ctx.group("Desktop integration", &.{
        row("Desktop portal", status),
        row("GTK theme", if (ctx.request.gtk_colors) "RediWM colors" else configured(ctx, "GTK_THEME")),
        row("Qt style", if (ctx.request.qt_colors) "RediWM colors" else configured(ctx, "QT_STYLE_OVERRIDE")),
        row("Qt platform theme", configured(ctx, "QT_QPA_PLATFORMTHEME")),
    });
}

fn libraries(ctx: Context) !protocol.Group {
    var rows: Rows = .empty;
    for ([_][2]Text{
        .{ "Wayland", "wayland-server" }, .{ "wlroots", "wlroots-0.20" }, .{ "libdrm", "libdrm" },
        .{ "GTK", "gtk4" },               .{ "Qt", "Qt6Core" },           .{ "Cairo", "cairo" },
    }) |pair| {
        const result = try ctx.run("pkg-config", &.{ "--modversion", pair[1] });
        try rows.append(ctx.a, row(pair[0], result));
    }
    const version = try ctx.run("Xwayland", &.{"-version"});
    const prefix = "Xwayland version ";
    const release = if (std.ascii.findIgnoreCase(version, prefix)) |start| blk: {
        const tail = version[start + prefix.len ..];
        break :blk tail[0 .. std.mem.indexOfNone(u8, tail, "0123456789.") orelse tail.len];
    } else Context.unknown;
    try rows.append(ctx.a, row("XWayland", try ctx.fmt("{s} · {s}", .{ release, if (ctx.request.xwayland) |enabled| (if (enabled) "enabled" else "inactive") else "unknown" })));
    return .{ .title = "Libraries & protocols", .rows = rows.items };
}

fn packages(ctx: Context) !Text {
    var result = try ctx.run("pacman", &.{"-Q"});
    if (result.len == 0) result = try ctx.run("dpkg-query", &.{ "-W", "-f=${binary:Package} ${Version}\\n" });
    if (result.len == 0) result = try ctx.run("rpm", &.{ "-qa", "--qf", "%{NAME} %{VERSION}-%{RELEASE}\\n" });
    if (result.len == 0) result = try ctx.run("pkg", &.{ "query", "%n %v" });
    return result;
}

const List = enum { packages, services };

fn inventory(ctx: Context, kind: List, data: Text, local: bool) !protocol.Group {
    var rows: Rows = .empty;
    try rows.append(ctx.a, undefined);
    var count: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const name = fields.next() orelse continue;
        const version = fields.next() orelse continue;
        if (kind == .services) {
            if (!std.mem.endsWith(u8, name, ".service")) continue;
            const active = fields.next() orelse continue;
            const state = fields.next() orelse continue;
            if (local) try rows.append(ctx.a, row(name, try ctx.fmt("{s} · {s}", .{ active, state })));
        } else if (local) try rows.append(ctx.a, row(name, version));
        count += 1;
    }
    if (kind == .packages) std.mem.sort(protocol.Row, rows.items[1..], {}, struct {
        fn less(_: void, left: protocol.Row, right: protocol.Row) bool {
            return std.mem.lessThan(u8, left.label, right.label);
        }
    }.less);
    rows.items[0] = row(if (kind == .packages) "Packages" else "Loaded services", if (count == 0) "" else try ctx.fmt("{d}", .{count}));
    return .{ .title = if (kind == .packages) "Installed packages" else "System services", .rows = rows.items };
}

pub fn collect(ctx: Context, status: Text, local: bool) ![]const protocol.Group {
    const services = try ctx.run("systemctl", &.{ "list-units", "--all", "--type=service", "--no-legend", "--no-pager", "--plain" });
    return ctx.a.dupe(protocol.Group, &.{
        try versions(ctx),                                       try integration(ctx, status),                   try libraries(ctx),
        try inventory(ctx, .packages, try packages(ctx), local), try inventory(ctx, .services, services, local),
    });
}

pub fn checks(ctx: Context, inv: Inventory, status: Text) ![]const protocol.Group {
    const request = ctx.request;
    var rows: Rows = .empty;
    if (request.fallback) try rows.append(ctx.a, row("Renderer fallback", "The preferred renderer failed. Check the GPU driver and Vulkan runtime."));
    const acceleration = @import("desktop.zig").acceleration(request.renderer, request.gl_renderer, request.drm);
    if (std.mem.eql(u8, acceleration, "Software")) try rows.append(ctx.a, row("Software rendering", "Graphics may be slower. Check the GPU driver and render device permissions."));
    if (request.dmabuf == false) try rows.append(ctx.a, row("DMA-BUF unavailable", "Zero-copy imports are unavailable. Check the renderer and DRM device access."));
    for (request.displays, 1..) |output, index| {
        if (output.enabled and output.vrr == false) try rows.append(ctx.a, row(try ctx.fmt("Display {d} · VRR unsupported", .{index}), "Use a fixed refresh rate or a VRR-capable display and connection."));
    }
    for (inv.gpus) |gpu| {
        if (gpu.active and gpu.driver.len == 0) try rows.append(ctx.a, row("Driver unknown", "Check the kernel driver for the active GPU in Graphics."));
    }
    if (request.xwayland == false and ctx.tool("Xwayland") == null) try rows.append(ctx.a, row("XWayland missing", "Install XWayland to run legacy X11 applications."));
    if (!std.mem.eql(u8, status, "Running")) try rows.append(ctx.a, row("Desktop portal", try ctx.fmt("{s}. Test a file chooser or screen share. Check the portal service if it fails.", .{status})));
    if (ctx.tool("eglinfo") == null or ctx.tool("vulkaninfo") == null) try rows.append(ctx.a, row("Incomplete graphics checks", "Install the EGL and Vulkan utilities to see API versions."));
    if (rows.items.len == 0) try rows.append(ctx.a, row("Result", "No issues detected by the available checks."));
    return ctx.a.dupe(protocol.Group, &.{.{ .title = "Compatibility checks", .rows = rows.items }});
}

test "only package and service counts enter shared reports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: Context = undefined;
    ctx.a = arena.allocator();
    const list = try inventory(ctx, .packages, "private 2.0\nother 1.0", false);
    try std.testing.expectEqual(@as(usize, 1), list.rows.len);
    try std.testing.expectEqualStrings("2", list.rows[0].value);
    const unit = try inventory(ctx, .services, "private.service loaded active running", false);
    try std.testing.expectEqual(@as(usize, 1), unit.rows.len);
    try std.testing.expectEqualStrings("1", unit.rows[0].value);
}
