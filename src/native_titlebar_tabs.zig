//! rediwm_titlebar_tabs_v1 in Clint: an application publishes the tabs of its
//! window and the titlebar paints them. The list itself is `published_tabs`,
//! shared with Classic. The compositor never changes what is selected: clicks
//! go back to the application, and the strip changes when it commits.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const ui = @import("ui");
const title_tabs = ui.widgets.title_tabs;
const Published = @import("published_tabs.zig");
const TabGroup = @import("native_tab_group.zig");
const origin = @import("native_repaint_origin.zig");
const Surface = c.struct_surface;
const Resource = wl.Resource;
const alloc = std.heap.c_allocator;
const Tabs = @This();

pub const max_tabs = Published.max_tabs;
pub const Storage = [max_tabs]title_tabs.Tab;

resource: Resource,
/// Null once the surface is gone: the resource may outlive it, inert.
surface: ?*Surface,
tabs: Published = .{},
/// The client handles tear_off and drop_on (set_detachable).
detachable: bool = false,
/// The focused client handles Ctrl+Tab and Ctrl+Shift+Tab.
cycle_shortcut: bool = false,
/// The Always on Top state last sent (version 5), so unchanged sends nothing.
sent_on_top: ?bool = null,
/// What the window's own titlebar shows of its strip.
first: usize = 0,
hover: u64 = 0,
drag: title_tabs.Drag = .{},
drop: ?usize = null,

/// The surface's strip object, also while it has no tabs.
pub fn find(surface: *const Surface) ?*Tabs {
    return @ptrCast(@alignCast(surface.titlebar_tabs));
}

/// The strip of a window that shows one.
pub fn of(surface: *const Surface) ?*Tabs {
    const self = find(surface) orelse return null;
    return if (self.tabs.active()) self else null;
}

/// Tells clients apart within one strip (`title_tabs.Segment.owner`).
pub fn clientKey(self: *const Tabs) u32 {
    return @truncate(@intFromPtr(c.wl_resource_get_client(self.resource)));
}

/// The strip `surface`'s titlebar shows, laid out for `width` logical pixels:
/// its own tabs, or those of its whole tab group.
pub fn strip(self: *Tabs, surface: *Surface, storage: *Storage, width: i32, border_controls: bool, icon_pixels: i32) title_tabs.Strip {
    var result: title_tabs.Strip = .{
        .first = self.first,
        .hover = self.hover,
        .drag = self.drag,
        .drop_index = self.drop,
        .controls = !border_controls,
        .close_only = border_controls,
    };
    const selected = if (TabGroup.of(surface)) |group| group.fill(surface, storage, &result, icon_pixels) else self.tabs.fill(storage, &result);
    const layout = title_tabs.geometry(width, 1, result);
    if (selected < result.first) result.first = selected;
    if (selected >= result.first + layout.count) result.first = selected + 1 -| layout.count;
    self.first = result.first;
    if (result.hasSpinner(layout)) result.spinner_phase = ui.widgets.progress_ring.frame(ui.anim.nowMs());
    return result;
}

pub fn select(self: *Tabs, id: u32) void {
    if (self.tabs.selected != id) c.rediwm_titlebar_tabs_v1_send_select(self.resource, id);
}

pub fn close(self: *Tabs, id: u32) void {
    c.rediwm_titlebar_tabs_v1_send_close(self.resource, id);
}

pub fn newTab(self: *Tabs) void {
    c.rediwm_titlebar_tabs_v1_send_new_tab(self.resource);
}

pub fn move(self: *Tabs, id: u32, index: usize) void {
    c.rediwm_titlebar_tabs_v1_send_move(self.resource, id, @intCast(index));
}

/// Asks the application to select the neighboring tab, wrapping around.
pub fn step(self: *Tabs, forward: bool) void {
    if (self.tabs.neighbor(forward)) |id| c.rediwm_titlebar_tabs_v1_send_select(self.resource, id);
}

/// The leading button was pressed: `rect` is in the frame's coordinates, the
/// client gets it in its surface's, so a menu can open under it.
pub fn activateLeading(self: *Tabs, rect: anytype, client_x: i32, client_y: i32) void {
    c.rediwm_titlebar_tabs_v1_send_leading_activated(
        self.resource,
        @as(i32, @intFromFloat(@round(rect.x))) - client_x,
        @as(i32, @intFromFloat(@round(rect.y))) - client_y,
        @intFromFloat(@round(rect.w)),
        @intFromFloat(@round(rect.h)),
    );
}

/// Where a torn-off tab's window goes: it opens at `x`, `y` (layout
/// coordinates of the pointer), or joins the tab group of window `into`.
pub const Join = struct { into: u64, index: ?usize };
pub const TearOff = struct { client: wl.Client, x: f64, y: f64, join: ?Join, deadline_ms: i64 };
const tear_off_window_ms = 2000;
var tear_off: ?TearOff = null;

