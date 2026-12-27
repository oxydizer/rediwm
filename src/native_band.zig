//! Native XDG border controls. A tree attachment owns four non-overlapping
//! strips outside the committed window geometry. Never attach to a popup.
const std = @import("std");
const c = @import("native_scene");
const root = @import("root");
const installed = @hasDecl(root, "Host");
const fixture = @hasDecl(root, "fixture_band");
const ui = @import("ui");
const chrome = if (installed or fixture) ui.window_chrome else struct {
    pub const Slot = void;
};
const Surface = c.struct_surface;
const View = c.struct_scene_view;
const Box = c.struct_rediwm_snap;
const preview = @import("native_snap_preview.zig");
const alloc = std.heap.c_allocator;
// UI owns all painter code and its transitively imported geometry and blend
// functions. The fixture also imports that same module, not these files
// through the native root (Zig rejects dual ownership even in a lazy branch).
pub const band_ink = ui.control_band_ink;
pub const band_raster = ui.control_band_raster;
pub const border_glow = ui.border_glow;
const Surfaces = @import("native_resource.zig").Surfaces;

// Blend a premultiplied ring/tint over a premultiplied backing. The native
// protocol fixture and the installed desktop use identical integer rounding
// without importing the UI module's source files into the fixture root.
fn over(dst: u32, src: u32) u32 {
    const inv = 255 - (src >> 24);
    const rb = (dst & 0x00FF00FF) * inv + 0x00800080;
    const ag = ((dst >> 8) & 0x00FF00FF) * inv + 0x00800080;
    const rb_done = ((rb + ((rb >> 8) & 0x00FF00FF)) >> 8) & 0x00FF00FF;
    const ag_done = (ag + ((ag >> 8) & 0x00FF00FF)) & 0xFF00FF00;
    return src +% (rb_done | ag_done);
}
const Style = struct {
    outer: i32,
    band: i32,
    inner: i32,
    colors: [3]u32,
    hover_color: u32 = 0,
    active_color: u32 = 0,
    pressed_color: u32 = 0,
    lighting: band_ink.Lighting = .{},
    glow: border_glow.Light = .{},
    fn depth(self: Style) i32 {
        return self.outer + self.band + self.inner;
    }
};

fn style(s: *Surface) ?Style {
    if (s.top == null or s.fullscreen or s.xwayland) return null;
    if (fixture and root.fixture_band) return .{
        .outer = 1,
        .band = root.fixture_width,
        .inner = 1,
        .colors = .{ over(root.fixture_backing, root.fixture_ink[0]), over(root.fixture_backing, root.fixture_fill), over(root.fixture_backing, root.fixture_ink[2]) },
        .hover_color = root.fixture_hover_tint,
        .active_color = root.fixture_active_tint,
        .pressed_color = root.fixture_hover_tint,
        .lighting = root.fixture_lighting,
        .glow = root.fixture_glow,
    };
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
    // Classic paints the three translucent rings over its window chrome
    // fill, not directly over the wallpaper. Keep the configured alpha:
    // a deliberately transparent window_bg must remain transparent.
    const backing = preview.pixel(theme.window_bg, 1);
    const fill = preview.pixel(theme.window_band_fill orelse theme.window_fg, if (theme.window_band_fill == null) 0.06 else 1);
    const hover = theme.window_band_hover orelse theme.accent;
    const hover_strength: f32 = if (theme.window_band_hover == null) 0.4 else 1;
    return .{
        .outer = chrome.outerBorder(),
        .inner = chrome.innerBorder(),
        .band = @intFromFloat(@round(std.math.clamp(theme.window_band_width, 4, 12))),
        .colors = .{ over(backing, preview.pixel(theme.window_border, 1)), over(backing, fill), over(backing, preview.pixel(theme.window_inner_border, 1)) },
        .hover_color = preview.pixel(hover, hover_strength),
        .active_color = preview.pixel(theme.accent, theme.window_band_active_alpha),
        .pressed_color = preview.pixel(hover, hover_strength * 1.5),
        .lighting = .{
            .rest = band_ink.reliefFor(theme.window_band_relief),
            .hover = band_ink.reliefFor(theme.window_band_hover_relief),
            .depth = theme.relief_depth,
            .angle = theme.relief_light_angle,
            .dark = theme.relief_dark,
            .light = theme.relief_light,
        },
        .glow = if (theme.border_glow_enabled) .{
            .reach = theme.border_glow_reach,
            .radius = @max(0.5 * theme.border_glow_length, 1),
            .depth = @max(theme.border_glow_depth, 0),
            .color = theme.border_glow,
        } else .{},
    };
}

