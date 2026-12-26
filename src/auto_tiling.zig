//! Event-driven bridge from workspace membership to pure split geometry.
const std = @import("std");
const welcome_app_id = @import("session/settings_app.zig").welcome_app_id;
const wl = @import("wayland").server.wl;
const Server = @import("Server.zig");
const Top = @import("Toplevel.zig");
const layout = @import("auto_layout.zig");
const scroll = @import("scroll_layout.zig");
const scrolling = @import("scroll_tiling.zig");
const gpa = @import("main.zig").gpa;
const app_float = @import("app_float.zig");

pub const State = struct {
    workspace: u8,
    constraints: @import("resize.zig").SizeConstraints,
    horizontal: i32,
    vertical: i32,
    excluded: bool,
    suspended: bool,
    cover: layout.Cover,
};

/// What decides whether a window floats, strongest first: this window's own
/// choice beats rules for its app, a hand-written rule beats the choice
/// saved for the app, and that beats the `floating_apps` patterns.
pub const Floating = struct {
    /// The welcome chooser stays usable while switching into tiling mode.
    welcome: bool = false,
    /// Super+Ctrl+V or the window menu, for this window only.
    override: ?bool = null,
    /// Dialogs and size-constrained windows (`auto_float`).
    dialog: bool = false,
    /// `[[window_rules]]`.
    rule: ?bool = null,
    /// "Always float/tile this app" (`app_float.zig`).
    saved: ?bool = null,

    pub fn decide(self: Floating, glob: anytype) bool {
        if (self.welcome) return true;
        if (self.override) |value| return value;
        if (self.dialog) return true;
        if (self.rule) |value| return value;
        if (self.saved) |value| return value;
        return glob.matches();
    }
};

pub fn isFloating(top: *const Top) bool {
    const facts: Floating = .{
        .welcome = std.mem.eql(u8, top.appId(), welcome_app_id),
        .override = top.auto_float_override,
        .dialog = top.auto_float,
        .rule = top.live_rules.floating,
    };
    if (facts.welcome or facts.override != null or facts.dialog or facts.rule != null) return facts.decide(GlobMatch{ .top = top });
    var with_saved = facts;
    with_saved.saved = savedChoice(top);
    return with_saved.decide(GlobMatch{ .top = top });
}

const GlobMatch = struct {
    top: *const Top,

    fn matches(self: GlobMatch) bool {
        for (self.top.server.config.compositor.floating_apps) |pattern| {
            if (@import("config").window_rules.matchGlob(pattern, self.top.appId())) return true;
        }
        return false;
    }
};

/// The choice saved for the window's app, cached on the window until the app
/// ID or the saved choices change: layout passes call this often, and the
/// lookup hashes the app ID. The cache is the only state written here.
pub fn savedChoice(top: *const Top) ?bool {
    const mutable: *Top = @constCast(top);
    if (mutable.app_float_generation != app_float.generation) {
        mutable.app_float = app_float.lookup(app_float.contextOf(top.server), top.appId());
        mutable.app_float_generation = app_float.generation;
    }
    return mutable.app_float;
}

/// Floating can be toggled for this window: on a tiled workspace, and not a
/// dialog or a fixed-size window, which never tile.
pub fn canToggleFloating(top: *Top) bool {
    const spaces = &top.server.world.workspaces;
    if (!spaces.active or top.workspace_id == 0 or !spaces.tiles(top.workspace_id) or top.minimized) return false;
    return !floatsBySize(top, top.sizeConstraints()) and !top.currentIdentity().dialog;
}

/// Floats as the menu shows it: by a rule, or placed by hand.
pub fn floatsNow(top: *const Top) bool {
    return isFloating(top) or top.tile != null;
}

pub const AppAction = enum { always_float, always_tile, forget };

/// Saves (or forgets) the choice for `top`'s app and applies it to the app's
/// open windows; a window floated or tiled by hand keeps its own choice.
pub fn applyAppChoice(server: *Server, top: *Top, action: AppAction) void {
    if (server.locker != null or server.greeter_mode) return;
    const app_id = top.appId();
    if (app_id.len == 0) return;
    server.app_float_jobs.submit(server, app_id, top.id, action) catch |err|
        std.log.scoped(.tiling).warn("could not queue the floating choice: {s}", .{@errorName(err)});
}

