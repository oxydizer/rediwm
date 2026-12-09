//! A physical display: the `wlr_output` a backend made, and everything that
//! presents frames on it (docs/plans/virtual-monitors.md). The monitors it
//! shows are `Output`s in `outputs`; an unsplit display has one, sharing this
//! `wlr_output`. Frames, commits, presentation, late rendering, fifo latching,
//! tearing, VRR, HDR, colour, blanking and the committed cursor live here;
//! panels, workspaces and layout live on the `Output`.
const std = @import("std");

const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");

const Output = @import("Output.zig");
const Server = @import("Server.zig");
const anim = @import("ui").anim;
const gpa = @import("main.zig").gpa;
const head_frame = @import("head/frame.zig");
const head_late = @import("head/late.zig");
const head_tearing = @import("head/tearing.zig");
const head_vrr = @import("head/vrr.zig");
const head_split = @import("head/split.zig");

const Head = @This();

const log = std.log.scoped(.output);

pub const wlr_color_transform_init_lut_3x1d = wlr.color.transformInitLut3x1d;
pub const wlr_color_transform_unref = wlr.color.transformUnref;

pub const ColorKey = struct {
    temperature: u16,
    gamma_milli: u16,
    gamma_size: usize,
};

pub const ColorStatus = enum {
    neutral,
    pending,
    applied,
    unsupported,
    rejected,
    disabled,
};

pub const OutputColor = struct {
    external: ?*wlr.gamma_control.Control = null,
    transform: ?*wlr.ColorTransform = null,
    key: ?ColorKey = null,
    pending: bool = false,
    status: ColorStatus = .neutral,
    consecutive_failures: u8 = 0,
    logged_unsupported: bool = false,
    logged_rejected: bool = false,

    /// Takes ownership of the replacement transform.
    pub fn replaceTransform(self: *OutputColor, transform: ?*wlr.ColorTransform) void {
        if (self.transform) |old| wlr_color_transform_unref(old);
        self.transform = transform;
    }
};

pub const CursorState = struct {
    cursor: ?*wlr.OutputCursor = null,
    buffer: ?*wlr.Buffer = null,
    x: f64 = 0,
    y: f64 = 0,
    hotspot_x: i32 = 0,
    hotspot_y: i32 = 0,
    enabled: bool = false,
    visible: bool = false,

    pub fn of(wlr_output: *wlr.Output) CursorState {
        const hw = wlr_output.hardware_cursor orelse return .{ .buffer = wlr_output.cursor_front_buffer };
        return .{
            .cursor = hw,
            .buffer = wlr_output.cursor_front_buffer,
            .x = hw.x,
            .y = hw.y,
            .hotspot_x = hw.hotspot_x,
            .hotspot_y = hw.hotspot_y,
            .enabled = hw.enabled,
            .visible = hw.visible,
        };
    }
};

