//! Clint's side of Classic's scrolling strips (`scroll_layout.zig`): one for
//! each workspace and display, synced by the layout pass in
//! `native_auto_layout.zig`. A window really sits at its strip position, however
//! far outside the display, and is on that display alone. The view follows the
//! selected window.
//!
//! Not here yet: Super+Shift+wheel.
const std = @import("std");
const c = @import("native_scene");
const scroll = @import("scroll_layout.zig");
const targets = @import("scroll_targets.zig");
const workspace = @import("native_workspace.zig");
const wl = @import("native_resource.zig");
const Server = c.struct_server;
const Surface = c.struct_surface;
const Head = c.struct_output_head;
const Box = c.struct_rediwm_snap;
const alloc = std.heap.c_allocator;

pub const Entry = struct {
    strip: scroll.Strip = .{},
    members: std.ArrayList(scroll.Member) = .empty,
    area: scroll.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    gap: u32 = 0,
    options: scroll.Options = .{},
    /// The column the view showed last: a new window opens beside it.
    shown: ?scroll.Key = null,
    motion: @import("native_strip_motion.zig").Motion = .{},
    /// As the last pass read them.
    pan_speed: f64 = 1,
    center: scroll.Center = .on_overflow,
    /// The view was moved by hand: it glides back.
    loose: bool = false,
    /// False after an edit: the next pass measures the strip again.
    valid: bool = false,

    /// This pass measured the strip on the same display: windows slide.
    slides: bool = false,
    now: i64 = 0,
    /// The last frame asked for another.
    ran: bool = false,

    pub fn deinit(self: *Entry) void {
        self.motion.deinit();
        self.strip.deinit(alloc);
        self.members.deinit(alloc);
        self.* = .{};
    }

    /// `members` in order of mapping. False if out of memory: the strip then
    /// stays as it was.
    pub fn sync(self: *Entry, members: []scroll.Member, area: scroll.Box, gap: u32, preferences: Preferences, selected: ?scroll.Key, clock: ?i64) bool {
        // Without a clock every move is at once.
        const now = clock orelse 0;
        const fresh = !std.meta.eql(self.area, area);
        self.now = now;
        self.slides = false;
        self.motion.retainSlides(members);
        if (!self.valid or !std.meta.eql(self.area, area) or self.gap != gap or !std.meta.eql(self.options, preferences.options) or !same(self.members.items, members)) {
            self.valid = false;
            self.members.ensureTotalCapacity(alloc, members.len) catch return false;
            self.members.clearRetainingCapacity();
            self.members.appendSliceAssumeCapacity(members);
            // Only new members look at it.
            for (members) |*member| member.anchor = self.shown;
            self.strip.sync(alloc, members, area, gap, preferences.options) catch return false;
            self.area = area;
            self.gap = gap;
            self.options = preferences.options;
            self.valid = true;
            self.slides = clock != null and !fresh;
        }
        self.pan_speed = preferences.pan_speed;
        self.center = preferences.center;
        self.motion.step(&self.strip, now);
        if (selected) |key| if (self.strip.rectangle(key) != null) {
            // Another column glides into view. After a change of the strip itself
            // the view is there at once and the windows slide (`place`).
            const glide = !fresh and self.shown != null and !std.meta.eql(self.shown.?, key);
            self.shown = key;
            self.motion.show(&self.strip, key, preferences.center, clock != null and (glide or self.loose), now);
            self.loose = self.motion.holds();
            self.strip.place();
            return true;
        };
        self.motion.fit(&self.strip);
        self.loose = self.motion.holds();
        self.strip.place();
        return true;
    }
};

fn same(old: []const scroll.Member, new: []const scroll.Member) bool {
    if (old.len != new.len) return false;
    for (old, new) |a, b| if (!std.meta.eql(a, b)) return false;
    return true;
}