pub fn appChoiceSaved(server: *Server, app_id: []const u8, from: u64, action: AppAction) void {
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |other| observe(other);
    server.world.workspaces.tiler.schedule(server);
    if (server.locker != null) return;
    // The menu's own name for the app when it has one; the name is shown
    // only here, to the user who just chose.
    const snapshot = server.start_menu_catalog.retainSnapshot();
    defer snapshot.release();
    const entry = @import("start_menu/applications.zig").entryForAppId(snapshot.entries, app_id);
    const notice = @import("osd_paint.zig").AppChoice.init(switch (action) {
        .always_float => .float,
        .always_tile => .tile,
        .forget => .forget,
    }, if (entry) |found| found.name else app_id);
    const chosen = if (server.findToplevelById(from)) |top| top.currentOutput() else null;
    const output = chosen orelse server.getDefaultOutput() orelse return;
    @import("osd.zig").showOn(server, output, .{ .kind = .app_choice, .app_choice = notice });
}

fn state(top: *Top) State {
    const constraints = top.sizeConstraints();
    return .{
        .workspace = top.workspace_id,
        .constraints = constraints,
        .horizontal = top.horizontalFrame(),
        // Fullscreen/maximize decoration suppression must not alter the saved tile.
        .vertical = top.titlebarHeight() + if (top.hasServerDecorations()) @import("chrome.zig").frameBorder() else @as(i32, 0),
        .excluded = isFloating(top) or top.tile != null or floatsBySize(top, constraints) or top.currentIdentity().dialog,
        .suspended = top.minimized or top.fullscreen or top.maximized,
        .cover = if (top.fullscreen) .fullscreen else if (top.maximized) .maximized else .none,
    };
}

fn layoutMember(top: *Top, tile_state: State, active: bool, cover: layout.Cover) layout.Member {
    const limits = tile_state.constraints;
    const min_width = if (limits.control_min_width > limits.min_width and
        (limits.max_width == 0 or limits.control_min_width <= limits.max_width))
        limits.control_min_width
    else
        limits.min_width;
    return .{
        .key = key(top),
        .order = top.workspace_order,
        .active = active,
        .cover = cover,
        .min_width = @max(1, min_width) +| tile_state.horizontal,
        .min_height = @max(1, limits.min_height) +| tile_state.vertical,
        .max_width = if (limits.max_width > 0) limits.max_width +| tile_state.horizontal else 0,
        .max_height = if (limits.max_height > 0) limits.max_height +| tile_state.vertical else 0,
        .anchor = anchorOf(top),
    };
}

fn mergeMember(existing: *layout.Member, member: layout.Member) void {
    existing.active = existing.active or member.active;
    if (member.cover != .none) existing.cover = member.cover;
    existing.order = @min(existing.order, member.order);
    existing.min_width = @max(existing.min_width, member.min_width);
    existing.min_height = @max(existing.min_height, member.min_height);
    existing.max_width = boundedMin(existing.max_width, member.max_width);
    existing.max_height = boundedMin(existing.max_height, member.max_height);
}

fn floatsBySize(top: *const Top, constraints: @import("resize.zig").SizeConstraints) bool {
    // A strip has room for fixed-size windows and respects both size limits.
    if (scrolling.scrolling(top.server, top.workspace_id)) return false;
    return constraints.min_width > 0 and constraints.min_height > 0 and constraints.min_width == constraints.max_width and constraints.min_height == constraints.max_height;
}

pub fn observe(top: *Top) void {
    if (!top.in_world or !top.server.world.workspaces.active) return;
    const next = state(top);
    if ((next.suspended or next.excluded) and top.server.input.tiling_grab != null and top.server.input.grabbed_toplevel == top)
        top.server.input.finishTilingGrab(false);
    if (top.auto_seen) |previous| if (std.meta.eql(next, previous)) return;
    top.auto_seen = next;
    top.server.world.workspaces.tiler.schedule(top.server);
}

pub fn key(top: *Top) layout.Key {
    return .{ .id = top.workspace_order };
}

/// Manual placement opts the window out until explicitly rejoined.
pub fn setFloating(top: *Top, floating: bool) void {
    if (!top.server.world.workspaces.active) return;
    if (floating and top.auto_target != null and top.workspace_id != 0)
        top.auto_reinsert = top.server.world.workspaces.tiler.trees[top.workspace_id - 1].placement(key(top));
    top.auto_float = floating;
    top.auto_float_override = floating;
    if (floating) top.clearAutoTile(false);
    observe(top);
    top.server.world.workspaces.tiler.schedule(top.server);
}

pub fn unmapped(top: *Top) void {
    if (!top.server.world.workspaces.active or top.workspace_id == 0) return;
    if (!top.auto_float) top.auto_reinsert = top.server.world.workspaces.tiler.trees[top.workspace_id - 1].placement(key(top));
    top.auto_seen = null;
}

