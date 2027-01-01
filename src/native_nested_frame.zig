// Present frames to the parent, one surface transaction at a time, and carry
// frame callbacks, presentation feedback and capture tickets with each one.
const c = @import("native_scene");
const std = @import("std");
const wl = @import("native_resource.zig");
const Nested = @import("native_nested_output.zig").Nested;
const Slot = @import("native_nested_shm.zig").Slot;
const alloc = std.heap.c_allocator;
const Server = c.struct_server;
const Box = c.struct_rediwm_snap;
const Feedback = ?*c.struct_wp_presentation_feedback;
const from = Nested.from;

// Keep picking and focus current on every motion. Only the latest layout
// needs rendering when the parent can take another interactive frame.
fn interactive(nested: *const Nested) bool {
    const seat = nested.seat;
    return seat.grab.target != null or seat.transfer != null or seat.desktop_grab;
}

pub fn deferRender(server: [*c]Server) callconv(.c) bool {
    const nested = from(server);
    if (server.*.gpu_pending) {
        nested.redraw = true;
        return true;
    }
    nested.deferred = nested.frame != null and interactive(nested) and !nested.layout_changed and
        server.*.locker == null and !c.capture_requested(server, 0) and c.pacing_ticket(server, 0) == 0;
    return nested.deferred;
}

const frame_events: c.struct_wl_callback_listener = .{ .done = parentTick };

fn parentTick(data: ?*anyopaque, callback: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(data.?));
    const nested = from(server);
    c.wl_callback_destroy(callback);
    nested.frame = null;
    // Motion can queue a new render before every parent tick. Complete
    // only callbacks that traveled with the previous submission, even if
    // another render is already waiting, then collect the new batch.
    c.complete_frames(server, 0, true);
    c.desktop_animation_presented(server, 0);
    server.frame_pending = 0;
    if (nested.deferred and !nested.closed) {
        nested.deferred = false;
        nested.rendering_tick = true;
        return @import("native_repaint_origin.zig").emit(server, .nested_frame_parent_tick);
    }
    if (!nested.dirty and !nested.closed) c.schedule_callbacks(server);
}

fn armFrame(server: *Server) bool {
    const nested = from(server);
    nested.frame = c.wl_surface_frame(nested.surface);
    if (nested.frame == null or c.wl_callback_add_listener(nested.frame, &frame_events, server) != 0) return false;
    c.submit_frames(server, 0);
    if (server.switcher_frame) |row| row(server.seat, c.ROW_SUBMITTED, 0);
    return true;
}

pub fn requestFrame(server: [*c]Server) callconv(.c) bool {
    const nested = from(server);
    if (!nested.configured or nested.dirty or nested.closed or nested.frame != null or server.*.gpu_pending) return true;
    nested.rendering_tick = false;
    if (!armFrame(server)) return false;
    c.wl_surface_commit(nested.surface);
    return nested.flush();
}

// The state that completes when the parent presents one commit.
const Submission = extern struct {
    server: *Server,
    link: c.struct_wl_list = .{},
    feedback: c.struct_wl_list = .{},
    parent: Feedback = null,
    lock_epoch: u64,
    capture_ticket: u64,
    barrier_serial: u64,
    receipt: @import("native_frame_receipt.zig").Ticket = .{},

    fn finish(self: *Submission) void {
        if (self.receipt.id != 0) from(self.server).frame_receipts -= 1;
        c.discard_samples(&self.feedback, from(self.server).dirty);
        if (self.parent) |parent| c.wp_presentation_feedback_destroy(parent);
        c.wl_list_remove(&self.link);
        alloc.destroy(self);
    }
};
const Submissions = wl.Iterator(Submission, "link");

const submission_events: c.struct_wp_presentation_feedback_listener = .{
    .sync_output = syncOutput,
    .presented = parentPresented,
    .discarded = parentDiscarded,
};

// Child clients have their own wl_output bindings.
fn syncOutput(_: ?*anyopaque, _: Feedback, _: ?*c.struct_wl_output) callconv(.c) void {}

fn parentPresented(data: ?*anyopaque, _: Feedback, seconds_hi: u32, seconds_lo: u32, ns: u32, refresh: u32, seq_hi: u32, seq_lo: u32, flags: u32) callconv(.c) void {
    const submission: *Submission = @ptrCast(@alignCast(data.?));
    const server = submission.server;
    if (submission.receipt.id != 0) {
        submission.receipt.presented(server);
        return submission.finish();
    }
    c.capture_presented(server, submission.capture_ticket, seconds_hi, seconds_lo, ns);
    c.lock_presented(server, submission.lock_epoch);
    c.pacing_latched(server, 0, submission.barrier_serial);
    const zero_copy: u32 = c.WP_PRESENTATION_FEEDBACK_KIND_ZERO_COPY;
    c.presented(server, &submission.feedback, seconds_hi, seconds_lo, ns, refresh, seq_hi, seq_lo, flags & ~zero_copy);
    submission.finish();
}

