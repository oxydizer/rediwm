//! The name of a monitor as wlroots gives it, which is what sessions publish
//! for the greeter. Both ask libdisplay-info.
const std = @import("std");
const hdr_login = @import("../output/hdr_login.zig");

const Info = opaque {};
extern fn di_info_parse_edid(data: [*]const u8, size: usize) ?*Info;
extern fn di_info_destroy(info: *Info) void;
extern fn di_info_get_make(info: *const Info) ?[*:0]u8;
extern fn di_info_get_model(info: *const Info) ?[*:0]u8;
extern fn di_info_get_serial(info: *const Info) ?[*:0]u8;

/// Null: the display does not say who it is.
pub fn identity(edid: []const u8) ?u64 {
    const info = di_info_parse_edid(edid.ptr, edid.len) orelse return null;
    defer di_info_destroy(info);
    const parts = [_]?[*:0]u8{ di_info_get_make(info), di_info_get_model(info), di_info_get_serial(info) };
    defer for (parts) |part| std.c.free(part);
    return hdr_login.identity(vendor(text(parts[0])), text(parts[1]), text(parts[2]));
}

fn text(part: ?[*:0]u8) []const u8 {
    return if (part) |value| std.mem.span(value) else "";
}

/// wlroots uses the bare code of an unknown maker, the library "PNP(ABC)".
fn vendor(make: []const u8) []const u8 {
    return if (make.len == 8 and std.mem.startsWith(u8, make, "PNP(") and make[7] == ')') make[4..7] else make;
}
