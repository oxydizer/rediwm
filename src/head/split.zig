//! Splitting a display into monitors (docs/plans/virtual-monitors.md). A split
//! Head shows each monitor through a proxy output (`virtual_output.c`) and
//! leaves the layout itself; an unsplit one shows one Output on its own
//! `wlr_output`. Splits are equal-scale: every monitor has the Head's scale and
//! transform, and starts at a whole logical pixel (`output_split.place`).

const std = @import("std");
const wlr = @import("wlroots");
const Head = @import("../Head.zig");
const Output = @import("../Output.zig");
const output_split = @import("config").output_split;
const virtual_output = @import("../virtual_output.zig");
const log = std.log.scoped(.output);

/// What the configuration asks of this display. The greeter never splits.
pub fn wanted(head: *Head) output_split.Split {
    if (head.server.greeter_mode) return output_split.whole();
    const config = Output.configured(head.server, head.wlr_output) orelse return output_split.whole();
    // Checked when the configuration loaded.
    return output_split.parse(config.split) catch output_split.whole();
}

pub fn isSplit(head: *const Head) bool {
    return head.split.count > 1;
}

fn transformedSize(out: *wlr.Output) [2]i32 {
    var width: c_int = 0;
    var height: c_int = 0;
    out.transformedResolution(&width, &height);
    return .{ width, height };
}

/// The monitors' device boxes, or null when the display stays whole.
fn place(head: *Head, split: *const output_split.Split, buffer: *[output_split.max_monitors]output_split.Box) ?[]const output_split.Box {
    if (split.count <= 1) return null;
    const size = transformedSize(head.wlr_output);
    return output_split.place(split, size[0], size[1], head.wlr_output.scale, buffer) catch |err| {
        log.warn("{s}: cannot split {d}x{d} at scale {d} into {d} monitors ({s}); it stays one monitor", .{
            head.wlr_output.name, size[0], size[1], head.wlr_output.scale, split.count, @errorName(err),
        });
        return null;
    };
}

/// A proxy's mode: its box before the Head's transform.
fn modeSize(transform: @import("wayland").server.wl.Output.Transform, box: output_split.Box) [2]i32 {
    const turned = @intFromEnum(transform) & 1 != 0;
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
    var split = wanted(head);
    var buffer: [output_split.max_monitors]output_split.Box = undefined;
    const boxes = place(head, &split, &buffer) orelse {
        head.split = output_split.whole();
        return Output.create(head.server, head, head.wlr_output, .{ 0, 0 });
    };
    const owner = try backend(head);
    var made: usize = 0;
    for (boxes, 0..) |box, i| {
        createMonitor(head, owner, box, i, boxes.len) catch |err| {
            log.err("{s}: could not create monitor {d}: {}", .{ head.wlr_output.name, i + 1, err });
            continue;
        };
        made += 1;
    }
    if (made == 0) {
        head.split = output_split.whole();
        return Output.create(head.server, head, head.wlr_output, .{ 0, 0 });
    }
    head.split = split;
    log.info("{s}: split into {d} monitors", .{ head.wlr_output.name, made });
}

fn createMonitor(head: *Head, owner: *wlr.Backend, box: output_split.Box, index: usize, count: usize) !void {
    var name: [64]u8 = undefined;
    const mode = modeSize(head.wlr_output.transform, box);
    const proxy = try virtual_output.create(owner, head.wlr_output, .{
        .name = try std.fmt.bufPrintSentinel(&name, "{s}.{d}", .{ head.wlr_output.name, index + 1 }, 0),
        .index = @intCast(index + 1),
        .count = @intCast(count),
        .width = mode[0],
        .height = mode[1],
        .scale = head.wlr_output.scale,
        .origin_x = box.x,
        .origin_y = box.y,
    }, head.server.allocator, head.server.renderer);
    Output.create(head.server, head, proxy, .{ box.x, box.y }) catch |err| {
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

fn same(a: *const output_split.Split, b: *const output_split.Split) bool {
    if (a.count != b.count) return false;
    for (a.slice(), b.slice()) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

/// Splits or merges the display when its configuration changed.
pub fn rebuild(head: *Head) void {
    const split = wanted(head);
    if (same(&split, &head.split)) return;
    log.info("{s}: {d} monitor(s) now, was {d}", .{ head.wlr_output.name, split.count, head.split.count });
    while (head.outputs.first()) |output| destroyOutput(head, output);
    build(head) catch |err| log.err("{s}: could not rebuild its monitors: {}", .{ head.wlr_output.name, err });
}

/// After the Head's mode, scale, transform or enabled state changed: the
/// monitors follow, at their boxes for the new size.
pub fn sync(head: *Head) void {
    if (!isSplit(head)) return;
    var buffer: [output_split.max_monitors]output_split.Box = undefined;
    const boxes = place(head, &head.split, &buffer) orelse return;
    const out = head.wlr_output;
    var i: usize = 0;
    var outputs = head.outputs.iterator(.forward);
    while (outputs.next()) |output| : (i += 1) {
        if (i == boxes.len) break;
        const box = boxes[i];
        const proxy = output.wlr_output;
        const mode = modeSize(out.transform, box);
        var state = wlr.Output.State.init();
        defer state.finish();
        if (proxy.enabled != out.enabled) state.setEnabled(out.enabled);
        if (proxy.width != mode[0] or proxy.height != mode[1] or proxy.refresh != out.refresh) state.setCustomMode(mode[0], mode[1], out.refresh);
        if (proxy.scale != out.scale) state.setScale(out.scale);
        if (proxy.transform != out.transform) state.setTransform(out.transform);
        if (state.committed.enabled or state.committed.mode or state.committed.scale or state.committed.transform) {
            if (!virtual_output.configure(proxy, &state)) log.warn("{s}: could not follow {s}", .{ proxy.name, out.name });
        }
        output.setDeviceOrigin(.{ box.x, box.y });
    }
}
