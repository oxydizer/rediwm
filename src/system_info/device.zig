const std = @import("std");
const platform = @import("platform");
const Context = @import("context.zig");
const Text = Context.Text;
const protocol = @import("protocol.zig");

// Indices are persisted and match the Settings device selector.
const Device = enum {
    unknown,
    laptop,
    desktop,
    mini_pc,
    tablet,
    server,
    vm,
    all_in_one,
    convertible,
    detachable,
    embedded,

    fn label(self: Device) Text {
        return switch (self) {
            .unknown => "Computer",
            .laptop => "Laptop",
            .desktop => "Desktop",
            .mini_pc => "Mini PC",
            .tablet => "Tablet",
            .server => "Server",
            .vm => "Virtual machine",
            .all_in_one => "All-in-one",
            .convertible => "Convertible",
            .detachable => "Detachable",
            .embedded => "Embedded PC",
        };
    }

    fn icon(self: Device) Text {
        return switch (self) {
            .laptop, .convertible => "laptop",
            .desktop, .all_in_one => "desktop",
            .tablet, .detachable => "tablet",
            .mini_pc => "mini-pc",
            .server => "server",
            .vm, .unknown, .embedded => "generic",
        };
    }
};

fn classify(choice: Device, vm: Text, chassis: u64) Device {
    if (choice != .unknown) return choice;
    if (vm.len > 0 and !std.mem.eql(u8, vm, "none")) return .vm;
    return switch (chassis) {
        8, 9, 10, 14 => .laptop,
        3...7 => .desktop,
        35 => .mini_pc,
        30 => .tablet,
        17, 23, 28 => .server,
        13 => .all_in_one,
        31 => .convertible,
        32 => .detachable,
        34 => .embedded,
        else => .unknown,
    };
}

fn preference(ctx: Context) !Device {
    const base = @import("config").app_theme.configHome(ctx.a, ctx.env) catch {
        if (ctx.request.action == .override) return error.NoHome;
        return .unknown;
    };
    const path = try std.fs.path.join(ctx.a, &.{ base, "rediwm", "device-type" });
    const count = @typeInfo(Device).@"enum".field_names.len;
    if (ctx.request.action == .override) {
        const choice = ctx.request.choice;
        if (choice >= count) return error.InvalidDevice;
        if (choice == 0) {
            std.Io.Dir.cwd().deleteFile(ctx.io, path) catch |err| if (err != error.FileNotFound) return err;
        } else {
            try @import("../app_kit/state.zig").write(ctx.io, path, try ctx.fmt("{d}", .{choice}));
        }
        return @fromBackingInt(@intCast(choice));
    }
    const saved = Context.number(try ctx.read(path));
    return if (saved < count) @fromBackingInt(@intCast(saved)) else .unknown;
}

pub fn dmi(ctx: Context, comptime keys: []const Text) !Text {
    var fields: std.ArrayList(Text) = .empty;
    inline for (keys) |key| {
        const value = try ctx.read("/sys/class/dmi/id/" ++ key);
        if (valid(value, fields.items)) try fields.append(ctx.a, value);
    }
    return std.mem.join(ctx.a, " ", fields.items);
}

fn valid(value: Text, previous: []const Text) bool {
    for ([_]Text{ "", "unknown", "none", "not specified", "default string", "system product name", "system manufacturer", "to be filled by o.e.m" }) |placeholder| {
        if (std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, value, "."), placeholder)) return false;
    }
    for (previous) |part| if (std.ascii.eqlIgnoreCase(part, value)) return false;
    return true;
}

pub fn banner(ctx: Context, reply: *protocol.Reply) !void {
    const saved = try preference(ctx);
    const vm = if (saved == .unknown) try ctx.run("systemd-detect-virt", &.{"--vm"}) else "";
    const kind = classify(saved, vm, Context.number(try ctx.read("/sys/class/dmi/id/chassis_type")));
    const product = try dmi(ctx, &.{ "sys_vendor", "product_name", "product_version" });
    var host: [256]u8 = undefined;
    const name = if (std.c.gethostname(&host, host.len) == 0) std.mem.sliceTo(&host, 0) else "";
    const minutes = @divTrunc(@max(ctx.request.uptime, 0), 60);
    reply.device = @backingInt(saved);
    reply.icon = kind.icon();
    reply.name = if (name.len > 0 and std.unicode.utf8ValidateSlice(name)) try ctx.a.dupe(u8, name) else kind.label();
    reply.model = if (product.len > 0) try ctx.fmt("{s} · {s}", .{ kind.label(), product }) else kind.label();
    reply.uptime = try ctx.fmt("Uptime  {d}d {d}h {d}m", .{ minutes / 1440, minutes / 60 % 24, minutes % 60 });
    var path: [platform.exe.max_path]u8 = undefined;
    const viewer = platform.exe.siblingOrName(&path, "rediwm-logs");
    reply.log_viewer = if (std.fs.path.isAbsolute(viewer))
        try ctx.a.dupe(u8, viewer)
    else
        ctx.tool("gnome-logs") orelse ctx.tool("ksystemlog") orelse "";
}

test "manual device choice precedes virtualization and chassis detection" {
    const expect = std.testing.expectEqual;
    try expect(Device.mini_pc, classify(.unknown, "", 35));
    try expect(Device.vm, classify(.unknown, "kvm", 8));
    try expect(Device.desktop, classify(.desktop, "kvm", 8));
    try expect(Device.unknown, classify(.unknown, "none", 0));
    try expect(Device.laptop, classify(.unknown, "none", 14));
    try expect(Device.server, classify(.unknown, "", 28));
    try expect(Device.tablet, classify(.unknown, "", 30));
    try std.testing.expect(!valid("To be filled by O.E.M.", &.{}));
}