server: *Server,
wlr_output: *wlr.Output,
/// What the output pass draws into: the buffer's damage, scan-out, timelines.
scene_target: *@import("scene_outputs.zig").SceneTarget = undefined,
/// The monitors this display shows (`Output.head_link`), in reading order.
outputs: wl.list.Head(Output, .head_link) = undefined,
/// How the display is split (`head/split.zig`); one monitor unless configured.
split: @import("config").output_split.Split = @import("config").output_split.whole(),
split_override: ?@import("config").output_split.Split = null,
rebuilding_split: bool = false,
capture_only: bool = false,
capture_description: ?[:0]u8 = null,
/// Logical span reserved for the group, and whether its views use different scales.
split_width: ?i32 = null,
mixed_scales: bool = false,
listening: bool = false,
/// server.heads
link: wl.list.Link = undefined,
greeter_commit_seq: ?u32 = null,
greeter_presented: bool = false,
greeter_unveiled: bool = true,
color: OutputColor = .{},
frame_seq: u64 = 0,
// Match a scene buffer, excluding the backend's initial empty modeset.
startup_commit_seq: ?u32 = null,
startup_committing: bool = false,
startup_presented: bool = false,
animation_budget: anim.FrameBudget = .{},
idle_blanked: bool = false,
lid_blanked: bool = false,
/// Turned off by a wlr-output-power-management client (`output_power.zig`):
/// held `idle_blanked` until a client turns it back on.
power_off: bool = false,
user_disabled: bool = false,
/// Paces frames whose output commit was skipped (see `commitIsRedundant`):
/// no page flip is pending then, so this timer stands in for the vblank.
vblank_timer: ?*wl.EventSource = null,
vblank_armed: bool = false,
vblank_target_ns: u64 = 0,
vblank_scene_serial: u64 = 0,
/// A frame event arrived while `vblank_timer` was armed; replay it then.
frame_wanted: bool = false,
/// Last known vblank: a page-flip frame event or a fired `vblank_timer`.
last_vblank_ns: u64 = 0,
flip_pending: bool = false,
/// Latching deadlines passed: a non-tearing buffer commit, or a `vblank_timer`
/// refresh after a skipped commit. fifo-v1 barriers clear on these, never on
/// frame callbacks (late render sends those before it renders).
latch_seq: u64 = 0,
commit_refresh: @import("commit_refresh.zig") = .{},
/// Keep a predicted fixed-refresh frame synchronous until its content is due.
timed_vsync_until: u64 = 0,
/// Late rendering (`head/late.zig`): the decision model, the timer that
/// starts a deferred frame, whether one is waiting (frame events are ignored
/// meanwhile), the plan `runFrame` takes when it runs, and whether the last
/// frame asked for another (an animation) so the next is worth deferring.
late: @import("head/late_render.zig").State = .{},
late_timer: ?*wl.EventSource = null,
late_armed: bool = false,
late_plan: ?@import("head/late_render.zig").Plan = null,
late_animating: bool = false,
/// Decides, once this dispatch's commits are handled, whether client frame
/// callbacks need a frame (`frameCallbacksWanted`).
callback_idle: ?*wl.EventSource = null,
callback_frame_seq: u64 = 0,
/// Asynchronous page flips for a game window (`head/tearing.zig`).
tearing: head_tearing.State = .{},
/// Adaptive sync for the `[[outputs]] adaptive_sync` mode (`head/vrr.zig`).
vrr: head_vrr.State = .{},
/// The HDR10 signal for `[[outputs]] hdr` (`head/hdr.zig`).
hdr: @import("head/hdr.zig").State = .{},
/// An ext-session-lock client waits for this output to commit a locked frame.
lock_commit_pending: bool = false,
/// Hardware cursor state as of the last commit. Atomic DRM applies cursor
/// moves only with a commit, so a change here must not be skipped.
committed_cursor: CursorState = .{},

frame: wl.Listener(*wlr.Output) = .init(handleFrame),
present: wl.Listener(*wlr.Output.event.Present) = .init(handlePresent),
request_state: wl.Listener(*wlr.Output.event.RequestState) = .init(handleRequestState),
destroy: wl.Listener(*wlr.Output) = .init(handleDestroy),

