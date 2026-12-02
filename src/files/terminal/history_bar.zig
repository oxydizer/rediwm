const scrollbar = @import("ui").widgets.scrollbar;
const tc = @import("model.zig").c;

pub fn geometry(session: *tc.FT, track: scrollbar.Rect) ?scrollbar.Geometry {
    if (tc.ft_alternate(session)) return null;
    const rows = tc.ft_rows(session);
    return scrollbar.Geometry.compute(.vertical, track, @floatFromInt(rows), @floatFromInt(rows + tc.ft_history(session)), offset(session));
}

pub fn offset(session: *tc.FT) f32 {
    return @floatFromInt(tc.ft_history(session) - tc.ft_offset(session));
}

pub fn setOffset(session: *tc.FT, value: f32) void {
    const from_bottom = tc.ft_history(session) - @as(i32, @intFromFloat(@round(value)));
    tc.ft_scroll(session, from_bottom - tc.ft_offset(session));
}