pub const Manager = struct {
    trees: [@import("workspaces.zig").slot_count]layout.Tree = @splat(.{}),
    /// Each workspace keeps both arrangements; its layout picks which one
    /// places its windows, and the other waits as it was left.
    strips: [@import("workspaces.zig").slot_count]@import("scroll_layout.zig").Strip = @splat(.{}),
    /// A strip's view moved by hand or settling (`scroll_motion.zig`).
    motions: [@import("workspaces.zig").slot_count]@import("scroll_motion.zig").Motion = @splat(.{}),
    idle: ?*wl.EventSource = null,
    applying: bool = false,
    /// The next flush places tiles at once instead of gliding: entering the
    /// mode, output changes and restored layouts are not user rearrangements.
    quiet: bool = false,

    pub fn deinit(self: *Manager) void {
        if (self.idle) |source| source.remove();
        self.idle = null;
        for (&self.trees) |*tree| tree.deinit(gpa);
        for (&self.strips) |*strip| strip.deinit(gpa);
        self.motions = @splat(.{});
    }
    pub fn schedule(self: *Manager, server: *Server) void {
        if (!server.world.workspaces.active or self.applying or self.idle != null) return;
        if (server.layout_autosave) |autosave| autosave.changed();
        self.idle = server.wl_server.getEventLoop().addIdle(*Server, flush, server) catch null;
    }
    /// Resolve pending membership before a user operation takes a snapshot.
    pub fn flushNow(self: *Manager, server: *Server) void {
        if (self.applying or !server.world.workspaces.active) return;
        if (self.idle) |source| source.remove();
        flush(server);
    }
    fn flush(server: *Server) void {
        const self = &server.world.workspaces.tiler;
        self.idle = null;
        if (!server.world.workspaces.active) return;
        self.applying = true;
        defer self.applying = false;
        defer self.quiet = false;
        self.reflow(server) catch |err| {
            std.log.warn("automatic layout: {s}", .{@errorName(err)});
            return;
        };
        @import("tiling_grab.zig").refreshPreview(&server.input);
    }
    fn reflow(self: *Manager, server: *Server) !void {
        var tops: std.ArrayList(*Top) = .empty;
        defer tops.deinit(gpa);
        var iterator = server.world.toplevels.iterator(.forward);
        while (iterator.next()) |top| try tops.append(gpa, top);
        std.mem.sort(*Top, tops.items, {}, struct {
            fn less(_: void, left: *Top, right: *Top) bool {
                return left.workspace_order < right.workspace_order;
            }
        }.less);
        var members: std.ArrayList(layout.Member) = .empty;
        defer members.deinit(gpa);
        // A live split drag follows the pointer exactly.
        const dragging = if (server.input.tiling_grab) |grab| grab.kind == .resize else false;
        const animate = !self.quiet and !dragging;
        for (&self.trees, 0..) |*tree, index| {
            if (!server.world.workspaces.slots[index].exists and tree.root == null and self.strips[index].columns.items.len == 0) continue;
            members.clearRetainingCapacity();
            const id: u8 = @intCast(index + 1);
            const is_scrolling = scrolling.scrolling(server, id);
            const output = server.world.workspaces.slots[index].output;
            for (tops.items) |top| {
                if (top.workspace_id != id) continue;
                const tile_state = state(top);
                const active = server.world.workspaces.tiles(id) and !tile_state.excluded and
                    (if (is_scrolling) !top.minimized else !tile_state.suspended);
                const cover = if (is_scrolling and active) tile_state.cover else .none;
                const member = layoutMember(top, tile_state, active, cover);
                // A launch placeholder hands its order to the window replacing
                // it while both are mapped: they share one leaf.
                const existing = for (members.items) |*candidate| {
                    if (std.meta.eql(candidate.key, member.key)) break candidate;
                } else null;
                if (existing) |shared| mergeMember(shared, member) else if (!tile_state.excluded) try members.append(gpa, member);
            }
            for (members.items) |*member| {
                // Conflicting size limits have no valid tile. Keep the window
                // floating instead of violating the client's max.
                if (member.cover == .none and ((member.max_width > 0 and member.min_width > member.max_width) or
                    (member.max_height > 0 and member.min_height > member.max_height))) member.active = false;
            }
            if (is_scrolling) {
                if (!try scrolling.sync(server, id, members.items)) continue;
            } else try syncTree(server, tree, id, output, tops.items, members.items);
            for (tops.items) |top| {
                if (top.workspace_id != id) continue;
                const tile_state = state(top);
                // Used by the sync above, or moot for a window that floats.
                top.auto_anchor = null;
                if (is_scrolling and !tile_state.excluded and !top.minimized) {
                    if (!scrolling.placeWindow(top, animate)) top.clearAutoTile(true);
                } else if (!tile_state.excluded and !tile_state.suspended) {
                    if (tree.rectangle(key(top))) |rect| {
                        top.setAutoTile(.{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height }, animate and @import("workspaces.zig").visible(top), @import("toplevel/paired_resize.zig").splitDirections(top, tree));
                    } else top.clearAutoTile(true);
                } else if (tile_state.excluded) top.clearAutoTile(true);
                if (top.scroll_cover and !top.minimized and (!is_scrolling or tile_state.excluded)) if (output) |out| {
                    if (top.fullscreen) top.setFullscreenOn(out) else if (top.maximized) top.setMaximizedOn(out);
                };
                top.auto_seen = state(top);
            }
            if (is_scrolling) {
                for (tops.items) |top| {
                    if (top.workspace_id == id) @import("toplevel/resize_seam_visual.zig").sync(top);
                }
                if (members.items.len > 0) scrolling.restack(server, id);
                if (output) |out| if (out.workspace_id == id) if (out.taskbar) |bar| {
                    if (server.taskbar_hold == 0) bar.notifyToplevelsChanged() else server.taskbar_hold_pending = true;
                };
            }
        }
    }
    /// Reinserts windows coming back where they were, then syncs the tree.
    fn syncTree(server: *Server, tree: *layout.Tree, id: u8, output: ?*@import("Output.zig"), tops: []const *Top, members: []const layout.Member) !void {
        const box = if (output) |out| @import("world/panorama.zig").workspaceBox(out, id) else @import("wlroots").Box{ .x = 0, .y = 0, .width = 0, .height = 0 };
        if (@import("hybrid_zones.zig").settings(&server.world.workspaces, id)) |zone| if (zone.mode == .master_stack) {
            return tree.syncMaster(gpa, members, .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height }, server.config.compositor.windowGap());
        };
        for (tops) |top| {
            if (top.workspace_id != id or tree.contains(key(top))) continue;
            const at = top.auto_reinsert orelse continue;
            if (!tree.contains(at.anchor)) continue;
            for (members) |member| if (std.meta.eql(member.key, key(top))) {
                try tree.insertAt(gpa, member, at);
                top.auto_reinsert = null;
                break;
            };
        }
        try tree.sync(gpa, members, .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height }, server.config.compositor.windowGap());
    }
};

