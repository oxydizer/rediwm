const std = @import("std");
const controls = @import("gtk_window_controls");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.ExpectedConfigHomeAndMode;
    const border = if (std.mem.eql(u8, args[2], "border")) true else if (std.mem.eql(u8, args[2], "buttons")) false else return error.InvalidMode;
    try controls.apply(init.io, args[1], border);
}
