const i18n = @import("i18n");
const std = @import("std");
const posix = std.posix;
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const sn = @import("../node.zig");

const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Toplevel = @import("../Toplevel.zig");
const protocol = @import("../ipc/protocol.zig");
const worker = @import("worker.zig");
const log = std.log.scoped(.screenshot);

const DRM_FORMAT_ARGB8888: u32 = 0x34325241;

pub const PendingJob = struct {
    job_id: u64,
    client_id: ?u64 = null,
    request_id: ?protocol.RequestId = null,
    output: *Output,
    output_name: []const u8,
    capture_mode: []const u8,
    window_id: ?u64 = null,
    path: ?[]const u8,
    include_cursor: bool,
    crop_box: ?wlr.Box, // logical box relative to output
    is_device_crop: bool = false,
    device_crop: ?protocol.RectData = null,
    /// `path` is the shared default-destination base; see `worker.Job`.
    auto_path: bool = false,
};

pub const Manager = struct {
    server: *Server,
    allocator: std.mem.Allocator,
    worker_pool: *worker.WorkerPool,
    pending_jobs: std.ArrayList(PendingJob),
    frame_seq: u64 = 1,

    pub fn create(server: *Server, allocator: std.mem.Allocator) !*Manager {
        const mgr = try allocator.create(Manager);
        errdefer allocator.destroy(mgr);

        const pool = try worker.WorkerPool.init(allocator, server.wl_server.getEventLoop(), onWorkerComplete);
        errdefer pool.deinit();

        mgr.* = .{
            .server = server,
            .allocator = allocator,
            .worker_pool = pool,
            .pending_jobs = std.ArrayList(PendingJob).empty,
        };
        global_mgr = mgr;
        return mgr;
    }

    pub fn deinit(mgr: *Manager) void {
        mgr.worker_pool.deinit();
        for (mgr.pending_jobs.items) |*job| {
            mgr.allocator.free(job.output_name);
            mgr.allocator.free(job.capture_mode);
            if (job.path) |path| mgr.allocator.free(path);
        }
        mgr.pending_jobs.deinit(mgr.allocator);
        global_mgr = null;
        mgr.allocator.destroy(mgr);
    }

    pub fn cancelForPrompt(mgr: *Manager) void {
        while (mgr.pending_jobs.pop()) |pending| {
            var job = pending;
            failJob(&job, "AuthenticationActive");
        }
    }

    pub fn cancelForOutput(mgr: *Manager, output: *Output) void {
        var idx: usize = 0;
        while (idx < mgr.pending_jobs.items.len) {
            if (mgr.pending_jobs.items[idx].output == output) {
                var job = mgr.pending_jobs.orderedRemove(idx);
                failJob(&job, "Output disconnected");
            } else idx += 1;
        }
    }

    pub fn cancelForClient(mgr: *Manager, client_id: u64) void {
        var idx: usize = 0;
        while (idx < mgr.pending_jobs.items.len) {
            if (mgr.pending_jobs.items[idx].client_id == client_id) {
                const job = mgr.pending_jobs.orderedRemove(idx);
                mgr.allocator.free(job.output_name);
                mgr.allocator.free(job.capture_mode);
                if (job.path) |path| mgr.allocator.free(path);
            } else {
                idx += 1;
            }
        }
    }

    /// Interactive captures snapshot the destination preference at request time.
    /// In clipboard-only mode this never resolves or creates a screenshot folder.
    /// IPC requests keep their explicit path or base64 result independently.
    pub fn queuePickerRequest(mgr: *Manager, params: protocol.ScreenshotParams, reply_allocator: std.mem.Allocator) !protocol.Response {
        if (mgr.server.screenshot_save_pending) return .{ .err = "Busy" };
        var request = params;
        const base = if (mgr.server.config.compositor.screenshot_save_to_disk) blk: {
            const destination = @import("../capture/destination.zig");
            const now_ns = std.Io.Clock.real.now(mgr.server.io).nanoseconds;
            break :blk try destination.defaultDestination(mgr.allocator, mgr.server.io, mgr.server.environ, destination.screenshot, @intCast(@divTrunc(now_ns, std.time.ns_per_s)));
        } else null;
        defer if (base) |path| mgr.allocator.free(path);
        request.path = base;
        return mgr.queueRequest(request, reply_allocator, null, null, base != null);
    }

    pub fn queueRequest(
        mgr: *Manager,
        params: protocol.ScreenshotParams,
        reply_allocator: std.mem.Allocator,
        client_id: ?u64,
        request_id: ?protocol.RequestId,
        auto_path: bool,
    ) !protocol.Response {
        if (mgr.server.locker != null) return .{ .err = "SessionLocked" };
        if (mgr.server.prompt_capture.blocked or mgr.server.polkit_dialog != null) return .{ .err = "AuthenticationActive" };
        if (mgr.pending_jobs.items.len + mgr.worker_pool.outstanding >= worker.WorkerPool.max_jobs) {
            return .{ .err = "Busy" };
        }

        // Validate mode
        const mode_str = params.mode orelse if (params.window_id != null) "visible-region" else "output";

        if (!std.mem.eql(u8, mode_str, "output") and
            !std.mem.eql(u8, mode_str, "visible-region") and
            !std.mem.eql(u8, mode_str, "isolated-window") and
            !std.mem.eql(u8, mode_str, "window-content"))
        {
            const msg = try std.fmt.allocPrint(reply_allocator, "InvalidMode: unknown mode {s}", .{mode_str});
            return .{ .err = msg };
        }

        // Validate output
        const target_output: *Output = if (params.output) |name|
            mgr.server.findOutputByName(name) orelse {
                const msg = try std.fmt.allocPrint(reply_allocator, "UnknownOutput: {s}", .{name});
                return .{ .err = msg };
            }
        else
            mgr.server.getDefaultOutput() orelse return .{ .err = "NoOutput" };

        var out_box: wlr.Box = undefined;
        mgr.server.output_layout.getBox(target_output.wlr_output, &out_box);

        var crop_box: ?wlr.Box = null;
        var is_device_crop: bool = false;
        var dev_crop: ?protocol.RectData = null;

        if (params.crop) |crop| {
            const coord_space = params.crop_space orelse "logical";
            if (std.mem.eql(u8, coord_space, "device")) {
                is_device_crop = true;
                dev_crop = .{
                    .x = crop.x,
                    .y = crop.y,
                    .width = crop.width,
                    .height = crop.height,
                };
            } else {
                crop_box = .{
                    .x = crop.x,
                    .y = crop.y,
                    .width = crop.width,
                    .height = crop.height,
                };
            }
        }

        if (std.mem.eql(u8, mode_str, "visible-region")) {
            const win_id = params.window_id orelse return .{ .err = "InvalidRequest: visible-region mode requires window_id" };
            const toplevel = mgr.server.findToplevelById(win_id) orelse {
                const msg = try std.fmt.allocPrint(reply_allocator, "UnknownWindow: {d}", .{win_id});
                return .{ .err = msg };
            };

            if (toplevel.minimized) return .{ .err = "WindowIsMinimized" };
            if (!toplevel.isMapped()) return .{ .err = "WindowNotVisible" };

            // Decorated frame geometry
            const origin = mgr.server.world.toLayout(@floatFromInt(toplevel.x), @floatFromInt(toplevel.y));
            const corner = mgr.server.world.toLayout(@floatFromInt(toplevel.x + toplevel.chrome_width), @floatFromInt(toplevel.y + toplevel.chrome_height));
            const win_x: i32 = @intFromFloat(@round(origin.x));
            const win_y: i32 = @intFromFloat(@round(origin.y));
            const win_w: i32 = @as(i32, @intFromFloat(@round(corner.x))) - win_x;
            const win_h: i32 = @as(i32, @intFromFloat(@round(corner.y))) - win_y;

            // Intersect with output logical box
            const ix = @max(win_x, out_box.x);
            const iy = @max(win_y, out_box.y);
            const ix2 = @min(win_x + win_w, out_box.x + out_box.width);
            const iy2 = @min(win_y + win_h, out_box.y + out_box.height);

            if (ix2 <= ix or iy2 <= iy) {
                return .{ .err = "WindowNotVisible" };
            }

            // Store relative to output origin
            crop_box = .{
                .x = ix - out_box.x,
                .y = iy - out_box.y,
                .width = ix2 - ix,
                .height = iy2 - iy,
            };
        } else if (std.mem.eql(u8, mode_str, "isolated-window")) {
            const win_id = params.window_id orelse return .{ .err = "InvalidRequest: isolated-window mode requires window_id" };
            const toplevel = mgr.server.findToplevelById(win_id) orelse {
                const msg = try std.fmt.allocPrint(reply_allocator, "UnknownWindow: {d}", .{win_id});
                return .{ .err = msg };
            };

            if (toplevel.minimized) return .{ .err = "WindowIsMinimized" };
            if (!toplevel.isMapped()) return .{ .err = "WindowNotVisible" };

            const shadow_margin: i32 = @intFromFloat(@ceil(@import("ui").theme.global.shadow_size));
            // A shadow that follows the light can fall to either side or up.
            const shadow_offset = @import("ui").theme.global.shadowOffset();
            const extra_left: i32 = @intFromFloat(@ceil(@max(0, -shadow_offset[0])));
            const extra_right: i32 = @intFromFloat(@ceil(@max(0, shadow_offset[0])));
            const extra_top: i32 = @intFromFloat(@ceil(@max(0, -shadow_offset[1])));
            const origin = mgr.server.world.toLayout(@floatFromInt(toplevel.x), @floatFromInt(toplevel.y));
            const corner = mgr.server.world.toLayout(@floatFromInt(toplevel.x + toplevel.chrome_width), @floatFromInt(toplevel.y + toplevel.chrome_height));
            const win_x: i32 = @as(i32, @intFromFloat(@round(origin.x))) - shadow_margin - extra_left;
            const win_y: i32 = @as(i32, @intFromFloat(@round(origin.y))) - shadow_margin - extra_top;
            const win_w: i32 = @as(i32, @intFromFloat(@round(corner.x))) - @as(i32, @intFromFloat(@round(origin.x))) + 2 * shadow_margin + extra_left + extra_right;
            const win_h: i32 = @as(i32, @intFromFloat(@round(corner.y))) - @as(i32, @intFromFloat(@round(origin.y))) + 2 * shadow_margin + extra_top + @as(i32, @intFromFloat(@ceil(shadow_offset[1])));

            const ix = @max(win_x, out_box.x);
            const iy = @max(win_y, out_box.y);
            const ix2 = @min(win_x + win_w, out_box.x + out_box.width);
            const iy2 = @min(win_y + win_h, out_box.y + out_box.height);

            if (ix2 <= ix or iy2 <= iy) {
                return .{ .err = "WindowNotVisible" };
            }

            crop_box = .{
                .x = ix - out_box.x,
                .y = iy - out_box.y,
                .width = ix2 - ix,
                .height = iy2 - iy,
            };
        }

        if (std.mem.eql(u8, mode_str, "window-content")) {
            const id = params.window_id orelse return .{ .err = "InvalidRequest: window-content mode requires window_id" };
            const top = mgr.server.findToplevelById(id) orelse return .{ .err = "UnknownWindow" };
            if (!selectableWindow(top)) return .{ .err = "WindowNotVisible" };
            if (params.crop != null or params.include_cursor) return .{ .err = "InvalidRequest: window-content mode captures only the window" };
        }

        // Validate an explicitly chosen path. The shared default destination
        // (auto_path) has no final name until the worker publishes past
        // collisions, so it is not checked here.
        if (!auto_path) if (params.path) |path| {
            if (!std.fs.path.isAbsolute(path)) {
                return .{ .err = "InvalidPath: compositor path must be absolute" };
            }

            // Check if destination file exists
            if (std.posix.openat(std.posix.AT.FDCWD, path, .{}, 0)) |fd| {
                _ = std.posix.system.close(fd);
                const msg = try std.fmt.allocPrint(reply_allocator, "FileExists: {s}", .{path});
                return .{ .err = msg };
            } else |_| {}
        };

        const job_id = mgr.server.prompt_capture.admitScreenshot() catch |err| return .{ .err = @errorName(err) };

        const out_name = std.mem.span(target_output.wlr_output.name);
        const dup_out_name = try mgr.allocator.dupe(u8, out_name);
        errdefer mgr.allocator.free(dup_out_name);

        const dup_mode = try mgr.allocator.dupe(u8, mode_str);
        errdefer mgr.allocator.free(dup_mode);

        const dup_path = if (params.path) |path| try mgr.allocator.dupe(u8, path) else null;
        errdefer if (dup_path) |path| mgr.allocator.free(path);

        try mgr.pending_jobs.append(mgr.allocator, .{
            .job_id = job_id,
            .client_id = client_id,
            .request_id = request_id,
            .output = target_output,
            .output_name = dup_out_name,
            .capture_mode = dup_mode,
            .window_id = params.window_id,
            .path = dup_path,
            .auto_path = auto_path,
            .include_cursor = params.include_cursor,
            .crop_box = crop_box,
            .is_device_crop = is_device_crop,
            .device_crop = dev_crop,
        });

        target_output.wlr_output.scheduleFrame();
        return .{ .ok = .async_pending };
    }

    pub fn handleOutputFrame(mgr: *Manager, output: *Output) bool {
        var idx: usize = 0;
        while (idx < mgr.pending_jobs.items.len) {
            if (mgr.pending_jobs.items[idx].output == output) {
                var job = mgr.pending_jobs.orderedRemove(idx);
                const offscreen = std.mem.eql(u8, job.capture_mode, "window-content");
                mgr.processPendingJob(&job);
                // Requests for the same output can coalesce into one frame.
                // Only one readback runs per frame, including on a quiet desktop.
                for (mgr.pending_jobs.items) |next| {
                    if (next.output == output) {
                        output.wlr_output.scheduleFrame();
                        break;
                    }
                }
                // A client-content screenshot never commits an output frame.
                // Let the normal presenter draw this output, including the
                // freshly dismissed picker, even if offscreen capture fails.
                return !offscreen;
            } else {
                idx += 1;
            }
        }
        return false;
    }

    fn readJobPixels(
        mgr: *Manager,
        job: *PendingJob,
        output: *@import("../scene_outputs.zig").SceneOutput,
        state: *wlr.Output.State,
        isolated: bool,
        box: wlr.Box,
    ) ![]u32 {
        var hidden: std.ArrayList(*sn.Node) = .empty;
        defer hidden.deinit(mgr.allocator);
        if (isolated) {
            // Collect everything before changing the scene. An allocation failure
            // must leave even the last window visible.
            for ([_]*sn.Node{ &mgr.server.background_tree.node, &mgr.server.taskbar_tree.node, &mgr.server.overlay_tree.node }) |node| {
                if (node.enabled) try hidden.append(mgr.allocator, node);
            }
            var windows = mgr.server.world.toplevels.iterator(.forward);
            while (windows.next()) |window| {
                if (job.window_id == null or window.id == job.window_id.?) continue;
                for ([_]*sn.Node{ &window.frame_tree.node, &window.shadow_tree.node }) |node| {
                    if (node.enabled) try hidden.append(mgr.allocator, node);
                }
            }
            for (hidden.items) |node| node.setEnabled(false);
            mgr.server.world.syncPresentation();
        }
        defer if (isolated) {
            for (hidden.items) |node| node.setEnabled(true);
            mgr.server.world.syncPresentation();
        };

        const buffer = @import("../output/hdr.zig").captureBuffer(job.output, output, state, false) orelse return error.NoBuffer;
        const texture = wlr.Texture.fromBuffer(mgr.server.renderer, buffer) orelse return error.NoTexture;
        defer texture.destroy();
        const width: u32 = @intCast(box.width);
        const height: u32 = @intCast(box.height);
        const pixels = try mgr.allocator.alloc(u32, width * height);
        errdefer mgr.allocator.free(pixels);
        var options: wlr.Texture.ReadPixelsOptions = .{
            .data = pixels.ptr,
            .format = DRM_FORMAT_ARGB8888,
            .stride = width * 4,
            .dst_x = 0,
            .dst_y = 0,
            .src_box = box,
        };
        if (!texture.readPixels(&options)) return error.ReadFailed;
        return pixels;
    }

    fn processWindowJob(mgr: *Manager, job: *PendingJob) void {
        // The picker stored an ID, not a Toplevel pointer; a close, minimize,
        // workspace change or lock between click and frame must not capture a
        // replacement or unrelated surface.
        const top = mgr.server.findToplevelById(job.window_id.?) orelse {
            failJob(job, "WindowNotVisible");
            return;
        };
        if (!selectableWindow(top)) {
            failJob(job, "WindowNotVisible");
            return;
        }
        const all = @import("../capture/window_source.zig").screenshotPixels(mgr.allocator, mgr.server, top, job.output.wlr_output.scale) catch |err| {
            failJob(job, @errorName(err));
            return;
        };
        mgr.worker_pool.enqueue(.{
            .job_id = job.job_id,
            .client_id = job.client_id,
            .request_id = job.request_id,
            .width = all.width,
            .height = all.height,
            .output_name = job.output_name,
            .capture_mode = job.capture_mode,
            .frame_seq = job.output.frame_seq,
            .path = job.path,
            .auto_path = job.auto_path,
            .pixels = all.pixels,
            .crop_applied = null,
        }) catch {
            mgr.allocator.free(all.pixels);
            failJob(job, "CaptureFailed: worker queue full");
        };
    }

    fn processPendingJob(mgr: *Manager, job: *PendingJob) void {
        if (mgr.server.prompt_capture.blocked or mgr.server.polkit_dialog != null) {
            failJob(job, "AuthenticationActive");
            return;
        }
        if (mgr.server.locker != null) {
            failJob(job, "SessionLocked");
            return;
        }
        if (std.mem.eql(u8, job.capture_mode, "window-content")) {
            mgr.processWindowJob(job);
            return;
        }
        const scene_output = mgr.server.scene_outputs.get(job.output.wlr_output) orelse {
            log.err("processPendingJob: no scene output for {s}", .{job.output_name});
            failJob(job, "CaptureFailed: missing scene output");
            return;
        };

        const is_isolated = std.mem.eql(u8, job.capture_mode, "isolated-window");
        const scale = job.output.wlr_output.scale;
        const buf_w: u32 = @intCast(job.output.wlr_output.width);
        const buf_h: u32 = @intCast(job.output.wlr_output.height);

        var dev_x: u32 = 0;
        var dev_y: u32 = 0;
        var dev_w: u32 = buf_w;
        var dev_h: u32 = buf_h;

        if (job.is_device_crop and job.device_crop != null) {
            const device_crop = job.device_crop.?;
            dev_x = if (device_crop.x < 0) 0 else @intCast(device_crop.x);
            dev_y = if (device_crop.y < 0) 0 else @intCast(device_crop.y);
            const dw: u32 = if (device_crop.width < 0) 0 else @intCast(device_crop.width);
            const dh: u32 = if (device_crop.height < 0) 0 else @intCast(device_crop.height);
            dev_w = if (dev_x + dw > buf_w) (if (buf_w > dev_x) buf_w - dev_x else 0) else dw;
            dev_h = if (dev_y + dh > buf_h) (if (buf_h > dev_y) buf_h - dev_y else 0) else dh;
        } else if (job.crop_box) |crop_box| {
            const dx = @as(f32, @floatFromInt(crop_box.x)) * scale;
            const dy = @as(f32, @floatFromInt(crop_box.y)) * scale;
            const dw = @as(f32, @floatFromInt(crop_box.width)) * scale;
            const dh = @as(f32, @floatFromInt(crop_box.height)) * scale;

            dev_x = @as(u32, @intFromFloat(@round(dx)));
            dev_y = @as(u32, @intFromFloat(@round(dy)));
            dev_w = @as(u32, @intFromFloat(@round(dx + dw))) - dev_x;
            dev_h = @as(u32, @intFromFloat(@round(dy + dh))) - dev_y;

            if (dev_x + dev_w > buf_w) dev_w = if (buf_w > dev_x) buf_w - dev_x else 0;
            if (dev_y + dev_h > buf_h) dev_h = if (buf_h > dev_y) buf_h - dev_y else 0;
        }

        if (dev_w == 0 or dev_h == 0) {
            failJob(job, "CaptureFailed: zero-size crop box");
            return;
        }
        if (@as(u64, dev_w) * dev_h > 32_000_000) {
            failJob(job, "CaptureFailed: image exceeds 32M pixel limit");
            return;
        }

        var state = wlr.Output.State.init();
        defer state.finish();
        const pixels = mgr.readJobPixels(job, scene_output, &state, is_isolated, .{
            .x = @intCast(dev_x),
            .y = @intCast(dev_y),
            .width = @intCast(dev_w),
            .height = @intCast(dev_h),
        }) catch |err| {
            failJob(job, switch (err) {
                error.OutOfMemory => "OutOfMemory",
                error.NoBuffer => "CaptureFailed: missing frame buffer",
                error.NoTexture => "CaptureFailed: texture creation failed",
                error.ReadFailed => "CaptureFailed: readPixels failed",
            });
            return;
        };

        if (is_isolated) {
            // Render full normal scene cleanly
            var state_normal = wlr.Output.State.init();
            defer state_normal.finish();
            if (mgr.server.buildOutputState(scene_output, &state_normal)) {
                if (!job.output.commitFrameState(&state_normal)) {
                    log.err("processPendingJob: scene commit failed for {s}", .{job.output_name});
                }
            } else {
                log.err("processPendingJob: scene buildState failed for {s}", .{job.output_name});
            }
            var now = Output.timestamp();
            mgr.server.sendFrameDone(scene_output, &now);
        } else {
            // Commit frame state to keep output pipeline in sync
            _ = job.output.commitFrameState(&state);
        }

        // Optionally draw cursor
        if (job.include_cursor and !is_isolated and !mgr.server.input.cursorImageHidden()) {
            var out_box: wlr.Box = undefined;
            mgr.server.output_layout.getBox(job.output.wlr_output, &out_box);
            const cur_lx = mgr.server.input.cursor.x - @as(f64, @floatFromInt(out_box.x));
            const cur_ly = mgr.server.input.cursor.y - @as(f64, @floatFromInt(out_box.y));

            const cur_cx = @as(i32, @intFromFloat(@round(cur_lx * scale))) - @as(i32, @intCast(dev_x));
            const cur_cy = @as(i32, @intFromFloat(@round(cur_ly * scale))) - @as(i32, @intCast(dev_y));

            drawCursor(pixels, dev_w, dev_h, cur_cx, cur_cy);
        }

        var crop_applied: ?protocol.RectData = null;
        if (job.crop_box != null or job.is_device_crop) {
            crop_applied = .{
                .x = @intCast(dev_x),
                .y = @intCast(dev_y),
                .width = @intCast(dev_w),
                .height = @intCast(dev_h),
            };
        }

        mgr.worker_pool.enqueue(.{
            .job_id = job.job_id,
            .client_id = job.client_id,
            .request_id = job.request_id,
            .width = dev_w,
            .height = dev_h,
            .output_name = job.output_name,
            .capture_mode = job.capture_mode,
            .frame_seq = job.output.frame_seq,
            .path = job.path,
            .auto_path = job.auto_path,
            .pixels = pixels,
            .crop_applied = crop_applied,
        }) catch {
            mgr.allocator.free(pixels);
            failJob(job, "CaptureFailed: worker queue full");
        };
    }
};

