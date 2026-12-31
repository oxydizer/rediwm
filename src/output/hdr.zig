//! HDR on an `Output`: the `[[outputs]] hdr` and
//! `sdr_white` settings, what the display can do, whether the output pass
//! blends it in linear light (phase 2), and the HDR10 signal (phase 3): a
//! 10-bit render format and a PQ/BT.2020 image description committed with a
//! frame encoded for them, night light moved from the gamma table into the
//! encode, software cursors, and client gamma ramps refused. Decided per
//! frame (`hdr_policy.zig`); a refusal is remembered for the mode. A commit
//! that turns an output on carries the signal already (`commitEnabling`).

const std = @import("std");
const wlr = @import("wlroots");
const Output = @import("../Output.zig");
const Server = @import("../Server.zig");
const SceneOutput = @import("../scene_outputs.zig").SceneOutput;
const Encode = @import("../scene_output.zig").Encode;
const output_config = @import("config").output_config;
const policy = @import("hdr_policy.zig");
const edid_hdr = @import("edid_hdr.zig");
const hdr_login = @import("hdr_login.zig");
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
const xr30 = fourcc("XR30"); // XRGB2101010
const xb30 = fourcc("XB30"); // XBGR2101010

/// HDR is opt-in. With a shown account's published list, the greeter sends
/// the signal only where that account's session committed it on the same
/// monitor in the same mode (`hdr_login.greeterSetting`); otherwise it
/// follows its own config.
fn setting(output: *Output) hdr_login.Setting {
    return settingFor(output.server, output.wlr_output, facts(output));
}

/// `setting` for an output that has no `Output` yet, in the mode `now` gives.
fn settingFor(server: *Server, out: *wlr.Output, now: hdr_login.Facts) hdr_login.Setting {
    if (server.greeter_outputs) |published| return hdr_login.greeterSetting(published, now);
    const config = Output.configured(server, out) orelse return .{};
    return .{ .mode = config.hdr, .sdr_white = config.sdr_white };
}

fn facts(output: *Output) hdr_login.Facts {
    const out = output.wlr_output;
    return factsAt(out, .{ out.width, out.height, out.refresh });
}

/// The output in a display mode: width, height and refresh (mHz).
fn factsAt(out: *wlr.Output, display_mode: [3]i32) hdr_login.Facts {
    return .{ .name = std.mem.span(out.name), .identity = identity(out), .width = display_mode[0], .height = display_mode[1], .refresh_mhz = display_mode[2] };
}

pub fn identity(out: *wlr.Output) u64 {
    const span = struct {
        fn of(text: ?[*:0]u8) []const u8 {
            return if (text) |value| std.mem.span(value) else "";
        }
    }.of;
    return hdr_login.identity(span(out.make), span(out.model), span(out.serial));
}

/// After a successful commit in a desktop session: what the output now
/// carries is the evidence the greeter may follow. Blanked or client-off
/// outputs are not evidence.
fn record(output: *Output) void {
    const server = output.server;
    if (server.greeter_mode or server.login_appearance_dir == null) return;
    const now = facts(output);
    const lit = output.isAvailable() and !output.power_off;
    const seen: hdr_login.Observed = .{ .on = active(output), .identity = now.identity, .width = now.width, .height = now.height, .refresh_mhz = now.refresh_mhz, .scale = output.wlr_output.scale };
    if (hdr_login.observe(&output.hdr.evidence, lit, seen)) server.queueLoginHdr();
}

/// The configured mode for this output.
pub fn mode(output: *Output) Mode {
    return setting(output).mode;
}

/// The configured SDR white level in nits.
pub fn sdrWhite(output: *Output) f32 {
    return setting(output).sdr_white;
}

/// The white level the signal uses: the setting, capped at the peak the
/// display's EDID suggests for content, when it gives one.
pub fn sdrWhiteSent(output: *Output) f32 {
    const configured = sdrWhite(output);
    const peak = (output.hdr.edid orelse return configured).max_nits orelse return configured;
    return @floatCast(@min(@as(f64, configured), peak));
}

