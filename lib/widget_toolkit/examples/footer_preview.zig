//! This host draws with SVG. It uses the toolkit's computed slots for both
//! rendering and hit-testing, so it does not repeat the layout rules.
const std = @import("std");
const toolkit = @import("widget_toolkit");
const footer = toolkit.dialog_footer;

const Id = enum { Save, Discard, Cancel };
const Footer = footer.Footer(Id);
const actions = [_]Footer.Action{
    .{ .id = .Save, .role = .primary },
    .{ .id = .Discard, .role = .secondary, .destructive = true },
    .{ .id = .Cancel, .role = .cancel },
};

fn drawRow(writer: *std.Io.Writer, y: f32, order: footer.Order, caption: []const u8) !void {
    const area: toolkit.Rect = .{ .x = 16, .y = y, .w = 328, .h = 34 };
    const layout = Footer.layout(&actions, order, area, .{ .arrangement = .fill });
    try writer.print("<text x=\"{d}\" y=\"{d}\">{s}</text>\n", .{ area.x, area.y - 8, caption });
    for (layout.displayed()) |slot| {
        const box = slot.rect;
        const center_x = box.x + box.w / 2;
        const center_y = box.y + box.h / 2;
        const hit = layout.hit(center_x, center_y) orelse return error.MissingAction;
        if (hit != slot.action.id) return error.WrongAction;
        try writer.print(
            \\<rect x="{d}" y="{d}" width="{d}" height="{d}" rx="6" fill="none" stroke="currentColor"/>
            \\<text x="{d}" y="{d}" text-anchor="middle" dominant-baseline="central">{s}</text>
            \\
        , .{ box.x, box.y, box.w, box.h, center_x, center_y, @tagName(hit) });
    }
}

pub fn main(init: std.process.Init) !void {
    var buffer: [2048]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const writer = &stdout.interface;
    try writer.writeAll(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 360 152" width="360" height="152"
        \\     font-family="sans-serif" font-size="14" fill="currentColor">
        \\<title>RediWM toolkit dialog footer preview</title>
        \\
    );
    try drawRow(writer, 36, .trailing, "Primary action last");
    try drawRow(writer, 100, .leading, "Primary action first");
    try writer.writeAll("</svg>\n");
    try writer.flush();
}
