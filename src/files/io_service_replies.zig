//! Replies to windows' requests and job-view snapshots: the coordinator
//! hands them to a window's slot, the window takes them through its
//! `Handle`. Methods of `Service`, aliased there.
const std = @import("std");
const io_service = @import("io_service.zig");
const Service = io_service.Service;
const WindowId = io_service.WindowId;
const Reply = io_service.Reply;
const ReplyEvent = io_service.ReplyEvent;
const ViewSnapshot = io_service.ViewSnapshot;

/// Called by the coordinator: hands a reply to its window's reserved
/// slot, or frees it when the window is gone.
pub fn deliverReply(self: *Service, window_id: WindowId, reply: *Reply) void {
    enqueueReply(self, window_id, .{ .tag = reply.tag, .reply = reply });
}

/// Allocation-free terminal event, charged to the request's reserved slot.
pub fn failReply(self: *Service, window_id: WindowId, tag: u64) void {
    enqueueReply(self, window_id, .{ .tag = tag, .reply = null });
}

fn enqueueReply(self: *Service, window_id: WindowId, event: ReplyEvent) void {
    self.lock();
    defer self.unlock();
    const slot = self.findSlot(window_id) orelse {
        if (event.reply) |reply| reply.destroy();
        return;
    };
    std.debug.assert(slot.reserved_replies > 0);
    slot.reserved_replies -= 1;
    std.debug.assert(slot.replies.push(event));
    Service.signalWake(self.update_wake_fd);
}

/// Called by the coordinator: the newest snapshot of a watched view
/// replaces one the window has not taken (latest wins), or is freed
/// when the window is gone. False in that case.
pub fn deliverView(self: *Service, window_id: WindowId, snapshot: *ViewSnapshot) bool {
    self.lock();
    defer self.unlock();
    const slot = self.findSlot(window_id) orelse {
        snapshot.destroy();
        return false;
    };
    const view = &slot.views[snapshot.slot];
    if (view.*) |old| old.destroy();
    view.* = snapshot;
    Service.signalWake(self.update_wake_fd);
    return true;
}

pub fn takeView(self: *Service, window_id: WindowId, view_slot: u8) !?*ViewSnapshot {
    if (!self.tryLock()) return error.ServiceBusy;
    defer self.unlock();
    const slot = self.findSlot(window_id) orelse return error.WindowClosed;
    const snapshot = slot.views[view_slot];
    slot.views[view_slot] = null;
    return snapshot;
}

pub fn takeReply(self: *Service, window_id: WindowId) !?ReplyEvent {
    if (!self.tryLock()) return error.ServiceBusy;
    defer self.unlock();
    const slot = self.findSlot(window_id) orelse return error.WindowClosed;
    return slot.replies.pop();
}
