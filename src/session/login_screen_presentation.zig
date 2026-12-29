//! Backend-neutral presentation choices. No credential data enters this model.
const std = @import("std");
pub const Submit = enum { sign_in, continue_prompt, log_in, checking, unlock };
pub fn submit(greeter: bool, busy: bool, prompting: bool) Submit {
    if (greeter) return if (busy) .sign_in else if (prompting) .continue_prompt else .log_in;
    return if (busy) .checking else .unlock;
}

pub fn fieldState(comptime State: type, focus: u8, busy: bool, reveal: bool) State {
    return .{
        .focused = focus == 0,
        .disabled = busy,
        .revealed = reveal,
        .trailing_focused = focus == 1,
        .external_caret = true,
    };
}

test "Classic secret field presentation and all submit label decisions" {
    const State = struct { focused: bool, disabled: bool, revealed: bool, trailing_focused: bool, external_caret: bool };
    for ([_]bool{ false, true }) |greeter| for ([_]bool{ false, true }) |busy| for ([_]bool{ false, true }) |prompting| {
        const expected: Submit = if (greeter)
            (if (busy) .sign_in else if (prompting) .continue_prompt else .log_in)
        else if (busy) .checking else .unlock;
        try std.testing.expectEqual(expected, submit(greeter, busy, prompting));
        for (0..8) |i| for ([_]bool{ false, true }) |reveal| {
            const focus: u8 = @intCast(i);
            try std.testing.expectEqual(State{
                .focused = focus == 0,
                .disabled = busy,
                .revealed = reveal,
                .trailing_focused = focus == 1,
                .external_caret = true,
            }, fieldState(State, focus, busy, reveal));
        };
    };
}