pub const Rim = c.struct_window_rim;
pub fn snapshot(s: *Surface) Rim {
    const st = style(s) orelse return .{ .fixed = true };
    return .{
        .fixed = true,
        .outer = st.outer,
        .inner = st.inner,
        .band = st.band,
        .colors = st.colors,
        .hover_color = st.hover_color,
        .active_color = st.active_color,
        .pressed_color = st.pressed_color,
        .rest_relief = @backingInt(st.lighting.rest),
        .hover_relief = @backingInt(st.lighting.hover),
        .relief_depth = st.lighting.depth,
        .light_angle = st.lighting.angle,
        .relief_dark = st.lighting.dark,
        .relief_light = st.lighting.light,
        .glow_reach = st.glow.reach,
        .glow_radius = st.glow.radius,
        .glow_depth = st.glow.depth,
        .glow_color = st.glow.color,
    };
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
    return .{
        .outer = r.outer,
        .inner = r.inner,
        .band = r.band,
        .colors = r.colors,
        .hover_color = r.hover_color,
        .active_color = r.active_color,
        .pressed_color = r.pressed_color,
        .lighting = .{ .rest = @fromBackingInt(@intCast(r.rest_relief)), .hover = @fromBackingInt(@intCast(r.hover_relief)), .depth = r.relief_depth, .angle = r.light_angle, .dark = r.relief_dark, .light = r.relief_light },
        .glow = .{ .reach = r.glow_reach, .radius = r.glow_radius, .depth = r.glow_depth, .color = r.glow_color },
    };
}

// Only fixed placements reserve the rim. Floating restores already describe
// client geometry, and a fullscreen request always consumes the full head.
pub fn inset(s: *Surface, b: Box) Box {
    const d = (style(s) orelse return b).depth();
    if (b.width <= 2 * d or b.height <= 2 * d) return b;
    return .{ .x = b.x + d, .y = b.y + d, .width = b.width - 2 * d, .height = b.height - 2 * d };
}

const Highlight = struct {
    active: ?chrome.Slot = null,
    hovered: ?chrome.Slot = null,
    pressed: ?chrome.Slot = null,
    glow: ?border_glow.Probe = null,

    // Only repaint strips that actually show the changed segments.
    fn forSide(self: Highlight, side: usize, frame: Box, st: Style) Highlight {
        if (!installed and !fixture) return .{};
        const slots = band_raster.stripSlots(band_raster.edges[side]);
        var result: Highlight = .{};
        inline for (.{ "active", "hovered", "pressed" }) |field| {
            if (@field(self, field)) |slot| for (slots) |shown| {
                if (shown == slot) @field(result, field) = slot;
            };
        }
        if (self.glow) |p| {
            const d: f32 = @floatFromInt(st.depth());
            const w: f32 = @floatFromInt(frame.width);
            const h: f32 = @floatFromInt(frame.height);
            const distance = switch (side) {
                0 => @max(0, p.y - d),
                1 => @max(0, h - d - p.y),
                2 => @max(0, p.x - d),
                else => @max(0, w - d - p.x),
            };
            if (distance < st.glow.radius) result.glow = p;
        }
        return result;
    }
};

fn activeSlot(s: *const Surface) ?chrome.Slot {
    if (!installed and !fixture) return null;
    const ack = s.window.ack;
    if (s.automatic_box.width != 0) return null;
    if (ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED) return .top;
    const l = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
    const r = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    const t = c.XDG_TOPLEVEL_RESIZE_EDGE_TOP;
    const b = c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM;
    return switch (ack.tiled_edges) {
        l | t | b => .left,
        r | t | b => .right,
        l | t => .top_left,
        r | t => .top_right,
        l | b => .bottom_left,
        r | b => .bottom_right,
        else => null,
    };
}

