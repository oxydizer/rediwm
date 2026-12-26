//! Native XDG border controls. A tree attachment owns four non-overlapping
//! strips outside the committed window geometry. Never attach to a popup.
const std = @import("std");
const c = @import("native_scene");
const root = @import("root");
const installed = @hasDecl(root, "Host");
const fixture = @hasDecl(root, "fixture_band");
const chrome = if (installed) @import("ui").window_chrome else if (fixture) root.fixture_chrome else struct {
    pub const Slot = void;
};
const Surface = c.struct_surface;
const View = c.struct_scene_view;
const Box = c.struct_rediwm_snap;
const preview = @import("native_snap_preview.zig");
const alloc = std.heap.c_allocator;
const Style = struct {
    outer: i32,
    band: i32,
    inner: i32,
    colors: [3]u32,
    fn depth(self: Style) i32 {
        return self.outer + self.band + self.inner;
    }
};

fn style(s: *Surface) ?Style {
    if (s.top == null or s.fullscreen or s.xwayland) return null;
    if (fixture and root.fixture_band) return .{ .outer = 1, .band = root.fixture_width, .inner = 1, .colors = .{ 0xffff0000, root.fixture_fill, 0xff0000ff } };
    if (!installed) return null;
    const host = s.server.*.desktop_input orelse return null;
    const prefs = if (root.Host.from(host.*.context orelse return null).preferences) |*prefs| prefs else return null;
    const cfg = &prefs.compositor;
    if (cfg.window_controls != .border or (!cfg.workspace_window_chrome and s.server.*.automatic_layout)) return null;
    const id: []const u8 = if (s.app_id == null) "" else std.mem.span(s.app_id);
    const rules = @import("config").window_rules.resolve(prefs.window_rules, .{
        .app_id = id,
        .title = if (s.title == null) "" else std.mem.span(s.title),
        .dialog = s.owner != null,
    });
    if (rules.decorations) |mode| {
        if (mode == .client) return null;
    } else if (cfg.other_app_chrome == .never and !std.mem.startsWith(u8, id, "rediwm-")) return null;
    const theme = &@import("ui").theme.global;
    var fill = theme.window_band_fill orelse theme.window_fg;
    if (theme.window_band_fill == null) fill[3] = 0.06;
    return .{ .outer = chrome.outerBorder(), .inner = chrome.innerBorder(), .band = @intFromFloat(@round(std.math.clamp(theme.window_band_width, 4, 12))), .colors = .{ preview.pixel(theme.window_border, 1), preview.pixel(fill, 1), preview.pixel(theme.window_inner_border, 1) } };
}

pub const Rim = c.struct_window_rim;
pub fn snapshot(s: *Surface) Rim {
    const st = style(s) orelse return .{ .fixed = true };
    return .{ .fixed = true, .outer = st.outer, .inner = st.inner, .band = st.band, .colors = st.colors };
}

pub fn depth(r: Rim) i32 {
    return r.outer + r.band + r.inner;
}

// A newer request can already be in the transaction queue when an older
// buffer lands. Never infer the latest request from the applied serial.
fn committed(s: *Surface) ?Style {
    const live = style(s);
    const d = if (live) |st| st.depth() else 0;
    if (s.top != null and !s.fullscreen and !s.xwayland and s.server.*.head_count != 0 and
        (s.maximized or s.tile != 0 or s.automatic_box.width != 0) and d != s.pending_window.requested_depth)
        c.window_configure(s);
    const r = s.window.ack.rim;
    if (!r.fixed or depth(r) == d) return live;
    if (r.band == 0) return null;
    return .{ .outer = r.outer, .inner = r.inner, .band = r.band, .colors = r.colors };
}