/// Asks the client to move `id` into a new window. The event is the same with
/// `join`: the client never learns about the group. False when the client
/// cannot be asked.
pub fn sendTearOff(self: *Tabs, id: u32, x: f64, y: f64, join: ?Join) bool {
    if (!self.detachable or c.wl_resource_get_version(self.resource) < 2 or self.tabs.items.items.len < 2) return false;
    tear_off = .{ .client = c.wl_resource_get_client(self.resource), .x = x, .y = y, .join = join, .deadline_ms = ui.anim.nowMs() + tear_off_window_ms };
    c.rediwm_titlebar_tabs_v1_send_tear_off(self.resource, id, @intFromFloat(@round(x)), @intFromFloat(@round(y)));
    return true;
}

/// Where to open `surface` if it is the window a tear-off asked for (once).
/// One that joins a group waits for a window that can only be the torn-off
/// tab's: no dialog, and exactly one tab.
pub fn takePlacement(surface: *Surface) ?TearOff {
    const pending = tear_off orelse return null;
    if (ui.anim.nowMs() > pending.deadline_ms) {
        tear_off = null;
        return null;
    }
    if (c.wl_resource_get_client(surface.base) != pending.client) return null;
    if (pending.join != null) {
        const self = of(surface) orelse return null;
        if (self.tabs.items.items.len != 1 or surface.owner != null) return null;
    }
    tear_off = null;
    return pending;
}

/// Asks the client to move `id` into `target`, another strip of the same client.
pub fn sendDropOn(self: *Tabs, id: u32, target: *Tabs, index: usize) bool {
    if (!self.detachable or c.wl_resource_get_version(self.resource) < 2) return false;
    if (c.wl_resource_get_client(self.resource) != c.wl_resource_get_client(target.resource)) return false;
    c.rediwm_titlebar_tabs_v1_send_drop_on(self.resource, id, target.resource, @intCast(index));
    return true;
}

/// Sends the window's Always on Top state if it changed since the last send.
pub fn syncAlwaysOnTop(self: *Tabs) void {
    const surface = self.surface orelse return;
    if (c.wl_resource_get_version(self.resource) < 5) return;
    const on_top = c.window_always_on_top(surface);
    if (self.sent_on_top == on_top) return;
    self.sent_on_top = on_top;
    c.rediwm_titlebar_tabs_v1_send_always_on_top(self.resource, @intFromBool(on_top));
}

/// The strip changed: the titlebar that shows it is painted again.
pub fn changed(surface: *const Surface) void {
    if (surface.map_id != 0) origin.emitDetail(surface.server, .unknown, origin.detailBit(.band_visual));
}

/// The window got a strip or lost it, which can decide whether it has a
/// titlebar (`window_rules.borderOnlyChrome`).
fn toggled(surface: *Surface) void {
    if (surface.map_id == 0) return;
    if (@import("native_decoration.zig").outdated(surface)) c.window_reconfigure(surface);
    origin.emit(surface.server, .window_rules_changed);
}

fn addTab(client: wl.Client, resource: Resource, id: u32, title: [*c]const u8, _: [*c]const u8, flags: u32) callconv(.c) void {
    const self = wl.owner(Tabs, resource).?;
    self.tabs.add(alloc, id, std.mem.span(title), flags) catch |err| switch (err) {
        error.InvalidId => c.wl_resource_post_error(resource, c.REDIWM_TITLEBAR_TABS_V1_ERROR_INVALID_ID, "tab ids must not be zero"),
        error.TooManyTabs => c.wl_resource_post_error(resource, c.REDIWM_TITLEBAR_TABS_V1_ERROR_TOO_MANY_TABS, "too many tabs"),
        error.DuplicateId => c.wl_resource_post_error(resource, c.REDIWM_TITLEBAR_TABS_V1_ERROR_DUPLICATE_ID, "duplicate tab id"),
        error.OutOfMemory => c.wl_client_post_no_memory(client),
    };
}

fn setSelected(_: wl.Client, resource: Resource, id: u32) callconv(.c) void {
    wl.owner(Tabs, resource).?.tabs.pending_selected = id;
}

fn setLeading(_: wl.Client, resource: Resource, enabled: u32) callconv(.c) void {
    wl.owner(Tabs, resource).?.tabs.pending_leading = enabled != 0;
}

fn setDetachable(_: wl.Client, resource: Resource, enabled: u32) callconv(.c) void {
    wl.owner(Tabs, resource).?.detachable = enabled != 0;
}

