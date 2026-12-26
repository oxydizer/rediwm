const std = @import("std");
const Record = @import("c_volumes").vol_record;
const text = @import("udisks.zig").text;

/// Desktop and automatic-mount policy, independent of the Files sidebar.
pub fn eligibleRemovable(record: *const Record) bool {
    if (record.policy_flags_known == 0 or record.hint_ignore != 0 or record.hint_system != 0 or record.optical != 0) return false;
    const bus = text(&record.bus);
    const media = text(&record.media);
    return std.mem.eql(u8, bus, "usb") or
        std.mem.eql(u8, bus, "sdio") or
        std.mem.eql(u8, media, "flash_sd") or
        std.mem.eql(u8, media, "flash_sdhc") or
        std.mem.eql(u8, media, "flash_sdxc");
}

/// Automatic admission requires affirmative evidence of an empty MountPoints array.
pub fn eligibleUnmounted(record: *const Record) bool {
    return eligibleRemovable(record) and record.mount_state == 1 and
        text(&record.mount).len == 0 and text(&record.fstype).len != 0;
}