/// The kernel DRM driver of a DRM output when it is a hypervisor's virtual GPU.
fn virtualGpuDriver(wlr_output: *wlr.Output) ?[]const u8 {
    if (!wlr_output.isDrm()) return null;
    const fd = wlr_output.backend.getDrmFd();
    if (fd < 0) return null;
    // struct drm_version; only the name is asked for.
    const Version = extern struct {
        major: c_int = 0,
        minor: c_int = 0,
        patch: c_int = 0,
        name_len: usize,
        name: [*]u8,
        date_len: usize = 0,
        date: ?[*]u8 = null,
        desc_len: usize = 0,
        desc: ?[*]u8 = null,
    };
    // The request number below is Linux's ioctl encoding; the virtual-GPU drivers listed are Linux's too.
    if (comptime @import("builtin").os.tag != .linux) return null;
    const DRM_IOCTL_VERSION = std.os.linux.IOCTL.IOWR('d', 0x00, Version);
    var name: [32]u8 = undefined;
    var version: Version = .{ .name_len = name.len, .name = &name };
    if (std.os.linux.errno(std.os.linux.ioctl(fd, DRM_IOCTL_VERSION, @intFromPtr(&version))) != .SUCCESS) return null;
    const driver = name[0..@min(version.name_len, name.len)];
    for ([_][]const u8{ "vmwgfx", "vboxvideo", "virtio_gpu", "qxl", "bochs-drm", "cirrus", "cirrus-qemu", "hyperv_drm" }) |known| {
        if (std.mem.eql(u8, driver, known)) return known;
    }
    return null;
}

/// Brings up a display the backend enabled, with one monitor covering it.
// The wlr.Output should be destroyed by the caller on failure to trigger cleanup.
pub fn create(server: *Server, wlr_output: *wlr.Output) !void {
    const head = try gpa.create(Head);
    errdefer gpa.destroy(head); // listeners are attached last, so this cannot double-free with handleDestroy
    head.* = .{ .server = server, .wlr_output = wlr_output };
    head.outputs.init();

    if (virtualGpuDriver(wlr_output)) |driver| {
        // These drivers' cursor planes are often invisible in the guest
        // (VMware, VirtualBox): draw the cursor in the frame instead.
        wlr_output.lockSoftwareCursors(true);
        log.info("{s}: software cursor ({s} virtual GPU)", .{ wlr_output.name, driver });
    }
    head.vblank_timer = server.wl_server.getEventLoop().addTimer(*Head, handleVblank, head) catch null;
    errdefer if (head.vblank_timer) |timer| timer.remove();
    head.late_timer = server.wl_server.getEventLoop().addTimer(*Head, lateFire, head) catch null;
    errdefer if (head.late_timer) |timer| timer.remove();
    head.scene_target = try server.scene_outputs.createTarget(wlr_output);
    errdefer head.scene_target.destroy();

    try head_split.build(head);
}

/// Called by `Output.create` where a monitor joins: after everything that can
/// fail, before its first configuration commit. The display starts taking
/// events with its first monitor.
pub fn adopt(head: *Head, output: *Output) void {
    head.outputs.append(output);
    if (head.listening) return;
    head.listening = true;
    head.server.heads.append(head);
    head.wlr_output.events.frame.add(&head.frame);
    head.wlr_output.events.present.add(&head.present);
    head.wlr_output.events.request_state.add(&head.request_state);
    head.wlr_output.events.destroy.add(&head.destroy);
}

pub const isSplit = head_split.isSplit;
pub const syncSplit = head_split.sync;
pub const rebuildSplit = head_split.rebuild;
pub const acceptsSplitState = head_split.acceptsState;

pub fn fromWlr(server: *Server, output: *const wlr.Output) ?*Head {
    var heads = server.heads.iterator(.forward);
    while (heads.next()) |head| if (head.wlr_output == output) return head;
    return null;
}

pub fn isBuiltinPanel(head: *const Head) bool {
    return Output.isBuiltinPanel(std.mem.span(head.wlr_output.name));
}

fn handleDestroy(listener: *wl.Listener(*wlr.Output), _: *wlr.Output) void {
    const head: *Head = @fieldParentPtr("destroy", listener);
    if (head.server.capture_mgr) |mgr| mgr.stopForOutput(head.wlr_output, @import("capture/manager.zig").failure_output_destroyed);
    if (head.server.capture_socket) |socket| socket.withdrawHead(head, false);
    head.server.world.overview.cancel(&head.server.world);
    head_tearing.deinit(head);
    head_vrr.deinit(head);
    while (head.outputs.first()) |output| head_split.destroyOutput(head, output);
    head.scene_target.destroy();
    head.color.replaceTransform(null);
    if (head.vblank_timer) |timer| timer.remove();
    if (head.late_timer) |timer| timer.remove();
    if (head.callback_idle) |idle| idle.remove();
    head.link.remove();
    head.frame.link.remove();
    head.present.link.remove();
    head.request_state.link.remove();
    head.destroy.link.remove();
    gpa.destroy(head);
}

