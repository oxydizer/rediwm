//! Make, model and serial number of a connected display.
const std = @import("std");
const c = @import("native_scene");
const edid_name = @import("output/edid_name.zig");

pub fn read(fd: c_int, connector: u32, info: *c.struct_desktop_output_info) void {
    const edid = @import("native_kms_frame.zig").property(fd, connector, c.DRM_MODE_OBJECT_CONNECTOR, "EDID") orelse return;
    if (edid.value == 0) return;
    const blob: *c.drmModePropertyBlobRes = c.drmModeGetPropertyBlob(fd, @truncate(edid.value)) orelse return;
    defer c.drmModeFreePropertyBlob(blob);
    const bytes: [*]const u8 = @ptrCast(blob.data orelse return);
    const name = edid_name.parse(bytes[0..blob.length]) orelse return;
    @memcpy(info.vendor[0..name.pnp.len], &name.pnp);
    @memcpy(info.model[0..name.model.len], &name.model);
    @memcpy(info.serial[0..name.serial.len], &name.serial);
}
