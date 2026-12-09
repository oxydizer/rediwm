//! HDR on a `Head`: the `[[outputs]] hdr` and
//! `sdr_white` settings, what the display can do, whether the output pass
//! blends it in linear light (phase 2), and the HDR10 signal (phase 3): a
//! 10-bit render format and a PQ/BT.2020 image description committed with a
//! frame encoded for them, night light moved from the gamma table into the
//! encode, software cursors, and client gamma ramps refused. Decided per
//! frame (`hdr_policy.zig`); a refusal is remembered for the mode.

const std = @import("std");
const wlr = @import("wlroots");
const Output = @import("../Output.zig");
const Head = @import("../Head.zig");
const Server = @import("../Server.zig");
const SceneTarget = @import("../scene_outputs.zig").SceneTarget;
const Encode = @import("../scene_output.zig").Encode;
const output_config = @import("config").output_config;
const policy = @import("hdr_policy.zig");
const edid_hdr = @import("edid_hdr.zig");
const hdr_login = @import("../output/hdr_login.zig");
const night_color = @import("../night_light/color.zig");
const log = std.log.scoped(.output);

pub const Mode = output_config.Hdr;

pub const State = struct {
    policy: policy.State = .{},
    /// Software cursors are locked for the signal (wlroots' GLES2 cursor path
    /// cannot convert a cursor to PQ).
    cursor_locked: bool = false,
    /// The EDID's HDR static metadata, read the first time the signal is wanted.
    edid: ?edid_hdr.Static = null,
    edid_read: bool = false,
    /// What the last successful commit on a lit output carried, for the
    /// login snapshot (`hdr_login.observe`).
    evidence: ?hdr_login.Observed = null,
};

fn fourcc(code: *const [4]u8) u32 {
    return @as(u32, code[0]) | @as(u32, code[1]) << 8 | @as(u32, code[2]) << 16 | @as(u32, code[3]) << 24;
}
const format_sdr = fourcc("XR24"); // DRM_FORMAT_XRGB8888, wlroots' default
const formats_10bit = [_]u32{ fourcc("XR30"), fourcc("XB30") }; // XRGB2101010, XBGR2101010

/// HDR is opt-in. With a shown account's published list, the greeter sends
/// the signal only where that account's session committed it on the same
/// monitor in the same mode (`hdr_login.greeterSetting`); otherwise it
/// follows its own config.
fn setting(head: *Head) hdr_login.Setting {
    if (head.server.greeter_hdr) |published| return hdr_login.greeterSetting(published, facts(head));
    const config = Output.configured(head.server, head.wlr_output) orelse return .{};
    return .{ .mode = config.hdr, .sdr_white = config.sdr_white };
}

fn facts(head: *Head) hdr_login.Facts {
    const out = head.wlr_output;
    return .{ .name = std.mem.span(out.name), .identity = identity(out), .width = out.width, .height = out.height, .refresh_mhz = out.refresh };
}

fn identity(out: *wlr.Output) u64 {
    const span = struct {
        fn of(text: ?[*:0]u8) []const u8 {
            return if (text) |value| std.mem.span(value) else "";
        }
    }.of;
    return hdr_login.identity(span(out.make), span(out.model), span(out.serial));
}

/// After a successful commit in a desktop session: what the head now
/// carries is the evidence the greeter may follow. Blanked or client-off
/// outputs are not evidence.
fn record(head: *Head) void {
    const server = head.server;
    if (server.greeter_mode or server.login_appearance_dir == null) return;
    const now = facts(head);
    const lit = (head.wlr_output.enabled and !head.idle_blanked and !head.user_disabled) and !head.power_off;
    const seen: hdr_login.Observed = .{ .on = active(head), .identity = now.identity, .width = now.width, .height = now.height, .refresh_mhz = now.refresh_mhz };
    if (hdr_login.observe(&head.hdr.evidence, lit, seen)) server.queueLoginHdr();
}

/// The configured mode for this head.
pub fn mode(head: *Head) Mode {
    return setting(head).mode;
}

/// The configured SDR white level in nits.
pub fn sdrWhite(head: *Head) f32 {
    return setting(head).sdr_white;
}

/// The white level the signal uses: the setting, capped at the peak the
/// display's EDID suggests for content, when it gives one.
pub fn sdrWhiteSent(head: *Head) f32 {
    const configured = sdrWhite(head);
    const peak = (head.hdr.edid orelse return configured).max_nits orelse return configured;
    return @floatCast(@min(@as(f64, configured), peak));
}

/// The display and driver can take an HDR10 signal: wlroots' DRM backend
/// fills these bits from the EDID and the connector's `Colorspace` and
/// `HDR_OUTPUT_METADATA` properties; other backends leave them empty.
pub fn supported(head: *Head) bool {
    const out = head.wlr_output;
    const pq_value: u32 = @intCast(@backingInt(wlr.color.TransferFunction.st2084_pq));
    const bt2020: u32 = @intCast(@backingInt(wlr.color.NamedPrimaries.bt2020));
    return out.supported_transfer_functions & pq_value != 0 and out.supported_primaries & bt2020 != 0;
}