fn parentDiscarded(data: ?*anyopaque, _: Feedback) callconv(.c) void {
    const submission: *Submission = @ptrCast(@alignCast(data.?));
    const server = submission.server;
    if (submission.receipt.id != 0) return submission.finish();
    c.capture_discarded(server, submission.capture_ticket);
    const retry = submission.lock_epoch != 0 and submission.lock_epoch == c.lock_ticket(server);
    submission.finish();
    if (!retry) return;
    var others = Submissions.init(&from(server).batches);
    while (others.next()) |other| if (other.lock_epoch == c.lock_ticket(server)) return;
    @import("native_repaint_origin.zig").emit(server, .nested_frame_parent_discarded);
}

fn submitFeedback(server: *Server) bool {
    const nested = from(server);
    var pending: c.struct_wl_list = undefined;
    if (!c.sample_feedback(server, &pending, 0)) return false;
    const ticket = c.capture_submit(server, 0);
    const serial = c.pacing_ticket(server, 0);
    if (c.wl_list_empty(&pending) != 0 and c.lock_ticket(server) == 0 and ticket == 0 and serial == 0) return true;
    const submission = alloc.create(Submission) catch {
        c.discard_samples(&pending, false);
        return false;
    };
    submission.* = .{ .server = server, .capture_ticket = ticket, .barrier_serial = serial, .lock_epoch = c.lock_ticket(server) };
    c.wl_list_init(&submission.feedback);
    c.wl_list_insert_list(&submission.feedback, &pending);
    c.wl_list_insert(&nested.batches, &submission.link);
    submission.parent = c.wp_presentation_feedback(nested.presentation, nested.surface);
    if (submission.parent == null or c.wp_presentation_feedback_add_listener(submission.parent, &submission_events, submission) < 0) {
        submission.finish();
        return false;
    }
    return true;
}

pub fn finishSubmissions(nested: *Nested) void {
    var pending = Submissions.init(&nested.batches);
    while (pending.next()) |submission| submission.finish();
}

fn pendingFeedback(server: *Server) bool {
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| if (c.wl_list_empty(&surface.feedback) == 0) return true;
    return false;
}

fn needsSubmission(server: *Server) bool {
    return c.lock_ticket(server) != 0 or c.capture_requested(server, 0) or pendingFeedback(server) or c.pacing_ticket(server, 0) != 0;
}

// Observe an actual commit, not its earlier GPU attachment or parent
// frame callback. Failure to allocate observer feedback is not a compositor
// failure. Bound outstanding objects even if a parent stops replying.
fn observeCommit(server: *Server) void {
    const nested = from(server);
    if (nested.presentation == null or nested.frame_receipts >= 16) return;
    const receipt = @import("native_frame_receipt.zig").Ticket.submit(server, 0);
    if (receipt.id == 0) return;
    const submission = alloc.create(Submission) catch return;
    submission.* = .{ .server = server, .capture_ticket = 0, .barrier_serial = 0, .lock_epoch = 0, .receipt = receipt };
    c.wl_list_init(&submission.feedback);
    c.wl_list_insert(&nested.batches, &submission.link);
    nested.frame_receipts += 1;
    submission.parent = c.wp_presentation_feedback(nested.presentation, nested.surface);
    if (submission.parent == null or c.wp_presentation_feedback_add_listener(submission.parent, &submission_events, submission) < 0) submission.finish();
}

fn publishBuffer(server: *Server) void {
    const nested = from(server);
    observeCommit(server);
    c.wl_surface_commit(nested.surface);
    // A deferred render used this parent tick already. Waiting for another
    // one before waking the client would halve its animation rate.
    if (nested.rendering_tick) c.complete_frames(server, 0, true);
    nested.rendering_tick = false;
}

fn commitBuffer(server: *Server, buffer: ?*c.struct_wl_buffer, damage: Box) bool {
    const nested = from(server);
    const surface = nested.surface;
    const logical = server.logical;
    if ((server.frame_pending != 0 or interactive(nested)) and nested.frame == null and !armFrame(server)) return false;
    if (!submitFeedback(server)) return false;
    c.wl_surface_attach(surface, buffer, 0, 0);
    if (nested.viewport != null and nested.layout_changed) c.wp_viewport_set_destination(nested.viewport, logical.width, logical.height);
    nested.layout_changed = false;
    if (c.wl_surface_get_version(surface) >= c.WL_SURFACE_DAMAGE_BUFFER_SINCE_VERSION) {
        c.wl_surface_damage_buffer(surface, damage.x, damage.y, damage.width, damage.height);
    } else if (server.heads[0].mode.scale == c.SCALE_UNIT) {
        c.wl_surface_damage(surface, damage.x, damage.y, damage.width, damage.height);
    } else c.wl_surface_damage(surface, 0, 0, logical.width, logical.height);
    if (server.gpu_pending) nested.queued = buffer else publishBuffer(server);
    return true;
}

