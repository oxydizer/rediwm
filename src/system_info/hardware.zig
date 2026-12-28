//! Sysfs inventory. Only model, capacity and driver fields are read.
//! The active GPU matches the compositor's DRM device, never list order.
const std = @import("std");
const c = @import("c");
const Context = @import("context.zig");
const protocol = @import("protocol.zig");
const dmi = @import("device.zig").dmi;
const Text = Context.Text;
const Rows = Context.Rows;
const row = Context.row;
const Inventory = @This();

const GPU = struct { active: bool, model: Text, driver: Text };
pci: []const protocol.Row,
drives: []const protocol.Row,
gpus: []const GPU,

pub fn collect(ctx: Context) !Inventory {
    var pci: Rows = .empty;
    var lines = std.mem.tokenizeScalar(u8, try ctx.run("lspci", &.{"-D"}), '\n');
    while (lines.next()) |line| {
        const slot = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        try pci.append(ctx.a, row(line[0..slot], line[slot + 1 ..]));
    }
    if (pci.items.len == 0) {
        const root = "/sys/bus/pci/devices";
        for (try ctx.entries(root)) |slot| {
            const path = try ctx.fmt(root ++ "/{s}", .{slot});
            try pci.append(ctx.a, row(slot, try vendorId(ctx, path)));
        }
    }
    var gpus: std.ArrayList(GPU) = .empty;
    const drm = "/sys/class/drm";
    for (try ctx.entries(drm)) |card| {
        if (!std.mem.startsWith(u8, card, "card") or (std.fmt.parseInt(u32, card[4..], 10) catch null) == null) continue;
        const link = try ctx.fmt(drm ++ "/{s}/device", .{card});
        const path = std.Io.Dir.cwd().realPathFileAlloc(ctx.io, link, ctx.a) catch continue;
        const slot = std.fs.path.basename(path);
        const model = for (pci.items) |item| {
            if (std.mem.eql(u8, slot, item.label)) {
                const start = if (std.mem.indexOf(u8, item.value, ": ")) |at| at + 2 else 0;
                break item.value[start..];
            }
        } else try vendorId(ctx, path);
        const driver = std.Io.Dir.cwd().realPathFileAlloc(ctx.io, try ctx.fmt("{s}/driver", .{path}), ctx.a) catch "";
        var active = false;
        if (ctx.request.drm) |device| {
            for (try ctx.entries(try ctx.fmt("{s}/drm", .{path}))) |node| {
                const file = try std.fmt.allocPrintSentinel(ctx.a, "/dev/dri/{s}", .{node}, 0);
                var info: c.struct_stat = undefined;
                if (c.stat(file.ptr, &info) == 0 and info.st_mode & c.S_IFMT == c.S_IFCHR and info.st_rdev == device) active = true;
            }
        }
        try gpus.append(ctx.a, .{ .active = active, .model = if (model.len > 0) model else card, .driver = std.fs.path.basename(driver) });
    }
    return .{ .pci = pci.items, .gpus = gpus.items, .drives = try storage(ctx) };
}

fn vendorId(ctx: Context, path: Text) !Text {
    const vendor = try ctx.read(try ctx.fmt("{s}/vendor", .{path}));
    const product = try ctx.read(try ctx.fmt("{s}/device", .{path}));
    if (vendor.len == 0 or product.len == 0) return "";
    return ctx.fmt("{s}:{s}", .{ vendor, product });
}

fn storage(ctx: Context) ![]const protocol.Row {
    var drives: Rows = .empty;
    const root = "/sys/block";
    disk: for (try ctx.entries(root)) |disk| {
        for ([_]Text{ "loop", "ram", "zram", "dm-", "md", "sr" }) |prefix| {
            if (std.mem.startsWith(u8, disk, prefix)) continue :disk;
        }
        const sectors = Context.number(try ctx.read(try ctx.fmt(root ++ "/{s}/size", .{disk})));
        if (sectors == 0) continue;
        const model = try ctx.read(try ctx.fmt(root ++ "/{s}/device/model", .{disk}));
        const gigabytes = @as(f64, @floatFromInt(sectors)) * 512 / 1e9;
        try drives.append(ctx.a, row(disk, try ctx.fmt("{d:.1} GB  {s}", .{ gigabytes, model })));
    }
    return drives.items;
}

