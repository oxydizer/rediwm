//! Native XDG border controls. A tree attachment owns four non-overlapping
//! strips around the committed window geometry, with a concentric inner cutout. Never attach to a popup.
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
const isWindow = @import("native_surface_role.zig").isWindow;
const pair = @import("native_pair_presentation.zig");
const frame_clip = @import("native_frame_clip.zig");
const seams = @import("native_seam.zig");
// The standalone servers have no fonts or icons, and so no titlebar.
const titlebar = if (installed) @import("native_titlebar.zig") else struct {
    pub const Kind = enum { minimize, maximize, close };
    pub const Part = union(enum) { control: Kind, icon: Box, tab: title_tabs.Hit, title };
    pub const Titlebar = struct {
        view: View = .{},
        fn hide(_: *@This()) void {}
        fn deinit(_: *@This()) void {}
    };
};
const pair_model = @import("desktop_model").paired_presentation;
const title_tabs = ui.widgets.title_tabs;
const Tabs = if (installed) @import("native_titlebar_tabs.zig") else void;

const Style = struct {
    outer: i32,
    band: i32,
    inner: i32,
    header: i32 = 0,
    radius: f32 = 0,
    backing: u32,
    outer_color: [4]f32,
    inner_color: [4]f32,
    fill: [4]f32,
    hover_color: [4]f32 = @splat(0),
    active_color: [4]f32 = @splat(0),
    lighting: band_ink.Lighting = .{},
    glow: border_glow.Light = .{},
    fn depth(self: Style) i32 {
        return self.outer + self.band + self.inner;
    }
    fn extent(self: Style) Extent {
        return .{ .depth = self.depth(), .header = self.header };
    }
};

/// A configure plans with the mode it offers. What is on screen follows the
/// mode of the client's last commit.
const Stage = enum { offered, committed };

fn style(s: *Surface, stage: Stage) ?Style {
    return if (s.fullscreen) null else nonFullscreenStyle(s, stage);
}

/// Query future floating geometry without changing the live fullscreen rim.
pub fn restoreExtent(s: *Surface) Extent {
    return (nonFullscreenStyle(s, .offered) orelse return .{}).extent();
}

/// The rim's depth on every side, and the titlebar it surrounds with the client.
pub const Extent = struct { depth: i32 = 0, header: i32 = 0 };

/// Classic draws the titlebar of X11 windows, and what is measured by it, smaller.
fn density(s: *const Surface) f32 {
    return if (s.xwindow != null) 0.75 else 1;
}

fn preferences(s: *Surface) ?*@import("config").loader.Config {
    const host = s.server.*.desktop_input orelse return null;
    return if (root.Host.from(host.*.context orelse return null).preferences) |*prefs| prefs else null;
}

const window_rules = @import("config").window_rules;
const Policy = struct { rule: ?window_rules.DecorationMode, mode: window_rules.DecorationMode };

fn decorationPolicy(s: *Surface, prefs: *const @import("config").loader.Config) Policy {
    const id: []const u8 = if (s.app_id == null) "" else std.mem.span(s.app_id);
    const x11 = s.top == null;
    const instance: []const u8 = if (comptime @hasDecl(c, "xwm_instance")) name: {
        const text = c.xwm_instance(s);
        break :name if (x11 and text != null) std.mem.span(text) else "";
    } else "";
    const rule = window_rules.resolve(prefs.window_rules, .{
        // As in Classic, X11 windows are named by their class and instance.
        .app_id = if (x11) "" else id,
        .title = if (s.title == null) "" else std.mem.span(s.title),
        .x11_class = if (x11) id else "",
        .x11_instance = instance,
        .backend = if (x11) .xwayland else .xdg,
        .dialog = s.owner != null,
    }).decorations;
    return .{ .rule = rule, .mode = window_rules.decorationPolicy(rule, prefs.compositor.otherAppChrome(), !x11 and std.mem.startsWith(u8, id, "rediwm-")) };
}

/// `frame`: the window gets our rim. `server`: the client is told to leave
/// out its own decorations. `title`: we paint the titlebar. `client`: a rule or
/// preference forces the client's.
pub const Offer = struct {
    frame: bool = false,
    server: bool = false,
    title: bool = false,
    client: bool = false,

    pub fn state(self: Offer) u32 {
        return if (self.title) c.DECORATION_TITLEBAR else if (self.frame) c.DECORATION_FRAME else c.DECORATION_CLIENT;
    }
};

/// The shared policy decides on the frame. Where Classic would paint a
/// titlebar that Clint cannot (`native_titlebar.available`), the client keeps
/// its own inside the rim. An explicit server rule is passed on as it is.
pub fn decorationOffer(s: *Surface) Offer {
    if (comptime !installed) return .{};
    const prefs = preferences(s) orelse return .{};
    const policy = decorationPolicy(s, prefs);
    const wants_server = if (s.top == null) !s.x_frameless else @import("native_decoration.zig").requestsServer(s);
    const frame = window_rules.offeredDecoration(policy.mode, wants_server) == .server;
    const band = chrome.controlBandWidth(prefs.compositor.window_controls == .border);
    const rim_only = window_rules.borderOnlyChrome(band, policy.rule, policy.mode, wants_server, Tabs.of(s) != null);
    const title = frame and !rim_only and titlebar.available();
    return .{ .client = policy.mode == .client, .frame = frame, .title = title, .server = title or (frame and (rim_only or policy.rule == .server)) };
}

fn committedMode(s: *const Surface) u32 {
    return if (s.decoration != null) s.window.ack.decoration else s.window.kde_decoration;
}

fn nonFullscreenStyle(s: *Surface, stage: Stage) ?Style {
    if (!isWindow(s)) return null;
    if (fixture and root.fixture_band) return .{
        .outer = 1,
        .band = root.fixtureWidth(s),
        .inner = 1,
        .radius = if (@hasDecl(root, "fixture_radius")) root.fixture_radius else 0,
        .backing = root.fixture_backing,
        .outer_color = band_ink.straight(root.fixture_ink[0]),
        .inner_color = band_ink.straight(root.fixture_ink[2]),
        .fill = band_ink.straight(root.fixture_fill),
        .hover_color = band_ink.straight(root.fixture_hover_tint),
        .active_color = band_ink.straight(root.fixture_active_tint),
        .lighting = root.fixture_lighting,
        .glow = root.fixture_glow,
    };
    if (!installed) return null;
    const prefs = preferences(s) orelse return null;
    const cfg = &prefs.compositor;
    if (!window_rules.workspaceChromeEnabled(cfg.workspace_window_chrome, s.server.*.automatic_layout)) return null;
    // An X11 window says what it wants once and takes what it is given.
    const x11 = s.top == null;
    const negotiated: ?bool = if (x11) decorationOffer(s).frame else if (s.decoration == null and s.kde_decoration == null) null else switch (stage) {
        .offered => decorationOffer(s).frame,
        .committed => committedMode(s) >= c.DECORATION_FRAME,
    };
    if (!window_rules.xdgServerDecorations(decorationPolicy(s, prefs).mode, negotiated)) return null;
    const theme = &@import("ui").theme.global;
    // Classic paints the three translucent rings over its window chrome
    // fill, not directly over the wallpaper. Keep the configured alpha:
    // a deliberately transparent window_bg must remain transparent.
    const backing = preview.pixel(theme.window_bg, 1);
    const widths = chrome.rimWidths(cfg.window_controls == .border);
    const titled = if (!x11 and negotiated != null and stage == .committed) committedMode(s) == c.DECORATION_TITLEBAR else decorationOffer(s).title;
    return .{
        .header = if (titled) titlebar.header(widths.depth(), density(s)) else 0,
        .outer = widths.outer,
        .inner = widths.inner,
        .band = widths.band,
        .radius = chrome.frameRadius(),
        .backing = backing,
        .outer_color = theme.window_border,
        .inner_color = theme.window_inner_border,
        .fill = theme.window_band_fill orelse band_ink.withAlpha(theme.window_fg, 0.06),
        .hover_color = theme.window_band_hover orelse band_ink.withAlpha(theme.accent, 0.4),
        .active_color = band_ink.withAlpha(theme.accent, std.math.clamp(theme.window_band_active_alpha, 0, 1)),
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
            .radius = @max(0.5 * theme.border_glow_length * density(s), 1),
            .depth = @max(theme.border_glow_depth * density(s), 0),
            .color = theme.border_glow,
        } else .{},
    };
}