const attachment_type = c.struct_rediwm_attachment_type{ .name = "control band", .destroy = destroy };
const Frame = struct {
    attachment: c.struct_rediwm_attachment = .{},
    sides: [4]View = @splat(.{}),
    cached: ?Style = null,
    box: Box = .{},
    pressed: ?chrome.Slot = null,
    hovered: ?chrome.Slot = null,
    glow: ?border_glow.Probe = null,
    painted: [4]Highlight = @splat(.{}),
    map_id: u64 = 0,

    fn find(s: *Surface) ?*Frame {
        if (s.tree == null) return null;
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
        f.hovered = null;
        f.glow = null;
        f.cached = null;
        f.painted = @splat(.{});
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

fn paint(v: *View, b: Box, side: usize, st: Style, frame: Box, highlight: Highlight) bool {
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, b.width, b.height, null, 0) orelse return false;
    defer _ = c.pixman_image_unref(image);
    const data = c.pixman_image_get_data(image);
    const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(image), 4));
    const d = st.depth();
    const ink: band_ink.Ink = .{
        .fill = @splat(0),
        .active = band_ink.straight(st.active_color),
        .hover = band_ink.straight(st.hover_color),
        .pressed = band_ink.straight(st.pressed_color),
        .disabled = @splat(0),
    };
    const bevel = st.lighting.prepare();
    const show_segments = highlight.active != null or highlight.hovered != null or highlight.pressed != null;
    const sculpted = bevel.mode(.{}) != .flat or bevel.mode(.{ .hovered = true }) != .flat;
    for (0..@intCast(b.height)) |y| for (0..@intCast(b.width)) |x| {
        const i: i32 = @intCast(x);
        const j: i32 = @intCast(y);
        const distance = switch (side) {
            0 => @min(i, b.width - 1 - i, j),
            1 => @min(i, b.width - 1 - i, b.height - 1 - j),
            2 => i,
            else => b.width - 1 - i,
        };
        const ring: usize = if (distance < st.outer) 0 else if (distance < st.outer + st.band) 1 else 2;
        var color = st.colors[ring];
        const fx = i + if (side == 3) frame.width - d else @as(i32, 0);
        const fy = j + switch (side) {
            0 => @as(i32, 0),
            1 => frame.height - d,
            else => d,
        };
        if (ring == 1 and (show_segments or sculpted)) {
            if (chrome.bandSlotAt(frame.width, frame.height, d, @as(f64, @floatFromInt(fx)) + 0.5, @as(f64, @floatFromInt(fy)) + 0.5)) |slot| {
                const state: band_ink.State = .{ .active = highlight.active == slot, .hovered = highlight.hovered == slot, .pressed = highlight.pressed == slot };
                if (show_segments) ink.paint(&color, 1, state, false);
                if (bevel.mode(state) != .flat) {
                    // The native frame is still rectangular; use that actual
                    // visible outline rather than claiming a rounded hit mask.
                    const left = fx;
                    const right = frame.width - 1 - fx;
                    const top = fy;
                    const bottom = frame.height - 1 - fy;
                    var nx: f32 = if (left == distance) -1 else if (right == distance) 1 else 0;
                    var ny: f32 = if (top == distance) -1 else if (bottom == distance) 1 else 0;
                    const length = @sqrt(nx * nx + ny * ny);
                    if (length > 0) {
                        nx /= length;
                        ny /= length;
                        const midpoint = @as(f32, @floatFromInt(st.band)) / 2;
                        const across = (@as(f32, @floatFromInt(distance - st.outer)) + 0.5 - midpoint) / midpoint;
                        bevel.paint(&color, state, across, nx, ny, 1);
                    }
                }
            }
        }
        if (highlight.glow) |p| {
            const px: f32 = @as(f32, @floatFromInt(fx)) + 0.5;
            const py: f32 = @as(f32, @floatFromInt(fy)) + 0.5;
            const inward: f32 = @as(f32, @floatFromInt(distance)) + 0.5;
            const coverage = st.glow.coverage(p, px, py, inward, @floatFromInt(st.outer));
            if (coverage > 0) band_ink.blend(&color, st.glow.color, coverage);
        }
        data[y * stride + x] = color;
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
    if (f.map_id != s.map_id or redraw) {
        f.pressed = null;
        f.hovered = null;
        f.glow = null;
    }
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
        const state = highlights(s, f).forSide(i, box, tokens);
        if (redraw or !std.meta.eql(f.painted[i], state)) {
            if (!paint(v, b, i, tokens, box, state)) return f.hide();
            f.painted[i] = state;
        }
        c.rediwm_node_set_position(&v.buffer.*.node, b.x, b.y);
        c.rediwm_node_set_enabled(&v.buffer.*.node, true);
    }
    f.map_id = s.map_id;
    f.box = box;
    f.cached = st;
}