/// The display and driver can take an HDR10 signal: wlroots' DRM backend
/// fills these bits from the EDID and the connector's `Colorspace` and
/// `HDR_OUTPUT_METADATA` properties; other backends leave them empty.
pub fn supported(output: *Output) bool {
    return supportedBy(output.wlr_output);
}

fn supportedBy(out: *wlr.Output) bool {
    const pq_value: u32 = @intCast(@backingInt(wlr.color.TransferFunction.st2084_pq));
    const bt2020: u32 = @intCast(@backingInt(wlr.color.NamedPrimaries.bt2020));
    return out.supported_transfer_functions & pq_value != 0 and out.supported_primaries & bt2020 != 0;
}

/// The output has committed an HDR image description.
pub fn active(output: *Output) bool {
    return output.wlr_output.image_description != null;
}

/// The signal the next commit carries, or the output carries now.
pub fn signal(output: *Output) bool {
    return output.hdr.policy.pending orelse active(output);
}

/// The driver would not take the signal in this mode.
pub fn refused(output: *Output) bool {
    return output.hdr.policy.refused;
}

/// The output pass should blend this output in linear light: HDR is on, and
/// the output either can take HDR10 or is headless or nested, where the linear
/// pass, encoded back to sRGB, is how phase 2 is checked without a test hook.
/// A DRM display that cannot take HDR stays as it was.
pub fn linearWanted(output: *Output) bool {
    return linearFor(mode(output), output.wlr_output);
}

fn linearFor(setting_mode: Mode, out: *wlr.Output) bool {
    if (setting_mode != .on) return false;
    return !out.isDrm() or supportedBy(out);
}

fn inputs(output: *Output) policy.Inputs {
    const out = output.wlr_output;
    return inputsFor(mode(output), out, out.enabled and !output.power_off);
}

fn inputsFor(setting_mode: Mode, out: *wlr.Output, lit: bool) policy.Inputs {
    return .{ .linear = linearFor(setting_mode, out), .drm = out.isDrm(), .supported = supportedBy(out), .lit = lit };
}

fn keyFor(setting_mode: Mode, display_mode: [3]i32) policy.Key {
    return .{ .width = display_mode[0], .height = display_mode[1], .refresh = display_mode[2], .on = setting_mode == .on };
}

/// Before a frame: puts a switch of the signal on its state, after a test
/// commit, and has the output pass encode for what the commit will carry.
/// True when the frame must commit for it.
pub fn prepare(output: *Output, state: *wlr.Output.State) bool {
    const out = output.wlr_output;
    const key = keyFor(mode(output), .{ out.width, out.height, out.refresh });
    var changes = false;
    if (policy.step(&output.hdr.policy, key, inputs(output), active(output))) |on| {
        if (on) {
            readEdid(output);
            const description = imageDescription(output);
            if (enableFormat(out, state, &description, null, output.server.renderer_policy.prefer_xb30)) {
                changes = true;
            } else {
                policy.refuse(&output.hdr.policy);
                log.warn("output '{s}': the driver refused an HDR10 signal in this mode; it stays SDR", .{out.name});
            }
        } else {
            state.allow_reconfiguration = true;
            state.setRenderFormat(format_sdr);
            changes = state.setImageDescription(null);
            if (!changes) output.hdr.policy.pending = null;
        }
        // The gamma table changes hands in the same commit: neutral under the
        // signal (night light moves into the encode, a client ramp is
        // refused), night light's again without it.
        if (changes) handOverGamma(output);
    }
    sync(output);
    return changes;
}

fn handOverGamma(output: *Output) void {
    if (signal(output)) if (output.color.external) |control| {
        control.fail();
        output.color.external = null;
    };
    output.color.key = null;
    output.server.night_light.retargetOutput(output);
}