pub const Rim = c.struct_window_rim;
pub fn snapshot(s: *Surface) Rim {
    const st = style(s, .offered) orelse return .{ .fixed = true };
    return .{
        .fixed = true,
        .outer = st.outer,
        .inner = st.inner,
        .band = st.band,
        .header = st.header,
        .radius = st.radius,
        .backing = st.backing,
        .outer_color = st.outer_color,
        .inner_color = st.inner_color,
        .fill = st.fill,
        .hover_color = st.hover_color,
        .active_color = st.active_color,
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
    const live = style(s, .offered);
    const now: Extent = if (live) |st| st.extent() else .{};
    const d = now.depth;
    if (isWindow(s) and !s.fullscreen and s.server.*.head_count != 0) {
        const fixed = s.maximized or s.tile != 0 or s.automatic_box.width != 0;
        if ((fixed and (d != s.pending_window.requested_depth or now.header != s.pending_window.requested_header)) or @import("native_decoration.zig").outdated(s))
            c.window_reconfigure(s);
    }
    const r = s.window.ack.rim;
    if (!r.fixed) return style(s, .committed);
    if (depth(r) == d and r.header == now.header) return live;
    if (depth(r) == 0) return null;
    return .{
        .outer = r.outer,
        .inner = r.inner,
        .band = r.band,
        .header = r.header,
        .radius = r.radius,
        .backing = r.backing,
        .outer_color = r.outer_color,
        .inner_color = r.inner_color,
        .fill = r.fill,
        .hover_color = r.hover_color,
        .active_color = r.active_color,
        .lighting = .{ .rest = @fromBackingInt(@intCast(r.rest_relief)), .hover = @fromBackingInt(@intCast(r.hover_relief)), .depth = r.relief_depth, .angle = r.light_angle, .dark = r.relief_dark, .light = r.relief_light },
        .glow = .{ .reach = r.glow_reach, .radius = r.glow_radius, .depth = r.glow_depth, .color = r.glow_color },
    };
}

// Only fixed placements reserve the rim. Floating restores already describe
// client geometry, and a fullscreen request always consumes the full head.
pub fn inset(s: *Surface, b: Box) Box {
    const st = style(s, .offered) orelse return b;
    const d = st.depth();
    if (b.width <= 2 * d or b.height <= 2 * d + st.header) return b;
    return .{ .x = b.x + d, .y = b.y + d + st.header, .width = b.width - 2 * d, .height = b.height - 2 * d - st.header };
}

const Highlight = struct {
    /// Classic workspace focus accent, separate from the active placement slot.
    focus_outline: ?[4]f32 = null,
    active: ?chrome.Slot = null,
    hovered: ?chrome.Slot = null,
    pressed: ?chrome.Slot = null,
    /// The one under the pointer or a press has no command for the window now.
    disabled: ?chrome.Slot = null,
    glow: ?border_glow.Probe = null,

    // Only repaint strips that actually show the changed segments.
    fn forSide(self: Highlight, side: usize, frame: Box, st: Style, polygon: bool) Highlight {
        if (!installed and !fixture) return .{};
        const edge: usize = if (side < 4) side else if (polygon) side - 4 else if (side < 6) 0 else 1;
        const slots = band_raster.stripSlots(band_raster.edges[edge]);
        var result: Highlight = .{ .focus_outline = self.focus_outline };
        inline for (.{ "active", "hovered", "pressed", "disabled" }) |field| {
            if (@field(self, field)) |slot| for (slots) |shown| {
                if (shown == slot) @field(result, field) = slot;
            };
        }
        if (self.glow) |p| {
            const d: f32 = @floatFromInt(st.depth());
            const w: f32 = @floatFromInt(frame.width);
            const h: f32 = @floatFromInt(frame.height);
            const distance = switch (edge) {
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
const Polygon = if (installed or fixture) ui.window_shape.Resolved else void;
const Frame = struct {
    attachment: c.struct_rediwm_attachment = .{},
    shadow: if (installed) @import("native_shadow.zig") else void = if (installed) .{} else {},
    sides: [8]View = @splat(.{}),
    strips: [2]View = @splat(.{}),
    // One independently committed, opaque client body observed at full size
    // before a strip resize. This is visual state, never input authority.
    content_child: ?*Surface = null,
    // An opaque body demonstrated by the mapped window before a seam drag.
    body_opaque: bool = false,
    content_pending: ?struct { client: ContentRect, automatic: Box, horizontal: bool } = null,
    content_backing: View = .{},
    content_color: ?u32 = null,
    /// The lines to the tiles after this one, kept for reuse.
    seams: std.ArrayList(*View) = .empty,
    seam_color: u32 = 0,
    title: titlebar.Titlebar = .{},
    control: ?titlebar.Kind = null,
    strip_colors: ?StripColors = null,
    visual_only: bool = false,
    cached: ?Style = null,
    box: Box = .{},
    scale: f32 = 1,
    pressed: ?chrome.Slot = null,
    pressed_tile: ?@import("native_auto_layout.zig").BandTile = null,
    hovered: ?chrome.Slot = null,
    glow: ?border_glow.Probe = null,
    painted: [8]Highlight = @splat(.{}),
    map_id: u64 = 0,
    clip: c.struct_rediwm_clip = .{},
    /// The theme's outline of this frame, or null for `clip`'s radius.
    polygon: ?Polygon = null,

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
        if (installed) f.shadow.hide();
        f.pressed = null;
        f.pressed_tile = null;
        f.hovered = null;
        f.glow = null;
        f.cached = null;
        f.clip = .{};
        f.polygon = null;
        f.visual_only = false;
        f.hideStrips();
        f.hideContentBacking();
        f.content_child = null;
        f.body_opaque = false;
        f.content_pending = null;
        f.hideSeams(0);
        f.control = null;
        f.title.hide();
        f.painted = @splat(.{});
        for (&f.sides) |*v| if (v.buffer != null) {
            c.rediwm_node_set_enabled(&v.buffer.*.node, false);
        };
    }
    fn hideSeams(f: *Frame, from: usize) void {
        for (f.seams.items[@min(from, f.seams.items.len)..]) |v| c.rediwm_node_set_enabled(&v.buffer.*.node, false);
    }
    fn hideStrips(f: *Frame) void {
        for (&f.strips) |*v| if (v.buffer != null) c.rediwm_node_set_enabled(&v.buffer.*.node, false);
    }
    fn hideContentBacking(f: *Frame) void {
        if (f.content_backing.buffer != null) c.rediwm_node_set_enabled(&f.content_backing.buffer.*.node, false);
    }
};
fn destroy(raw: [*c]c.struct_rediwm_attachment) callconv(.c) void {
    const item: *c.struct_rediwm_attachment = raw;
    c.rediwm_attachment_finish(item);
    const f: *Frame = @fieldParentPtr("attachment", item);
    f.title.deinit();
    for (f.seams.items) |v| alloc.destroy(v);
    f.seams.deinit(alloc);
    alloc.destroy(f);
}

fn paint(v: *View, box: ui.window_chrome.Rect, st: Style, frame: Box, scale: f32, highlight: Highlight, radius: f32, polygon: ?Polygon) bool {
    const width: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(box.w)) * scale))));
    const height: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(box.h)) * scale))));
    if (width > c.MAX_SIDE or height > c.MAX_SIDE) return false;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, width, height, null, 0) orelse return false;
    defer _ = c.pixman_image_unref(image);
    const data = c.pixman_image_get_data(image);
    const stride: usize = @intCast(@divTrunc(c.pixman_image_get_stride(image), 4));
    if (stride != width) return false;
    const d = st.depth();
    const memo: band_raster.Memo = .{
        .width = frame.width,
        .height = frame.height,
        .scale = scale,
        .radius = radius,
        .shape = 0,
        .ring = st.outer + st.inner,
        .border = d,
        .fill = st.fill,
        .hover_color = st.hover_color,
        .active_color = st.active_color,
        .rest_relief = st.lighting.rest,
        .hover_relief = st.lighting.hover,
        .relief_depth = st.lighting.depth,
        .light_angle = st.lighting.angle,
        .relief_dark = st.lighting.dark,
        .relief_light = st.lighting.light,
        .hover = highlight.hovered,
        .pressed = highlight.pressed,
        .active = highlight.active,
        .disabled = highlight.disabled,
        .disabled_color = if (installed and highlight.disabled != null) band_ink.withAlpha(ui.theme.global.window_fg, 0.12) else @splat(0),
    };
    band_raster.paintNativeRim(data[0 .. stride * @as(usize, @intCast(height))], stride, @intCast(height), memo, box, .{
        .backing = st.backing,
        .outer = st.outer,
        .inner = st.inner,
        .outer_color = highlight.focus_outline orelse st.outer_color,
        .inner_color = st.inner_color,
        .light = st.glow,
        .probe = highlight.glow,
        .polygon = polygon,
    });
    // Like the physical shell/pair rasters, sample the complete image.
    // Clamp bilinear reconstruction at each disjoint piece's texture edge.
    c.pixman_image_set_repeat(image, c.PIXMAN_REPEAT_PAD);
    _ = c.pixman_image_set_filter(image, c.PIXMAN_FILTER_BILINEAR, null, 0);
    v.physical_raster = true;
    c.replace_image(v, image);
    c.rediwm_buffer_set_source(v.buffer, .{ .width = @floatFromInt(width), .height = @floatFromInt(height) });
    c.rediwm_buffer_set_dest_size(v.buffer, box.w, box.h);
    c.rediwm_buffer_set_filter(v.buffer, c.REDIWM_FILTER_BILINEAR);
    return true;
}

/// One for each density: it keeps one size only.
var outline_cache: if (installed or fixture) [2]ui.window_shape.FrameOutlineCache else void = if (installed or fixture) @splat(.{}) else {};

/// The theme's outline of a frame, where this renderer can show one.
fn outline(s: *const Surface, state: ui.window_shape.FrameState, box: Box) ?Polygon {
    const text = if (fixture) (if (@hasDecl(root, "fixture_shape")) root.fixture_shape else "") else ui.theme.global.window_shape;
    return outline_cache[@intFromBool(s.xwindow != null)].frame(state, frame_clip.polygon_ready, text, box.width, box.height, density(s));
}

pub const Cut = struct { radius: f32 = 0, polygon: if (installed or fixture) ?Polygon else ?ui.window_shape.Resolved = null };

