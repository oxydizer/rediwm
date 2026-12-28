//! Automatic split and bounded Scrolling placement for the native desktop. Policy is shared with
//! the wlroots compositor; only membership and XDG configure transport differ.
const std = @import("std");
const c = @import("native_scene");
const layout = @import("auto_layout.zig");
const scrolling = @import("native_scrolling_layout.zig");
const workspace = @import("native_workspace.zig");
const wl = @import("native_resource.zig");
const isWindow = @import("native_surface_role.zig").isWindow;
const Server = c.struct_server;
const Surface = c.struct_surface;
const note = @import("native_state_note.zig").changed;
const alloc = std.heap.c_allocator;
const max_members = 256;
// A peer may advertise INT_MAX as a minimum size. The shared strip sums
// logical columns; keep its admitted dimensions below a bounded extent.
const max_scroll_dimension = 32768;
const all_edges = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT | c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT |
    c.XDG_TOPLEVEL_RESIZE_EDGE_TOP | c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM;

const Entry = struct {
    tree: layout.Tree = .{},
    scroll: scrolling.Entry = .{},
    members: std.ArrayList(layout.Member) = .empty,
    usable: layout.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    gap: u32 = 0,
    identity: u32 = 0,
    valid: bool = false,

    fn deinit(self: *Entry) void {
        self.tree.deinit(alloc);
        self.scroll.deinit();
        self.members.deinit(alloc);
        self.* = .{};
    }

    fn sync(self: *Entry, members: []const layout.Member, usable: layout.Box, gap: u32, identity: u32) bool {
        // A replacement connector must not inherit another display's tree.
        if (self.identity != identity) self.deinit();
        if (self.valid and std.meta.eql(self.usable, usable) and self.gap == gap and self.members.items.len == members.len) {
            var equal = true;
            for (self.members.items, members) |a, b| if (!std.meta.eql(a, b)) {
                equal = false;
                break;
            };
            if (equal) return true;
        }
        self.valid = false;
        self.members.ensureTotalCapacity(alloc, members.len) catch return false;
        self.tree.sync(alloc, members, usable, gap) catch return false;
        self.members.clearRetainingCapacity();
        self.members.appendSliceAssumeCapacity(members);
        self.usable = usable;
        self.gap = gap;
        self.identity = identity;
        self.valid = true;
        return true;
    }
};

const State = struct {
    trees: [workspace.count][c.MAX_HEADS]Entry = @splat(@splat(.{})),
};

fn state(server: *Server) ?*State {
    if (server.automatic_layout_state) |raw| return @ptrCast(@alignCast(raw));
    const new = alloc.create(State) catch return null;
    new.* = .{};
    server.automatic_layout_state = new;
    return new;
}

pub export fn desktop_layout_finish(server: *Server) void {
    const raw = server.automatic_layout_state orelse return;
    const current: *State = @ptrCast(@alignCast(raw));
    for (&current.trees) |*group| for (group) |*entry| entry.deinit();
    alloc.destroy(current);
    server.automatic_layout_state = null;
    server.automatic_suspended = 0;
}

pub fn desktop_layout_enabled(raw: *anyopaque) callconv(.c) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    return server.automatic_layout;
}

pub fn desktop_layout_set(raw: *anyopaque, enabled: bool) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (server.automatic_layout == enabled and !server.automatic_scrolling and !server.canvas_requested) return;
    if (server.cancel_native_navigation) |cancel| cancel(server.direct_input_owner);
    @import("native_canvas.zig").leave(server);
    server.automatic_layout = enabled;
    server.automatic_scrolling = false;
    note(server);
    // Reconciliation happens in the next real scene pass, not a private
    // renderer timer or a second recursive repaint.
}

/// A strip belongs to one physical output identity, within a shared workspace.
pub export fn desktop_layout_scroll_available(raw: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    return server.head_count > 0 and server.head_count <= c.MAX_HEADS;
}

pub export fn desktop_layout_scrolling(raw: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    return server.automatic_layout and server.automatic_scrolling and desktop_layout_scroll_available(raw);
}

pub fn desktop_layout_set_scrolling(raw: *anyopaque) callconv(.c) void {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (server.automatic_layout and server.automatic_scrolling and !server.canvas_requested) return;
    if (server.cancel_native_navigation) |cancel| cancel(server.direct_input_owner);
    @import("native_canvas.zig").leave(server);
    server.automatic_layout = true;
    server.automatic_scrolling = true;
    note(server);
}