// Some parent drivers sample a newly attached image before honoring
// implicit fences. Stage only one transaction and commit it on readiness.
// Continue dispatching input, layout changes and acquire points meanwhile.
pub fn gpuReady(server: [*c]Server) callconv(.c) void {
    const nested = from(server);
    if (nested.closed or nested.queued == null) return;
    if (server.*.locker != null or nested.layout_changed) {
        // Replace this pending attachment before committing a new size or
        // lock guard. The parent has never owned it.
        nested.dma.?.cancel(nested.queued);
        c.wl_surface_attach(nested.surface, null, 0, 0);
        nested.dirty = true;
        nested.redraw = true;
        server.*.full_repaint = true;
    } else publishBuffer(server);
    nested.queued = null;
    if (nested.redraw) {
        nested.redraw = false;
        @import("native_repaint_origin.zig").emit(server, .nested_frame_gpu_ready);
    } else c.schedule_callbacks(server);
    c.nested_flush(server);
}

pub fn renderDirect(raw: [*c]Server) callconv(.c) bool {
    const server: *Server = raw;
    const nested = from(server);
    const dma = nested.dma orelse return false;
    if (!nested.configured or nested.closed) return false;
    if (server.damage.width == 0 and server.locker == null and !nested.layout_changed and !needsSubmission(server)) return nested.gpu_current;
    // A path switch invalidates the other path's retained pixels, including
    // on a capture request with no new scene damage.
    if (server.damage.width != 0 and server.locker == null and !c.capture_requested(server, 0)) {
        const damage = server.damage;
        if (!nested.gpu_current or nested.layout_changed) server.damage = c.full_frame(server);
        nested.direct = dma.draw(server);
        if (nested.direct != null) {
            // Repairing an entire new target does not change what the parent
            // already displays. Include any SHM updates still awaiting release.
            if (!nested.layout_changed) if (nested.submitted) |submitted| {
                server.damage = damage;
                c.damage_include(&server.damage, submitted.repair);
            };
            nested.submitted = null;
            nested.gpu_current = true;
            return true;
        }
        server.damage = damage;
    }
    if (nested.gpu_current) {
        server.damage = c.full_frame(server);
        nested.gpu_current = false;
    }
    return false;
}

fn presentDirect(server: *Server, nested: *Nested) bool {
    nested.dirty = false;
    const buffer = nested.direct;
    nested.direct = null;
    if (buffer != null) {
        if (!commitBuffer(server, buffer, server.damage)) return false;
    } else {
        nested.rendering_tick = false;
        if (server.frame_pending != 0 and !requestFrame(server)) return false;
    }
    return nested.flush();
}

// A released last submission already has the parent's pixels.
// Reuse it first so only the exact visible difference needs copying.
fn freeSlot(nested: *Nested) ?*Slot {
    if (nested.submitted) |submitted| if (!submitted.busy) return submitted;
    for (&nested.slots) |*slot| if (!slot.busy) return slot;
    return null;
}

// Copy the frame into a slot the parent has released and commit it.
fn presentSlot(server: *Server, nested: *Nested, slot: *Slot, full: Box) bool {
    // Compare with the last parent commit, independent of the free slot.
    var damage = full;
    if (nested.submitted) |previous| {
        if (!nested.layout_changed and previous.width == full.width and previous.height == full.height)
            damage = c.output_damage(previous.words(), server.output, full, previous.repair);
        if (slot == previous) slot.repair = damage;
    }
    if (damage.width == 0) {
        // A feedback request still needs a presentation opportunity even
        // when the client attached a new buffer with identical pixels.
        if (!needsSubmission(server)) {
            nested.rendering_tick = false;
            nested.submitted.?.repair = .{};
            nested.dirty = false;
            return server.frame_pending == 0 or requestFrame(server);
        }
        damage = full;
    }
    if ((slot.width != full.width or slot.height != full.height) and
        !slot.allocate(nested.shm, full.width, full.height, c.WL_SHM_FORMAT_XRGB8888)) return false;
    slot.update(c.pixman_image_get_data(server.output));
    slot.busy = true;
    nested.dirty = false;
    nested.submitted = slot;
    return commitBuffer(server, slot.buffer, damage);
}

pub fn present(raw: [*c]Server) callconv(.c) bool {
    const server: *Server = raw;
    const nested = from(server);
    if (nested.closed or !nested.configured) return true;
    if (nested.queued != null) return nested.flush();
    nested.dirty = true;
    // Register callbacks on this submission. A second empty commit can
    // supersede the parent's pending presentation feedback.
    c.schedule_callbacks(server);
    if (nested.gpu_current) return presentDirect(server, nested);
    const full: Box = .{ .width = c.pixman_image_get_width(server.output), .height = c.pixman_image_get_height(server.output) };
    // Only update metadata while the parent owns a slot. A busy slot may
    // miss several frames even if the other slot is reused on every one.
    const everything = nested.layout_changed or (server.damage.width == full.width and server.damage.height == full.height);
    for (&nested.slots) |*slot| {
        if (everything) slot.repair = c.full_frame(server) else c.damage_include(&slot.repair, server.damage);
    }
    // Both busy: the Pixman image keeps the latest frame until release.
    if (freeSlot(nested)) |slot| if (!presentSlot(server, nested, slot, full)) return false;
    return nested.flush();
}
