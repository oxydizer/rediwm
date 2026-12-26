const std = @import("std");
const privacy = @import("prompt_privacy.zig");
const local = @import("local_prompt.zig");
const channel = @import("prompt_channel.zig");
const expect = std.testing.expect;
const sentinel = "synthetic-only-test";
const setup: local.Ticket = .{ .generation = 1, .mode = .setup };
const unlock: local.Ticket = .{ .generation = 2, .mode = .unlock };

fn enter(modal: anytype, permit: anytype, field: local.Controller.Field, now: u64) !void {
    for (sentinel) |byte| try expect(modal.key(permit, .physical_seat, field, &.{byte}, now));
}

fn wiped(modal: anytype) !void {
    for ([_]*const local.Input{ &modal.password, &modal.confirmation }) |input| {
        try expect(input.len == 0);
        try expect(std.mem.allEqual(u8, input.bytes, 0));
    }
}

// Exercise the real one-shot frame and reader on an anonymous test pipe.
// The process never opens a bus, display, password file or vault.
fn consume(modal: anytype, permit: anytype, ticket: local.Ticket, now: u64) !void {
    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeUnavailable;
    defer _ = std.c.close(fds[0]);
    {
        defer _ = std.c.close(fds[1]);
        const bytes = try modal.takeSubmission(permit, .physical_seat, now);
        defer channel.free(bytes);
        try wiped(modal);
        try std.testing.expectError(error.NotAuthorized, modal.takeSubmission(permit, .physical_seat, now));
        try channel.writeAll(fds[1], bytes);
    }
    var reader = try channel.SubmissionReader.init();
    defer reader.deinit();
    const frame = while (true) {
        if (try reader.readReady(fds[0], ticket)) |result| break result;
    };
    try expect(frame.action == .submit);
    try expect(std.mem.eql(u8, frame.password, sentinel));
    try expect(std.mem.eql(u8, frame.confirmation, if (ticket.mode == .setup) sentinel else ""));
}

fn exercise(comptime backend: privacy.Backend) !void {
    const Modal = privacy.Modal(backend);
    var modal = try Modal.init();
    defer modal.deinit();
    try expect(modal.begin(.normal_desktop, setup, 3, 0) == null);
    modal.event(.desktop_confirmed_unlocked);
    for (std.enums.values(@import("startup_gate.zig").Session)) |kind| {
        if (kind != .normal_desktop) try expect(modal.begin(kind, setup, 3, 0) == null);
    }
    try expect(modal.begin(.normal_desktop, setup, 0, 0) == null);
    const old = modal.acquire().?;
    const first = modal.begin(.normal_desktop, setup, 3, 10).?;
    try expect(!modal.publish(old) and modal.acquire() == null);
    try expect(modal.view(first, 11) == null);
    try expect(!modal.key(first, .physical_seat, .password, "x", 11));
    try expect(modal.sealed(first, 12));
    try expect(!modal.sealed(first, 12));
    for (std.enums.values(privacy.Source)) |source| {
        if (source == .physical_seat) continue;
        try expect(!modal.key(first, source, .password, "x", 13));
        try std.testing.expectError(error.NotAuthorized, modal.takeSubmission(first, source, 13));
    }
    try expect(!modal.key(first, .physical_seat, .password, sentinel, 13));
    try expect(!modal.key(first, .physical_seat, .password, "\n", 13));
    try expect(!modal.key(first, .physical_seat, .password, "\xff", 13));
    try enter(&modal, first, .password, 14);
    try enter(&modal, first, .confirmation, 14);
    const view = modal.view(first, 14).?;
    const bullets = @import("prompt_mask.zig").text(sentinel.len);
    try expect(std.mem.eql(u8, view.password, bullets));
    try expect(std.mem.eql(u8, view.confirmation.?, bullets));
    try expect(!modal.publish(old) and modal.acquire() == null);
    try consume(&modal, first, setup, 15);
    try expect(modal.view(first, 15) == null);
    try expect(modal.acquire() == null);
    try expect(modal.begin(.normal_desktop, unlock, 1, 16) == null);

    // Prior, discarded, duplicate and wrong-head completions cannot release.
    const serial = if (backend == .classic) 0 else 0x100000001;
    modal.replacement(first, 0, serial);
    modal.presented(first, 1, serial, true);
    modal.presented(first, 0, serial, false);
    modal.presented(first, 0, serial, true);
    modal.replacement(first, 1, 82);
    modal.presented(first, 1, 82, true);
    modal.resourcesGone(first);
    try expect(modal.acquire() == null);
    modal.replacement(first, 0, 90);
    modal.replacement(first, 0, 91);
    modal.presented(first, 0, 90, true);
    try expect(modal.acquire() == null);
    modal.presented(first, 0, 91, true);
    try expect(modal.acquire() != null and !modal.publish(old));
    try expect(modal.begin(.normal_desktop, setup, 1, 20) == null);

    const second = modal.begin(.normal_desktop, unlock, 1, 20).?;
    try expect(!modal.sealed(first, 12));
    try expect(modal.sealed(second, 21));
    try expect(!modal.key(first, .physical_seat, .password, "x", 14));
    try expect(!modal.key(second, .physical_seat, .confirmation, "x", 21));
    try expect(modal.view(second, 21).?.confirmation == null);
    try enter(&modal, second, .password, 22);
    try consume(&modal, second, unlock, 23);
    modal.replacement(second, 0, serial);
    modal.presented(first, 0, serial, true);
    modal.resourcesGone(first);
    try expect(modal.acquire() == null);
    modal.presented(second, 0, serial, true);
    try expect(modal.acquire() == null);
    modal.resourcesGone(second);
    try expect(modal.acquire() != null);
}