/// The tile a window joining the tree splits: the window that had focus on
/// its workspace when it joined.
fn anchorOf(top: *Top) ?layout.Key {
    const other = top.server.findToplevelById(top.auto_anchor orelse return null) orelse return null;
    if (other == top or other.workspace_id != top.workspace_id) return null;
    return key(other);
}

fn boundedMin(first: i32, second: i32) i32 {
    return if (first == 0) second else if (second == 0) first else @min(first, second);
}

pub fn execute(server: *Server, target: ?*Top, action: @import("config").keybinds.TilingAction) void {
    if (!server.world.workspaces.active or server.locker != null or server.polkit_dialog != null) return;
    if (server.input.tiling_grab != null) server.input.finishTilingGrab(false);
    const manager = &server.world.workspaces.tiler;
    if (action == .toggle_workspace_tiling) {
        const id = if (target) |top| top.workspace_id else (server.getDefaultOutput() orelse return).workspace_id;
        // Floating, or back to the desktop mode's layout.
        @import("config_runtime/workspace_controls.zig").layout(server, id, if (server.world.workspaces.tiles(id)) .floating else null);
        return;
    }
    const app_action: ?AppAction = switch (action) {
        .always_float_app => .always_float,
        .always_tile_app => .always_tile,
        .forget_app_floating => .forget,
        else => null,
    };
    if (app_action) |choice| {
        if (target) |top| if (top.in_world) applyAppChoice(server, top, choice);
        return;
    }
    manager.flushNow(server);
    const top = target orelse return;
    if (!top.in_world or top.workspace_id == 0 or top.minimized or top.fullscreen or top.maximized) return;
    if (!@import("workspaces.zig").visible(top)) return;
    var transaction = @import("layout_undo.zig").Transaction.begin(server, &.{top.workspace_id});
    defer transaction.finish();
    const tree = &manager.trees[top.workspace_id - 1];
    if (action == .toggle_floating) {
        if (floatsBySize(top, top.sizeConstraints()) or top.currentIdentity().dialog) return;
        const floating = !isFloating(top) and top.tile == null;
        const saved = top.auto_restore;
        if (!floating) top.leaveLayout();
        setFloating(top, floating);
        if (floating) if (saved) |geometry| top.restoreGeometryNow(geometry);
    } else {
        if (top.auto_target == null or !server.world.workspaces.tiles(top.workspace_id)) return;
        if (server.world.workspaces.layoutOf(top.workspace_id) == .scrolling) {
            if (!(@import("scroll_tiling.zig").execute(server, top, action) catch false)) return;
            manager.schedule(server);
            return;
        }
        switch (action) {
            .toggle_split => {
                if (tree.splitFor(key(top), null) == null) return;
                tree.rotate(key(top));
            },
            .swap_left, .swap_right, .swap_up, .swap_down => {
                const direction: layout.Direction = switch (action) {
                    .swap_left => .left,
                    .swap_right => .right,
                    .swap_up => .up,
                    else => .down,
                };
                const other = tree.neighbor(key(top), direction) orelse return;
                tree.swap(key(top), other);
            },
            .resize_split_left, .resize_split_right, .resize_split_up, .resize_split_down => {
                const horizontal = action == .resize_split_left or action == .resize_split_right;
                const split = tree.splitFor(key(top), if (horizontal) .horizontal else .vertical) orelse return;
                const delta: f64 = if (action == .resize_split_left or action == .resize_split_up) -32 else 32;
                tree.setRatio(key(top), split.axis, split.ratio + delta / @as(f64, @floatFromInt(split.span)));
            },
            // Strip actions; a split workspace has no columns.
            .consume_left, .consume_right, .cycle_column_width => return,
            else => unreachable,
        }
    }
    manager.schedule(server);
}