/// Commit the remembered preference through the shared config disk lane.
/// Deny an overlapping interactive capture until the new preference settles.
pub fn setSaveToDisk(server: *Server, enabled: bool, done: ?*const fn (*Server, anyerror!void) void) !void {
    if (server.screenshot_save_pending) return error.Busy;
    server.screenshot_save_pending = true;
    server.screenshot_save_done = done;
    errdefer {
        server.screenshot_save_pending = false;
        server.screenshot_save_done = null;
    }
    const save = @import("config").setting_save;
    const jobs = @import("../config_runtime/save_jobs.zig");
    try jobs.queue(server, save.saveCompositor, .{ "screenshot_save_to_disk", enabled }, .{ .reload = true, .done = savePreferenceFinished });
}

fn savePreferenceFinished(server: *Server, result: anyerror!void) void {
    const completion = server.screenshot_save_done;
    server.screenshot_save_pending = false;
    server.screenshot_save_done = null;
    if (!server.shutting_down) server.screenshot_selector.preferenceChanged();
    if (completion) |done| done(server, result);
}

/// Only mapped, current, visible windows are targets for the screenshot
/// picker. The protocol capture's longer-lived hidden sources are separate.
pub fn selectableWindow(top: *Toplevel) bool {
    return !top.closing and top.in_world and top.isMapped() and
        @import("../window_visibility.zig").visible(top) and
        top.frame_tree.node.visible() and top.content_tree.node.visible();
}

