//! Splitting a display into monitors (docs/plans/virtual-monitors.md). A split
//! Head shows each monitor through a proxy output (`virtual_output.c`) and
//! leaves the layout itself; an unsplit one shows one Output on its own
//! `wlr_output`. A monitor inherits the Head's transform and can override its
//! scale. The physical rectangles and logical layout are placed together.

const std = @import("std");
const wlr = @import("wlroots");
const Head = @import("../Head.zig");
const Output = @import("../Output.zig");
const output_split = @import("config").output_split;
const placement = output_split.placement;
const auto_place = @import("../output/auto_place.zig");
const virtual_output = @import("../virtual_output.zig");
const log = std.log.scoped(.output);

/// What the configuration asks of this display. The greeter never splits.
pub fn wanted(head: *Head) output_split.Split {
    if (head.server.greeter_mode) return output_split.whole();
    if (head.split_override) |split| return split;
    if (head.server.config.screen_layouts.get(std.mem.span(head.wlr_output.name))) |split| return split;
    const config = Output.configured(head.server, head.wlr_output) orelse return output_split.whole();
    // Checked when the configuration loaded.
    return output_split.parse(config.split) catch output_split.whole();
}

pub fn isSplit(head: *const Head) bool {
    return head.split.count > 1;
}

/// Check proposed physical geometry before it can invalidate active views.
pub fn acceptsState(head: *const Head, state: *const wlr.Output.State) bool {
    if (!isSplit(head) or !(state.committed.mode or state.committed.scale or state.committed.transform)) return true;
    const out = head.wlr_output;
    var size = [2]i32{ out.width, out.height };
    if (state.committed.mode) {
        size = if (state.mode_type == .fixed)
            .{ state.mode.?.width, state.mode.?.height }
        else
            .{ state.custom_mode.width, state.custom_mode.height };
    }
    const transform = if (state.committed.transform) state.transform else out.transform;
    if (@backingInt(transform) & 1 != 0) std.mem.swap(i32, &size[0], &size[1]);
    const scale = if (state.committed.scale) state.scale else out.scale;
    _ = placement.place(&head.split, size[0], size[1], scale) catch return false;
    return true;
}

fn transformedSize(out: *wlr.Output) [2]i32 {
    var width: c_int = 0;
    var height: c_int = 0;
    out.transformedResolution(&width, &height);
    return .{ width, height };
}

/// The monitors' device boxes, or null when the display stays whole.
fn place(head: *Head, split: *const output_split.Split) ?placement.Placement {
    if (split.count <= 1) return null;
    const size = transformedSize(head.wlr_output);
    return placement.place(split, size[0], size[1], head.wlr_output.scale) catch |err| {
        log.warn("{s}: cannot place {d} monitors on {d}x{d} with the configured scales ({s})", .{
            head.wlr_output.name, split.count, size[0], size[1], @errorName(err),
        });
        return null;
    };
}

/// A proxy's mode: its box before the Head's transform.
fn modeSize(transform: @import("wayland").server.wl.Output.Transform, box: output_split.Box) [2]i32 {
    const turned = @backingInt(transform) & 1 != 0;
    return if (turned) .{ box.height, box.width } else .{ box.width, box.height };
}

fn backend(head: *Head) !*wlr.Backend {
    if (head.server.virtual_backend) |existing| return existing;
    const created = try virtual_output.createBackend(head.server.wl_server.getEventLoop());
    head.server.virtual_backend = created;
    return created;
}

/// Creates the display's monitors as the configuration asks. Never fails once
/// a monitor exists: a monitor that cannot be made is left out.
pub fn build(head: *Head) !void {
    const split = wanted(head);
    const placed = place(head, &split) orelse return buildWhole(head);
    {
        // Publish the panel capture global only after every proxy has copied
        // the original display description.
        head.rebuilding_split = true;
        defer head.rebuilding_split = false;
        try buildPlacement(head, split, &placed);
    }
    sync(head);
    Output.syncLayout(head.server);
}