// Only fixed placements reserve the rim. Floating restores already describe
// client geometry, and a fullscreen request always consumes the full head.
pub fn inset(s: *Surface, b: Box) Box {
    const d = (style(s) orelse return b).depth();
    if (b.width <= 2 * d or b.height <= 2 * d) return b;
    return .{ .x = b.x + d, .y = b.y + d, .width = b.width - 2 * d, .height = b.height - 2 * d };
}

const attachment_type = c.struct_rediwm_attachment_type{ .name = "control band", .destroy = destroy };
const Frame = struct {
    attachment: c.struct_rediwm_attachment = .{},
    sides: [4]View = @splat(.{}),
    cached: ?Style = null,
    box: Box = .{},
    pressed: ?chrome.Slot = null,
    map_id: u64 = 0,

    fn find(s: *Surface) ?*Frame {
        const item: *c.struct_rediwm_attachment = c.rediwm_attachment_find(&s.tree.*.node.attachments, s, &attachment_type) orelse return null;
        return @fieldParentPtr("attachment", item);
    }
    fn create(s: *Surface) ?*Frame {
        const f = alloc.create(Frame) catch return null;
        f.* = .{};
        c.rediwm_attachment_init(&f.attachment, &s.tree.*.node.attachments, s, &attachment_type);
        return f;
    }
    fn hide(f: *Frame) void {
        f.pressed = null;
        f.cached = null;
        for (&f.sides) |*v| if (v.buffer != null) {
            c.rediwm_node_set_enabled(&v.buffer.*.node, false);
        };
    }
};
fn destroy(raw: [*c]c.struct_rediwm_attachment) callconv(.c) void {
    const item: *c.struct_rediwm_attachment = raw;
    c.rediwm_attachment_finish(item);
    alloc.destroy(@as(*Frame, @fieldParentPtr("attachment", item)));
}

fn paint(v: *View, b: Box, side: usize, st: Style) bool {
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, b.width, b.height, null, 0) orelse return false;
    defer _ = c.pixman_image_unref(image);
    const data = c.pixman_image_get_data(image);
    const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(image), 4));
    for (0..@intCast(b.height)) |y| for (0..@intCast(b.width)) |x| {
        const i: i32 = @intCast(x);
        const j: i32 = @intCast(y);
        const distance = switch (side) {
            0 => @min(i, b.width - 1 - i, j),
            1 => @min(i, b.width - 1 - i, b.height - 1 - j),
            2 => i,
            else => b.width - 1 - i,
        };
        data[y * stride + x] = st.colors[if (distance < st.outer) @as(usize, 0) else if (distance < st.outer + st.band) @as(usize, 1) else 2];
    };
    c.replace_image(v, image);
    c.rediwm_buffer_set_source(v.buffer, .{ .width = @floatFromInt(b.width), .height = @floatFromInt(b.height) });
    c.rediwm_buffer_set_dest_size(v.buffer, b.width, b.height);
    return true;
}

