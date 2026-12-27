//! Make, model and serial number of a connected display.
const std = @import("std");
const c = @import("native_scene");
const edid_name = @import("output/edid_name.zig");

pub fn read(fd: c_int, connector: u32, info: *c.struct_desktop_output_info) void {
    const id = edidBlob(fd, connector) orelse return;
    const blob: *c.drmModePropertyBlobRes = c.drmModeGetPropertyBlob(fd, id) orelse return;
    defer c.drmModeFreePropertyBlob(blob);
    const name = edid_name.parse(@as([*]const u8, @ptrCast(blob.data.?))[0..blob.length]) orelse return;
    @memcpy(info.model[0..name.model.len], &name.model);
    @memcpy(info.serial[0..name.serial.len], &name.serial);
    const alloc = std.heap.c_allocator;
    const list = vendors(alloc);
    defer if (list) |bytes| alloc.free(bytes);
    const make = (if (list) |bytes| edid_name.vendor(bytes, name.pnp) else null) orelse &name.pnp;
    const length = @min(make.len, info.make.len - 1);
    @memcpy(info.make[0..length], make[0..length]);
}

/// From hwdata, which wlroots compiles in. Without it the letters have to do.
fn vendors(alloc: std.mem.Allocator) ?[]u8 {
    const fd = c.open("/usr/share/hwdata/pnp.ids", c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    const bytes = alloc.alloc(u8, 256 * 1024) catch return null;
    var length: usize = 0;
    while (length < bytes.len) {
        const count = c.read(fd, bytes[length..].ptr, bytes.len - length);
        if (count <= 0) break;
        length += @intCast(count);
    }
    return alloc.realloc(bytes, length) catch {
        alloc.free(bytes);
        return null;
    };
}

fn edidBlob(fd: c_int, connector: u32) ?u32 {
    const props: *c.drmModeObjectProperties = c.drmModeObjectGetProperties(fd, connector, c.DRM_MODE_OBJECT_CONNECTOR) orelse return null;
    defer c.drmModeFreeObjectProperties(props);
    for (0..props.count_props) |i| {
        const entry: *c.drmModePropertyRes = c.drmModeGetProperty(fd, props.props[i]) orelse continue;
        defer c.drmModeFreeProperty(entry);
        if (c.strcmp(&entry.name, "EDID") == 0) return if (props.prop_values[i] == 0) null else @truncate(props.prop_values[i]);
    }
    return null;
}