// Read the applied scene attachment, never a new config or pending ACK.
// This does not call sync/committed (which may configure a window).
pub const AppliedFrame = struct { box: Box, depth: i32 };
pub fn appliedFrame(s: *Surface) ?AppliedFrame {
    if ((!installed and !fixture) or s.xwayland or s.root != s or s.minimized or s.tree == null) return null;
    const f = Frame.find(s) orelse return null;
    const st = f.cached orelse return null;
    if (f.map_id != s.map_id or !s.tree.*.node.enabled) return null;
    for (&f.sides) |*view| {
        const buffer = view.buffer orelse return null;
        if (!buffer.*.node.enabled or buffer.*.image == null) return null;
    }
    return .{ .box = f.box, .depth = st.depth() };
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

// Layout refreshes output membership and surface stacking before this
// query. Use the same hit path as the press, so an occluding window or a
// popup cannot light a control behind it.
fn hoveredTarget(server: *c.struct_server) ?Hit {
    if (fixture) {
        const pos = root.fixture_hover orelse return null;
        return hit(server, pos[0], pos[1]);
    }
    if (!installed) return null;
    const seat: *c.struct_seat = server.seat orelse return null;
    if (!seat.active or !seat.inside or seat.panel_hover or seat.buttons != 0 or seat.grab.target != null or
        seat.transfer != null or seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or seat.switcher.count != 0 or
        seat.switcher_pointer_grab or seat.touch.emulating or seat.protocols.active != null or c.popup_grab(server) != null) return null;
    const result = hit(server, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y)) orelse return null;
    if (c.window_modal(result.surface) != result.surface) return null;
    return result;
}

fn glowFor(s: *Surface, f: *const Frame, st: Style, target: ?Hit) ?border_glow.Probe {
    if (!(st.glow.reach > 0 and st.glow.radius > 0 and st.glow.color[3] > 0) or
        s.window.ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED or s.server.*.locker != null or
        !@import("native_workspace.zig").visible(s)) return null;
    const point: [2]f64 = if (fixture) root.fixture_hover orelse return null else blk: {
        if (!installed) return null;
        const seat: *c.struct_seat = s.server.*.seat orelse return null;
        if (!seat.active or !seat.inside or seat.panel_hover or seat.buttons != 0 or seat.grab.target != null or
            seat.transfer != null or seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or seat.switcher.count != 0 or
            seat.switcher_pointer_grab or seat.touch.emulating or seat.protocols.active != null or c.popup_grab(s.server) != null)
            return null;
        // Like Classic, a picked band owns the glow. Otherwise only the
        // focused window can light, and never through another surface.
        if (target) |hit_target| {
            if (hit_target.surface != s) return null;
        } else {
            if (seat.focus == null or seat.focus.*.root != s) return null;
            if (seat.hover != null and seat.hover.*.root != s) return null;
        }
        if (c.window_modal(s) != s) return null;
        break :blk .{ c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y) };
    };
    if (fixture and (target == null or target.?.surface != s)) return null;
    if (!c.output_contains(s.server, point[0], point[1])) return null;
    const w: f32 = @floatFromInt(f.box.width);
    const h: f32 = @floatFromInt(f.box.height);
    const x: f32 = @floatCast(point[0] - @as(f64, @floatFromInt(f.box.x)));
    const y: f32 = @floatCast(point[1] - @as(f64, @floatFromInt(f.box.y)));
    return border_glow.quantized(border_glow.probe(w, h, 0, x, y, st.glow.reach));
}