pub const Drop = struct {
    workspace: u8,
    anchor: ?layout.Key = null,
    axis: layout.Axis = .horizontal,
    before: bool = false,
    /// Onto a scrolling strip: between its columns or into one.
    strip: ?scroll.Drop = null,
};
pub const PreparedDrop = struct {
    tree: ?layout.Tree,
    strip: ?scroll.Strip = null,
    rect: @import("wlroots").Box,

    pub fn deinit(self: *PreparedDrop) void {
        if (self.tree) |*tree| tree.deinit(gpa);
        if (self.strip) |*strip| strip.deinit(gpa);
        self.tree = null;
        self.strip = null;
    }
};

pub fn dropAt(top: *Top, lx: f64, ly: f64) ?Drop {
    const server = top.server;
    const input = &server.input;
    const panorama = @import("world/panorama.zig");
    const zones = @import("hybrid_zones.zig");
    const output = @import("Output.zig").atLayout(server, input.cursor.x, input.cursor.y) orelse return null;
    const id = zones.at(output, input.cursor.x, input.cursor.y) orelse if (panorama.membership(top) != .none and output == server.world.panorama.output) top.workspace_id else output.workspace_id;
    const point = if (zones.view(output, id)) |zone| zone.source(input.cursor.x, input.cursor.y) else @import("camera.zig").Vec{ .x = lx, .y = ly };
    const x = point.x;
    const y = point.y;
    if (id == 0) return null;
    if (server.world.workspaces.layoutOf(id) == .scrolling) {
        const strip = &server.world.workspaces.tiler.strips[id - 1];
        const place = strip.dropAt(@intFromFloat(x), @intFromFloat(y), if (id == top.workspace_id) key(top) else null) orelse return null;
        return .{ .workspace = id, .strip = place };
    }
    if (!server.world.workspaces.tiles(id)) return .{ .workspace = id };
    if (id == top.workspace_id) if (server.world.workspaces.tiler.trees[id - 1].rectangle(key(top))) |box| {
        if (x >= @as(f64, @floatFromInt(box.x)) and y >= @as(f64, @floatFromInt(box.y)) and
            x < @as(f64, @floatFromInt(box.x + box.width)) and y < @as(f64, @floatFromInt(box.y + box.height))) return null;
    };
    var nearest: ?*Top = null;
    var distance: f64 = std.math.inf(f64);
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |candidate| {
        if (candidate.workspace_id != id or candidate.minimized or candidate.maximized or candidate.fullscreen or candidate.auto_target == null) continue;
        if (std.meta.eql(key(candidate), key(top))) continue;
        const box = server.world.workspaces.tiler.trees[id - 1].rectangle(key(candidate)) orelse continue;
        const dx = @max(0, @max(@as(f64, @floatFromInt(box.x)) - x, x - @as(f64, @floatFromInt(box.x + box.width))));
        const dy = @max(0, @max(@as(f64, @floatFromInt(box.y)) - y, y - @as(f64, @floatFromInt(box.y + box.height))));
        const distance_squared = dx * dx + dy * dy;
        if (distance_squared < distance or (distance_squared == distance and nearest != null and candidate.workspace_order < nearest.?.workspace_order)) {
            nearest = candidate;
            distance = distance_squared;
        }
    }
    const other = nearest orelse return if (id != top.workspace_id) .{ .workspace = id } else null;
    const box = server.world.workspaces.tiler.trees[id - 1].rectangle(key(other)).?;
    const dx = (x - @as(f64, @floatFromInt(box.x))) / @as(f64, @floatFromInt(@max(1, box.width))) - 0.5;
    const dy = (y - @as(f64, @floatFromInt(box.y))) / @as(f64, @floatFromInt(@max(1, box.height))) - 0.5;
    const horizontal = @abs(dx) >= @abs(dy);
    return .{ .workspace = id, .anchor = key(other), .axis = if (horizontal) .horizontal else .vertical, .before = if (horizontal) dx < 0 else dy < 0 };
}