pub fn sync(s: *Surface) void {
    if ((!installed and !fixture) or s.tree == null) return;
    const prior = Frame.find(s);
    const st = if (s.visual.buffer.*.image != null and !s.minimized and s.tree.*.node.enabled and !c.window_fullscreen(s) and @import("native_workspace.zig").visible(s)) committed(s) else null;
    const tokens = st orelse {
        if (prior) |f| f.hide();
        return;
    };
    const client = c.window_bounds(s);
    const d = tokens.depth();
    if (client.width < 1 or client.height < 1 or client.width > c.MAX_SIDE - 2 * d or client.height > c.MAX_SIDE - 2 * d) {
        if (prior) |f| f.hide();
        return;
    }
    const f = prior orelse Frame.create(s) orelse return;
    // Reject geometry whose outer edge or local offset is not representable.
    for ([_]i64{ client.x, client.y, @as(i64, client.x) - s.tree.*.node.x, @as(i64, client.y) - s.tree.*.node.y }) |axis| {
        if (axis < std.math.minInt(i32) + d or axis > std.math.maxInt(i32) - @max(client.width, client.height) - d) return f.hide();
    }
    const box: Box = .{ .x = client.x - d, .y = client.y - d, .width = client.width + 2 * d, .height = client.height + 2 * d };
    const redraw = f.box.width != box.width or f.box.height != box.height or !std.meta.eql(f.cached, st);
    const x = box.x - s.tree.*.node.x;
    const y = box.y - s.tree.*.node.y;
    for (&f.sides, [_]Box{
        .{ .x = x, .y = y, .width = box.width, .height = d },
        .{ .x = x, .y = y + box.height - d, .width = box.width, .height = d },
        .{ .x = x, .y = y + d, .width = d, .height = client.height },
        .{ .x = x + box.width - d, .y = y + d, .width = d, .height = client.height },
    }, 0..) |*v, b, i| {
        if (v.buffer == null) {
            v.buffer = c.rediwm_buffer_create_bound(s.tree, null, null) orelse return f.hide();
            v.buffer.*.node.data = v;
        }
        if (redraw and !paint(v, b, i, tokens)) return f.hide();
        c.rediwm_node_set_position(&v.buffer.*.node, b.x, b.y);
        c.rediwm_node_set_enabled(&v.buffer.*.node, true);
    }
    if (f.map_id != s.map_id or redraw) f.pressed = null;
    f.map_id = s.map_id;
    f.box = box;
    f.cached = st;
}

pub const Hit = struct { surface: *Surface, slot: chrome.Slot };
pub fn hit(server: *c.struct_server, x: f64, y: f64) ?Hit {
    if ((!installed and !fixture) or server.locker != null or !c.output_contains(server, x, y)) return null;
    var link: *c.struct_wl_list = server.stack.prev;
    while (link != &server.stack) : (link = link.prev) {
        const v: *View = @fieldParentPtr("link", link);
        if (v.outputs == 0 or v == @as(?*View, server.osd_view) or v == @as(?*View, server.tooltip_view) or preview.owns(server, v) or !c.rediwm_snap_contains(v.box, x, y)) continue;
        if (v.surface != null) return null;
        const tree = v.buffer.*.node.parent orelse return null;
        const item: *c.struct_rediwm_attachment = c.rediwm_attachment_find(&tree.*.node.attachments, tree.*.node.data, &attachment_type) orelse return null;
        const f: *Frame = @fieldParentPtr("attachment", item);
        for (&f.sides) |*side| {
            if (side == v) break;
        } else return null;
        const s: *Surface = @ptrCast(@alignCast(tree.*.node.data.?));
        if (s.root != s or s.minimized or s.map_id != f.map_id or f.cached == null or !std.meta.eql(f.cached, style(s)) or !@import("native_workspace.zig").visible(s)) return null;
        const b = f.box;
        const slot = chrome.bandSlotAt(b.width, b.height, f.cached.?.depth(), x - @as(f64, @floatFromInt(b.x)), y - @as(f64, @floatFromInt(b.y))) orelse return null;
        return .{ .surface = s, .slot = slot };
    }
    return null;
}

pub fn mark(s: *Surface, slot: ?chrome.Slot) void {
    if ((installed or fixture) and s.tree != null) if (Frame.find(s)) |f| {
        f.pressed = slot;
    };
}
pub fn release(s: *Surface, x: f64, y: f64, click: bool) void {
    if (!installed and !fixture) return;
    if (s.tree == null) return;
    const f = Frame.find(s) orelse return;
    const slot = f.pressed orelse return;
    f.pressed = null;
    if (!click or c.window_modal(s) != s) return;
    const current = hit(s.server, x, y) orelse return;
    if (current.surface != s or current.slot != slot) return;
    switch (slot) {
        .center => return,
        .bottom => c.window_minimize(s),
        .top => _ = c.window_toggle_mode(s, false),
        inline else => |edge| @import("native_window.zig").bandTile(s, @field(@import("snap_model.zig").Tile, @tagName(edge))),
    }
}