fn setCycle(_: wl.Client, resource: Resource, enabled: u32) callconv(.c) void {
    wl.owner(Tabs, resource).?.cycle_shortcut = enabled != 0;
}

fn setProgress(_: wl.Client, resource: Resource, id: u32, state: u32, percent: i32) callconv(.c) void {
    wl.owner(Tabs, resource).?.tabs.setProgress(id, state, percent);
}

/// The application's menu asked to change Always on Top. Honored only for a
/// window that has the keyboard, which is where its menu is used, so a
/// background client cannot lift itself over other windows. Each request is
/// answered with exactly one event.
fn setAlwaysOnTop(_: wl.Client, resource: Resource, enabled: u32) callconv(.c) void {
    const self = wl.owner(Tabs, resource).?;
    const surface = self.surface orelse return;
    if (surface.map_id == 0 or surface.minimized or surface.server.*.focused_window != surface.map_id) return;
    if (c.window_always_on_top(surface) != (enabled != 0)) return c.window_toggle_always_on_top(surface);
    self.sent_on_top = null;
    self.syncAlwaysOnTop();
}

fn commit(_: wl.Client, resource: Resource) callconv(.c) void {
    const self = wl.owner(Tabs, resource).?;
    const had_tabs = self.tabs.active();
    self.tabs.commit(alloc) catch |err| return switch (err) {
        error.NoSelection => c.wl_resource_post_error(resource, c.REDIWM_TITLEBAR_TABS_V1_ERROR_UNKNOWN_SELECTED, "commit without a selected tab"),
        error.UnknownSelected => c.wl_resource_post_error(resource, c.REDIWM_TITLEBAR_TABS_V1_ERROR_UNKNOWN_SELECTED, "selected tab is not in the strip"),
    };
    const surface = self.surface orelse return;
    // A pressed tab that is gone takes its drag along.
    if (self.drag.pressed() and TabGroup.ownerOf(surface, self.drag.id) == null) self.drag.cancel();
    if (had_tabs != self.tabs.active()) toggled(surface) else changed(surface);
}

const requests: c.struct_rediwm_titlebar_tabs_v1_interface = .{
    .destroy = wl.destroy_request,
    .add_tab = addTab,
    .set_selected = setSelected,
    .set_leading_button = setLeading,
    .set_detachable = setDetachable,
    .commit = commit,
    .set_tab_progress = setProgress,
    .set_cycle_shortcut = setCycle,
    .set_always_on_top = setAlwaysOnTop,
};

fn gone(resource: Resource) callconv(.c) void {
    const self = wl.owner(Tabs, resource).?;
    if (self.surface) |surface| {
        surface.titlebar_tabs = null;
        toggled(surface);
    }
    self.tabs.deinit(alloc);
    alloc.destroy(self);
}

/// The surface is being destroyed.
fn orphan(surface: [*c]Surface) callconv(.c) void {
    const self = find(surface) orelse return;
    self.surface = null;
    surface.*.titlebar_tabs = null;
}

fn getTabs(client: wl.Client, manager: Resource, id: u32, base: Resource) callconv(.c) void {
    const surface = wl.owner(Surface, base).?;
    if (surface.titlebar_tabs != null)
        return c.wl_resource_post_error(manager, c.REDIWM_TITLEBAR_TABS_MANAGER_V1_ERROR_ALREADY_CONSTRUCTED, "surface already has titlebar tabs");
    const self = alloc.create(Tabs) catch return c.wl_client_post_no_memory(client);
    const resource = wl.create_version(client, id, @intCast(c.wl_resource_get_version(manager)), &c.rediwm_titlebar_tabs_v1_interface, &requests, self, gone);
    if (resource == null) return alloc.destroy(self);
    self.* = .{ .resource = resource, .surface = surface };
    surface.titlebar_tabs = self;
    self.syncAlwaysOnTop();
}

const manager_requests: c.struct_rediwm_titlebar_tabs_manager_v1_interface = .{ .destroy = wl.destroy_request, .get_titlebar_tabs = getTabs };

fn bind(client: wl.Client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
    _ = wl.create_version(client, id, version, &c.rediwm_titlebar_tabs_manager_v1_interface, &manager_requests, data, null);
}

const host: c.struct_tab_host = .{
    .front = TabGroup.frontOf,
    .orphan = orphan,
    .unmapped = TabGroup.unmapped,
    .place = TabGroup.place,
    .mapped = TabGroup.mapped,
    .show = TabGroup.show,
    .close = TabGroup.closeWindow,
    .on_top_changed = TabGroup.onTopChanged,
    .committed = TabGroup.committed,
};

pub fn init(server: *c.struct_server) bool {
    server.tab_host = &host;
    return c.wl_global_create(server.display, &c.rediwm_titlebar_tabs_manager_v1_interface, 5, server, bind) != null;
}