pub fn prepareDrop(top: *Top, drop: Drop) !?PreparedDrop {
    const server = top.server;
    const slot = &server.world.workspaces.slots[drop.workspace - 1];
    const output = slot.output orelse return null;
    const usable = @import("world/panorama.zig").workspaceBox(output, drop.workspace);
    if (!server.world.workspaces.tiles(drop.workspace)) {
        const saved = top.auto_restore orelse top.rememberGeometry();
        const width = saved.width + top.horizontalFrame();
        const height = saved.height + top.titlebarHeight() + top.footerHeight();
        return .{ .tree = null, .rect = .{
            .x = std.math.clamp(@as(i32, @intFromFloat(server.input.cursor.x)) - @divTrunc(width, 2), usable.x, usable.x + @max(0, usable.width - width)),
            .y = std.math.clamp(@as(i32, @intFromFloat(server.input.cursor.y)) - @divTrunc(top.titlebarHeight(), 2), usable.y, usable.y + @max(0, usable.height - height)),
            .width = width,
            .height = height,
        } };
    }
    const manager = &server.world.workspaces.tiler;
    const value = (if (server.world.workspaces.layoutOf(top.workspace_id) == .scrolling)
        manager.strips[top.workspace_id - 1].getMember(key(top))
    else
        manager.trees[top.workspace_id - 1].getMember(key(top))) orelse return null;
    if (drop.strip) |place| return prepareStripDrop(top, drop.workspace, value, place, null);
    var copy = try server.world.workspaces.tiler.trees[drop.workspace - 1].clone(gpa);
    var keep = false;
    defer if (!keep) copy.deinit(gpa);
    copy.remove(gpa, value.key);
    if (drop.anchor) |anchor| {
        if (!copy.contains(anchor)) return null;
        try copy.insertAt(gpa, value, .{ .anchor = anchor, .axis = drop.axis, .before = drop.before });
    } else try copy.insert(gpa, value, null, .horizontal);
    try copy.arrangeExisting(gpa, .{ .x = usable.x, .y = usable.y, .width = usable.width, .height = usable.height }, server.config.compositor.windowGap());
    const rect = copy.rectangle(value.key) orelse return null;
    // Refuse an insertion that would evict any of the target's current tiles.
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |other| {
        if (other.workspace_id != drop.workspace or other.auto_target == null or other.minimized or other.fullscreen or other.maximized) continue;
        if (copy.rectangle(key(other)) == null) return null;
    }
    keep = true;
    return .{ .tree = copy, .rect = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height } };
}

/// Whether a manual snap should enter the strip instead of using screen geometry.
pub fn snapsIntoStrip(top: *Top, workspace: u8) bool {
    return scrolling.scrolling(top.server, workspace) and top.layout() == .floating and
        top.in_world and !top.minimized and !top.fullscreen and
        top.parentWindow() == null and !top.currentIdentity().dialog and
        !std.mem.eql(u8, top.appId(), welcome_app_id);
}

pub fn prepareStripSnap(top: *Top, workspace: u8, tile: @import("snap.zig").Tile) !?PreparedDrop {
    const server = top.server;
    const strip = &server.world.workspaces.tiler.strips[workspace - 1];
    if (strip.viewport.width <= 0 or strip.viewport.height <= 0) return null;
    const member = layoutMember(top, state(top), true, .none);
    if ((member.max_width > 0 and member.min_width > member.max_width) or
        (member.max_height > 0 and member.min_height > member.max_height)) return null;

    const target = scrolling.snapDrop(strip, member.key, tile);
    if (target.join) |join| {
        if (try prepareStripJoinDrop(top, workspace, member, join)) |prepared| return prepared;
    }
    return prepareStripDrop(top, workspace, member, target.column, null);
}