/// What a commit that turned an output on did about the signal. Fed by
/// `commitEnabling`, kept across its calls for one output (the EDID is read
/// once), and handed to the `Output` by `adopt`.
pub const Enabling = struct {
    /// The mode the commit asked for, with the setting.
    key: policy.Key = .{},
    /// The settings and the display want the signal in that mode.
    wanted: bool = false,
    /// A refusal for `key` is already known: the signal is not tried.
    refused: bool = false,
    /// The signal was tested and committed, and did not take.
    tried: bool = false,
    /// The commit carried the signal.
    on: bool = false,
    edid: ?edid_hdr.Static = null,
    edid_read: bool = false,
    /// The frame left on screen (`inherit.capture`): committed as the
    /// enabling commit's buffer when its format and size fit, so turning the
    /// output on shows no black buffer.
    inherited: ?*wlr.Buffer = null,
};

/// Width, height and refresh (mHz) of the mode `state` commits.
fn pendingMode(out: *wlr.Output, state: *const wlr.Output.State) [3]i32 {
    if (!state.committed.mode) return .{ out.width, out.height, out.refresh };
    return switch (state.mode_type) {
        .fixed => if (state.mode) |m| .{ m.width, m.height, m.refresh } else .{ out.width, out.height, out.refresh },
        .custom => .{ state.custom_mode.width, state.custom_mode.height, state.custom_mode.refresh },
    };
}

/// Commits `base`, a state that turns `out` on, carrying the HDR10 signal
/// when the settings and display want it in that mode (the rules `prepare`
/// follows, for a lit output), so the output is not lit SDR and switched a
/// frame later: each switch is a full modeset on some drivers. Without a
/// 10-bit format the driver takes, or when that commit fails, `base` is
/// committed SDR. An output that still carries the signal and should not is
/// switched off in the same commit. Otherwise `base` is committed as it is.
pub fn commitEnabling(server: *Server, out: *wlr.Output, base: *wlr.Output.State, result: *Enabling) bool {
    const display_mode = pendingMode(out, base);
    const setting_mode = settingFor(server, out, factsAt(out, display_mode)).mode;
    const key = keyFor(setting_mode, display_mode);
    if (!std.meta.eql(key, result.key)) result.refused = false;
    result.key = key;
    result.wanted = policy.wanted(inputsFor(setting_mode, out, true));
    result.tried = false;
    result.on = false;
    var attempt = wlr.Output.State.init();
    defer attempt.finish();
    if (result.wanted and !result.refused) {
        if (!result.edid_read) {
            result.edid = readEdidFor(server, out);
            result.edid_read = true;
        }
        const description = describe(result.edid);
        if (attempt.copy(base) and enableFormat(out, &attempt, &description, base, server.renderer_policy.prefer_xb30)) {
            if (commitWith(server, out, &attempt, result.inherited)) {
                result.on = out.image_description != null;
                // Accepted but not shown: refused, as `policy.committed` would.
                result.tried = !result.on;
                return true;
            }
        }
        result.tried = true;
    } else if (!result.wanted and (out.image_description != null or out.render_format != format_sdr)) {
        if (attempt.copy(base)) {
            attempt.allow_reconfiguration = true;
            attempt.setRenderFormat(format_sdr);
            if (attempt.setImageDescription(null) and commitWith(server, out, &attempt, result.inherited)) return true;
        }
    }
    return commitWith(server, out, base, result.inherited);
}

/// Commits `state`, with `inherited` as its buffer when that buffer has the
/// state's mode size and render format; if that commit fails, or the buffer
/// does not fit, without it (wlroots then allocates a black one).
fn commitWith(server: *Server, out: *wlr.Output, state: *const wlr.Output.State, inherited: ?*wlr.Buffer) bool {
    const buffer = inherited orelse return server.prompt_capture.commitOrdinary(out, state);
    const display_mode = pendingMode(out, state);
    const render_format = if (state.committed.render_format) state.render_format else out.render_format;
    if (buffer.width == display_mode[0] and buffer.height == display_mode[1] and
        @import("inherit.zig").format(buffer) == render_format)
    {
        var with = wlr.Output.State.init();
        defer with.finish();
        if (with.copy(state)) {
            with.setBuffer(buffer);
            if (server.prompt_capture.commitOrdinary(out, &with)) return true;
            log.info("output '{s}': the inherited frame did not commit; enabling with a black frame", .{out.name});
        }
    }
    return server.prompt_capture.commitOrdinary(out, state);
}

