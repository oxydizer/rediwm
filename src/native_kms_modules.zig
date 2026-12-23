// Managed-seat components shared by the desktop and the device-free tests.
comptime {
    _ = @import("native_kms_connectors.zig");
    if (@hasDecl(@import("native_scene"), "kms_hdr_create")) {
        _ = @import("native_kms_gpu.zig");
        _ = @import("native_kms_hdr.zig");
    }
}