fn buildPlacement(head: *Head, split: output_split.Split, placed: *const placement.Placement) !void {
    const owner = try backend(head);
    head.split = split;
    head.split_width = placed.width;
    head.mixed_scales = placed.mixed;
    var made: usize = 0;
    for (placed.slice()) |monitor| {
        createMonitor(head, owner, monitor, placed.count) catch |err| {
            log.err("{s}: could not create monitor {d}: {}", .{ head.wlr_output.name, monitor.index + 1, err });
            continue;
        };
        made += 1;
    }
    if (made == 0) return buildWhole(head);
    log.info("{s}: split into {d} monitors", .{ head.wlr_output.name, made });
}

fn buildWhole(head: *Head) !void {
    head.split = output_split.whole();
    head.split_width = null;
    head.mixed_scales = false;
    return Output.create(head.server, head, head.wlr_output, null);
}

fn createMonitor(head: *Head, owner: *wlr.Backend, monitor: placement.Monitor, count: usize) !void {
    var name: [64]u8 = undefined;
    const box = monitor.device;
    const index = monitor.index;
    const mode = modeSize(head.wlr_output.transform, box);
    const proxy = try virtual_output.create(owner, head.wlr_output, .{
        .name = try std.fmt.bufPrintSentinel(&name, "{s}.{d}", .{ head.wlr_output.name, index + 1 }, 0),
        .index = @intCast(index + 1),
        .count = @intCast(count),
        .width = mode[0],
        .height = mode[1],
        .scale = monitor.scale,
        .origin_x = box.x,
        .origin_y = box.y,
        .capture_buffer = @import("../capture/sdr.zig").proxyBuffer,
    }, head.server.allocator, head.server.renderer);
    Output.create(head.server, head, proxy, monitor) catch |err| {
        proxy.destroy();
        return err;
    };
}

/// Takes one monitor away, and its proxy.
pub fn destroyOutput(head: *Head, output: *Output) void {
    const proxy = if (output.wlr_output != head.wlr_output) output.wlr_output else null;
    output.destroy();
    if (proxy) |out| out.destroy();
}

/// Splits or merges the display when its configuration changed.
pub fn rebuild(head: *Head) void {
    const split = wanted(head);
    apply(head, split) catch |err| log.warn("{s}: could not change the split: {}", .{ head.wlr_output.name, err });
}

pub fn geometry(head: *Head, split: *const output_split.Split) !?placement.Placement {
    if (split.count <= 1) return null;
    const size = transformedSize(head.wlr_output);
    return try placement.place(split, size[0], size[1], head.wlr_output.scale);
}

pub fn apply(head: *Head, split: output_split.Split) !void {
    if (split.eql(&head.split)) return;
    const placed = try geometry(head, &split);
    if (split.count == head.split.count) {
        const server = head.server;
        const Fullscreen = struct { top: *@import("../Toplevel.zig"), output: *Output };
        const a = @import("../main.zig").gpa;
        var fullscreen: std.ArrayList(Fullscreen) = .empty;
        defer fullscreen.deinit(a);
        if (!server.world.workspaces.active and !split.rectsEql(&head.split)) {
            var windows = server.world.toplevels.iterator(.forward);
            while (windows.next()) |top| {
                if (!top.fullscreen or !top.in_world) continue;
                const output = top.currentOutput() orelse continue;
                if (output.head == head) try fullscreen.append(a, .{ .top = top, .output = output });
            }
        }
        head.split = split;
        if (placed) |boxes| syncPlacement(head, &boxes);
        server.applyTaskbarPosition();
        for (fullscreen.items) |item| item.top.setFullscreenOn(item.output);
        head.wlr_output.scheduleFrame();
        return;
    }
    if (placed != null) _ = try backend(head);
    const previous = head.split;
    const old_boxes = try geometry(head, &previous);
    const cc = if (head.server.input.open_control_center) |cc|
        if (Output.fromWlr(cc.wlr_output)) |output| (if (output.head == head) cc else null) else null
    else
        null;
    if (cc) |settings| settings.wlr_output = head.wlr_output;
    head.rebuilding_split = true;
    defer {
        head.rebuilding_split = false;
        sync(head);
        if (cc) |settings| {
            if (head.outputs.first() orelse head.server.getDefaultOutput()) |output| settings.adoptOutput(output.wlr_output);
        }
        head.server.applyTaskbarPosition();
        if (head.server.xwayland) |xwayland| xwayland.refreshScale();
        head.scene_target.damageWhole();
    }
    replace(head, split, placed) catch |err| {
        replace(head, previous, old_boxes) catch |restore_err| {
            log.err("{s}: could not restore its previous split: {}", .{ head.wlr_output.name, restore_err });
        };
        return err;
    };
}