/// How the frame of a tile is cut when it has the size of `box`: as `sync` does it.
pub fn cutFor(s: *Surface, box: Box) Cut {
    if (!installed and !fixture) return .{};
    const st = style(s, .committed) orelse return .{};
    const d = st.depth();
    if (box.width <= 2 * d or box.height <= 2 * d) return .{};
    if (outline(s, .windowed, box)) |polygon| return .{ .polygon = polygon };
    return .{ .radius = band_raster.concentricRadius(box.width - 2 * d, box.height - 2 * d, d, ui.window_shape.FrameState.windowed.cornerRadius(st.radius, density(s))) };
}

/// Paints the gutter after a tile for as long as both edges beside it are
/// straight. Beside their curves the wallpaper shows.
fn syncSeams(s: *Surface, f: *Frame) void {
    if (!installed) return;
    var used: usize = 0;
    defer f.hideSeams(used);
    if (f.cached.?.band == 0) return;
    const color = preview.pixel(stripColors(.right).seam, 1);
    const refresh = f.seam_color != color;
    f.seam_color = color;
    for ([_]bool{ true, false }) |along| {
        var shown = seams.lines(s, f.box, along) orelse return;
        while (shown.it.next()) |line| {
            const v = if (used < f.seams.items.len) f.seams.items[used] else made: {
                const v = alloc.create(View) catch return;
                v.* = .{};
                v.buffer = c.rediwm_buffer_create_bound(s.tree, null, null);
                if (v.buffer == null) return alloc.destroy(v);
                v.buffer.*.node.data = v;
                // The gutter answers through the frames beside it.
                v.passive = true;
                f.seams.append(alloc, v) catch {
                    c.rediwm_node_destroy(&v.buffer.*.node);
                    return alloc.destroy(v);
                };
                break :made v;
            };
            if (refresh or v.buffer.*.image == null) {
                const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0) orelse return;
                defer _ = c.pixman_image_unref(image);
                c.pixman_image_get_data(image)[0] = color;
                c.pixman_image_set_repeat(image, c.PIXMAN_REPEAT_PAD);
                c.replace_image(v, image);
                c.rediwm_buffer_set_source(v.buffer, .{ .width = 1, .height = 1 });
            }
            c.rediwm_node_set_position(&v.buffer.*.node, f.box.x - s.tree.*.node.x + line.x - shown.tile.x, f.box.y - s.tree.*.node.y + line.y - shown.tile.y);
            c.rediwm_buffer_set_dest_size(v.buffer, line.width, line.height);
            c.rediwm_node_set_enabled(&v.buffer.*.node, true);
            used += 1;
        }
    }
}

fn rimStrips(box: Box, st: Style, radius: f32, polygon: ?Polygon) [8]ui.window_chrome.Rect {
    if (polygon) |points| return band_raster.nativePolygonStrips(box.width, box.height, st.depth(), st.outer + st.inner, points);
    return band_raster.nativeRimStrips(box.width, box.height, st.depth(), radius);
}

fn frameScale(server: *const c.struct_server, box: Box, previous: f32) f32 {
    var scale: f32 = 0;
    for (server.heads[0..server.head_count]) |head| {
        const h = head.box;
        if (@as(i64, box.x) + box.width <= h.x or @as(i64, h.x) + h.width <= box.x or
            @as(i64, box.y) + box.height <= h.y or @as(i64, h.y) + h.height <= box.y) continue;
        scale = @max(scale, @as(f32, @floatFromInt(head.mode.scale)) / c.SCALE_UNIT);
    }
    if (scale == 0) scale = previous;
    // Retain logical geometry and cap pathological raster allocation.
    return @max(1, @min(scale, @as(f32, @floatFromInt(c.MAX_SIDE)) / @as(f32, @floatFromInt(@max(box.width, box.height)))));
}

const StripColors = struct { body: [4]f32, seam: [4]f32, edge: pair_model.Edge };

fn stripColors(edge: pair_model.Edge) StripColors {
    if (fixture) return .{ .body = .{ 0.12, 0.18, 0.24, 1 }, .seam = .{ 0.6, 0.7, 0.8, 1 }, .edge = edge };
    if (!installed) return .{ .body = @splat(0), .seam = @splat(0), .edge = edge };
    const t = ui.theme.global;
    const fill = t.window_band_fill orelse t.window_fg;
    const amount = std.math.clamp(if (t.window_band_fill != null) fill[3] else 0.17, 0, 1);
    var seam_color = t.window_bg;
    for (0..3) |i| seam_color[i] += (fill[i] - seam_color[i]) * amount;
    seam_color[3] = 1;
    return .{ .body = t.window_bg, .seam = seam_color, .edge = edge };
}

// A desynchronized content child can trail an already committed XDG geometry
// (Firefox's scale-two root plus independently sized viewport is one example).
// Learn a child only if it covered the whole committed client before resizing.
// Never guess a content rectangle from a small decorative or video subsurface.
const ContentRect = @import("desktop_model").geometry.Rect;
const ContentChildren = @import("native_resource.zig").Iterator(Surface, "pending_link");
fn contentGeometry(s: *Surface, child: *Surface) ?ContentRect {
    if (child.parent != @as([*c]Surface, s) or child.subsurface == null or child.synchronized or
        child.tree == null or child.tree.*.node.parent != s.tree or !child.tree.*.node.enabled or
        child.visual.buffer == null or child.visual.buffer.*.image == null) return null;
    const b = child.visual.buffer;
    if (!b.*.node.enabled or b.*.opacity != 1 or b.*.alpha_multiplier != 1) return null;
    var w: i32 = 0;
    var h: i32 = 0;
    c.rediwm_buffer_size(b, &w, &h);
    if (w <= 0 or h <= 0 or w != child.client_width or h != child.client_height) return null;
    return .{
        .x = std.math.cast(i32, @as(i64, s.tree.*.node.x) + child.tree.*.node.x + b.*.node.x) orelse return null,
        .y = std.math.cast(i32, @as(i64, s.tree.*.node.y) + child.tree.*.node.y + b.*.node.y) orelse return null,
        .width = w,
        .height = h,
    };
}

fn contentRect(s: *Surface, child: *Surface) ?ContentRect {
    const rect = contentGeometry(s, child) orelse return null;
    if (!@import("native_opaque.zig").coversSeamBody(child.opaque_region, rect.width, rect.height)) return null;
    return rect;
}

/// Only a single edge strip of the retained client can be missing. Preserve
/// actual child/root pixels and arbitrary transparent holes; never fill both
/// axes or a disconnected interior. Coordinates have already been clipped.
fn contentGap(kept: ContentRect, covered: ContentRect, horizontal: bool) ?ContentRect {
    const inside = kept.intersection(covered) orelse return null;
    if (horizontal) {
        if (inside.y != kept.y or inside.height != kept.height or inside.width == kept.width) return null;
        if (inside.x == kept.x)
            return .{ .x = inside.x + inside.width, .y = kept.y, .width = kept.width - inside.width, .height = kept.height };
        if (@as(i64, inside.x) + inside.width == @as(i64, kept.x) + kept.width)
            return .{ .x = kept.x, .y = kept.y, .width = kept.width - inside.width, .height = kept.height };
    } else {
        if (inside.x != kept.x or inside.width != kept.width or inside.height == kept.height) return null;
        if (inside.y == kept.y)
            return .{ .x = kept.x, .y = inside.y + inside.height, .width = kept.width, .height = kept.height - inside.height };
        if (@as(i64, inside.y) + inside.height == @as(i64, kept.y) + kept.height)
            return .{ .x = kept.x, .y = kept.y, .width = kept.width, .height = kept.height - inside.height };
    }
    return null;
}

// The root's opaque declaration may use XDG window geometry with a shadow
// margin. It is only evidence for a temporary visual backing, never occlusion.
fn rootBodyOpaque(s: *Surface, full: ContentRect) bool {
    if (s.opaque_region == null or full.width <= 0 or full.height <= 0) return false;
    const x = @as(i64, full.x) - s.tree.*.node.x;
    const y = @as(i64, full.y) - s.tree.*.node.y;
    var box: c.pixman_box32_t = .{
        .x1 = std.math.cast(i32, x) orelse return false,
        .y1 = std.math.cast(i32, y) orelse return false,
        .x2 = std.math.cast(i32, x + full.width) orelse return false,
        .y2 = std.math.cast(i32, y + full.height) orelse return false,
    };
    if (c.pixman_region32_contains_rectangle(s.opaque_region, &box) == c.PIXMAN_REGION_IN) return true;
    if (full.width <= 1) return false;
    box.x2 -= 1;
    return c.pixman_region32_contains_rectangle(s.opaque_region, &box) == c.PIXMAN_REGION_IN;
}

fn learnContentChild(s: *Surface, f: *Frame, full: ContentRect) void {
    f.content_pending = null;
    f.content_child = null;
    var children = ContentChildren.init(&s.children);
    while (children.next()) |child| {
        const rect = contentRect(s, child) orelse continue;
        if (!std.meta.eql(full, rect)) continue;
        if (f.content_child != null) {
            f.content_child = null;
            break;
        }
        f.content_child = child;
    }
    f.body_opaque = f.content_child != null or rootBodyOpaque(s, full);
    f.hideContentBacking();
}