pub fn stripOf(server: *Server, id: u32, head: usize) ?*const @import("scroll_layout.zig").Strip {
    if (!desktop_layout_scrolling(server) or id == 0 or id > workspace.count or head >= server.head_count or
        server.automatic_suspended & workspace.bit(id) != 0) return null;
    const raw = server.automatic_layout_state orelse return null;
    const current: *State = @ptrCast(@alignCast(raw));
    for (&current.trees[id - 1]) |*entry| {
        if (entry.scroll.valid and entry.scroll.identity == server.heads[head].mode.identity) return &entry.scroll.strip;
    }
    return null;
}

pub const ManualView = struct { value: f64, manual: bool, horizontal: bool };

fn currentStrip(server: *Server, head: usize) ?*scrolling.Entry {
    const id = workspace.active(server);
    if (!desktop_layout_scrolling(server) or head >= server.head_count or server.automatic_suspended & workspace.bit(id) != 0) return null;
    const raw = server.automatic_layout_state orelse return null;
    const current: *State = @ptrCast(@alignCast(raw));
    for (&current.trees[id - 1]) |*entry| {
        if (entry.scroll.valid and entry.scroll.identity == server.heads[head].mode.identity) return &entry.scroll;
    }
    return null;
}

pub fn manualView(server: *Server, head: usize) ?ManualView {
    const entry = currentStrip(server, head) orelse return null;
    // Covers can monopolize their screen; don't scroll underneath them.
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (surface.map_id != 0 and workspace.visible(surface) and !surface.minimized and covered(surface) and headFor(server, surface) == head) return null;
    }
    return .{ .value = entry.strip.view, .manual = entry.manual_view, .horizontal = entry.strip.direction == .horizontal };
}

pub fn setManualView(server: *Server, head: usize, value: f64, manual: bool) bool {
    if (!std.math.isFinite(value) or manualView(server, head) == null) return false;
    const entry = currentStrip(server, head) orelse return false;
    entry.strip.view = value;
    entry.strip.clampView();
    entry.strip.place();
    entry.manual_view = manual;
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
    note(server);
    return true;
}

pub fn revealWindow(server: *Server, surface: *const Surface) void {
    if (currentStrip(server, headFor(server, workspace.owner(surface)))) |entry| entry.manual_view = false;
}

// Entries are keyed by stable connector identity, independently of slot
// order. Removed heads are recyclable, never copied onto a different head.
fn scrollEntry(row: *[c.MAX_HEADS]Entry, server: *Server, identity: u32) ?*scrolling.Entry {
    for (row) |*entry| if (entry.scroll.identity == identity and entry.scroll.valid) return &entry.scroll;
    for (row) |*entry| {
        const live = for (server.heads[0..server.head_count]) |head| {
            if (head.mode.identity == entry.scroll.identity) break true;
        } else false;
        if (!entry.scroll.valid or !live) {
            entry.scroll.deinit();
            return &entry.scroll;
        }
    }
    return null;
}

fn mapped(surface: *const Surface) bool {
    return surface.base != null and isWindow(surface) and surface.map_id != 0 and surface.tree != null;
}

fn covered(surface: *Surface) bool {
    if (surface.maximized or surface.fullscreen) return true;
    if (@hasDecl(c, "xwm_layout_blocked")) {
        if (surface.xwindow != null) return c.xwm_layout_blocked(surface);
    }
    return false;
}

fn floating(surface: *const Surface) bool {
    if (surface.automatic_override) return surface.automatic_floating;
    if (surface.window_rules & c.DESKTOP_RULE_FLOAT != 0) return true;
    if (surface.window_rules & c.DESKTOP_RULE_TILE != 0) return false;
    const host = surface.server.*.desktop_input;
    if (host != null and surface.app_id != null) if (host.*.float_app) |rule| return rule(host.*.context, surface.app_id);
    return false;
}

fn eligible(surface: *const Surface) bool {
    return mapped(surface) and surface.owner == null and surface.tile == 0 and !floating(surface);
}

pub fn window_toggle_floating(target: ?*Surface) callconv(.c) bool {
    const requested = target orelse return false;
    if (requested.owner != null) return false;
    const surface = requested;
    const server: *Server = surface.server;
    if (!server.automatic_layout or server.locker != null or !mapped(surface) or !workspace.visible(surface) or surface.minimized or covered(surface)) return false;
    const was_floating = floating(surface) or surface.tile != 0;
    surface.automatic_floating = !was_floating;
    surface.automatic_override = true;
    if (surface.tile != 0) {
        surface.tile = 0;
        c.window_configure(surface);
    }
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_toggle_floating);
    return true;
}

pub fn desktop_layout_workspace_toggle(raw: *anyopaque) callconv(.c) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (!server.automatic_layout or server.locker != null) return false;
    _ = state(server) orelse return false;
    const id = workspace.active(server);
    return desktop_layout_workspace_set(raw, id, server.automatic_suspended & workspace.bit(id) != 0);
}

