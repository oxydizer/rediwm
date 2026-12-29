//! The titlebar tab strip: model, geometry, hit testing, the damage hash and
//! the drag-reorder arithmetic, with its painter in `title_tabs_paint.zig`. No
//! compositor imports: the compositor paints the strip into its retained
//! chrome (`chrome_tabs.zig`), and an app that has to show its tabs itself
//! uses the same strip through `ui/tab_strip.zig`.
//! Tab ids are non-zero: `Strip.hover` and `Drag.id` use 0 for "none".
const std = @import("std");
const theme = @import("../theme.zig");
const window_chrome = @import("../window_chrome.zig");
const button = @import("button.zig");
const Rect = button.Rect;
const ring = @import("progress_ring.zig");
const attention_geometry = @import("title_attention.zig");
pub const attentionClip = attention_geometry.safeClip;
pub const attentionOutline = attention_geometry.outline;

pub const Attention = enum { none, neutral, success, failure };

pub const Tab = struct {
    id: u64,
    title: []const u8,
    active: bool,
    attention: bool,
    attention_kind: Attention = .none,
    modified: bool = false,
    progress: ring.Progress = .{},

    pub fn contentHash(tab: Tab, phase: u5) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(tab.title);
        h.update(std.mem.asBytes(&tab.progress));
        if (tab.progress.state == .indeterminate) h.update(&.{phase});
        return h.final();
    }
};
/// A run of consecutive tabs published by one window. A window that holds
/// several applications' windows (a tab group) shows one segment per member;
/// `owner` tells the clients apart, so tabs of one client are never snapped.
pub const Segment = struct { start: usize, len: usize, owner: u32 };

/// The application icon at the start of a segment, shown when a strip mixes
/// applications. The strip's owner looks it up from the window's app id, never
/// from the client, so one application can't dress its tabs as another's.
pub const SegmentIcon = union(enum) {
    /// Not loaded yet: nothing is drawn until it is.
    none,
    /// No icon for the app id: the generic application glyph.
    generic,
    /// `id` changes when the picture does (the icon service's handle).
    image: struct { id: u64, image: @import("../paint.zig").Image },

    fn hashInto(icon: SegmentIcon, h: *std.hash.Wyhash) void {
        const tag: u8 = @backingInt(std.meta.activeTag(icon));
        h.update(&.{tag});
        if (icon == .image) h.update(std.mem.asBytes(&icon.image.id));
    }
};

/// Packs a member's slot in its tab group and the id its client gave a tab
/// into one strip id. Slot 0 keeps the client's id unchanged, so a window that
/// is not in a group has the ids it always had.
pub fn memberTabId(slot: u32, client_id: u32) u64 {
    std.debug.assert(slot < max_members);
    return (@as(u64, slot) << 32) | client_id;
}
pub fn memberSlot(id: u64) u32 {
    return @intCast(id >> 32);
}
pub fn clientTabId(id: u64) u32 {
    return @truncate(id);
}
/// Members of one tab group; also keeps `key` (id * 4) from overflowing.
pub const max_members = 64;

/// Where a tab of client `owner` dropped at `index` lands: an index inside a
/// segment of another client moves to that segment's nearer edge (the end on
/// a tie), so applications' tabs never interleave. Inside a segment of the
/// same client, and without segments, `index` stays.
pub fn snapToBoundary(index: usize, segments: []const Segment, owner: u32) usize {
    for (segments) |segment| {
        if (index <= segment.start or index >= segment.start + segment.len) continue;
        if (segment.owner == owner) return index;
        return nearerEdge(index, segment);
    }
    return index;
}

/// Where a whole window dropped at `index` joins: always at the nearer edge of
/// the segment `index` falls inside (the end on a tie), whatever its client,
/// since a window's tabs never go inside another window's. Without segments
/// the strip is one window's: `count` is its number of tabs.
pub fn snapToEdge(index: usize, segments: []const Segment, count: usize) usize {
    const whole = [1]Segment{.{ .start = 0, .len = count, .owner = 0 }};
    for (if (segments.len > 0) segments else &whole) |segment| {
        if (index <= segment.start or index >= segment.start + segment.len) continue;
        return nearerEdge(index, segment);
    }
    return index;
}

