//! Shared wire format only. The masked editor does not import the vault.
const std = @import("std");
const secure = @import("../network/secure_allocator.zig").allocator;
pub const Mode = enum { setup, unlock };
pub const Ticket = struct { generation: u64, mode: Mode };
pub const limit = 1024;
const magic = "RDIPRM\x01\x00";
const header_len = 24;
pub const max_frame = header_len + 2 * limit;
pub const Action = enum(u8) { cancel, submit };

pub const Frame = struct {
    action: Action,
    ticket: Ticket,
    password: []const u8,
    confirmation: []const u8,
};

pub fn encode(ticket: Ticket, action: Action, password: []const u8, confirmation: []const u8) ![]u8 {
    if (ticket.generation == 0 or password.len > limit or confirmation.len > limit) return error.InvalidFrame;
    if (action == .cancel and (password.len != 0 or confirmation.len != 0)) return error.InvalidFrame;
    if (ticket.mode == .unlock and confirmation.len != 0) return error.InvalidFrame;
    const bytes = try secure.alloc(u8, header_len + password.len + confirmation.len);
    @memset(bytes, 0);
    @memcpy(bytes[0..8], magic);
    bytes[8] = @backingInt(action);
    bytes[9] = @backingInt(ticket.mode);
    std.mem.writeInt(u64, bytes[12..20], ticket.generation, .little);
    std.mem.writeInt(u16, bytes[20..22], @intCast(password.len), .little);
    std.mem.writeInt(u16, bytes[22..24], @intCast(confirmation.len), .little);
    @memcpy(bytes[header_len..][0..password.len], password);
    @memcpy(bytes[header_len + password.len ..], confirmation);
    return bytes;
}

pub fn free(bytes: []u8) void {
    secure.free(bytes);
}

pub fn decode(bytes: []const u8) !Frame {
    if (bytes.len < header_len or bytes.len > max_frame or !std.mem.eql(u8, bytes[0..8], magic)) return error.InvalidFrame;
    if (bytes[10] != 0 or bytes[11] != 0) return error.InvalidFrame;
    const action = std.enums.fromInt(Action, bytes[8]) orelse return error.InvalidFrame;
    const mode = std.enums.fromInt(Mode, bytes[9]) orelse return error.InvalidFrame;
    const generation = std.mem.readInt(u64, bytes[12..20], .little);
    const first: usize = std.mem.readInt(u16, bytes[20..22], .little);
    const second: usize = std.mem.readInt(u16, bytes[22..24], .little);
    if (generation == 0 or first > limit or second > limit or bytes.len != header_len + first + second) return error.InvalidFrame;
    if (action == .cancel and (first != 0 or second != 0)) return error.InvalidFrame;
    if (mode == .unlock and second != 0) return error.InvalidFrame;
    return .{
        .action = action,
        .ticket = .{ .generation = generation, .mode = mode },
        .password = bytes[header_len..][0..first],
        .confirmation = bytes[header_len + first ..],
    };
}
