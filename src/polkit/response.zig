//! One owner per conversation. Never copy a live editor. The
//! editor borrows only the locked, non-dumpable page released by deinit.
const Response = @This();
const Event = @import("helper.zig").Event;
const Agent = @import("agent.zig").Agent;
extern fn rediwm_polkit_secret_new() ?*anyopaque;
extern fn rediwm_polkit_secret_free(*anyopaque) void;

memory: *anyopaque,
input: @import("ui").widgets.secret_input.Input,
waiting: bool = true,
ended: bool = false,
hidden: bool = true,
revealed: bool = false,

pub fn init() !Response {
    const memory = rediwm_polkit_secret_new() orelse return error.SecretMemory;
    return .{ .memory = memory, .input = .{ .storage = @as([*]u8, @ptrCast(memory))[0..510] } };
}

pub fn deinit(self: *Response) void {
    self.input.clear();
    rediwm_polkit_secret_free(self.memory);
    self.* = undefined;
}

/// The owner destroys the conversation on success or cancellation.
pub fn transition(self: *Response, restart: bool, happened: Event) void {
    if (restart) {
        self.input.clear();
        self.waiting = true;
    }
    switch (happened) {
        .failure, .transport_error => {
            self.input.clear();
            self.waiting = true;
            self.ended = true;
            self.revealed = false;
        },
        .prompt_hidden, .prompt_visible => {
            self.input.clear();
            self.revealed = false;
            self.hidden = happened == .prompt_hidden;
            self.waiting = false;
        },
        .info, .error_message, .success, .canceled => {},
    }
}

pub fn submit(self: *Response, agent: *Agent) !void {
    if (self.waiting) return error.NoPrompt;
    defer {
        self.input.clear();
        self.revealed = false;
    }
    try agent.respond(self.input.value());
    self.waiting = true;
}