fn nearerEdge(index: usize, segment: Segment) usize {
    const end = segment.start + segment.len;
    return if (index - segment.start < end - index) segment.start else end;
}

pub const Strip = struct {
    rail: ?@import("title_rail.zig").Layout = null,
    tabs: []const Tab = &.{},
    /// Window controls sit right of the strip (the titlebar). An app's own
    /// strip inside its window has none and may run to the edge.
    controls: bool = true,
    /// Border mode leaves only the window Close button at the end.
    close_only: bool = false,
    /// Paint-only boundary of a compositor titlebar that is cropped by a rim.
    /// Classic and app-local strips keep the ordinary uncut painter.
    attention_clip: ?attention_geometry.Box = null,
    first: usize = 0,
    hover: u64 = 0,
    /// A button before the first tab: the application's icon, opening its menu.
    leading: bool = false,
    /// A reorder in progress; the painter follows it (`Drag.rect`).
    drag: Drag = .{},
    /// Another window's tab is being dragged over this strip: the gap opens
    /// before this tab index (0..tabs.len) and a marker shows it.
    drop_index: ?usize = null,
    /// Empty for a window holding one application's window: its tabs are one
    /// segment. Otherwise covers `tabs` in order, one entry per member.
    segments: []const Segment = &.{},
    /// Empty, or one per segment: the icon painted in each segment's first
    /// tab (and in the first tab shown when the strip is scrolled into it).
    segment_icons: []const SegmentIcon = &.{},
    spinner_phase: u5 = 0,

    /// The icon to paint in tab `index`, if any; `first` is the first tab shown.
    pub fn segmentIcon(strip: Strip, index: usize, first: usize) ?SegmentIcon {
        if (strip.segment_icons.len != strip.segments.len) return null;
        for (strip.segments, strip.segment_icons) |segment, icon| {
            if (index < segment.start or index >= segment.start + segment.len) continue;
            if (index != segment.start and index != first) return null;
            return if (icon == .none) null else icon;
        }
        return null;
    }

    pub fn hasSpinner(strip: Strip, layout: Geometry) bool {
        for (strip.tabs[layout.first..][0..layout.count]) |tab| {
            if (tab.progress.state == .indeterminate) return true;
        }
        return false;
    }
};
pub const Hit = union(enum) { none, tab: u64, close: u64, plus, previous, next, leading };
pub fn key(target: Hit) u64 {
    return switch (target) {
        .none => 0,
        .tab => |id| id * 4,
        .close => |id| id * 4 + 1,
        .plus => 1,
        .previous => 2,
        .next => 3,
        // Tabs are id * 4 and their close buttons id * 4 + 1.
        .leading => 6,
    };
}
pub const Geometry = struct {
    vertical: bool = false,
    compact: bool = false,
    x: f32,
    y: f32,
    height: f32,
    width: f32,
    first: usize,
    count: usize,
    plus: Rect,
    previous: ?Rect,
    next: ?Rect,
    leading: ?Rect = null,
    pub fn pitch(layout: Geometry) f32 {
        return (if (layout.vertical) layout.height else layout.width) + 4;
    }
    pub fn start(layout: Geometry) f32 {
        return if (layout.vertical) layout.y else layout.x;
    }
    pub fn tab(layout: Geometry, i: usize) Rect {
        if (layout.vertical) return .{ .x = layout.x, .y = layout.y + @as(f32, @floatFromInt(i)) * layout.pitch(), .w = layout.width, .h = layout.height };
        return .{ .x = layout.x + @as(f32, @floatFromInt(i)) * (layout.width + 4), .y = layout.y, .w = layout.width, .h = layout.height };
    }
    pub fn close(layout: Geometry, i: usize) Rect {
        if (layout.compact) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const bounds = layout.tab(i);
        const size = @max(0, @min(22, layout.height - 4));
        return .{ .x = bounds.x + bounds.w - size - 3, .y = bounds.y + (bounds.h - size) / 2, .w = size, .h = size };
    }
};

/// Logical pixels left empty between the strip and the window controls.
pub const drag_gap: f32 = 48;