fn syncContentBacking(s: *Surface, f: *Frame, placement: ?pair.Plan, actual: Box) bool {
    if (comptime !installed) return true;
    const full: ContentRect = .{ .x = actual.x, .y = actual.y, .width = actual.width, .height = actual.height };
    if (s.server.*.locker != null or s.server.*.capture_suspended) {
        f.content_pending = null;
        f.content_child = null;
        f.body_opaque = false;
        f.hideContentBacking();
        return true;
    }
    // Like Classic's temporary resize backing, place a themed underlay
    // behind an already proven opaque body. A child buffer, viewport and
    // opaque-region declaration can all advance independently. Do not
    // let one of them retire the backing during the actual seam drag.
    if (placement) |plan| {
        if (plan.shaped and s.staged_edge != 0 and f.body_opaque) {
            const desired: ContentRect = .{ .x = plan.client.x, .y = plan.client.y, .width = plan.client.width, .height = plan.client.height };
            if (f.content_child != null) f.content_pending = .{
                .client = desired,
                .automatic = s.automatic_box,
                .horizontal = s.staged_edge == c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT or s.staged_edge == c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT,
            };
            return paintContentBacking(s, f, desired);
        }
    }
    var kept: ContentRect = undefined;
    var horizontal: bool = undefined;
    if (placement) |plan| {
        if (!plan.shaped or s.staged_edge == 0 or f.content_child == null) {
            f.content_pending = null;
            f.hideContentBacking();
            return true;
        }
        kept = plan.retained;
        horizontal = s.staged_edge == c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT or s.staged_edge == c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT;
    } else {
        // The final parent ACK can retire the strip while the desynchronized
        // child still shows its previous extent. Carry only this exact target
        // over the transition, not a general-purpose background for the app.
        const pending = f.content_pending orelse {
            learnContentChild(s, f, full);
            return true;
        };
        if (f.content_child == null or s.staged_edge != 0 or
            !std.meta.eql(full, pending.client) or !std.meta.eql(s.automatic_box, pending.automatic) or
            s.automatic_box.width == 0 or s.tile != 0 or s.maximized or s.fullscreen) {
            learnContentChild(s, f, full);
            return true;
        }
        kept = full;
        horizontal = pending.horizontal;
    }
    // Resolve the remembered identity against current children; never dereference
    // a pointer retained across a detach. Loss cancels this visual hint.
    var children = ContentChildren.init(&s.children);
    var coverage: ?ContentRect = null;
    var attached = false;
    while (children.next()) |child| {
        if (child != f.content_child.?) continue;
        const rect = contentGeometry(s, child) orelse break;
        attached = true;
        // The actual visible body may lag even an already enlarged viewport.
        // Back only the trailing gap beneath this previously qualified child.
        if (@import("native_opaque.zig").seamBackingExtent(child.opaque_region, rect.width, rect.height, horizontal)) |known| {
            coverage = .{ .x = rect.x, .y = rect.y, .width = known.width, .height = known.height };
        }
        break;
    }
    const rect = coverage orelse {
        // A viewport/buffer commit may precede its opaque-region update.
        // Hide the backing until the current body is proven again, but keep
        // the identity of this already qualified, still attached child.
        // Actual detach, unmap or geometry invalidation still retires it.
        if (!attached) {
            f.content_child = null;
            f.content_pending = null;
        }
        f.hideContentBacking();
        return true;
    };
    const gap = contentGap(kept, rect, horizontal) orelse {
        if (placement == null) {
            learnContentChild(s, f, full);
        } else {
            f.content_pending = null;
            f.hideContentBacking();
        }
        return true;
    };
    if (placement) |plan| f.content_pending = .{
        .client = .{ .x = plan.client.x, .y = plan.client.y, .width = plan.client.width, .height = plan.client.height },
        .automatic = s.automatic_box,
        .horizontal = horizontal,
    };
    return paintContentBacking(s, f, if (f.body_opaque) kept else gap);
}

fn paintContentBacking(s: *Surface, f: *Frame, gap: ContentRect) bool {
    const v = &f.content_backing;
    if (v.buffer == null) {
        v.buffer = c.rediwm_buffer_create_bound(s.tree, null, null) orelse return false;
        v.buffer.*.node.data = v;
        v.passive = true;
        v.physical_raster = true;
    }
    var body = ui.theme.global.window_bg;
    body[3] = 1;
    const color = preview.pixel(body, 1);
    if (f.content_color == null or f.content_color.? != color or v.buffer.*.image == null) {
        const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0) orelse return false;
        defer _ = c.pixman_image_unref(image);
        c.pixman_image_get_data(image)[0] = color;
        c.replace_image(v, image);
        c.rediwm_buffer_set_source(v.buffer, .{ .width = 1, .height = 1 });
        f.content_color = color;
    }
    const x = std.math.cast(i32, @as(i64, gap.x) - s.tree.*.node.x) orelse return false;
    const y = std.math.cast(i32, @as(i64, gap.y) - s.tree.*.node.y) orelse return false;
    c.rediwm_node_set_position(&v.buffer.*.node, x, y);
    c.rediwm_buffer_set_dest_size(v.buffer, gap.width, gap.height);
    // A parent commit can restack its children. Keep this temporary backing
    // beneath all client nodes, not above the child's or parent's real ink.
    c.rediwm_node_lower_to_bottom(&v.buffer.*.node);
    c.rediwm_node_set_enabled(&v.buffer.*.node, true);
    return true;
}

fn syncStrips(s: *Surface, f: *Frame, placement: ?pair.Plan) bool {
    const plan = placement orelse {
        f.hideStrips();
        return true;
    };
    const strips = plan.fill orelse {
        f.hideStrips();
        return true;
    };
    const colors = stripColors(strips.edge);
    const refresh = !std.meta.eql(f.strip_colors, @as(?StripColors, colors));
    for (&f.strips, [_]@import("desktop_model").geometry.Rect{ strips.gap, strips.feather }, 0..) |*v, b, index| {
        if (v.buffer == null) {
            v.buffer = c.rediwm_buffer_create_bound(s.tree, null, null) orelse return false;
            v.buffer.*.node.data = v;
            v.physical_raster = true;
        }
        if (refresh or v.buffer.*.image == null) {
            const wide: c_int = if (colors.edge.horizontal()) 128 else 1;
            const tall: c_int = if (colors.edge.horizontal()) 1 else 128;
            const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, wide, tall, null, 0) orelse return false;
            defer _ = c.pixman_image_unref(image);
            for (c.pixman_image_get_data(image)[0..128], 0..) |*pixel, i| {
                const sample = if (colors.edge.leading()) 127 - i else i;
                const t: f32 = @as(f32, @floatFromInt(sample)) / 127;
                var color = colors.body;
                if (index == 0) {
                    for (0..3) |channel| color[channel] += (colors.seam[channel] - color[channel]) * t;
                    color[3] = 1;
                } else color[3] = t;
                pixel.* = preview.pixel(color, 1);
            }
            c.pixman_image_set_repeat(image, c.PIXMAN_REPEAT_PAD);
            _ = c.pixman_image_set_filter(image, c.PIXMAN_FILTER_BILINEAR, null, 0);
            c.replace_image(v, image);
            c.rediwm_buffer_set_source(v.buffer, .{ .width = @floatFromInt(wide), .height = @floatFromInt(tall) });
            c.rediwm_buffer_set_filter(v.buffer, c.REDIWM_FILTER_BILINEAR);
        }
        const x = std.math.cast(i32, @as(i64, plan.client.x) + b.x - s.tree.*.node.x) orelse return false;
        const y = std.math.cast(i32, @as(i64, plan.client.y) + b.y - s.tree.*.node.y) orelse return false;
        c.rediwm_node_set_position(&v.buffer.*.node, x, y);
        c.rediwm_buffer_set_dest_size(v.buffer, b.width, b.height);
        c.rediwm_node_set_enabled(&v.buffer.*.node, true);
        // The rings of a cut frame cross the client: the fill goes beneath them.
        if (f.polygon != null or plan.shaped) {
            const above = if (index == 1) &f.strips[0] else if (f.cached.?.header > 0) &f.title.view else &f.sides[0];
            c.rediwm_node_place_below(&v.buffer.*.node, &above.buffer.*.node);
        }
    }
    f.strip_colors = colors;
    return true;
}

// The feather lies over real old pixels; only the missing gap blocks input.
fn frameOf(view: *const View) ?*const Frame {
    if (!installed and !fixture) return null;
    if (view.surface != null or view.buffer == null) return null;
    const tree = view.buffer.*.node.parent orelse return null;
    const item = c.rediwm_attachment_find(&tree.*.node.attachments, tree.*.node.data, &attachment_type) orelse return null;
    return @fieldParentPtr("attachment", @as(*c.struct_rediwm_attachment, item));
}

pub fn gapId(view: *const View) ?u64 {
    const f = frameOf(view) orelse return null;
    return if (view == &f.strips[0]) f.map_id else null;
}

pub fn shadowLeaf(view: *const View) bool {
    if (!installed) return false;
    const f = frameOf(view) orelse return false;
    for (&f.shadow.views) |*v| if (v == view) return true;
    return false;
}

pub fn frameLeaf(view: *const View) bool {
    if (!installed and !fixture) return false;
    const f = frameOf(view) orelse return false;
    for (&f.sides) |*side| if (side == view) return true;
    return view == &f.title.view or view == &f.content_backing;
}

pub fn rimHit(view: *const View, x: f64, y: f64) bool {
    const f = frameOf(view) orelse return true;
    const st = f.cached orelse return true;
    for (&f.sides) |*side| {
        if (side == view) {
            const d = st.depth();
            const client: Box = .{ .x = f.box.x + d, .y = f.box.y + d, .width = f.box.width - 2 * d, .height = f.box.height - 2 * d };
            return !c.rediwm_snap_contains(client, x, y);
        }
    }
    return true;
}

pub fn isFeather(view: *const View) bool {
    const f = frameOf(view) orelse return false;
    return &f.strips[1] == view;
}

