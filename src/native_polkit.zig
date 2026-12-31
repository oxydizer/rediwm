//! Clint's compositor-thread conversation owner. No bus discovery, helper
//! selection, registration or input here. Only the private runner binds it.
//! Keep this owner pinned and detach before destroying the shared Agent.
const Agent = @import("polkit/agent.zig").Agent;
const Event = @import("polkit/helper.zig").Event;
const Response = @import("polkit/response.zig");
const Host = @This();

agent: ?*Agent = null,
response: ?Response = null,

fn release(self: *Host) void {
    if (self.response) |*response| response.deinit();
    self.response = null;
}

pub fn attach(self: *Host, agent: *Agent) !void {
    if (self.agent != null or agent.conversation != null or agent.active != null or
        agent.queue.items.len != 0 or agent.helper != null or agent.closing or agent.conn.closed)
        return error.AgentBusy;
    self.agent = agent;
    self.registrationChanged();
}

// Called by the registration observer. Another agent's refusal is nonfatal.
pub fn registrationChanged(self: *Host) void {
    const agent = self.agent orelse return;
    if (!agent.registered or agent.suspended or agent.closing or agent.conn.closed) {
        self.release();
        agent.conversation = null;
        return;
    }
    agent.conversation = .{ .owner = self, .opened = opened, .event = event };
}

pub fn suspendForLoss(self: *Host) void {
    const agent = self.agent orelse return;
    // Stop admission before draining. A request made while locked must
    // not queue behind the lock and become a prompt in a later session.
    agent.conversation = null;
    self.release();
    agent.pauseForLock();
    agent.cancelAll();
}

pub fn resumeAfterLoss(self: *Host) void {
    const agent = self.agent orelse return;
    if (agent.closing or agent.conn.closed) return;
    agent.resumeAfterLock();
    self.registrationChanged();
}

pub fn detach(self: *Host) void {
    self.suspendForLoss();
    self.agent = null;
}

fn opened(owner: ?*anyopaque, agent: *Agent, _: []const u8, _: []const u8) void {
    const self: *Host = @ptrCast(@alignCast(owner.?));
    self.release();
    self.response = Response.init() catch return agent.cancel();
    defer self.release();
    // Agent.pump checks active again immediately after this callback.
    // Until exclusive input, capture retirement and protected pixels are
    // available, decline before Helper.create, even on a verified login.
    agent.cancel();
}

fn event(owner: ?*anyopaque, agent: *Agent, happened: Event) void {
    const self: *Host = @ptrCast(@alignCast(owner.?));
    if (self.response) |*response| response.transition(agent.restart, happened);
    // Cancellation is synchronous. No borrowed prompt text may escape.
    if (happened != .canceled and agent.active != null) agent.cancel();
}