pub fn geometry(width: i32, density: f32, strip: Strip) Geometry {
    if (strip.rail) |rail| if (rail.side_tabs) return rail.geometry(strip);
    const metrics: window_chrome.Metrics = .{ .density = density };
    const height: f32 = @floatFromInt(metrics.titlebarHeight());
    const h = @max(18, height - 12 * density);
    const y = (height - h) / 2;
    // Room is kept before the window controls so the titlebar can always be grabbed.
    var right = if (strip.controls or strip.close_only)
        @as(f32, @floatFromInt(window_chrome.controlRectFor(width, if (strip.close_only) .close else .minimize, metrics).x)) - (10 + drag_gap) * density
    else
        @as(f32, @floatFromInt(width)) - 8 * density;
    var left: f32 = 8 * density;
    if (strip.rail) |rail| {
        if (rail.left) left += @floatFromInt(rail.width) else right -= @floatFromInt(rail.width);
    }
    const leading: ?Rect = if (strip.leading) .{ .x = left, .y = y, .w = h, .h = h } else null;
    if (leading != null) left += h + 4 * density;
    const plus_size = @min(26 * density, h);
    const plus_y = (height - plus_size) / 2;
    const available = @max(0, right - left - plus_size - 8);
    if (available < 50 * density) return .{ .x = left, .y = y, .height = h, .width = 0, .first = 0, .count = 0, .plus = .{ .x = left, .y = plus_y, .w = @max(0, @min(plus_size, right - left)), .h = plus_size }, .previous = null, .next = null, .leading = leading };
    const min_width = 85 * density;
    const max_width = 170 * density;
    const overflow = @as(f32, @floatFromInt(strip.tabs.len)) * (min_width + 4) > available;
    const arrow_size = if (overflow) @min(22 * density, h) else 0;
    const space = @max(1, available - 2 * arrow_size);
    const count = @min(strip.tabs.len, @max(1, @as(usize, @intFromFloat(@floor(space / @max(1, min_width + 4))))));
    const first = @min(strip.first, strip.tabs.len -| count);
    const tab_width = @max(1, @min(max_width, space / @as(f32, @floatFromInt(@max(1, count))) - 4));
    const previous: ?Rect = if (overflow) .{ .x = left, .y = y, .w = arrow_size, .h = h } else null;
    left += arrow_size;
    const end = left + @as(f32, @floatFromInt(count)) * (tab_width + 4);
    const plus_x = end + arrow_size;
    return .{ .x = left, .y = y, .height = h, .width = tab_width, .first = first, .count = count, .previous = previous, .next = if (overflow) .{ .x = end, .y = y, .w = arrow_size, .h = h } else null, .plus = .{ .x = plus_x, .y = plus_y, .w = plus_size, .h = plus_size }, .leading = leading };
}
fn contains(area: Rect, x: f64, y: f64) bool {
    return x >= area.x and x < area.x + area.w and y >= area.y and y < area.y + area.h;
}
pub fn hit(width: i32, density: f32, strip: Strip, x: f64, y: f64) Hit {
    if (strip.tabs.len == 0) return .none;
    return hitGeometry(geometry(width, density, strip), strip.tabs, x, y);
}

// A client-owned header dispatches the geometry which actually reached its
// surface, not a new layout computed from a subsequently changed tab list.
pub fn hitGeometry(layout: Geometry, tabs: []const Tab, x: f64, y: f64) Hit {
    if (tabs.len == 0 or layout.first > tabs.len or layout.count > tabs.len - layout.first) return .none;
    if (layout.leading) |bounds| if (contains(bounds, x, y)) return .leading;
    if (contains(layout.plus, x, y)) return .plus;
    if (layout.previous) |bounds| if (contains(bounds, x, y)) return .previous;
    if (layout.next) |bounds| if (contains(bounds, x, y)) return .next;
    for (tabs[layout.first..][0..layout.count], 0..) |entry, i| {
        if (contains(layout.close(i), x, y)) return .{ .close = entry.id };
        if (contains(layout.tab(i), x, y)) return .{ .tab = entry.id };
    }
    return .none;
}