/// The output has committed an HDR image description.
pub fn active(head: *Head) bool {
    return head.wlr_output.image_description != null;
}

/// The signal the next commit carries, or the output carries now.
pub fn signal(head: *Head) bool {
    return head.hdr.policy.pending orelse active(head);
}

/// The driver would not take the signal in this mode.
pub fn refused(head: *Head) bool {
    return head.hdr.policy.refused;
}

/// The output pass should blend this output in linear light: HDR is on, and
/// the output either can take HDR10 or is headless or nested, where the linear
/// pass, encoded back to sRGB, is how phase 2 is checked without a test hook.
/// A DRM display that cannot take HDR stays as it was.
pub fn linearWanted(head: *Head) bool {
    if (mode(head) != .on) return false;
    return !head.wlr_output.isDrm() or supported(head);
}

fn inputs(head: *Head) policy.Inputs {
    const out = head.wlr_output;
    return .{ .linear = linearWanted(head), .drm = out.isDrm(), .supported = supported(head), .lit = out.enabled and !head.power_off };
}

/// Before a frame: puts a switch of the signal on its state, after a test
/// commit, and has the output pass encode for what the commit will carry.
/// True when the frame must commit for it.
pub fn prepare(head: *Head, state: *wlr.Output.State) bool {
    const out = head.wlr_output;
    const key: policy.Key = .{ .width = out.width, .height = out.height, .refresh = out.refresh, .on = mode(head) == .on };
    var changes = false;
    if (policy.step(&head.hdr.policy, key, inputs(head), active(head))) |on| {
        if (on) {
            readEdid(head);
            if (enable(head, state)) {
                changes = true;
            } else {
                policy.refuse(&head.hdr.policy);
                log.warn("output '{s}': the driver refused an HDR10 signal in this mode; it stays SDR", .{out.name});
            }
        } else {
            state.allow_reconfiguration = true;
            state.setRenderFormat(format_sdr);
            changes = state.setImageDescription(null);
            if (!changes) head.hdr.policy.pending = null;
        }
        // The gamma table changes hands in the same commit: neutral under the
        // signal (night light moves into the encode, a client ramp is
        // refused), night light's again without it.
        if (changes) handOverGamma(head);
    }
    sync(head);
    return changes;
}

fn handOverGamma(head: *Head) void {
    if (signal(head)) if (head.color.external) |control| {
        control.fail();
        head.color.external = null;
    };
    head.color.key = null;
    head.server.night_light.retargetOutput(head);
}

// The first 10-bit format the driver takes with the description, tested
// without a buffer (wlroots allocates one for a render format change).
fn enable(head: *Head, state: *wlr.Output.State) bool {
    const description = imageDescription(head);
    for (formats_10bit) |format| {
        var copy = wlr.Output.State.init();
        defer copy.finish();
        copy.allow_reconfiguration = true;
        copy.setRenderFormat(format);
        if (!copy.setImageDescription(&description)) return false;
        if (!head.wlr_output.testState(&copy)) continue;
        state.allow_reconfiguration = true;
        state.setRenderFormat(format);
        return state.setImageDescription(&description);
    }
    return false;
}

/// PQ on BT.2020, with the display's own suggested range as mastering
/// metadata when its EDID gives one (zero is unknown).
fn imageDescription(head: *Head) wlr.Output.ImageDescription {
    var description: wlr.Output.ImageDescription = .{ .primaries = .bt2020, .transfer_function = .st2084_pq };
    wlr.color.primariesFromNamed(&description.mastering_display_primaries, .bt2020);
    if (head.hdr.edid) |edid| {
        if (edid.max_nits) |nits| {
            description.mastering_luminance.max = nits;
            description.max_cll = nits;
        }
        if (edid.min_nits) |nits| description.mastering_luminance.min = nits;
        if (edid.max_fall_nits) |nits| description.max_fall = nits;
    }
    return description;
}

/// A frame state was committed, or failed to. Only one that carries the
/// switch `prepare` put on it counts; the next `prepare` decides again.
pub fn committed(head: *Head, state: *const wlr.Output.State, success: bool) void {
    if (success) record(head);
    const asked = head.hdr.policy.pending orelse return;
    if (!state.committed.image_description) return;
    policy.committed(&head.hdr.policy, success, active(head));
    const now = active(head);
    const name = head.wlr_output.name;
    if (asked and now) {
        log.info("output '{s}': HDR10 on, SDR white at {d} cd/m²", .{ name, sdrWhiteSent(head) });
    } else if (asked and refused(head)) {
        log.warn("output '{s}': the HDR10 signal did not take; it stays SDR in this mode", .{name});
    } else if (!asked and !now) {
        log.info("output '{s}': HDR10 off", .{name});
    }
    // A switch that did not take hands the gamma table back.
    if (now != asked) handOverGamma(head);
    sync(head);
}