/// A quarter command joins the named neighbor, not a viewport-relative
/// fallback column. The destination must keep every existing member.
pub fn prepareNeighborJoin(top: *Top, anchor: scroll.Key, side: scroll.Side) !?PreparedDrop {
    const member = layoutMember(top, state(top), true, .none);
    if ((member.max_width > 0 and member.min_width > member.max_width) or
        (member.max_height > 0 and member.min_height > member.max_height)) return null;
    return prepareStripJoinDrop(top, top.workspace_id, member, .{ .join = .{ .anchor = anchor, .side = side } });
}

fn prepareStripJoinDrop(top: *Top, workspace: u8, member: layout.Member, join: scroll.Drop) !?PreparedDrop {
    const strip = &top.server.world.workspaces.tiler.strips[workspace - 1];
    const original = strip.locate(join.join.anchor) orelse return null;
    var prepared = (try prepareStripDrop(top, workspace, member, join, null)) orelse return null;
    const candidate = &prepared.strip.?;
    const column = candidate.locate(member.key).?.column;
    for (strip.columns.items[original.column].cells.items) |cell| {
        if ((candidate.locate(cell.member.key) orelse break).column != column) break;
    } else return prepared;
    prepared.deinit();
    return null;
}

/// Where `top` would show after snapping into `tile` of the strip, scrolled
/// into view as the snap leaves it: a drag's drop preview and the window
/// grid's. Null when the strip cannot take it.
pub fn stripSnapPreview(top: *Top, workspace: u8, tile: @import("snap.zig").Tile) ?@import("wlroots").Box {
    var prepared = (prepareStripSnap(top, workspace, tile) catch return null) orelse return null;
    defer prepared.deinit();
    return stripDropLanding(top, &prepared);
}

fn stripDropLanding(top: *Top, prepared: *const PreparedDrop) @import("wlroots").Box {
    const strip = &prepared.strip.?;
    const view = strip.revealView(key(top), scrolling.center(top.server));
    const shift: i32 = @as(i32, @intFromFloat(@round(strip.view))) - @as(i32, @intFromFloat(@round(view)));
    var rect = prepared.rect;
    if (strip.direction == .horizontal) rect.x += shift else rect.y += shift;
    return rect;
}

/// Whether snapping `top` into `tile` of the strip puts it where `tile`
/// says: the strip takes the snap, and it lands on that side of the
/// viewport (`snap.landsIn`).
pub fn stripSnapFits(top: *Top, workspace: u8, tile: @import("snap.zig").Tile) bool {
    const rect = stripSnapPreview(top, workspace, tile) orelse return false;
    const viewport = top.server.world.workspaces.tiler.strips[workspace - 1].viewport;
    return @import("snap.zig").landsIn(rect, .{ .x = viewport.x, .y = viewport.y, .width = viewport.width, .height = viewport.height }, tile);
}

/// Record the source column before a corner joins it to another one.
pub fn commitStripSnap(top: *Top, prepared: *PreparedDrop, origin: ?Top.RestoreGeometry, tile: @import("snap.zig").Tile) void {
    const strip = &top.server.world.workspaces.tiler.strips[top.workspace_id - 1];
    const home = if (tile == .left or tile == .right) null else @import("scroll_quarter_restore.zig").Return.fromSnap(strip, &prepared.strip.?, key(top));
    commitStripGeometry(top, prepared, origin);
    top.strip_slot = tile;
    top.strip_column_return = if (home) |placement| .{ .workspace = top.workspace_id, .placement = placement } else null;
}

fn prepareStripColumnRestore(top: *Top) !?PreparedDrop {
    const saved = top.strip_column_return orelse return null;
    if (saved.workspace != top.workspace_id or !scrolling.isMember(top)) return null;
    const strip = &top.server.world.workspaces.tiler.strips[top.workspace_id - 1];
    const drop = saved.placement.drop(strip, key(top)) orelse return null;
    return prepareStripDrop(top, top.workspace_id, layoutMember(top, state(top), true, .none), drop, saved.placement.width);
}

pub fn stripColumnRestorePreview(top: *Top) ?@import("wlroots").Box {
    var prepared = (prepareStripColumnRestore(top) catch return null) orelse return null;
    defer prepared.deinit();
    return stripDropLanding(top, &prepared);
}