test "protected prompt classic commit sequence, setup and local unlock" {
    try exercise(.classic);
}

test "protected prompt Clint presentation ticket, setup and local unlock" {
    try exercise(.clint);
}

test "protected prompt loses authority before any replacement frame" {
    inline for (.{ privacy.Backend.classic, privacy.Backend.clint }) |backend| {
        for ([_]@import("session_guard.zig").Event{ .screen_locked, .suspended, .compositor_lost, .bus_lost, .session_ended }) |loss| {
            var modal = try privacy.Modal(backend).init();
            defer modal.deinit();
            modal.event(.desktop_confirmed_unlocked);
            const permit = modal.begin(.normal_desktop, setup, 1, 100).?;
            try expect(modal.sealed(permit, 101));
            try enter(&modal, permit, .password, 102);
            try enter(&modal, permit, .confirmation, 102);
            modal.event(loss);
            try wiped(&modal);
            try expect(modal.view(permit, 103) == null);
            try std.testing.expectError(error.NotAuthorized, modal.takeSubmission(permit, .physical_seat, 103));
            modal.event(.desktop_confirmed_unlocked);
            try expect(modal.acquire() == null);
            modal.resourcesGone(permit);
            modal.replacement(permit, 0, 9);
            modal.presented(permit, 0, 9, true);
            try expect((modal.acquire() == null) == (loss == .session_ended));
        }
    }
}

test "protected prompt focus loss, timeout and backward clock wipe and keep exports fenced" {
    for ([_]u64{ 0, 99, 101, 100 + local.lifetime_ms }) |at| {
        var modal = try privacy.Modal(.classic).init();
        defer modal.deinit();
        modal.event(.desktop_confirmed_unlocked);
        const permit = modal.begin(.normal_desktop, unlock, 1, 100).?;
        try expect(modal.sealed(permit, 101));
        try expect(modal.key(permit, .physical_seat, .password, "é", 102));
        try expect(std.mem.eql(u8, modal.view(permit, 102).?.password, "•"));
        if (at == 0) modal.revoke() else modal.expire(at);
        try wiped(&modal);
        try expect(modal.acquire() == null and modal.view(permit, 103) == null);
    }
}

test "protected prompt rejects foreign authority, expired sealing and invalid Clint completion" {
    const Modal = privacy.Modal(.clint);
    var a = try Modal.init();
    defer a.deinit();
    var b = try Modal.init();
    defer b.deinit();
    a.event(.desktop_confirmed_unlocked);
    b.event(.desktop_confirmed_unlocked);
    try expect(!a.publish(b.acquire().?));
    const first = a.begin(.normal_desktop, setup, 1, 0).?;
    const other = b.begin(.normal_desktop, setup, 1, 0).?;
    try expect(!a.sealed(other, 1));
    try expect(!a.sealed(first, local.lifetime_ms));
    try expect(a.view(first, local.lifetime_ms) == null);
    a.resourcesGone(first);
    a.replacement(first, 0, 0);
    a.presented(first, 0, 0, true);
    try expect(a.acquire() == null);
    a.replacement(first, 0, 1);
    a.presented(other, 0, 1, true);
    try expect(a.acquire() == null);
    a.presented(first, 0, 1, true);
    try expect(a.acquire() != null);
}