/// Has the output pass blend `output` as wanted and encode for its signal.
/// Each call is cheap; a change repaints the output.
pub fn sync(head: *Head) void {
    const server = head.server;
    // wlroots converts a hardware cursor using the transfer function's
    // reference luminance. Our custom white level and night-light matrix
    // require drawing it into the same linear image as the desktop.
    const software = active(head) and (!server.renderer_hdr_cursor or
        sdrWhiteSent(head) != output_config.sdr_white_default or server.night_light.outputTemperature(head) != 6500);
    if (software != head.hdr.cursor_locked) {
        head.wlr_output.lockSoftwareCursors(software);
        head.hdr.cursor_locked = software;
    }
    _ = server.output_renderer.setLinear(head.scene_target, linearWanted(head));
    _ = server.output_renderer.setEncode(head.scene_target, &encodeFor(head));
}

fn encodeFor(head: *Head) Encode {
    if (!signal(head)) {
        const white = sdrWhite(head);
        return .{ .sdr_white = if (white == output_config.sdr_white_default) 0 else white };
    }
    return .{ .pq = true, .sdr_white = sdrWhiteSent(head), .adjust = night_color.hdrAdjust(head.server.night_light.outputTemperature(head)) };
}

/// Hands the output pass what `sync` would for the display `target` belongs
/// to, before each build (frames and captures alike).
pub fn syncLinear(server: *Server, target: *SceneTarget) void {
    var it = server.heads.iterator(.forward);
    while (it.next()) |head| {
        if (head.scene_target != target) continue;
        sync(head);
        return;
    }
}

/// After a settings change: syncs every output now, which repaints the ones
/// it changes, and asks each for a frame (which switches the signal).
pub fn syncAll(server: *Server) void {
    var it = server.heads.iterator(.forward);
    while (it.next()) |head| {
        sync(head);
        head.wlr_output.scheduleFrame();
    }
}

/// A refused FP16 target or a failed PQ composition must not send SDR pixels
/// under the HDR signal. The next frame restores the SDR format and gamma.
pub fn buildFailed(head: *Head) void {
    policy.refuse(&head.hdr.policy);
    handOverGamma(head);
    head.wlr_output.scheduleFrame();
}

/// Capture from an output-sized composited image. A fullscreen HDR client's
/// scanout buffer can have a crop and has no retained SDR encode of its frame.
pub fn captureBuffer(head: *Head, state: *wlr.Output.State, raw: bool) ?*wlr.Buffer {
    const pq = active(head);
    if (pq) head.wlr_output.lockAttachRender(true);
    defer if (pq) head.wlr_output.lockAttachRender(false);
    if (!head.server.buildOutputState(head.scene_target, state)) return null;
    if (!raw) {
        if (head.server.output_renderer.sdrCopy(head.scene_target)) |buffer| return buffer;
        if (pq) return null;
    }
    return state.buffer;
}

/// The last frame built for this output blended in linear light.
pub fn linear(head: *Head) bool {
    return head.server.output_renderer.linear(head.scene_target);
}

/// The connector's EDID from sysfs (`card*-NAME/edid`, the connected one), once.
fn readEdid(head: *Head) void {
    if (head.hdr.edid_read) return;
    head.hdr.edid_read = true;
    const io = head.server.io;
    var dir = std.Io.Dir.cwd().openDir(io, "/sys/class/drm", .{ .iterate = true }) catch return;
    defer dir.close(io);
    const name = std.mem.span(head.wlr_output.name);
    var it = dir.iterate();
    while (it.next(io) catch return) |entry| {
        const dash = std.mem.indexOfScalar(u8, entry.name, '-') orelse continue;
        if (!std.mem.startsWith(u8, entry.name, "card") or !std.mem.eql(u8, entry.name[dash + 1 ..], name)) continue;
        var path_buf: [300]u8 = undefined;
        var status_buf: [16]u8 = undefined;
        const status_path = std.fmt.bufPrint(&path_buf, "{s}/status", .{entry.name}) catch continue;
        const status = dir.readFile(io, status_path, &status_buf) catch continue;
        if (!std.mem.startsWith(u8, status, "connected")) continue;
        var edid_buf: [4096]u8 = undefined;
        const edid_path = std.fmt.bufPrint(&path_buf, "{s}/edid", .{entry.name}) catch continue;
        const edid = dir.readFile(io, edid_path, &edid_buf) catch continue;
        head.hdr.edid = edid_hdr.parse(edid);
        if (head.hdr.edid) |found| {
            log.info("output '{s}': EDID HDR metadata: PQ {}, peak {?d:.0}, frame average {?d:.0}, min {?d:.3} cd/m²", .{ name, found.pq, found.max_nits, found.max_fall_nits, found.min_nits });
        }
        return;
    }
}