/// Where a tab dropped at `x` would be inserted: an index among all tabs,
/// 0..tabs.len, within the visible ones.
pub fn dropIndex(layout: Geometry, x: f32) usize {
    if (layout.count == 0) return layout.first;
    const slot = @round((x - layout.start()) / layout.pitch());
    return layout.first + @as(usize, @intFromFloat(std.math.clamp(slot, 0, @as(f32, @floatFromInt(layout.count)))));
}

pub fn hash(strip: Strip) u64 {
    return hashImpl(strip, true);
}
pub fn layoutHash(strip: Strip) u64 {
    return hashImpl(strip, false);
}
fn hashImpl(strip: Strip, include_titles: bool) u64 {
    if (strip.tabs.len == 0) return if (strip.rail != null) strip.hover else 0;
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&strip.first));
    h.update(std.mem.asBytes(&strip.hover));
    h.update(std.mem.asBytes(&strip.leading));
    h.update(std.mem.asBytes(&strip.controls));
    h.update(std.mem.asBytes(&strip.close_only));
    if (strip.attention_clip) |clip| h.update(std.mem.asBytes(&clip));
    // Only a drag that has begun changes what is painted.
    const dragging = strip.drag.dragging();
    h.update(std.mem.asBytes(&dragging));
    if (dragging) {
        h.update(std.mem.asBytes(&strip.drag.out));
        h.update(std.mem.asBytes(&strip.drag.id));
        h.update(std.mem.asBytes(&strip.drag.x));
    }
    const drop: usize = if (strip.drop_index) |drop_index| drop_index + 1 else 0;
    h.update(std.mem.asBytes(&drop));
    // Hashed only when present, so a strip without segments hashes as before.
    for (strip.segments) |segment| h.update(std.mem.asBytes(&segment));
    for (strip.segment_icons) |icon| icon.hashInto(&h);
    for (strip.tabs) |entry| {
        h.update(std.mem.asBytes(&entry.id));
        if (include_titles) {
            const content = entry.contentHash(strip.spinner_phase);
            h.update(std.mem.asBytes(&content));
        }
        h.update(std.mem.asBytes(&entry.active));
        h.update(std.mem.asBytes(&entry.attention));
        h.update(std.mem.asBytes(&entry.attention_kind));
        h.update(std.mem.asBytes(&entry.modified));
    }
    // The shared painter's palette is independent of the chrome palette.
    inline for (.{ "taskbar_surface", "taskbar_hover", "app_bg", "window_dim", "shell_accent", "start_menu_selected_marker", "taskbar_border", "surface_hover", "danger", "window_fg", "file_spinner", "radius", "taskbar_title_size", "chrome_round_buttons" }) |field| h.update(std.mem.asBytes(&@field(theme.global, field)));
    return h.final();
}