fn replace(head: *Head, split: output_split.Split, placed: ?placement.Placement) !void {
    if (head.server.capture_mgr) |mgr| mgr.stopForOutput(head.wlr_output, @import("../capture/manager.zig").failure_output_destroyed);
    if (head.server.capture_socket) |socket| socket.withdrawHead(head, true);
    while (head.outputs.first()) |output| destroyOutput(head, output);
    head.split = output_split.whole();
    if (placed) |boxes| try buildPlacement(head, split, &boxes) else try buildWhole(head);
    var count: usize = 0;
    var outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |_| count += 1;
    if (count != split.count) return error.MonitorCreationFailed;
}

/// After the Head's mode, scale, transform or enabled state changed: the
/// monitors follow, at their boxes for the new size.
pub fn sync(head: *Head) void {
    if (!isSplit(head) or head.rebuilding_split) return;
    const placed = place(head, &head.split) orelse return;
    syncPlacement(head, &placed);
}

fn syncPlacement(head: *Head, placed: *const placement.Placement) void {
    const out = head.wlr_output;
    const server = head.server;
    var carry: ?auto_place.Carry = null;
    defer if (carry) |*windows| windows.deinit();
    var outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        const monitor = placed.monitors[output.monitor_index];
        const box = monitor.device;
        const proxy = output.wlr_output;
        const mode = modeSize(out.transform, box);
        var state = wlr.Output.State.init();
        defer state.finish();
        if (proxy.enabled != out.enabled) state.setEnabled(out.enabled);
        if (proxy.width != mode[0] or proxy.height != mode[1] or proxy.refresh != out.refresh) state.setCustomMode(mode[0], mode[1], out.refresh);
        if (proxy.scale != monitor.scale) state.setScale(monitor.scale);
        if (proxy.transform != out.transform) state.setTransform(out.transform);
        const origin = [2]i32{ box.x, box.y };
        const offset = [2]i32{ monitor.layout.x, monitor.layout.y };
        const geometry_changed = state.committed.mode or state.committed.scale or state.committed.transform or
            !std.meta.eql(output.device_origin, origin) or !std.meta.eql(output.layout_offset, offset);
        if (geometry_changed and carry == null) {
            carry = auto_place.Carry.begin(server);
            head.scene_target.damageWhole();
        }
        if (state.committed.scale) @import("../input/cursor.zig").loadOutputScale(&server.input, monitor.scale);
        if (state.committed.enabled or state.committed.mode or state.committed.scale or state.committed.transform) {
            if (!virtual_output.configure(proxy, &state)) {
                log.warn("{s}: could not follow {s}", .{ proxy.name, out.name });
                continue;
            }
        }
        output.layout_offset = offset;
        output.setDeviceOrigin(origin);
    }
    head.split_width = placed.width;
    head.mixed_scales = placed.mixed;
    if (carry) |*windows| {
        outputs = head.outputs.iterator(.forward);
        while (outputs.next()) |output| {
            if (auto_place.savedPosition(server, output.wlr_output)) |at| {
                _ = server.output_layout.add(output.wlr_output, at[0], at[1]) catch {};
            }
        }
        auto_place.arrange(server);
        windows.finish(server);
        if (server.xwayland) |xwayland| xwayland.refreshScale();
    }
}