/// Split placement, or floating, for one workspace while split mode is on.
pub fn desktop_layout_workspace_set(raw: *anyopaque, id: u32, split: bool) callconv(.c) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (id == 0 or id > workspace.count or !server.automatic_layout or server.locker != null) return false;
    _ = state(server) orelse return false;
    const bit = workspace.bit(id);
    if ((server.automatic_suspended & bit == 0) == split) return true;
    server.automatic_suspended ^= bit;
    @import("native_repaint_origin.zig").emit(server, .auto_layout_desktop_layout_workspace_toggle);
    note(server);
    return true;
}

pub fn window_layout_action(target: ?*Surface, action: c_int) callconv(.c) bool {
    const surface = target orelse return false;
    const server: *Server = surface.server;
    if (!server.automatic_layout or server.locker != null or !eligible(surface) or !workspace.visible(surface) or
        surface.minimized or covered(surface) or server.head_count == 0) return false;
    desktop_layout_sync(server);
    const current = state(server) orelse return false;
    const slot = workspace.active(server) - 1;
    if (server.automatic_suspended & workspace.bit(slot + 1) != 0) return false;
    const entry = &current.trees[slot][headFor(server, surface)];
    const key: layout.Key = .{ .id = surface.map_id };
    if (desktop_layout_scrolling(server)) {
        const scroll = scrollEntry(&current.trees[slot], server, server.heads[headFor(server, surface)].mode.identity) orelse return false;
        if (!scroll.action(server, key, action)) return false;
        @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
        return true;
    }
    if (!entry.valid) return false;
    if (entry.tree.rectangle(key) == null) return false;
    switch (action) {
        c.SHORTCUT_LAYOUT_ROTATE => {
            if (entry.tree.splitFor(key, null) == null) return false;
            entry.tree.rotate(key);
        },
        c.SHORTCUT_LAYOUT_SWAP_LEFT, c.SHORTCUT_LAYOUT_SWAP_RIGHT, c.SHORTCUT_LAYOUT_SWAP_UP, c.SHORTCUT_LAYOUT_SWAP_DOWN => {
            const direction: layout.Direction = switch (action) {
                c.SHORTCUT_LAYOUT_SWAP_LEFT => .left,
                c.SHORTCUT_LAYOUT_SWAP_RIGHT => .right,
                c.SHORTCUT_LAYOUT_SWAP_UP => .up,
                else => .down,
            };
            const other = entry.tree.neighbor(key, direction) orelse return false;
            entry.tree.swap(key, other);
        },
        c.SHORTCUT_LAYOUT_RESIZE_LEFT, c.SHORTCUT_LAYOUT_RESIZE_RIGHT, c.SHORTCUT_LAYOUT_RESIZE_UP, c.SHORTCUT_LAYOUT_RESIZE_DOWN => {
            const horizontal = action == c.SHORTCUT_LAYOUT_RESIZE_LEFT or action == c.SHORTCUT_LAYOUT_RESIZE_RIGHT;
            const split = entry.tree.splitFor(key, if (horizontal) .horizontal else .vertical) orelse return false;
            if (split.span <= 0) return false;
            const delta: f64 = if (action == c.SHORTCUT_LAYOUT_RESIZE_LEFT or action == c.SHORTCUT_LAYOUT_RESIZE_UP) -32 else 32;
            entry.tree.setRatio(key, split.axis, split.ratio + delta / @as(f64, @floatFromInt(split.span)));
        },
        else => return false,
    }
    entry.tree.arrange(entry.members.items, entry.usable, entry.gap);
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
    return true;
}

pub fn headFor(server: *Server, surface: *const Surface) usize {
    if (surface.automatic_output != 0) for (server.heads[0..server.head_count], 0..) |head, index| {
        if (head.mode.identity == surface.automatic_output) return index;
    };
    return if (surface.visual.primary < server.head_count) surface.visual.primary else 0;
}

/// Clip every projected leaf of an admitted strip owner to its physical head.
pub fn stripHead(server: *Server, surface: *const Surface) ?usize {
    const root = workspace.owner(surface);
    if (!desktop_layout_scrolling(server) or root.automatic_box.width == 0 or root.automatic_output == 0 or covered(@constCast(root))) return null;
    for (server.heads[0..server.head_count], 0..) |head, index| {
        if (head.mode.identity == root.automatic_output) return index;
    }
    return null;
}

pub fn transfer(server: *Server, surface: *Surface, index: usize) bool {
    if (!desktop_layout_scrolling(server) or index >= server.head_count or !eligible(surface) or covered(surface) or surface.minimized or !workspace.visible(surface) or surface.automatic_box.width == 0) return false;
    if (server.heads[index].mode.identity == surface.automatic_output) return true;
    surface.automatic_output = server.heads[index].mode.identity;
    @import("native_repaint_origin.zig").emit(server, .auto_layout_window_layout_action);
    note(server);
    return true;
}