pub const Preferences = struct {
    options: scroll.Options,
    center: scroll.Center,
    /// How far the view goes for a finger's way.
    pan_speed: f64 = 1,
    widths: [8]f64 = @splat(0),
    count: usize = 0,

    pub fn of(server: *Server, head: *const Head, area: Box) Preferences {
        var raw: c.struct_desktop_strip_preferences = .{ .width = 0.5, .center = c.STRIP_CENTER_ON_OVERFLOW, .pan_speed = 1 };
        if (server.desktop_input) |host| if (host.*.strip_preferences) |read| read(host.*.context, &head.mode.name, &raw);
        return .{
            .options = .{
                .direction = switch (raw.direction) {
                    c.STRIP_HORIZONTAL => .horizontal,
                    c.STRIP_VERTICAL => .vertical,
                    // The longer side, as in Classic.
                    else => if (area.height > area.width) .vertical else .horizontal,
                },
                .width = raw.width,
                .border_seams = raw.border_seams,
                .fullscreen_box = .{ .x = head.box.x, .y = head.box.y, .width = head.box.width, .height = head.box.height },
            },
            .center = switch (raw.center) {
                c.STRIP_CENTER_NEVER => .never,
                c.STRIP_CENTER_ALWAYS => .always,
                else => .on_overflow,
            },
            .pan_speed = raw.pan_speed,
            .widths = raw.widths,
            .count = @min(raw.width_count, raw.widths.len),
        };
    }
};

/// A client may ask for any size; sums over a strip must stay in range.
pub fn bounded(member: scroll.Member) scroll.Member {
    var result = member;
    result.min_width = @min(result.min_width, c.MAX_SIDE);
    result.min_height = @min(result.min_height, c.MAX_SIDE);
    return result;
}

/// What a tiling shortcut does to a strip; null if it is for split tiles only.
pub fn actionFor(code: c_int, preferences: *const Preferences) ?targets.Action {
    return switch (code) {
        c.SHORTCUT_LAYOUT_SWAP_LEFT => .{ .swap = .left },
        c.SHORTCUT_LAYOUT_SWAP_RIGHT => .{ .swap = .right },
        c.SHORTCUT_LAYOUT_SWAP_UP => .{ .swap = .up },
        c.SHORTCUT_LAYOUT_SWAP_DOWN => .{ .swap = .down },
        c.SHORTCUT_LAYOUT_RESIZE_LEFT => .{ .resize = .left },
        c.SHORTCUT_LAYOUT_RESIZE_RIGHT => .{ .resize = .right },
        c.SHORTCUT_LAYOUT_RESIZE_UP => .{ .resize = .up },
        c.SHORTCUT_LAYOUT_RESIZE_DOWN => .{ .resize = .down },
        c.SHORTCUT_LAYOUT_CONSUME_LEFT => .{ .consume = .before },
        c.SHORTCUT_LAYOUT_CONSUME_RIGHT => .{ .consume = .after },
        c.SHORTCUT_LAYOUT_CYCLE_WIDTH => .{ .cycle_width = preferences.widths[0..preferences.count] },
        else => null,
    };
}