/// After a successful `commitEnabling`: the `Output` looks as though
/// `prepare` had made the switch. The policy will not switch again on the
/// first frame, the frame is encoded for the signal, the gamma table changes
/// hands, the switch is logged, and a refusal is remembered for the mode.
/// `was_active`: the output carried the signal before the commit.
pub fn adopt(output: *Output, result: Enabling, was_active: bool) void {
    if (result.edid_read and !output.hdr.edid_read) {
        output.hdr.edid = result.edid;
        output.hdr.edid_read = true;
    }
    output.hdr.policy = .{ .key = result.key };
    if (result.wanted and !result.on) policy.refuse(&output.hdr.policy);
    const name = output.wlr_output.name;
    const now = active(output);
    if (result.tried) log.warn("output '{s}': the driver refused an HDR10 signal in this mode; it stays SDR", .{name});
    if (now != was_active) {
        if (now) {
            log.info("output '{s}': HDR10 on, SDR white at {d} cd/m²", .{ name, sdrWhiteSent(output) });
        } else {
            log.info("output '{s}': HDR10 off", .{name});
        }
        handOverGamma(output);
    }
    record(output);
    sync(output);
}

/// `commitEnabling` for an `Output` that is turned back on (idle wake, a
/// re-enabled display), then `adopt`.
pub fn commitEnablingOutput(output: *Output, state: *wlr.Output.State) bool {
    const held = output.hdr.policy;
    var result: Enabling = .{ .key = held.key, .refused = held.refused, .edid = output.hdr.edid, .edid_read = output.hdr.edid_read };
    const was_active = active(output);
    if (!commitEnabling(output.server, output.wlr_output, state, &result)) return false;
    adopt(output, result, was_active);
    return true;
}

// The first 10-bit format the driver takes with the description, tested
// without a buffer (wlroots allocates one for a render format change). The
// test carries only the switch, or with `base` also what `base` commits (the
// mode and enable of a commit that turns the output on).
fn enableFormat(out: *wlr.Output, state: *wlr.Output.State, description: *const wlr.Output.ImageDescription, base: ?*const wlr.Output.State, prefer_xb30: bool) bool {
    const formats = if (prefer_xb30) [_]u32{ xb30, xr30 } else [_]u32{ xr30, xb30 };
    for (formats) |format| {
        var copy = wlr.Output.State.init();
        defer copy.finish();
        if (base) |whole| if (!copy.copy(whole)) return false;
        copy.allow_reconfiguration = true;
        copy.setRenderFormat(format);
        if (!copy.setImageDescription(description)) return false;
        if (!out.testState(&copy)) continue;
        state.allow_reconfiguration = true;
        state.setRenderFormat(format);
        return state.setImageDescription(description);
    }
    return false;
}

/// PQ on BT.2020, with the display's own suggested range as mastering
/// metadata when its EDID gives one (zero is unknown).
fn imageDescription(output: *Output) wlr.Output.ImageDescription {
    return describe(output.hdr.edid);
}

