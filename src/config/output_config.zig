const std = @import("std");
const output_transform = @import("output_transform.zig");

/// Variable refresh rate (FreeSync, G-Sync Compatible, Adaptive-Sync) per
/// output: on only while a game fills it, never, or always.
pub const AdaptiveSync = enum { off, auto, always };

/// HDR10 output, opt-in per output. An enum so `auto`
/// can follow once tone mapping has been seen on several monitors (D4).
pub const Hdr = enum { off, on };

/// Which way a scrolling workspace's strip runs on this output. `auto`
/// follows the longer side of the usable box, after the transform.
pub const ScrollDirection = enum { auto, horizontal, vertical };

/// SDR content brightness on an HDR output, in nits (cd/m²). The default is
/// the BT.2408 reference white.
pub const sdr_white_default: f32 = 203;
pub const sdr_white_min: f32 = 80;
pub const sdr_white_max: f32 = 1000;

/// Omitted fields retain their saved value. Automatic settings explicitly clear overrides.
pub const Patch = struct {
    output: []const u8 = "",
    width: ?i32 = null,
    height: ?i32 = null,
    refresh_mhz: ?i32 = null,
    x: ?i32 = null,
    y: ?i32 = null,
    scale: ?f32 = null,
    auto_scale: bool = false,
    auto_position: bool = false,
    enabled: ?bool = null,
    primary: ?bool = null,
    transform: ?output_transform.Transform = null,
    adaptive_sync: ?AdaptiveSync = null,
    hdr: ?Hdr = null,
    sdr_white: ?f32 = null,
    scroll_direction: ?ScrollDirection = null,

    pub fn validate(patch: Patch) !void {
        inline for (.{ "width", "height", "refresh_mhz" }) |field| {
            if (@field(patch, field)) |value| if (value <= 0) return error.InvalidOutputConfig;
        }
        if (patch.scale) |scale| {
            if (!std.math.isFinite(scale) or scale < 1 or scale > 3 or patch.auto_scale) return error.InvalidOutputConfig;
        }
        if (patch.sdr_white) |nits| {
            if (!std.math.isFinite(nits) or nits < sdr_white_min or nits > sdr_white_max) return error.InvalidOutputConfig;
        }
        if (patch.auto_position and (patch.x != null or patch.y != null)) return error.InvalidOutputConfig;
        // Leave ample room for output extents and integer layout arithmetic.
        inline for (.{ "x", "y" }) |field| {
            if (@field(patch, field)) |value| if (value < -1_000_000 or value > 1_000_000) return error.InvalidOutputConfig;
        }
        if (patch.width == null and patch.height == null and patch.refresh_mhz == null and
            patch.x == null and patch.y == null and patch.scale == null and !patch.auto_scale and !patch.auto_position and
            patch.enabled == null and patch.primary == null and patch.transform == null and patch.adaptive_sync == null and
            patch.hdr == null and patch.sdr_white == null and patch.scroll_direction == null)
            return error.EmptyOutputConfig;
    }
};