// During release settlement a visual-only rim/missing strip is inert.
// It must not leak the press to an unseen desktop icon or client below.
pub fn stagedNonClient(view: *const View) bool {
    const f = frameOf(view) orelse return false;
    if (&f.strips[0] == view) return true;
    if (!f.visual_only) return false;
    for (&f.sides) |*side| if (side == view) return true;
    return false;
}

pub fn sync(s: *Surface) bool {
    if ((!installed and !fixture) or s.tree == null) return true;
    const placement = pair.plan(s);
    const prior = Frame.find(s);
    const st = if (s.visual.buffer.*.image != null and !s.minimized and s.tree.*.node.enabled and !c.window_fullscreen(s) and @import("native_workspace.zig").visible(s)) committed(s) else null;
    const tokens = st orelse {
        if (prior) |f| f.hide();
        return placement == null;
    };
    const actual = c.window_bounds(s);
    // The rim surrounds the client together with its titlebar.
    var client = if (placement) |p| p.client else actual;
    client.y -|= tokens.header;
    client.height +|= tokens.header;
    const d = tokens.depth();
    if (client.width < 1 or client.height < 1 or client.width > c.MAX_SIDE - 2 * d or client.height > c.MAX_SIDE - 2 * d) {
        if (prior) |f| f.hide();
        return placement == null;
    }
    const f = prior orelse Frame.create(s) orelse return placement == null;
    // Reject geometry whose outer edge or local offset is not representable.
    for ([_]i64{ client.x, client.y, @as(i64, client.x) - s.tree.*.node.x, @as(i64, client.y) - s.tree.*.node.y }) |axis| {
        if (axis < std.math.minInt(i32) + d or axis > std.math.maxInt(i32) - @max(client.width, client.height) - d) {
            f.hide();
            return placement == null;
        }
    }
    const box: Box = .{ .x = client.x - d, .y = client.y - d, .width = client.width + 2 * d, .height = client.height + 2 * d };
    const scale = frameScale(s.server, box, f.scale);
    // The acquired state is authoritative, not a pending resize/drop. As in
    // Classic, manual half/quarter and automatic tiles are windowed frames.
    // Only an active retained pair lease uses a temporary rectangular rim:
    // its gap/feather strips are rectangular until both clients acquire.
    const ack = s.window.ack;
    const frame_state = ui.window_shape.FrameState.fromFlags(ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED, ack.state == c.XDG_TOPLEVEL_STATE_FULLSCREEN);
    // Maximized follows the configured radius; true fullscreen and the
    // maximized polygon policy remain separate.
    const inner_radius = frame_state.cornerRadius(tokens.radius, density(s));
    const rounded = if (placement == null or placement.?.shaped) band_raster.concentricRadius(client.width, client.height, d, inner_radius) else 0;
    // A polygon stays through a pair resize, as in Classic: `syncStrips` puts
    // the gap's fill under the rings and the clip cuts it too.
    const polygon = outline(s, frame_state, box);
    const radius = if (polygon == null) rounded else 0;
    const redraw = !std.meta.eql(f.polygon, polygon) or f.clip.radii[0] != radius or f.box.width != box.width or f.box.height != box.height or scale != f.scale or !std.meta.eql(f.cached, st);
    if (f.map_id != s.map_id or redraw) {
        f.pressed = null;
        f.pressed_tile = null;
        f.hovered = null;
        f.glow = null;
    }
    if (f.map_id != s.map_id) {
        f.content_child = null;
        f.body_opaque = false;
        f.content_pending = null;
        f.hideContentBacking();
        f.control = null;
        f.title.hide();
    }
    const x = box.x - s.tree.*.node.x;
    const y = box.y - s.tree.*.node.y;
    for (&f.sides, rimStrips(box, tokens, radius, polygon), 0..) |*v, b, i| {
        if (b.w <= 0 or b.h <= 0) {
            if (v.buffer != null) c.rediwm_node_set_enabled(&v.buffer.*.node, false);
            continue;
        }
        if (v.buffer == null) {
            v.buffer = c.rediwm_buffer_create_bound(s.tree, null, null) orelse {
                f.hide();
                return placement == null;
            };
            v.buffer.*.node.data = v;
        }
        const state = highlights(s, f).forSide(i, box, tokens, polygon != null);
        if (redraw or !std.meta.eql(f.painted[i], state)) {
            if (!paint(v, b, tokens, box, scale, state, radius, polygon)) {
                f.hide();
                return placement == null;
            }
            f.painted[i] = state;
        }
        c.rediwm_node_set_position(&v.buffer.*.node, x + b.x, y + b.y);
        c.rediwm_node_set_enabled(&v.buffer.*.node, true);
    }
    if (tokens.header > 0) {
        var tab_storage: TabStorage = undefined;
        if (installed and !f.title.sync(s, titleFrame(s, box, tokens, scale, polygon), titleTabs(s, titleFrame(s, box, tokens, scale, polygon), &tab_storage), x, y, &f.sides[0])) {
            f.hide();
            return placement == null;
        }
    } else {
        f.control = null;
        f.title.hide();
    }
    f.clip = if (polygon) |*points| frame_clip.resolvePolygon(box, points.points[0..points.count]) else frame_clip.resolve(box, radius);
    f.polygon = polygon;
    if (installed) f.shadow.sync(s.tree, box, &f.clip, scale, ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED or ack.state == c.XDG_TOPLEVEL_STATE_FULLSCREEN);
    f.map_id = s.map_id;
    f.box = box;
    f.scale = scale;
    f.cached = st;
    f.visual_only = placement != null and !std.meta.eql(placement.?.client, actual);
    if (!syncContentBacking(s, f, placement, actual) or !syncStrips(s, f, placement)) {
        f.hide();
        return false;
    }
    syncSeams(s, f);
    return true;
}


// Opt-in, bounded diagnostic. This runs after the final scene collection and
// cull, before publication. It records geometry only, never names or pixels.
var seam_trace_enabled: ?bool = null;
var seam_trace_reports: u32 = 0;
pub fn traceGap(scene: *c.struct_server) void {
    if (!installed) return;
    if (seam_trace_reports >= 800) return;
    if (seam_trace_enabled == null) {
        const env = c.getenv("REDIWM_NATIVE_SEAM_TRACE");
        seam_trace_enabled = env != null and std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(env))), "1");
    }
    if (!seam_trace_enabled.?) return;
    const grabbed = if (scene.seat) |seat| seat.*.grab.target != null else false;
    if (!pair.active(scene) and !grabbed) return;
    const count = scene.draws.size / @sizeOf(c.struct_scene_draw);
    var surfaces = Surfaces.init(&scene.surfaces);
    while (surfaces.next()) |s| {
        if (seam_trace_reports >= 800) break;
        if (s.automatic_box.width == 0 or s.map_id == 0 or s.minimized or
            !@import("native_workspace.zig").visible(s)) continue;
        const current = c.window_bounds(s);
        const placement = pair.plan(s);
        const plan_rect = if (placement) |p| p.client else Box{};
        const gap = if (placement) |p| if (p.fill) |fill| fill.gap else pair_model.Rect{ .x = 0, .y = 0, .width = 0, .height = 0 } else pair_model.Rect{ .x = 0, .y = 0, .width = 0, .height = 0 };
        const frame = Frame.find(s);
        var gap_box: Box = .{};
        var gap_opacity: f32 = 0;
        var gap_enabled = false;
        var gap_draws: u32 = 0;
        var gap_target: Box = .{};
        if (frame) |f| {
            const v = &f.strips[0];
            if (v.buffer != null) {
                gap_enabled = v.buffer.*.node.enabled;
                gap_box = v.box;
                gap_opacity = v.item.content.opacity;
                if (count != 0) {
                    const draws: [*]const c.struct_scene_draw = @ptrCast(@alignCast(scene.draws.data.?));
                    for (draws[0..count]) |draw| {
                        if (draw.view != v) continue;
                        gap_draws += 1;
                        gap_target = draw.target;
                    }
                }
            }
        }
        seam_trace_reports += 1;
        std.debug.print("clint-seam-trace n={d} id={d} staged={d} settling={} configure={d} ack={d} current={d},{d},{d},{d} target={d},{d},{d},{d} plan={} client={d},{d},{d},{d} gap={d},{d},{d},{d}\n", .{
            seam_trace_reports, s.map_id, s.staged_edge, s.staged_settling, s.debug_configure_serial, s.debug_applied_ack_serial,
            current.x, current.y, current.width, current.height, s.automatic_box.x, s.automatic_box.y, s.automatic_box.width, s.automatic_box.height,
            placement != null, plan_rect.x, plan_rect.y, plan_rect.width, plan_rect.height, gap.x, gap.y, gap.width, gap.height,
        });
        std.debug.print("clint-seam-draw n={d} id={d} enabled={} view={d},{d},{d},{d} opacity={d} draws={d} physical={d},{d},{d},{d} damage={d},{d},{d},{d}\n", .{
            seam_trace_reports, s.map_id, gap_enabled, gap_box.x, gap_box.y, gap_box.width, gap_box.height, gap_opacity, gap_draws,
            gap_target.x, gap_target.y, gap_target.width, gap_target.height,
            scene.damage.x, scene.damage.y, scene.damage.width, scene.damage.height,
        });
    }
}