fn describe(static: ?edid_hdr.Static) wlr.Output.ImageDescription {
    var description: wlr.Output.ImageDescription = .{ .primaries = .bt2020, .transfer_function = .st2084_pq };
    wlr.color.primariesFromNamed(&description.mastering_display_primaries, .bt2020);
    if (static) |edid| {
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
pub fn committed(output: *Output, state: *const wlr.Output.State, success: bool) void {
    if (success) record(output);
    const asked = output.hdr.policy.pending orelse return;
    if (!state.committed.image_description) return;
    policy.committed(&output.hdr.policy, success, active(output));
    const now = active(output);
    const name = output.wlr_output.name;
    if (asked and now) {
        log.info("output '{s}': HDR10 on, SDR white at {d} cd/m²", .{ name, sdrWhiteSent(output) });
    } else if (asked and refused(output)) {
        log.warn("output '{s}': the HDR10 signal did not take; it stays SDR in this mode", .{name});
    } else if (!asked and !now) {
        log.info("output '{s}': HDR10 off", .{name});
    }
    // A switch that did not take hands the gamma table back.
    if (now != asked) handOverGamma(output);
    sync(output);
}

/// Has the output pass blend `output` as wanted and encode for its signal.
/// Each call is cheap; a change repaints the output.
pub fn sync(output: *Output) void {
    if (!output.server.prompt_capture.ordinaryAllowed()) return;
    const server = output.server;
    const scene_output = server.scene_outputs.get(output.wlr_output) orelse return;
    // wlroots converts a hardware cursor using the transfer function's
    // reference luminance. Our custom white level and night-light matrix
    // require drawing it into the same linear image as the desktop.
    const software = active(output) and (!server.renderer_policy.hdr_cursor or
        sdrWhiteSent(output) != output_config.sdr_white_default or server.night_light.outputTemperature(output) != 6500);
    if (software != output.hdr.cursor_locked) {
        output.wlr_output.lockSoftwareCursors(software);
        output.hdr.cursor_locked = software;
    }
    _ = server.output_renderer.setLinear(scene_output, linearWanted(output));
    _ = server.output_renderer.setEncode(scene_output, &encodeFor(output));
}

fn encodeFor(output: *Output) Encode {
    if (!signal(output)) {
        const white = sdrWhite(output);
        return .{ .sdr_white = if (white == output_config.sdr_white_default) 0 else white };
    }
    return .{ .pq = true, .sdr_white = sdrWhiteSent(output), .adjust = night_color.hdrAdjust(output.server.night_light.outputTemperature(output)) };
}

/// Hands the output pass what `sync` would for the output `scene_output`
/// draws, before each build (frames and captures alike).
pub fn syncLinear(server: *Server, scene_output: *SceneOutput) void {
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (server.scene_outputs.get(output.wlr_output) != scene_output) continue;
        sync(output);
        return;
    }
}

/// After a settings change: syncs every output now, which repaints the ones
/// it changes, and asks each for a frame (which switches the signal).
pub fn syncAll(server: *Server) void {
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        sync(output);
        output.wlr_output.scheduleFrame();
    }
}

/// A refused FP16 target or a failed PQ composition must not send SDR pixels
/// under the HDR signal. The next frame restores the SDR format and gamma.
pub fn buildFailed(output: *Output) void {
    policy.refuse(&output.hdr.policy);
    handOverGamma(output);
    output.wlr_output.scheduleFrame();
}

/// Capture needs output-space pixels. A scanout buffer can have a crop,
/// a pending acquire point and a release that only a real flip can signal.
pub fn captureBuffer(output: *Output, scene_output: *SceneOutput, state: *wlr.Output.State, raw: bool) ?*wlr.Buffer {
    const wants_pq = active(output);
    output.wlr_output.lockAttachRender(true);
    defer output.wlr_output.lockAttachRender(false);
    if (!output.server.buildOutputState(scene_output, state)) return null;
    if (!raw) {
        if (output.server.output_renderer.sdrCopy(scene_output)) |buffer| return buffer;
        if (wants_pq) return null;
    }
    return state.buffer;
}

/// The last frame built for this output blended in linear light.
pub fn linear(output: *Output) bool {
    const scene_output = output.server.scene_outputs.get(output.wlr_output) orelse return false;
    return output.server.output_renderer.linear(scene_output);
}

/// The connector's EDID from sysfs (`card*-NAME/edid`, the connected one), once.
fn readEdid(output: *Output) void {
    if (output.hdr.edid_read) return;
    output.hdr.edid_read = true;
    output.hdr.edid = readEdidFor(output.server, output.wlr_output);
}

fn readEdidFor(server: *Server, out: *wlr.Output) ?edid_hdr.Static {
    const io = server.io;
    var dir = std.Io.Dir.cwd().openDir(io, "/sys/class/drm", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    const name = std.mem.span(out.name);
    var entries = dir.iterate();
    while (entries.next(io) catch return null) |entry| {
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
        const parsed = edid_hdr.parse(edid);
        if (parsed) |found| {
            log.info("output '{s}': EDID HDR metadata: PQ {}, peak {?d:.0}, frame average {?d:.0}, min {?d:.3} cd/m²", .{ name, found.pq, found.max_nits, found.max_fall_nits, found.min_nits });
        }
        return parsed;
    }
    return null;
}
