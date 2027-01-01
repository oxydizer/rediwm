//! Uninstalled exec fixture. The socketpair conveys synthetic key edges and
//! mask counts only. A separate one-writer pipe ends at the synthetic worker.
const std = @import("std");
const platform = @import("platform");
const local = @import("secret_service/local_prompt.zig");
const channel = @import("secret_service/prompt_channel.zig");
const secure = @import("network/secure_allocator.zig").allocator;
const c = std.c;

pub fn main(init: std.process.Init) void {
    // Return no diagnostic strings, including on malformed input or OOM.
    run(init) catch |err| std.process.exit(switch (err) {
        error.OutOfMemory => 3,
        error.PromptRetired => 4,
        error.InvalidFrame => 5,
        else => 2,
    });
}

fn descriptor(text: [*:0]const u8, access: std.posix.ACCMODE) !c_int {
    const fd = try std.fmt.parseInt(c_int, std.mem.span(text), 10);
    if (fd <= 2) return error.BadDescriptor;
    const raw = c.fcntl(fd, std.posix.F.GETFL);
    if (raw < 0) return error.BadDescriptor;
    const flags: std.posix.O = @bitCast(@as(u32, @intCast(raw)));
    if (flags.ACCMODE != access or flags.NONBLOCK) return error.BadDescriptor;
    if (c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) != 0) return error.BadDescriptor;
    if (access == .RDWR) {
        var kind: c_int = 0;
        var size: std.posix.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.TYPE, &kind, &size) != 0 or
            size != @sizeOf(c_int) or kind != std.posix.SOCK.STREAM) return error.BadDescriptor;
        const peer = platform.peer.of(fd) orelse return error.BadDescriptor;
        if (peer.uid != c.geteuid()) return error.BadDescriptor;
    } else {
        const info = platform.fs.statFd(fd) orelse return error.BadDescriptor;
        if (info.mode & std.posix.S.IFMT != std.posix.S.IFIFO or info.uid != c.geteuid()) return error.BadDescriptor;
    }
    return fd;
}

fn run(init: std.process.Init) !void {
    try platform.process.denyDumps();
    try platform.process.noNewPrivileges();
    platform.process.ignoreBrokenPipes();
    if (c.geteuid() == 0) return error.Root;
    const args = init.minimal.args.vector;
    if (args.len != 5 and args.len != 6) return error.Invalid;
    const ticket: local.Ticket = .{
        .generation = try std.fmt.parseInt(u64, std.mem.span(args[3]), 10),
        .mode = std.meta.stringToEnum(local.Mode, std.mem.span(args[2])) orelse return error.Invalid,
    };
    if (ticket.generation == 0 or ticket.mode == .rotate) return error.Invalid;
    if (args.len == 5 and std.mem.eql(u8, std.mem.span(args[1]), "--synthetic-worker")) {
        const reader = try descriptor(args[4], .RDONLY);
        defer _ = c.close(reader);
        return consume(reader, ticket);
    }
    if (args.len != 6 or !std.mem.eql(u8, std.mem.span(args[1]), "--synthetic-editor")) return error.Invalid;
    const control = try descriptor(args[4], .RDWR);
    defer _ = c.close(control);
    const writer = try descriptor(args[5], .WRONLY);
    defer _ = c.close(writer);
    try edit(init.io, control, writer, ticket);
}

fn wipe(bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    if (!std.mem.allEqual(u8, bytes, 0)) std.process.exit(6);
}

// A single synthetic known-answer record. No storage or authentication.
fn consume(fd: c_int, ticket: local.Ticket) !void {
    var reader = try channel.SubmissionReader.init();
    defer reader.deinit();
    defer wipe(reader.bytes);
    const frame = while (true) {
        const result = reader.readReady(fd, ticket) catch |err| {
            // An aborted editor must leave an empty pipe. A partial frame
            // is a different test failure, even though decoding rejected it.
            if (err == error.InvalidFrame and reader.used != 0) return error.PartialSubmission;
            return err;
        };
        if (result) |value| break value;
    };
    const expected = "qwertyuiopqwertyuiopqwertyuiop";
    if (frame.action != .submit or !std.mem.eql(u8, frame.password, expected) or
        !std.mem.eql(u8, frame.confirmation, if (ticket.mode == .setup) expected else "")) return error.WrongSubmission;
    _ = reader.readReady(fd, ticket) catch |err| {
        if (err == error.PromptRetired) return;
        return err;
    };
    return error.Reused;
}

// One absolute deadline covers partial reads and the final half-close.
fn read(io: std.Io, fd: c_int, bytes: []u8, start: u64) !usize {
    const now = channel.nowMs(io);
    if (now < start or now - start >= local.lifetime_ms) return error.Expired;
    var fds = [_]c.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if (c.poll(&fds, 1, @intCast(local.lifetime_ms - (now - start))) != 1) return error.Expired;
    const n = c.read(fd, bytes.ptr, bytes.len);
    if (n < 0) return error.Failed;
    return @intCast(n);
}

// A stalled host cannot pin secret memory by declining to read counts.
fn report(fd: c_int, response: *const [3]u8) !void {
    if (c.send(fd, response, response.len, std.posix.MSG.DONTWAIT) != response.len) return error.Disconnected;
}

fn edit(io: std.Io, control: c_int, writer: c_int, ticket: local.Ticket) !void {
    var password = try local.Input.init();
    defer password.deinit();
    defer wipe(password.bytes);
    var confirmation = try local.Input.init();
    defer confirmation.deinit();
    defer wipe(confirmation.bytes);
    const packet = try secure.alloc(u8, 4);
    defer secure.free(packet);
    defer wipe(packet);
    const start = channel.nowMs(io);
    var field = &password;
    var serial: u16 = 1;
    while (true) : (serial = try std.math.add(u16, serial, 1)) {
        defer wipe(packet);
        try report(control, &.{ @intFromBool(field == &confirmation), @intCast(@min(password.len, 24)), @intCast(@min(confirmation.len, 24)) });
        var used: usize = 0;
        while (used < packet.len) {
            const n = try read(io, control, packet[used..], start);
            if (n == 0) return error.Disconnected;
            used += n;
        }
        if (std.mem.readInt(u16, packet[0..2], .little) != serial) return error.Invalid;
        // One press, fixed synthetic evdev subset. No text message type.
        switch (std.mem.readInt(u16, packet[2..4], .little)) {
            1 => return error.Cancelled,
            14 => if (field.len > 0) {
                field.len -= 1;
                wipe(field.bytes[field.len..][0..1]);
            },
            15 => {
                if (ticket.mode != .setup or field == &confirmation) return error.Invalid;
                field = &confirmation;
            },
            16...25 => {
                const index = packet[2] - 16;
                packet[0] = "qwertyuiop"[index];
                try field.append(packet[0..1]);
            },
            28 => {
                if (password.len == 0) return error.Invalid;
                if (ticket.mode == .setup and (password.len < local.min_setup_bytes or password.len != confirmation.len or
                    std.crypto.timing_safe.compare(u8, password.bytes, confirmation.bytes, .little) != .eq)) return error.Invalid;
                // Any trailing event, even a partial replay, retires the attempt.
                if (try read(io, control, packet, start) != 0) return error.Invalid;
                const frame = try channel.encode(ticket, .submit, password.value(), confirmation.value());
                defer channel.free(frame);
                defer wipe(frame);
                password.clear();
                confirmation.clear();
                // A disconnected host must not be treated as consent.
                try report(control, &.{ 2, 0, 0 });
                return channel.writeAll(writer, frame);
            },
            else => return error.Invalid,
        }
    }
}