// During stack collection, root assignment is not yet guaranteed for the
// parent (a below-parent subsurface may be visited first). Only the actual
// applied frame attachment may supply a clip, and no popup inherits it.
pub fn groupClip(owner: *Surface, view: *View) ?*const c.struct_rediwm_clip {
    if ((!installed and !fixture) or owner.minimized or owner.tree == null) return null;
    const f = Frame.find(owner) orelse return null;
    if (f.cached == null or f.map_id != owner.map_id or !frame_clip.shaped(&f.clip) or !owner.tree.*.node.enabled) return null;
    if (view.surface) |surface| {
        var root_surface = surface;
        while (root_surface.*.parent != null) root_surface = root_surface.*.parent;
        if (root_surface != owner) return null;
    } else {
        for (&f.sides) |*side| {
            if (side == view) break;
        } else if (view != &f.title.view and view != &f.strips[0] and view != &f.strips[1] and view != &f.content_backing) return null;
    }
    return &f.clip;
}

pub fn rimClip(view: *View) ?*const c.struct_rediwm_clip {
    if ((!installed and !fixture) or view.buffer == null or view.surface != null) return null;
    const tree = view.buffer.*.node.parent orelse return null;
    const item: *c.struct_rediwm_attachment = c.rediwm_attachment_find(&tree.*.node.attachments, tree.*.node.data, &attachment_type) orelse return null;
    const owner: *Surface = @ptrCast(@alignCast(tree.*.node.data.?));
    const f: *Frame = @fieldParentPtr("attachment", item);
    if (!frame_clip.shaped(&f.clip)) return null;
    return groupClip(owner, view);
}

// Read the applied scene attachment, never a new config or pending ACK.
// This does not call sync/committed (which may configure a window).
pub const AppliedFrame = struct { box: Box, depth: i32, header: i32, radius: f32 };
pub fn appliedFrame(s: *Surface) ?AppliedFrame {
    if (!installed and !fixture) return null;
    const f = Frame.find(s) orelse return null;
    if (f.visual_only) return null;
    return displayedFrame(s);
}

pub fn displayedFrame(s: *Surface) ?AppliedFrame {
    if ((!installed and !fixture) or s.root != s or s.minimized or s.tree == null) return null;
    const f = Frame.find(s) orelse return null;
    const st = f.cached orelse return null;
    if (f.map_id != s.map_id or !s.tree.*.node.enabled) return null;
    const radius: f32 = @floatCast(f.clip.radii[0]);
    for (&f.sides, rimStrips(f.box, st, radius, f.polygon)) |*view, b| {
        if (b.w <= 0 or b.h <= 0) continue;
        const buffer = view.buffer orelse return null;
        if (!buffer.*.node.enabled or buffer.*.image == null) return null;
    }
    return .{ .box = f.box, .depth = st.depth(), .header = st.header, .radius = radius };
}

/// `title` is set on the titlebar, where `slot` means nothing.
pub const Hit = struct { surface: *Surface, slot: chrome.Slot, resize_edges: u32 = 0, outer_reach: bool = false, title: ?Part = null, seam: bool = false };
pub const Part = titlebar.Part;

fn belongsTo(v: *const View, s: *Surface) bool {
    if (v.surface) |leaf| return leaf.*.root != null and c.window_owner(leaf.*.root) == s;
    const tree = v.buffer.*.node.parent orelse return false;
    return tree == s.tree;
}

fn titleFrame(s: *const Surface, box: Box, st: Style, scale: f32, polygon: ?Polygon) titlebar.Frame {
    return .{ .density = density(s), .width = box.width, .height = box.height, .depth = st.depth(), .header = st.header, .border_controls = st.band > 0, .scale = scale, .polygon = polygon };
}

fn titleOf(s: *const Surface, f: *const Frame, st: Style) titlebar.Frame {
    return titleFrame(s, f.box, st, f.scale, f.polygon);
}

pub const TabStorage = if (installed) Tabs.Storage else void;

fn titleTabs(s: *Surface, frame: titlebar.Frame, storage: *TabStorage) title_tabs.Strip {
    const tabs = Tabs.of(s) orelse return .{};
    return tabs.strip(s, storage, frame.controlsWidth(), frame.border_controls, titlebar.iconPixels(frame.scale, frame.density));
}

/// A window's strip as its titlebar shows it, in the coordinates of `frame`.
/// `height` is the whole titlebar's, with the rim's `depth`.
pub const Shown = struct { strip: title_tabs.Strip, layout: title_tabs.Geometry, frame: Box, depth: i32, height: i32, scale: f32 };

/// `storage` holds the strip's tabs. Null without a painted titlebar.
pub fn strip(s: *Surface, storage: *TabStorage) ?Shown {
    if (comptime !installed) return null;
    const applied = displayedFrame(s) orelse return null;
    if (applied.header == 0 or Tabs.of(s) == null) return null;
    const f = Frame.find(s).?;
    const frame = titleOf(s, f, f.cached.?);
    const shown = titleTabs(s, frame, storage);
    return .{ .strip = shown, .layout = title_tabs.geometry(frame.controlsWidth(), 1, shown), .frame = f.box, .depth = applied.depth, .height = applied.depth + applied.header, .scale = f.scale };
}

/// The strip's leading button in layout coordinates.
pub fn leadingBox(s: *Surface) ?Box {
    var storage: TabStorage = undefined;
    const shown = strip(s, &storage) orelse return null;
    const rect = shown.layout.leading orelse return null;
    return .{ .x = shown.frame.x + @as(i32, @intFromFloat(@round(rect.x))), .y = shown.frame.y + @as(i32, @intFromFloat(@round(rect.y))), .width = @intFromFloat(@round(rect.w)), .height = @intFromFloat(@round(rect.h)) };
}

pub const Control = struct { kind: titlebar.Kind, box: Box };
/// The painted titlebar's buttons in layout coordinates, for inspection.
pub fn controls(s: *Surface, out: *[3]Control) []const Control {
    if (comptime !installed) return &.{};
    const applied = displayedFrame(s) orelse return &.{};
    if (applied.header == 0) return &.{};
    const f = Frame.find(s).?;
    var count: usize = 0;
    for ([_]titlebar.Kind{ .minimize, .maximize, .close }) |kind| {
        const box = titlebar.control(titleOf(s, f, f.cached.?), kind) orelse continue;
        out[count] = .{ .kind = kind, .box = .{ .x = f.box.x + box.x, .y = f.box.y + box.y, .width = box.w, .height = box.h } };
        count += 1;
    }
    return out[0..count];
}

// The physical Border pixels stay controls. Classic's shared geometry
// supplies only the reach outside the applied frame, in logical pixels.
fn resizeFlags(fx: f64, fy: f64, b: Box, st: Style, outside_only: bool) u32 {
    const edges = @import("resize.zig").detectResizeEdges(fx, fy, b.width, b.height, st.depth() + st.header, st.depth(), st.depth(), outside_only) orelse return 0;
    return (if (edges.left) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT) else 0) |
        (if (edges.right) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT) else 0) |
        (if (edges.top) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_TOP) else 0) |
        (if (edges.bottom) @as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM) else 0);
}

fn windowGap(server: *const c.struct_server) u32 {
    const host = server.desktop_input orelse return 0;
    return if (host.*.window_gap) |gap| gap(host.*.context) else 0;
}

pub fn floating(s: *const Surface) bool {
    const state = s.window.ack.state;
    return !s.maximized and !s.fullscreen and s.tile == 0 and s.automatic_box.width == 0 and s.window.ack.tiled_edges == 0 and
        state != c.XDG_TOPLEVEL_STATE_MAXIMIZED and state != c.XDG_TOPLEVEL_STATE_FULLSCREEN;
}

pub fn hit(server: *c.struct_server, x: f64, y: f64) ?Hit {
    return hitPast(server, x, y, null);
}

/// The window whose titlebar, with a strip, is topmost at a point, not
/// counting `moved`, which a drag holds there itself.
pub fn titleAt(server: *c.struct_server, x: f64, y: f64, moved: ?*Surface) ?*Surface {
    const target = hitPast(server, x, y, moved) orelse return null;
    if (comptime !installed) return null;
    const applied = displayedFrame(target.surface) orelse return null;
    if (target.outer_reach or applied.header == 0 or Tabs.of(target.surface) == null) return null;
    return if (y < @as(f64, @floatFromInt(applied.box.y + applied.depth + applied.header))) target.surface else null;
}

/// X11 windows and those that a rule leaves to their client have no frame here
/// to answer for the gutter beside them, but the seam is there all the same.
fn framelessSeam(s: *Surface, x: f64, y: f64) ?Hit {
    if (!installed or s.root != s or s.tree == null or !s.tree.*.node.enabled or s.map_id == 0) return null;
    if (Frame.find(s)) |f| if (f.cached != null) return null;
    if (!@import("native_workspace.zig").visible(s) or seams.at(s, x, y) == null) return null;
    const b = s.automatic_box;
    const edges: u32 = if (x < @as(f64, @floatFromInt(b.x)))
        c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT
    else if (x >= @as(f64, @floatFromInt(b.x)) + @as(f64, @floatFromInt(b.width)))
        c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT
    else if (y < @as(f64, @floatFromInt(b.y))) c.XDG_TOPLEVEL_RESIZE_EDGE_TOP else c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM;
    return .{ .surface = s, .slot = .center, .resize_edges = edges, .outer_reach = true, .seam = true };
}