fn highlights(s: *const Surface, f: *const Frame) Highlight {
    return .{ .active = activeSlot(s), .hovered = f.hovered, .pressed = f.pressed, .glow = f.glow };
}

// Pixels only change: the existing layout, source rectangles, input and
// frame geometry remain valid. On allocations failing leave the old
// strip visible, then retry from its stale memo on the next real repaint.
pub fn refreshHighlights(server: *c.struct_server) void {
    if (!installed and !fixture) return;
    const target = hoveredTarget(server);
    var it = Surfaces.init(&server.surfaces);
    while (it.next()) |s| {
        const f = Frame.find(s) orelse continue;
        const st = f.cached orelse continue;
        f.hovered = if (target != null and target.?.surface == s) target.?.slot else null;
        f.glow = glowFor(s, f, st, target);
        const state = highlights(s, f);
        for (&f.sides, 0..) |*v, i| {
            const shown = state.forSide(i, f.box, st);
            if (std.meta.eql(f.painted[i], shown)) continue;
            const b = Box{ .width = v.item.width, .height = v.item.height };
            if (b.width <= 0 or b.height <= 0) continue;
            if (paint(v, b, i, st, f.box, shown)) f.painted[i] = shown;
        }
    }
}

// The fixed 64-bit provenance table has no spare Site; tag band-only
// requests with an explicit Detail so the established IDs remain stable.
fn repaintBand(server: *c.struct_server) void {
    const origin = @import("native_repaint_origin.zig");
    origin.emitDetail(server, .unknown, origin.detailBit(.band_visual));
}

// Compare the final pointer state with the retained highlight. This works
// even when a button release or keyboard focus transition produces no motion.
pub fn hoverNeedsFrame(server: *c.struct_server) bool {
    if ((!installed and !fixture) or server.publish == null or server.failed != 0 or server.scene == null) return false;
    const target = hoveredTarget(server);
    var it = Surfaces.init(&server.surfaces);
    while (it.next()) |s| {
        const f = Frame.find(s) orelse continue;
        const st = f.cached orelse continue;
        const next = if (target != null and target.?.surface == s) target.?.slot else null;
        if (next != f.hovered or !std.meta.eql(glowFor(s, f, st, target), f.glow)) return true;
    }
    return false;
}

pub fn inputHoverChanged(seat: *c.struct_seat) void {
    if (!installed) return;
    const server: *c.struct_server = seat.server;
    if (hoverNeedsFrame(server)) repaintBand(server);
}

// Real KMS motion and capability changes already request a normal repaint.
// Nested motion/keyboard focus may not. A final button dispatch in either
// backend also calls inputHoverChanged after all ownership bookkeeping.
pub fn nestedHoverChanged(seat: *c.struct_seat) void {
    if (!installed or seat.cursor.local) return;
    inputHoverChanged(seat);
}

pub fn mark(s: *Surface, slot: ?chrome.Slot) void {
    if ((installed or fixture) and s.tree != null) if (Frame.find(s)) |f| {
        if (f.pressed == slot) return;
        f.pressed = slot;
        if (installed) repaintBand(s.server);
    };
}
pub fn release(s: *Surface, x: f64, y: f64, click: bool) void {
    if (!installed and !fixture) return;
    if (s.tree == null) return;
    const f = Frame.find(s) orelse return;
    const slot = f.pressed orelse return;
    f.pressed = null;
    // Process the existing action first; do not repick the input before
    // validating the press. Clearing the tint afterwards is a visual-only
    // repaint, even when the click did not queue a configure.
    defer if (installed) {
        repaintBand(s.server);
    };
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

// The renderer and Classic painter must belong to the exact same Zig
// module. Both direct desktop roots and desktop-as-an-import build this.
test "native band uses UI-owned painter and glow modules" {
    comptime {
        if (band_ink != ui.control_band_ink or
            band_raster != ui.control_band_raster or
            border_glow != ui.border_glow)
            @compileError("native and Classic band painters must have one module owner");
    }
}