fn modules(ctx: Context) ![]const protocol.Row {
    var memory: Rows = .empty;
    const root = "/sys/devices/system/edac/mc";
    for (try ctx.entries(root)) |controller| {
        if (!std.mem.startsWith(u8, controller, "mc")) continue;
        const path = try ctx.fmt(root ++ "/{s}", .{controller});
        for (try ctx.entries(path)) |slot| {
            if (!std.mem.startsWith(u8, slot, "dimm")) continue;
            const size = Context.number(try ctx.read(try ctx.fmt("{s}/{s}/size", .{ path, slot })));
            if (size == 0) continue;
            const kind = try ctx.read(try ctx.fmt("{s}/{s}/dimm_mem_type", .{ path, slot }));
            try memory.append(ctx.a, row(try ctx.fmt("{s} {s}", .{ controller, slot }), try ctx.fmt("{d} MiB  {s}", .{ size, kind })));
        }
    }
    if (memory.items.len != 0) return memory.items;
    // SMBIOS type 17 capacity fields only. Access is often restricted.
    const dmi_root = "/sys/firmware/dmi/entries";
    for (try ctx.entries(dmi_root)) |name| {
        if (!std.mem.startsWith(u8, name, "17-")) continue;
        var raw: [32]u8 = undefined;
        const bytes = std.Io.Dir.cwd().readFile(ctx.io, try ctx.fmt(dmi_root ++ "/{s}/raw", .{name}), &raw) catch continue;
        if (bytes.len < 14 or bytes[1] < 14) continue;
        const size = std.mem.readInt(u16, raw[12..14], .little);
        if (size == 0 or size == 0xffff) continue;
        var capacity: u32 = size & 0x7fff;
        if (size == 0x7fff) {
            if (bytes.len < 32 or bytes[1] < 32) continue;
            capacity = std.mem.readInt(u32, raw[28..32], .little) & 0x7fffffff;
        }
        try memory.append(ctx.a, row(name, try ctx.fmt("{d} {s}", .{ capacity, if (size & 0x8000 == 0) "MiB" else "KiB" })));
    }
    return memory.items;
}

fn usbDevices(ctx: Context, local: bool) ![]const protocol.Row {
    const root = "/sys/bus/usb/devices";
    var devices: Rows = .empty;
    for (try ctx.entries(root)) |name| {
        const path = try ctx.fmt(root ++ "/{s}", .{name});
        const vendor = try ctx.read(try ctx.fmt("{s}/idVendor", .{path}));
        if (vendor.len == 0) continue;
        const product = try ctx.read(try ctx.fmt("{s}/idProduct", .{path}));
        const label = if (local) try ctx.read(try ctx.fmt("{s}/product", .{path})) else "";
        try devices.append(ctx.a, row(try ctx.fmt("{s}:{s}", .{ vendor, product }), if (label.len > 0) label else "USB device"));
    }
    return devices.items;
}

pub fn details(inv: Inventory, ctx: Context, local: bool) ![]const protocol.Group {
    var groups: std.ArrayList(protocol.Group) = .empty;
    const request = ctx.request;
    try groups.append(ctx.a, try ctx.group("Motherboard & firmware", &.{
        row("Board", try dmi(ctx, &.{ "board_vendor", "board_name", "board_version" })),
        row("BIOS", try dmi(ctx, &.{ "bios_vendor", "bios_version", "bios_date" })),
    }));
    const memory = try modules(ctx);
    try groups.append(ctx.a, try ctx.group("Memory modules", if (memory.len == 0) &.{row("Modules", "")} else memory));
    try groups.append(ctx.a, try ctx.group("Storage", if (inv.drives.len == 0) &.{row("Drives", "")} else inv.drives));
    var battery: Rows = .empty;
    try battery.append(ctx.a, row("Battery", if (request.battery) "Present" else "Not detected"));
    if (request.charge) |charge| try battery.append(ctx.a, row("Charge", try ctx.fmt("{d}%", .{charge})));
    if (request.health) |health| try battery.append(ctx.a, row("Health", try ctx.fmt("{d}%", .{health})));
    try groups.append(ctx.a, try ctx.group("Power", battery.items));
    const usb = try usbDevices(ctx, local);
    if (local) {
        try groups.append(ctx.a, try ctx.group("PCI devices", if (inv.pci.len == 0) &.{row("PCI", "")} else inv.pci));
        try groups.append(ctx.a, try ctx.group("USB devices", if (usb.len == 0) &.{row("USB", "")} else usb));
    } else {
        try groups.append(ctx.a, try ctx.group("Devices", &.{
            row("PCI devices", if (inv.pci.len > 0) try ctx.fmt("{d}", .{inv.pci.len}) else ""),
            row("USB devices", if (usb.len > 0) try ctx.fmt("{d}", .{usb.len}) else ""),
        }));
    }
    return groups.items;
}