/// A press on a tab that may become a reorder. The owner feeds it the pointer
/// (`press`, `motion`, `release`) and paints each visible tab at `rect`, so the
/// dragged tab follows the pointer and its neighbors step aside. Nothing is
/// reordered until `release` returns the final index; the owner then moves the
/// tab (a window group, or an app told over the protocol).
pub const Drag = struct {
    /// Pointer travel, in logical pixels, before a press becomes a drag.
    pub const threshold: f32 = 4;
    pub const Move = struct { id: u64, index: usize };

    /// The pressed tab; 0 while idle.
    id: u64 = 0,
    /// Its index among all tabs when pressed.
    from: usize = 0,
    press_x: f32 = 0,
    /// Pointer x minus the tab's left edge at the press.
    grab: f32 = 0,
    x: f32 = 0,
    moved: bool = false,
    /// The pointer is far from the strip: the tab is on its way out of the
    /// window, so the strip shows no reorder preview.
    out: bool = false,
    /// Where the owner will put the tab, when that differs from the slot
    /// under the pointer (`rawTarget`): a tab group's strip keeps
    /// applications' tabs apart. The preview and `release` show and return
    /// this index. The owner sets it as the pointer moves.
    snapped: ?usize = null,

    pub fn pressed(drag: Drag) bool {
        return drag.id != 0;
    }
    /// True once the pointer has traveled past the threshold.
    pub fn dragging(drag: Drag) bool {
        return drag.id != 0 and drag.moved;
    }

    /// Starts tracking a press on tab `id`, which must be one of the visible
    /// tabs of `g`; returns false and tracks nothing otherwise.
    pub fn press(drag: *Drag, strip: Strip, layout: Geometry, id: u64, x: f32) bool {
        drag.* = .{};
        for (strip.tabs[layout.first..][0..layout.count], 0..) |entry, i| {
            if (entry.id != id) continue;
            drag.* = .{ .id = id, .from = layout.first + i, .press_x = x, .grab = x - (if (layout.vertical) layout.tab(i).y else layout.tab(i).x), .x = x };
            return true;
        }
        return false;
    }

    /// Follows the pointer; true when the preview changed and needs a repaint.
    pub fn motion(drag: *Drag, x: f32, density: f32) bool {
        if (drag.id == 0) return false;
        drag.x = x;
        if (!drag.moved) {
            if (@abs(x - drag.press_x) < threshold * density) return false;
            drag.moved = true;
        }
        return true;
    }

    /// Tells the drag where the pointer is vertically (0 is the top of the
    /// titlebar, `band` its height); true when it went out or came back.
    pub fn pointerY(drag: *Drag, y: f32, band: f32) bool {
        return drag.pointerBounds(y, band, false);
    }

    /// Native titlebars also detach when the pointer leaves the frame sideways.
    pub fn pointerBounds(drag: *Drag, y: f32, band: f32, outside_x: bool) bool {
        if (!drag.dragging()) return false;
        const now = outside_x or y < -band * 0.5 or y > band * 1.5;
        if (now == drag.out) return false;
        drag.out = now;
        return true;
    }

    /// The index, among all tabs, where the dragged tab would land now.
    pub fn target(drag: Drag, layout: Geometry) usize {
        return drag.snapped orelse drag.rawTarget(layout);
    }

    /// The slot under the pointer, among all tabs, before any `snapped`.
    pub fn rawTarget(drag: Drag, layout: Geometry) usize {
        if (layout.count == 0) return drag.from;
        const pitch = layout.pitch();
        const center = drag.x - drag.grab + (pitch - 4) / 2;
        const slot = @floor((center - layout.start()) / pitch);
        const last: f32 = @floatFromInt(layout.count - 1);
        return layout.first + @as(usize, @intFromFloat(std.math.clamp(slot, 0, last)));
    }

    /// Where to paint visible tab `i` (an index into the visible tabs): the
    /// dragged tab under the pointer, the tabs it passes one step aside.
    pub fn rect(drag: Drag, layout: Geometry, i: usize) Rect {
        var bounds = layout.tab(i);
        if (!drag.dragging() or drag.out or layout.count == 0) return bounds;
        const pitch = layout.pitch();
        const index = layout.first + i;
        const to = drag.target(layout);
        if (index == drag.from) {
            const last: f32 = @floatFromInt(layout.count - 1);
            const axis = std.math.clamp(drag.x - drag.grab, layout.start(), layout.start() + last * pitch);
            if (layout.vertical) bounds.y = axis else bounds.x = axis;
        } else if (drag.from < to and index > drag.from and index <= to) {
            if (layout.vertical) bounds.y -= pitch else bounds.x -= pitch;
        } else if (to < drag.from and index >= to and index < drag.from) {
            if (layout.vertical) bounds.y += pitch else bounds.x += pitch;
        }
        return bounds;
    }

    /// Ends the press. The move to make, or null for a click, a drag that
    /// ended where it began, or no press at all.
    pub fn release(drag: *Drag, layout: Geometry) ?Move {
        defer drag.* = .{};
        if (drag.id == 0 or !drag.moved or drag.out) return null;
        const to = drag.target(layout);
        if (to == drag.from) return null;
        return .{ .id = drag.id, .index = to };
    }

    pub fn cancel(drag: *Drag) void {
        drag.* = .{};
    }
};

pub const paint = @import("title_tabs_paint.zig").paint;
pub const Leading = @import("title_tabs_paint.zig").Leading;

test {
    _ = @import("title_tabs_tests.zig");
}