fn clear(surface: *Surface) void {
    if (surface.automatic_box.width != 0) _ = c.window_auto_place(surface, .{}, 0);
    surface.automatic_output = 0;
}

fn member(surface: *Surface) layout.Member {
    const limits = surface.window.limits;
    return .{
        .key = .{ .id = surface.map_id },
        .order = surface.map_id,
        .active = !surface.minimized and !covered(surface),
        .min_width = @max(1, limits.min_width),
        .min_height = @max(1, limits.min_height),
        .max_width = limits.max_width,
        .max_height = limits.max_height,
    };
}

fn before(_: void, a: layout.Member, b: layout.Member) bool {
    return a.order < b.order;
}

pub fn desktop_layout_sync(server: *Server) callconv(.c) void {
    if (server.locker != null) return;
    if (!server.automatic_layout) {
        if (server.automatic_layout_state == null) return;
        var surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| if (mapped(surface)) {
            clear(surface);
            surface.automatic_floating = false;
            surface.automatic_override = false;
        };
        desktop_layout_finish(server);
        return;
    }
    if (server.head_count == 0 or server.head_count > c.MAX_HEADS) return;
    const current = state(server) orelse return;
    const active = workspace.active(server);
    if (server.automatic_suspended & workspace.bit(active) != 0) {
        var visible = wl.Surfaces.init(&server.surfaces);
        while (visible.next()) |surface| {
            if (mapped(surface) and workspace.visible(surface)) clear(surface);
        }
        return;
    }
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |surface| {
        if (!mapped(surface) or !workspace.visible(surface)) continue;
        if (!eligible(surface)) {
            clear(surface);
        } else if (desktop_layout_scrolling(server)) {
            // Pin every candidate before arranging the first strip. Its
            // offscreen geometry can never nominate a different connector.
            surface.automatic_output = server.heads[headFor(server, surface)].mode.identity;
        }
    }
    const host = server.desktop_input;
    const gap = if (host != null and host.*.window_gap != null) host.*.window_gap.?(host.*.context) else 8;
    for (0..server.head_count) |index| {
        const head = &server.heads[index];
        const area = if (head.usable.width > 0) head.usable else if (index == 0 and server.work_area.width > 0) server.work_area else head.box;
        if (area.width <= 0 or area.height <= 0) continue;
        const is_scroll = desktop_layout_scrolling(server);
        const usable: layout.Box = .{ .x = area.x, .y = area.y, .width = area.width, .height = area.height };
        var members: [max_members]layout.Member = undefined;
        var count: usize = 0;
        surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            if (!eligible(surface) or !workspace.visible(surface) or headFor(server, surface) != index) continue;
            const candidate = member(surface);
            if (is_scroll and (candidate.min_width > max_scroll_dimension or candidate.min_height > max_scroll_dimension or
                usable.width > max_scroll_dimension or usable.height > max_scroll_dimension))
            {
                clear(surface);
                continue;
            }
            // Keep the oldest bounded set even if the surface list is in a
            // different creation order. Overflow remains a floating window.
            if (count == members.len) {
                var newest: usize = 0;
                for (members[1..count], 1..) |item, i| if (item.order > members[newest].order) {
                    newest = i;
                };
                if (candidate.order < members[newest].order) members[newest] = candidate;
            } else {
                members[count] = candidate;
                count += 1;
            }
        }
        std.mem.sort(layout.Member, members[0..count], {}, before);
        const entry = &current.trees[active - 1][index];
        const strip = if (is_scroll) scrollEntry(&current.trees[active - 1], server, head.mode.identity) orelse continue else null;
        if (strip) |scroll| {
            if (!scroll.sync(server, members[0..count], usable, gap, head)) continue;
        } else if (!entry.sync(members[0..count], usable, gap, head.mode.identity)) continue;
        surfaces = wl.Surfaces.init(&server.surfaces);
        while (surfaces.next()) |surface| {
            if (!eligible(surface) or !workspace.visible(surface) or headFor(server, surface) != index) continue;
            const key: layout.Key = .{ .id = surface.map_id };
            const rect = (if (strip) |scroll| scroll.strip.rectangle(key) else entry.tree.rectangle(key)) orelse {
                // Preserve the last tile intent during temporary covers;
                // the covered window does not occupy a split rectangle.
                if (!surface.minimized and !covered(surface)) clear(surface);
                continue;
            };
            surface.automatic_output = head.mode.identity;
            _ = c.window_auto_place(surface, .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height }, all_edges);
        }
    }
}