fn hitPast(server: *c.struct_server, x: f64, y: f64, moved: ?*Surface) ?Hit {
    // Test the painted band and its invisible floating reach in scene
    // order. The top frame owns its reach before a lower client is seen.
    if ((!installed and !fixture) or server.locker != null or !c.output_contains(server, x, y)) return null;
    var link: *c.struct_wl_list = server.stack.prev;
    while (link != &server.stack) : (link = link.prev) {
        const v: *View = @fieldParentPtr("link", link);
        if (v.passive or (server.drag_icon != null and v.surface != null and v.surface.*.root == server.drag_icon)) continue;
        if (v.outputs == 0 or v == @as(?*View, server.osd_view) or v == @as(?*View, server.tooltip_view) or preview.owns(server, v) or (pair.active(server) and isFeather(v))) continue;
        if (!@import("native_frame_clip.zig").supported(v.item.clip) or !@import("native_output_geometry.zig").reaches(server, v, x, y)) continue;
        if (moved != null and belongsTo(v, moved.?)) continue;
        const retained_hit = if (v.surface) |surface| blk: {
            if (pair.retained(surface)) |kept| break :blk kept.containsPoint(x, y);
            break :blk true;
        } else true;
        const painted = retained_hit and rimHit(v, x, y) and c.rediwm_snap_contains(v.box, x, y) and (v.item.clip == null or c.rediwm_clip_distance(v.item.clip, x, y) <= 0);
        if (v.surface) |surface| {
            if (painted) return null;
            if (framelessSeam(surface, x, y)) |target| return target;
            continue;
        }
        const tree = v.buffer.*.node.parent orelse {
            if (painted) return null;
            continue;
        };
        const item: *c.struct_rediwm_attachment = c.rediwm_attachment_find(&tree.*.node.attachments, tree.*.node.data, &attachment_type) orelse {
            if (painted) return null;
            continue;
        };
        const f: *Frame = @fieldParentPtr("attachment", item);
        for (&f.sides) |*side| {
            if (side == v) break;
        } else if (v != &f.title.view) {
            if (painted) return null;
            continue;
        }
        const s: *Surface = @ptrCast(@alignCast(tree.*.node.data.?));
        if (f.visual_only) {
            if (painted) return null;
            continue;
        }
        if (s.root != s or s.minimized or s.map_id != f.map_id or f.cached == null or !std.meta.eql(f.cached, style(s, .committed)) or !@import("native_workspace.zig").visible(s)) {
            if (painted) return null;
            continue;
        }
        const b = f.box;
        const fx = x - @as(f64, @floatFromInt(b.x));
        const fy = y - @as(f64, @floatFromInt(b.y));
        const st = f.cached.?;
        if (!painted) {
            // Higher painted leaves have already blocked this scan. The
            // invisible reach belongs to this frame, not a global margin.
            if (st.band == 0 or appliedFrame(s) == null) continue;
            // As in Classic a tile is resized from the gap beside it. The gap
            // is all it has: its reach must not cover a neighbor's controls.
            const tiled = s.automatic_box.width != 0 and s.tile == 0 and !s.maximized and !s.fullscreen;
            const manual = installed and !s.maximized and !s.fullscreen and (s.tile == 1 or s.tile == 2);
            if (manual) {
                const gap: f64 = @floatFromInt(windowGap(server));
                const width: f64 = @floatFromInt(b.width);
                if (if (s.tile == 1) fx < width or fx >= width + gap else fx < -gap or fx >= 0) continue;
                const inner: u32 = if (s.tile == 1) c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT else c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
                if (resizeFlags(fx, fy, b, st, true) != inner) continue;
            } else if (!floating(s) and !tiled) continue;
            if (tiled) {
                const gap = seams.reach(s, windowGap(server));
                if (fx < -gap or fy < -gap or fx >= @as(f64, @floatFromInt(b.width)) + gap or fy >= @as(f64, @floatFromInt(b.height)) + gap) continue;
            }
            const flags = resizeFlags(fx, fy, b, st, true);
            if (flags != 0) return .{ .surface = s, .slot = .center, .resize_edges = flags, .outer_reach = true, .seam = tiled and seams.at(s, x, y) != null };
            continue;
        }
        // Classic's order: buttons, icon, resize edges, band, then the bar itself.
        const in_title = st.header > 0 and fy < @as(f64, @floatFromInt(st.depth() + st.header));
        if (installed and in_title) if (titlebar.controlAt(titleOf(s, f, st), fx, fy)) |kind|
            return .{ .surface = s, .slot = .center, .title = .{ .control = kind } };
        if (installed and in_title and Tabs.of(s) != null) {
            var storage: TabStorage = undefined;
            const frame = titleOf(s, f, st);
            const shown = titleTabs(s, frame, &storage);
            const over = title_tabs.hit(frame.controlsWidth(), 1, shown, fx, fy);
            if (over != .none) return .{ .surface = s, .slot = .center, .title = .{ .tab = over } };
        } else if (installed and in_title) {
            const icon = titlebar.iconRect(titleOf(s, f, st));
            if (icon.contains(fx, fy)) return .{ .surface = s, .slot = .center, .title = .{ .icon = .{ .x = b.x + icon.x, .y = b.y + icon.y, .width = icon.w, .height = icon.h } } };
        }
        // No gutter exists at zero gap. The narrow inner painted rim is
        // the only possible half resize or magnetic capture target.
        if (installed and st.band > 0 and !s.maximized and !s.fullscreen and (s.tile == 1 or s.tile == 2) and
            @import("magnetic_dock.zig").zeroGapInnerRim(s.tile == 1, windowGap(server), b, st.depth(), st.header, fx, fy))
            return .{ .surface = s, .slot = .center, .resize_edges = if (s.tile == 1) c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT else c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT };
        const slot = chrome.bandSlotAt(b.width, b.height, st.depth(), fx, fy);
        if (st.band == 0) {
            const flags = resizeFlags(fx, fy, b, st, false);
            if (flags != 0) return .{ .surface = s, .slot = slot orelse .center, .resize_edges = flags };
        } else if (slot) |segment| return .{ .surface = s, .slot = segment };
        return if (in_title) .{ .surface = s, .slot = .center, .title = .title } else null;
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
    if (!seat.active or !seat.inside or seat.panel_hover or (seat.buttons != 0 and seat.transfer == null) or seat.grab.target != null or
        seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or seat.switcher.count != 0 or
        seat.switcher_pointer_grab or seat.touch.emulating or seat.protocols.active != null or c.popup_grab(server) != null) return null;
    const result = hit(server, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y)) orelse return null;
    // A drag of files or text can only open a tab.
    if (seat.transfer != null and (result.title == null or result.title.? != .tab)) return null;
    if (c.window_modal(result.surface) != result.surface or (result.outer_reach and seat.hover != null)) return null;
    return result;
}

/// The two windows of the seam that the pointer is near, or that a drag
/// holds. They light up together, whichever has the focus.
fn glowingPair(server: *c.struct_server, target: ?Hit) ?[2]*Surface {
    if (!installed) return null;
    const seat: *c.struct_seat = server.seat orelse return null;
    if (seat.grab.target != null) {
        if (!seat.grab.paired) return null;
        return seams.members(server, @import("native_auto_layout.zig").heldSeam(server) orelse return null);
    }
    const near = if (target) |over| over.surface else if (seat.hover) |hover| (hover.*.root orelse return null) else return null;
    const st = (Frame.find(near) orelse return null).cached orelse return null;
    return seams.lit(near, c.wl_fixed_to_double(seat.x), c.wl_fixed_to_double(seat.y), st.glow.reach);
}