pub fn restoreStripColumn(top: *Top) void {
    var transaction = @import("layout_undo.zig").Transaction.begin(top.server, &.{top.workspace_id});
    defer transaction.finish();
    var prepared = (prepareStripColumnRestore(top) catch return) orelse return;
    defer prepared.deinit();
    commitStripGeometry(top, &prepared, top.auto_restore);
    top.strip_slot = null;
    top.strip_column_return = null;
}

fn commitStripGeometry(top: *Top, prepared: *PreparedDrop, origin: ?Top.RestoreGeometry) void {
    const target = &top.server.world.workspaces.tiler.strips[top.workspace_id - 1];
    target.deinit(gpa);
    target.* = prepared.strip.?;
    prepared.strip = null;
    top.auto_restore = origin;
    setFloating(top, false);
    top.server.world.workspaces.tiler.flushNow(top.server);
}

/// A strip with `value` moved where `place` says, or null when that leaves
/// it where it was or the column it joins cannot take it.
fn prepareStripDrop(top: *Top, workspace: u8, value: layout.Member, place: scroll.Drop, restore_width: ?f64) !?PreparedDrop {
    const manager = &top.server.world.workspaces.tiler;
    const strip = &manager.strips[workspace - 1];
    // A window alone in its column keeps that column's width.
    var width: f64 = top.server.config.compositor.scroll_column_width;
    if (top.server.world.workspaces.layoutOf(top.workspace_id) == .scrolling) {
        const source = &manager.strips[top.workspace_id - 1];
        if (source.columnCount(value.key) == 1) width = source.widthOf(value.key) orelse width;
    }
    var copy = try strip.clone(gpa);
    var keep = false;
    defer if (!keep) copy.deinit(gpa);
    copy.remove(gpa, value.key);
    var member = value;
    member.anchor = null;
    if (!try copy.insertDrop(gpa, member, place, restore_width orelse width)) return null;
    try copy.rearrange(gpa);
    if (copy.eql(strip)) return null;
    const at = copy.locate(value.key) orelse return null;
    switch (place) {
        .join => |j| if ((copy.locate(j.anchor) orelse return null).column != at.column) return null,
        .column => {},
    }
    const rect = copy.rectangle(value.key) orelse return null;
    keep = true;
    return .{ .tree = null, .strip = copy, .rect = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height } };
}

pub fn commitDrop(top: *Top, drop: Drop, prepared: *PreparedDrop) void {
    const server = top.server;
    // Dragged to another place in the strip: no segment stands for it now.
    top.strip_slot = null;
    top.strip_column_return = null;
    var transaction = @import("layout_undo.zig").Transaction.begin(server, &.{ top.workspace_id, drop.workspace });
    defer transaction.finish();
    if (prepared.tree) |tree| {
        const target = &server.world.workspaces.tiler.trees[drop.workspace - 1];
        target.deinit(gpa);
        target.* = tree;
        prepared.tree = null;
    }
    if (prepared.strip) |strip| {
        const target = &server.world.workspaces.tiler.strips[drop.workspace - 1];
        target.deinit(gpa);
        target.* = strip;
        prepared.strip = null;
    }
    if (drop.workspace != top.workspace_id) server.world.workspaces.moveTo(top, drop.workspace);
    server.world.workspaces.tiler.schedule(server);
}

test "floating precedence: window, dialog, rule, saved choice, patterns" {
    const Glob = struct {
        value: bool,
        fn matches(self: @This()) bool {
            return self.value;
        }
    };
    const glob: Glob = .{ .value = true };
    const no_glob: Glob = .{ .value = false };
    // The window's own choice wins over everything below it.
    try std.testing.expect(!(Floating{ .override = false, .dialog = true, .rule = true, .saved = true }).decide(glob));
    try std.testing.expect((Floating{ .override = true, .rule = false, .saved = false }).decide(no_glob));
    // Dialogs float whatever the rules or the saved choice say.
    try std.testing.expect((Floating{ .dialog = true, .rule = false, .saved = false }).decide(no_glob));
    // A rule beats the saved choice.
    try std.testing.expect(!(Floating{ .rule = false, .saved = true }).decide(glob));
    try std.testing.expect((Floating{ .rule = true, .saved = false }).decide(no_glob));
    // A saved choice beats the patterns, both ways.
    try std.testing.expect((Floating{ .saved = true }).decide(no_glob));
    try std.testing.expect(!(Floating{ .saved = false }).decide(glob));
    // Nothing else: the patterns decide.
    try std.testing.expect((Floating{}).decide(glob));
    try std.testing.expect(!(Floating{}).decide(no_glob));
    try std.testing.expect((Floating{ .welcome = true, .override = false }).decide(no_glob));
}