pub fn setIdleBlanked(head: *Head, requested: bool) bool {
    const blanked = requested or head.lid_blanked;
    if (head.user_disabled) return false;
    if (head.idle_blanked == blanked) return true;
    head.commit_refresh = .{};
    head.idle_blanked = blanked;
    var state = wlr.Output.State.init();
    defer state.finish();
    if (blanked) {
        if (head.lock_commit_pending) {
            // A dark output shows nothing to hide from a lock client.
            head.lock_commit_pending = false;
            if (head.server.locker) |lock| lock.outputCovered();
        }
        var outputs = head.outputs.iterator(.forward);
        while (outputs.next()) |output| {
            if (output.volume_popup) |popup| popup.close();
            if (head.server.switcher.output == output) head.server.switcher.cancel();
            output.osd.hide();
        }
        state.setEnabled(false);
        const ok = head.wlr_output.commitState(&state);
        if (ok) head_split.sync(head);
        if (!ok) {
            head.idle_blanked = false;
            log.err("setIdleBlanked: disabling commit failed for {s}", .{head.wlr_output.name});
        } else if (head.server.capture_mgr) |cm| {
            // A disabled output stops getting frame commits, so any capture
            // session on it would otherwise hang waiting for a frame that
            // never completes (docs/screen-sharing.md's failure contract:
            // "Output idle blanking -> Initially close affected monitor
            // streams").
            cm.stopForOutput(head.wlr_output, @import("capture/manager.zig").failure_output_idle);
            outputs = head.outputs.iterator(.forward);
            while (outputs.next()) |output| cm.stopForOutput(output.wlr_output, @import("capture/manager.zig").failure_output_idle);
        }
        return ok;
    } else {
        state.setEnabled(true);
        state.setScale(head.wlr_output.scale);
        // Wake the mode that was in use, including backend-requested modes.
        if (head.wlr_output.current_mode) |mode| {
            state.setMode(mode);
        } else {
            state.setCustomMode(head.wlr_output.width, head.wlr_output.height, head.wlr_output.refresh);
        }
        const ok = head.wlr_output.commitState(&state);
        if (ok) {
            var outputs = head.outputs.iterator(.forward);
            while (outputs.next()) |output| output.applyConfig();
            Output.syncLayout(head.server);
            @import("head/gamma.zig").refresh(head);
            head.wlr_output.scheduleFrame();
        } else {
            head.idle_blanked = true;
            log.err("setIdleBlanked: enabling commit failed for {s}", .{head.wlr_output.name});
        }
        return ok;
    }
}

// head/frame.zig
pub const commitFrameState = head_frame.commitFrameState;
pub const commitIsRedundant = head_frame.commitIsRedundant;
pub const refreshPeriodNs = head_frame.refreshPeriodNs;
pub const deferFrameDone = head_frame.deferFrameDone;
pub const handleVblank = head_frame.handleVblank;
pub const frameCallbacksWanted = head_frame.frameCallbacksWanted;
pub const sendFrameDone = head_frame.sendFrameDone;
pub const handleFrame = head_frame.handleFrame;
pub const runFrame = head_frame.runFrame;
pub const setDisplayMode = head_frame.setDisplayMode;
pub const handleRequestState = head_frame.handleRequestState;
pub const handlePresent = head_frame.handlePresent;
pub const startupVisible = head_frame.startupVisible;

// head/late.zig
pub const lateFire = head_late.fire;

// head/tearing.zig
pub const tearingAllowed = head_tearing.allowed;
pub const queueTearing = head_tearing.queue;
