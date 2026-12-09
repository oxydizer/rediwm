//! Write-only OSC 52 for the selected, focused RediTerm tab.
const std = @import("std");
const App = @import("app.zig").App;
const tc = @import("../files/terminal/model.zig").c;
const gpa = @import("memory").gpa;
const limit = @import("app_kit").window.clipboard_limit;
const encoded_limit = std.base64.standard.Encoder.calcSize(limit) + 2;

pub const Copy = struct {
    source: ?*tc.FT = null,
    encoded: std.ArrayList(u8) = .empty,

    pub fn reset(self: *Copy) void {
        self.source = null;
        self.encoded.clearRetainingCapacity();
    }

    pub fn deinit(self: *Copy) void {
        self.encoded.deinit(gpa);
    }
};

pub fn receive(terminal_: ?*tc.FT, user: ?*anyopaque, bytes: [*c]const u8, len: usize, initial: bool, final: bool) callconv(.c) void {
    const terminal = terminal_ orelse return;
    const app: *App = @ptrCast(@alignCast(user orelse return));
    const copy = &app.osc52;
    const active = if (app.inputTab()) |tab| tab.session == terminal else false;
    if (!active or !app.focused or app.closing) {
        if (copy.source == terminal) copy.reset();
        return;
    }
    if (initial) {
        copy.reset();
        copy.source = terminal;
    }
    if (copy.source != terminal) return;
    if (len > encoded_limit - copy.encoded.items.len) return copy.reset();
    if (len != 0) copy.encoded.appendSlice(gpa, bytes[0..len]) catch return copy.reset();
    if (!final) return;

    defer copy.reset();
    const text = decode(copy.encoded.items) orelse return;
    app.clipboard.deinit(gpa);
    app.clipboard = .fromOwnedSlice(text);
    app.clipboard_revision +%= 1;
}

fn decode(message: []const u8) ?[]u8 {
    const target, const encoded = std.mem.cutScalar(u8, message, ';') orelse return null;
    if (target.len != 0 and !std.mem.eql(u8, target, "c")) return null;
    const decoder = if (std.mem.endsWith(u8, encoded, "=")) std.base64.standard.Decoder else std.base64.standard_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return null;
    if (size == 0 or size > limit) return null;
    const text = gpa.alloc(u8, size) catch return null;
    decoder.decode(text, encoded) catch {
        gpa.free(text);
        return null;
    };
    if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) {
        gpa.free(text);
        return null;
    }
    return text;
}