/// Puts a strip window at `rect` of its own size and frame. Moving along the
/// strip asks nothing of the client; only a new size does. A window that keeps
/// its size, but for a pixel of rounding, slides to a new place if `slides`.
/// True if it moved.
pub fn place(surface: *Surface, rect: scroll.Box, edges: u32, entry: *Entry, slides: bool) bool {
    const native = @import("native_window.zig");
    const band = @import("native_band.zig");
    const box: Box = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height };
    const motion = &entry.motion;
    const key = surface.tile_key;
    const last = surface.automatic_box;
    const same_size = last.width == box.width and last.height == box.height and surface.automatic_edges == edges;
    const keeps = @abs(last.width - box.width) <= 1 and @abs(last.height - box.height) <= 1;
    // The X server is told of every position.
    if (surface.top == null or surface.xwayland) {
        if (!keeps) motion.arrive(key) else if (slides) motion.slide(key, @as(i64, last.x) - box.x, @as(i64, last.y) - box.y, entry.now);
        const beside = motion.beside(key, entry.now);
        return c.window_auto_place(surface, .{ .x = box.x + beside[0], .y = box.y + beside[1], .width = box.width, .height = box.height }, edges);
    }
    const cover = surface.maximized or surface.fullscreen;
    if (!cover) {
        if (same_size) surface.automatic_box = box else _ = c.window_auto_place(surface, box, edges);
    }
    var target = if (surface.fullscreen) box else band.inset(surface, box);
    if (surface.staged_edge != 0) {
        // The old pixels stay at the side that does not move.
        const offset = @import("native_pair_presentation.zig").stagedOffset(surface, target);
        target.x += offset.x;
        target.y += offset.y;
    }
    if (cover or !keeps or native.resizing(surface, target.width, target.height)) {
        motion.arrive(key);
    } else if (slides) {
        const at = c.window_bounds(surface);
        motion.slide(key, @as(i64, at.x) - target.x, @as(i64, at.y) - target.y, entry.now);
    }
    const beside = motion.beside(key, entry.now);
    const moved = native.stripMove(surface, target.x + beside[0], target.y + beside[1]);
    // A staged frame changes before its window does.
    if (moved.x == 0 and moved.y == 0) return surface.staged_edge != 0 and !same_size;
    // Its dialogs come along, so none ends up over another column.
    var children = wl.Surfaces.init(&surface.server.*.surfaces);
    while (children.next()) |child| {
        if (child == surface or child.owner == null or child.map_id == 0 or child.tree == null or child.maximized or child.fullscreen or workspace.owner(child) != surface) continue;
        const at = c.window_bounds(child);
        c.window_put(child, c.rediwm_node_coordinate(@as(i64, at.x) + moved.x), c.rediwm_node_coordinate(@as(i64, at.y) + moved.y));
    }
    return true;
}

test "a new window opens beside the one shown, and an edit is measured again" {
    const t = std.testing;
    var entry: Entry = .{};
    defer entry.deinit();
    const area: scroll.Box = .{ .x = 0, .y = 0, .width = 1000, .height = 600 };
    const preferences: Preferences = .{ .options = .{}, .center = .never };
    const key = struct {
        fn of(id: u64) scroll.Key {
            return .{ .id = id };
        }
    }.of;
    var members = [_]scroll.Member{ .{ .key = key(1), .order = 1 }, .{ .key = key(2), .order = 2 }, .{ .key = key(3), .order = 3 }, .{ .key = key(4), .order = 4 } };
    try t.expect(entry.sync(members[0..3], area, 0, preferences, key(1), 0));
    try t.expectEqual(@as(f64, 0), entry.strip.view);
    try t.expect(entry.sync(members[0..4], area, 0, preferences, key(4), 0));
    try t.expectEqual(@as(usize, 1), entry.strip.locate(key(4)).?.column);
    // The same strip glides to another column.
    try t.expect(entry.sync(members[0..4], area, 0, preferences, key(3), 0));
    try t.expectEqual(@as(?f64, 1000), entry.motion.settlingTo());
    try t.expect(entry.sync(members[0..4], area, 0, preferences, key(3), 5000));
    try t.expectEqual(@as(f64, 1000), entry.strip.view);
    try t.expect(try targets.act(&entry.strip, t.allocator, key(3), .{ .swap = .left }));
    entry.valid = false;
    try t.expect(entry.sync(members[0..4], area, 0, preferences, key(3), 0));
    try t.expectEqual(@as(usize, 2), entry.strip.locate(key(3)).?.column);
    // Nothing selected: the view stays, within the strip.
    try t.expect(entry.sync(members[0..2], area, 0, preferences, null, 0));
    try t.expectEqual(@as(f64, 0), entry.strip.view);
}