fn glowFor(s: *Surface, f: *const Frame, st: Style, target: ?Hit, together: ?[2]*Surface) ?border_glow.Probe {
    if (!(st.glow.reach > 0 and st.glow.radius > 0 and st.glow.color[3] > 0) or
        s.window.ack.state == c.XDG_TOPLEVEL_STATE_MAXIMIZED or s.server.*.locker != null or
        !@import("native_workspace.zig").visible(s)) return null;
    const point: [2]f64 = if (fixture) root.fixture_hover orelse return null else blk: {
        if (!installed) return null;
        const seat: *c.struct_seat = s.server.*.seat orelse return null;
        const g = &seat.grab;
        if (g.magnet_timer != null and g.magnet_id != 0 and (s.map_id == g.magnet_id or s.map_id == g.magnet_source) and
            seat.active and seat.inside and c.window_modal(s) == s) {
            const right = (s.map_id == g.magnet_source) == (g.half.tile == 1);
            const bottom: f64 = @floatFromInt(f.box.y + f.box.height);
            const top: f64 = @floatFromInt(f.box.y);
            break :blk .{ @floatFromInt(f.box.x + (if (right) f.box.width else 0)), std.math.clamp(c.wl_fixed_to_double(seat.y), top, bottom) };
        }
        const dragged = together != null and seat.grab.target != null;
        if (!seat.active or !seat.inside or seat.panel_hover or (!dragged and (seat.buttons != 0 or seat.grab.target != null)) or
            seat.transfer != null or seat.xdg_menu_target != 0 or seat.xdg_menu_opener_grab or seat.switcher.count != 0 or
            seat.switcher_pointer_grab or seat.touch.emulating or seat.protocols.active != null or c.popup_grab(s.server) != null)
            return null;
        // Like Classic, a picked band owns the glow. Otherwise only the
        // focused window can light, and never through another surface.
        if (together) |both| {
            if (both[0] != s and both[1] != s) return null;
        } else if (target) |hit_target| {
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
    const found = border_glow.probe(w, h, 0, x, y, st.glow.reach) orelse return null;
    // As Classic: no light where the outline is cut away from the frame's box.
    if (f.polygon) |polygon| if (@abs(ui.window_shape.sdPolygon(polygon, found.x, found.y)) > 4) return null;
    return border_glow.quantized(found);
}

fn hoveredSlot(s: *const Surface, st: Style, target: ?Hit) ?chrome.Slot {
    const over = target orelse return null;
    return if (st.band > 0 and over.surface == s and over.resize_edges == 0 and over.title == null) over.slot else null;
}

fn hoveredControl(s: *const Surface, target: ?Hit) ?titlebar.Kind {
    const over = target orelse return null;
    if (over.surface != s) return null;
    return switch (over.title orelse return null) {
        .control => |kind| kind,
        .icon, .tab, .title => null,
    };
}

/// The part of the strip under the pointer, as `title_tabs.Strip.hover` keys it.
fn hoveredTab(s: *const Surface, target: ?Hit) u64 {
    const over = target orelse return 0;
    if (over.surface != s) return 0;
    return switch (over.title orelse return 0) {
        .tab => |part| title_tabs.key(part),
        else => 0,
    };
}

fn focusOutline(s: *Surface) ?[4]f32 {
    if (comptime !installed) return null;
    const prefs = preferences(s) orelse return null;
    // As in Classic, use the immediate focus owner in tiled workspaces.
    // This is paint state, never a decoration extent or a configure request.
    if (!s.server.*.automatic_layout or !prefs.compositor.workspace_window_chrome or
        s.map_id == 0 or s.server.*.focused_window != s.map_id or s.fullscreen) return null;
    return ui.chrome_paint.windowBorderFill(0, true).rgba();
}

fn highlights(s: *Surface, f: *const Frame) Highlight {
    const slot = f.pressed orelse f.hovered;
    const disabled = if (slot) |shown| installed and !slotAvailable(s, shown) else false;
    return .{ .focus_outline = focusOutline(s), .active = activeSlot(s), .hovered = f.hovered, .pressed = f.pressed, .disabled = if (disabled) slot else null, .glow = f.glow };
}

/// Whether a drag from the rim moves the window. A tile's rim is a control,
/// not a handle.
pub fn rimMoves(s: *const Surface) bool {
    return s.tile == 0 and s.automatic_box.width == 0;
}

/// Whether a click on a segment of this window's rim does anything now.
pub fn slotAvailable(s: *Surface, slot: chrome.Slot) bool {
    // Every window can be minimized, also a dialog, whose card has no controls.
    if (slot == .bottom) return true;
    return if (comptime installed) previewMask(s) & slotBit(slot) != 0 else true;
}

// Pixels only change: the existing layout, source rectangles, input and
// frame geometry remain valid. On allocations failing leave the old
// strip visible, then retry from its stale memo on the next real repaint.
pub fn refreshHighlights(server: *c.struct_server) void {
    if (!installed and !fixture) return;
    const target = hoveredTarget(server);
    const together = glowingPair(server, target);
    var it = Surfaces.init(&server.surfaces);
    while (it.next()) |s| {
        const f = Frame.find(s) orelse continue;
        const st = f.cached orelse continue;
        f.hovered = hoveredSlot(s, st, target);
        f.glow = glowFor(s, f, st, target, together);
        const over = hoveredControl(s, target);
        const tab = hoveredTab(s, target);
        const tab_changed = if (installed) if (Tabs.of(s)) |tabs| tabs.hover != tab else false else false;
        if (installed and (over != f.control or tab_changed) and st.header > 0) {
            if (tab_changed) Tabs.of(s).?.hover = tab;
            f.control = over;
            // The shell steps the rest of the way (`stepControls`).
            f.title.hover(over, f.scale);
            if (f.title.gliding) c.desktop_changed(server);
            var storage: TabStorage = undefined;
            _ = f.title.sync(s, titleOf(s, f, st), titleTabs(s, titleOf(s, f, st), &storage), f.box.x - s.tree.*.node.x, f.box.y - s.tree.*.node.y, &f.sides[0]);
        }
        const state = highlights(s, f);
        const radius: f32 = @floatCast(f.clip.radii[0]);
        for (&f.sides, rimStrips(f.box, st, radius, f.polygon), 0..) |*v, b, i| {
            const shown = state.forSide(i, f.box, st, f.polygon != null);
            if (std.meta.eql(f.painted[i], shown)) continue;
            if (b.w <= 0 or b.h <= 0) continue;
            if (paint(v, b, st, f.box, f.scale, shown, radius, f.polygon)) f.painted[i] = shown;
        }
    }
}

pub const Step = struct { changed: bool = false, active: bool = false };

/// Moves every hover chip that is under way; the next layout paints it.
pub fn stepControls(server: *c.struct_server) Step {
    var result: Step = .{};
    if (!installed) return result;
    var it = Surfaces.init(&server.surfaces);
    while (it.next()) |s| {
        const f = Frame.find(s) orelse continue;
        if (f.title.step(f.scale)) result.changed = true;
        if (f.title.gliding) result.active = true;
        if (f.title.spins()) |due| {
            result.active = true;
            if (due) result.changed = true;
        }
    }
    return result;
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
    const together = glowingPair(server, target);
    var it = Surfaces.init(&server.surfaces);
    while (it.next()) |s| {
        const f = Frame.find(s) orelse continue;
        const st = f.cached orelse continue;
        if (installed) if (Tabs.of(s)) |tabs| if (tabs.hover != hoveredTab(s, target)) return true;
        if (hoveredSlot(s, st, target) != f.hovered or hoveredControl(s, target) != f.control or !std.meta.eql(glowFor(s, f, st, target, together), f.glow)) return true;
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
        if (slot != null and (f.cached == null or f.cached.?.band == 0)) return;
        if (f.pressed == slot) return;
        f.pressed = slot;
        f.pressed_tile = null;
        if (slot) |pressed| if (control_policy.tileFor(pressed, @import("snap_model.zig").Tile)) |tile| {
            f.pressed_tile = @import("native_window.zig").bandTileCommand(s, tile);
        };
        if (installed) repaintBand(s.server);
    };
}
pub fn release(s: *Surface, x: f64, y: f64, click: bool) void {
    if (!installed and !fixture) return;
    if (s.tree == null) return;
    const f = Frame.find(s) orelse return;
    const slot = f.pressed orelse return;
    const expected = f.pressed_tile;
    f.pressed = null;
    f.pressed_tile = null;
    // Process the existing action first; do not repick the input before
    // validating the press. Clearing the tint afterwards is a visual-only
    // repaint, even when the click did not queue a configure.
    defer if (installed) {
        repaintBand(s.server);
    };
    if (!click or c.window_modal(s) != s) return;
    const current = hit(s.server, x, y) orelse return;
    if (current.surface != s or current.slot != slot or current.resize_edges != 0 or current.title != null) return;
    _ = runControl(s, slot, expected);
}

const control_policy = @import("start_menu/preview_band_policy.zig");

/// The ordinary on-window click and the Start preview use one native
/// command runner. The trusted launcher handles restore through seat focus.
fn runControl(s: *Surface, slot: chrome.Slot, expected: ?@import("native_auto_layout.zig").BandTile) bool {
    switch (control_policy.intent(s.minimized, slot) orelse return false) {
        .restore => return false,
        .minimize => {
            c.window_minimize(s);
            return true;
        },
        .maximize => {
            if (!slotAvailable(s, slot)) return false;
            var change = @import("native_auto_layout.zig").Control.start(s);
            defer change.end();
            return c.window_toggle_mode(s, false);
        },
        .tile => {
            const native = @import("native_window.zig");
            const tile = control_policy.tileFor(slot, @import("snap_model.zig").Tile).?;
            return native.bandTile(s, tile, expected orelse native.bandTileCommand(s, tile));
        },
    }
}

/// Bit 31 is decoration eligibility, low bits are the real available
/// control slots. Inactive workspaces keep the rim, but do not expose a
/// command that requires a visible scene root. A minimized card can restore
/// via the established launcher activation (including another workspace).
pub fn previewMask(s: *Surface) u32 {
    if (comptime !installed) return 0;
    if (style(s, .committed) == null or s.owner != null or s.server.*.head_count == 0) return 0;
    var mask: u32 = @as(u32, 1) << 31;
    if (s.minimized) return mask | slotBit(.bottom);
    if (s.root != s or !@import("native_workspace.zig").visible(s) or c.window_modal(s) != s) return mask;
    const limits = s.window.limits;
    const fixed = limits.min_width > 0 and limits.min_height > 0 and limits.min_width == limits.max_width and limits.min_height == limits.max_height;
    for (std.enums.values(chrome.Slot)) |slot| {
        const allow = switch (control_policy.intent(false, slot) orelse continue) {
            .restore => false,
            .minimize => true,
            .maximize => !fixed,
            .tile => !fixed and @import("native_window.zig").bandTileAvailable(s, control_policy.tileFor(slot, @import("snap_model.zig").Tile).?),
        };
        if (allow) mask |= slotBit(slot);
    }
    return mask;
}

fn slotBit(slot: chrome.Slot) u32 {
    return @as(u32, 1) << @intCast(@backingInt(slot));
}

pub fn previewAvailable(s: *Surface, raw: u32) bool {
    if (comptime !installed) return false;
    if (raw >= std.enums.values(chrome.Slot).len) return false;
    return previewMask(s) & slotBit(@fromBackingInt(@intCast(raw))) != 0;
}

pub fn previewRun(s: *Surface, raw: u32) bool {
    if (comptime !installed) return false;
    if (!previewAvailable(s, raw) or s.minimized) return false;
    return runControl(s, @fromBackingInt(@intCast(raw)), null);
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
