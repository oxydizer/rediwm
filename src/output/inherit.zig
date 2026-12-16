//! The frame on screen when an output comes up, kept as the start veil
//! instead of black (`plans/greeter-handover.md`, stages 4 and 5). Only when
//! rediwm-dm says another owner's frame is up (`dm_handoff.active`): for a
//! session beside the greeter, the greeter's last frame (its account
//! wallpaper); for the first greeter or an autologin session at boot,
//! Plymouth's deactivated splash (XR24, so it is not the enabling buffer of
//! an HDR commit, but the veil still fades from it).
//!
//! * `capture`, before the commit that enables the output: that frame as a
//!   dmabuf buffer (`output_inherit.c`). `hdr.commitEnabling` commits it as
//!   the enabling commit's buffer when its format and size fit, so turning
//!   the output on changes nothing on screen.
//! * `attach`, after `Output.create`: a scene node above the desktop showing
//!   that buffer, tagged PQ/BT.2020 for a 10-bit (HDR) frame, so the output
//!   pass converts it like HDR client content. `Reveal` fades this node out
//!   where it would fade a black veil (`setVeil`), then `release` drops it.
//!   Night light follows that fade from neutral (the greeter has none) to its
//!   temperature, so the hand-over has no colour step.
//!
//! Anything that fails leaves the black veil, as before.

const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const Output = @import("../Output.zig");

const log = std.log.scoped(.output);

extern fn rediwm_output_inherit_frame(output: *wlr.Output) ?*wlr.Buffer;
extern fn rediwm_output_inherited_format(buffer: *wlr.Buffer) u32;

pub const format = rediwm_output_inherited_format;

fn fourcc(code: *const [4]u8) u32 {
    return @as(u32, code[0]) | @as(u32, code[1]) << 8 | @as(u32, code[2]) << 16 | @as(u32, code[3]) << 24;
}

/// The 10-bit formats `hdr.zig` uses for the HDR10 signal.
fn tenBit(code: u32) bool {
    return code == fourcc("XR30") or code == fourcc("XB30") or code == fourcc("AR30") or code == fourcc("AB30");
}

/// The frame left on `wlr_output`'s CRTC, with one reference for the caller.
pub fn capture(wlr_output: *wlr.Output) ?*wlr.Buffer {
    if (!@import("../session/dm_handoff.zig").active()) return null;
    const buffer = rediwm_output_inherit_frame(wlr_output) orelse {
        log.info("output {s}: no frame to inherit; starting from black", .{wlr_output.name});
        return null;
    };
    log.info("output {s}: inherited the frame on screen ({d}x{d})", .{ wlr_output.name, buffer.width, buffer.height });
    return buffer;
}

/// Shows `buffer` over the whole output until `release`. The node keeps its
/// own reference.
pub fn attach(output: *Output, buffer: *wlr.Buffer) void {
    const server = output.server;
    const node = server.overlay_tree.createSceneBuffer(buffer) catch return;
    const box = output.cached_box;
    node.node.setPosition(box.x, box.y);
    node.setDestSize(box.width, box.height);
    node.setFilterMode(.bilinear);
    // A 10-bit frame is the greeter's HDR10 signal: PQ on BT.2020. Anything
    // else (Plymouth's XR24 splash, an SDR greeter) is sRGB.
    const hdr = tenBit(format(buffer));
    node.transfer_function = @intCast(@backingInt(if (hdr) wlr.color.TransferFunction.st2084_pq else wlr.color.TransferFunction.gamma22));
    node.primaries = @intCast(@backingInt(if (hdr) wlr.color.NamedPrimaries.bt2020 else wlr.color.NamedPrimaries.srgb));
    node.node.touch();
    node.node.raiseToTop();
    output.inherited = node;
}

/// For `Reveal`: show the inherited frame at `alpha` in place of the black
/// veil. False when this output has none.
pub fn setOpacity(output: *Output, alpha: f32) bool {
    const node = output.inherited orelse return false;
    node.setOpacity(alpha);
    if (alpha == 0) release(output);
    // Night light eases in as the frame fades (`NightLight.outputTemperature`);
    // the HDR encode reads it each frame, the gamma table needs a retarget.
    output.server.night_light.retargetOutput(output);
    return true;
}

pub fn release(output: *Output) void {
    const node = output.inherited orelse return;
    output.inherited = null;
    node.node.destroy();
}