var global_mgr: ?*Manager = null;

fn failJob(job: *PendingJob, err_msg: []const u8) void {
    if (global_mgr) |mgr| {
        defer mgr.allocator.free(job.output_name);
        defer mgr.allocator.free(job.capture_mode);
        const res = worker.Result{
            .job_id = job.job_id,
            .client_id = job.client_id,
            .request_id = job.request_id,
            .width = 0,
            .height = 0,
            .output_name = job.output_name,
            .capture_mode = job.capture_mode,
            .frame_seq = 0,
            .crop_applied = null,
            .err_msg = err_msg,
        };
        onWorkerComplete(res);
        if (job.path) |path| mgr.allocator.free(path);
    }
}

fn onWorkerComplete(res: worker.Result) void {
    const mgr = global_mgr orelse return;
    mgr.server.prompt_capture.deliver(res, publishResult);
}

fn publishResult(res: worker.Result) void {
    const mgr = global_mgr orelse return;
    if (res.client_id == null) {
        const picker = @import("selector.zig");
        if (res.err_msg) |err| {
            picker.report(mgr.server, i18n.tr("Screenshot failed"), err);
            return;
        }
        if (mgr.server.locker != null or mgr.server.shutting_down) return;
        if (res.path) |published_path| @import("../capture/folders.zig").remember(mgr.server, .screenshots, published_path);
        const clipboard_ok = if (res.png) |png| blk: {
            @import("../clipboard.zig").copyPng(mgr.server, png) catch break :blk false;
            break :blk true;
        } else false;
        if (res.path) |path| {
            picker.report(mgr.server, if (clipboard_ok) i18n.tr("Screenshot saved and copied") else i18n.tr("Screenshot saved; clipboard failed"), path);
        } else if (clipboard_ok) {
            picker.report(mgr.server, i18n.tr("Screenshot copied"), "");
        } else {
            picker.report(mgr.server, i18n.tr("Screenshot failed"), i18n.tr("Could not copy screenshot to clipboard"));
        }
        return;
    }
    const ipc = mgr.server.ipc orelse return;
    const client_id = res.client_id.?;
    const client = ipc.findClientById(client_id) orelse return;

    const buffer_writer = protocol.BufferWriter{ .list = &client.write_buf, .allocator = ipc.allocator };

    if (res.err_msg) |err_msg| {
        protocol.stringifyResponseWithId(res.request_id, .{ .err = err_msg }, buffer_writer) catch {};
    } else {
        const screenshot_result = protocol.ScreenshotResult{
            .width = res.width,
            .height = res.height,
            .format = "png",
            .data = res.data,
            .path = res.path,
            .output_name = res.output_name,
            .capture_mode = res.capture_mode,
            .frame_seq = res.frame_seq,
            .crop_applied = res.crop_applied,
        };
        protocol.stringifyResponseWithId(res.request_id, .{ .ok = .{ .screenshot = screenshot_result } }, buffer_writer) catch {};
    }
    client.updateFdInterest() catch {};
}

fn drawCursor(pixels: []u32, width: u32, height: u32, cursor_x: i32, cursor_y: i32) void {
    const arrow = [_][]const u8{
        "*...........",
        "**..........",
        "*O*.........",
        "*OO*........",
        "*OOO*.......",
        "*OOOO*......",
        "*OOOOO*.....",
        "*OOOOOO*....",
        "*OOOOOOO*...",
        "*OOOOOOOO*..",
        "*OOOOO*****.",
        "*OO*OO*.....",
        "*O*.*OO*....",
        "**...*OO*...",
        "*.....*OO*..",
        ".......**...",
    };

    for (arrow, 0..) |row, ry| {
        const py = cursor_y + @as(i32, @intCast(ry));
        if (py < 0 or py >= height) continue;
        for (row, 0..) |cell, rx| {
            const px = cursor_x + @as(i32, @intCast(rx));
            if (px < 0 or px >= width) continue;
            const idx = @as(usize, @intCast(py)) * width + @as(usize, @intCast(px));
            if (cell == '*') {
                pixels[idx] = 0xFF000000;
            } else if (cell == 'O') {
                pixels[idx] = 0xFFFFFFFF;
            }
        }
    }
}
