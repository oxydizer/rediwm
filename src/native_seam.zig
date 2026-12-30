//! Clint's side of the handle between scrolling tiles. Where a seam is, whether
//! there is one and what it does is Classic's (`scroll_resize_seam.zig`); this
//! only says how the frames on this desktop are cut, and which of its windows
//! can share an edge now.
const std = @import("std");
const c = @import("native_scene");
const model = @import("scroll_resize_seam.zig");
const scroll = @import("scroll_layout.zig");
const layouts = @import("native_auto_layout.zig");
const strips = @import("native_strip.zig");
const band = @import("native_band.zig");
const wl = @import("native_resource.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;
const Box = c.struct_rediwm_snap;
const installed = @hasDecl(@import("root"), "Host");

pub const Seam = model.Seam;

/// The strip learns of a change only with its next pass; the window knows at once.
pub fn tradesSpace(s: *const Surface) bool {
    return s.automatic_box.width != 0 and s.tile == 0 and !s.minimized and !s.desktop_hidden and !s.maximized and !s.fullscreen;
}

pub const Shapes = struct {
    server: *Server,

    pub fn edge(self: Shapes, key: scroll.Key, box: scroll.Box, side: model.Side) ?model.Span {
        const s = layouts.windowOf(self.server, key) orelse return null;
        if (!tradesSpace(s)) return null;
        const cut = band.cutFor(s, .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height });
        return model.straightEdge(box.width, box.height, cut.radius, cut.polygon, side);
    }
};

fn entryOf(s: *Surface) ?*strips.Entry {
    if (!installed or !tradesSpace(s)) return null;
    return layouts.stripEntry(s);
}

fn whole(value: f64) i32 {
    return @intFromFloat(@floor(value));
}

/// The seam between this window and a neighbor at a point of the gutter.
pub fn at(s: *Surface, x: f64, y: f64) ?Seam {
    const entry = entryOf(s) orelse return null;
    return model.pick(&entry.strip, Shapes{ .server = s.server }, layouts.keyOf(s), whole(x), whole(y));
}

/// How far a tile's edge can be held outside its frame: the gutter.
pub fn reach(s: *Surface, gap: u32) f64 {
    const entry = entryOf(s) orelse return @floatFromInt(gap);
    return @floatFromInt(@max(@as(i64, gap), entry.strip.inner_gap));
}

/// Both windows of a seam that light up with it. Null if one is gone.
pub fn members(server: *Server, seam: Seam) ?[2]*Surface {
    const first = layouts.windowOf(server, seam.first) orelse return null;
    const second = layouts.windowOf(server, seam.second) orelse return null;
    return if (tradesSpace(first) and tradesSpace(second)) .{ first, second } else null;
}

/// The windows of the nearest seam within `distance` of a point on this one.
pub fn lit(s: *Surface, x: f64, y: f64, distance: f32) ?[2]*Surface {
    const entry = entryOf(s) orelse return null;
    const seam = model.pickNear(&entry.strip, Shapes{ .server = s.server }, layouts.keyOf(s), whole(x), whole(y), @intFromFloat(@max(0, distance))) orelse return null;
    return members(s.server, seam);
}

/// The lines after this window, along the strip or across it. None while its
/// frame does not have the size of its tile.
pub fn lines(s: *Surface, frame: Box, along: bool) ?struct { it: model.TrailingLines(Shapes), tile: scroll.Box } {
    const entry = entryOf(s) orelse return null;
    const key = layouts.keyOf(s);
    const tile = entry.strip.rectangle(key) orelse return null;
    if (tile.width != frame.width or tile.height != frame.height) return null;
    return .{ .it = model.trailingLines(&entry.strip, Shapes{ .server = s.server }, key, along), .tile = tile };
}
