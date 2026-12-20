//! rediwm_titlebar_tabs_v1: an application publishes the tabs of its window and
//! the compositor paints them in the titlebar (`chrome_tabs.zig`, geometry and
//! hit testing in `ui/widgets/title_tabs.zig`). Like the KDE decoration
//! manager, the object belongs to a wl_surface and can precede its shell role.
//! The compositor never changes what is selected: clicks go back to the
//! application as events and the strip changes when it commits.
const std = @import("std");
const wl = @import("wayland").server.wl;
const rediwm = @import("wayland").server.rediwm;
const wlr = @import("wlroots");
const Server = @import("Server.zig");
const Toplevel = @import("Toplevel.zig");
const chrome_tabs = @import("chrome_tabs.zig");
const scene_data = @import("scene_data.zig");
const gpa = @import("main.zig").gpa;

const TitlebarTabs = @This();
const Resource = rediwm.TitlebarTabsV1;
const ManagerResource = rediwm.TitlebarTabsManagerV1;

/// Most tabs a strip holds; the toolkit strip draws at most this many.
pub const max_tabs = @import("ui").tab_strip.max_tabs;
/// Longest title kept, in bytes.
pub const max_title = 256;
pub const flag_modified: u32 = 1;
pub const flag_attention: u32 = 2;
pub const flag_attention_success: u32 = 4;
pub const flag_attention_failure: u32 = 8;

const Item = struct {
    id: u32,
    /// What the strip shows: the title, behind a bullet when modified.
    title: []u8,
    attention: bool,
    attention_kind: @import("ui").widgets.title_tabs.Attention = .none,
    progress: chrome_tabs.Progress = .{},
};

resource: *Resource,
surface: ?*wlr.Surface,
toplevel: ?*Toplevel = null,
link: wl.list.Link = undefined,
surface_destroy: wl.Listener(*wlr.Surface) = .init(handleSurfaceDestroy),
pending: std.ArrayList(Item) = .empty,
pending_selected: ?u32 = null,
pending_leading: bool = false,
items: std.ArrayList(Item) = .empty,
selected: u32 = 0,
leading: bool = false,
/// The client handles tear_off and drop_on (set_detachable).
detachable: bool = false,
/// The focused client handles Ctrl+Tab and Ctrl+Shift+Tab.
cycle_shortcut: bool = false,
/// The Always on Top state last sent (version 5), so unchanged sends nothing.
sent_on_top: ?bool = null,

/// Where the compositor put the pointer when it asked a client to tear a tab
/// off, so the window that follows opens there, and the tab group it joins
/// when the tab was dropped on another client's strip.
pub const TearOff = struct { client: *wl.Client, x: f64, y: f64, join: ?Join = null, deadline_ms: i64 };
/// The window a torn-off tab was dropped on (its id, so a window that has
/// gone is simply not found) and where its new window goes among that
/// window's tab group's members; null for the end.
pub const Join = struct { into: u64, index: ?usize };
/// Where a torn-off tab's window opens (`takePlacement`): at `x`, `y`, or,
/// with `join`, in that tab group, placed at `x`, `y` if it cannot join.
pub const Placement = struct { x: f64, y: f64, join: ?Join = null };
const tear_off_window_ms = 2000;

pub const Manager = struct {
    global: *wl.Global,
    tear_off: ?TearOff = null,
    strips: wl.list.Head(TitlebarTabs, .link) = undefined,

    pub fn init(self: *Manager, server: *Server) !void {
        self.* = .{ .global = try wl.Global.create(server.wl_server, ManagerResource, 6, *Manager, self, bind) };
        self.strips.init();
    }

    pub fn deinit(self: *Manager) void {
        self.global.destroy();
        while (self.strips.first()) |strip| strip.resource.destroy();
    }

    /// Where to open `toplevel` if it is the window a tear-off asked for (once).
    /// A tear-off that joins a tab group waits for a window that can only be
    /// the torn-off tab's: no dialog, and a strip of exactly one tab. Another
    /// window the client opens first (a dialog, a second New Window) leaves
    /// the hint for it.
    pub fn takePlacement(self: *Manager, toplevel: *Toplevel) ?Placement {
        const pending = self.tear_off orelse return null;
        const surface = toplevel.surface() orelse return null;
        if (Toplevel.nowMs() > pending.deadline_ms) {
            self.tear_off = null;
            return null;
        }
        if (surface.resource.getClient() != pending.client) return null;
        if (pending.join != null) {
            const strip = toplevel.titlebar_tabs orelse return null;
            if (strip.items.items.len != 1 or toplevel.parentWindow() != null) return null;
        }
        self.tear_off = null;
        return .{ .x = pending.x, .y = pending.y, .join = pending.join };
    }

    /// Called for each new toplevel: adopts a strip created before the shell role.
    pub fn attach(self: *Manager, toplevel: *Toplevel) void {
        var iterator = self.strips.iterator(.forward);
        while (iterator.next()) |strip| {
            if (strip.surface == toplevel.surface()) {
                strip.toplevel = toplevel;
                toplevel.titlebar_tabs = strip;
                strip.syncAlwaysOnTop();
                return;
            }
        }
    }

    fn bind(client: *wl.Client, self: *Manager, version: u32, id: u32) void {
        const resource = ManagerResource.create(client, version, id) catch {
            client.postNoMemory();
            return;
        };
        resource.setHandler(*Manager, handleRequest, null, self);
    }

    fn handleRequest(manager: *ManagerResource, request: ManagerResource.Request, self: *Manager) void {
        switch (request) {
            .destroy => manager.destroy(),
            .get_titlebar_tabs => |args| {
                const surface = wlr.Surface.fromWlSurface(args.surface);
                var iterator = self.strips.iterator(.forward);
                while (iterator.next()) |existing| {
                    if (existing.surface == surface) {
                        manager.postError(.already_constructed, "surface already has titlebar tabs");
                        return;
                    }
                }
                const strip = gpa.create(TitlebarTabs) catch {
                    manager.getClient().postNoMemory();
                    return;
                };
                const resource = Resource.create(manager.getClient(), manager.getVersion(), args.id) catch {
                    gpa.destroy(strip);
                    manager.getClient().postNoMemory();
                    return;
                };
                strip.* = .{ .resource = resource, .surface = surface };
                self.strips.append(strip);
                surface.events.destroy.add(&strip.surface_destroy);
                resource.setHandler(*TitlebarTabs, handleStripRequest, handleDestroy, strip);
                // Only the exact toplevel surface may receive chrome. Never
                // walk popup parents or subsurface roots here.
                if (wlr.XdgSurface.tryFromWlrSurface(surface)) |xdg| {
                    if (scene_data.xdgSceneTree(xdg)) |tree| {
                        if (scene_data.SceneData.fromNodeOrParents(&tree.node)) |data| {
                            if (data.role == .toplevel and data.role.toplevel.surface() == surface) {
                                strip.toplevel = data.role.toplevel;
                                data.role.toplevel.titlebar_tabs = strip;
                                strip.syncAlwaysOnTop();
                            }
                        }
                    }
                }
            },
        }
    }
};

/// Whether a strip is shown (a committed list with at least one tab).
pub fn active(self: *const TitlebarTabs) bool {
    return self.items.items.len > 0;
}

/// A v6 client can use the normal titlebar icon without a tab strip.
pub fn hasStandaloneMenu(self: *const TitlebarTabs) bool {
    return !self.active() and self.leading and self.resource.getVersion() >= 6;
}

/// Whether the committed strip has a tab with this id.
pub fn has(self: *const TitlebarTabs, id: u64) bool {
    for (self.items.items) |item| {
        if (item.id == id) return true;
    }
    return false;
}

/// The committed tabs into `storage` and `strip`; returns the index of the
/// selected tab (0 when none is).
pub fn fill(self: *const TitlebarTabs, storage: *[max_tabs]chrome_tabs.Tab, strip: *chrome_tabs.Strip) usize {
    var current: usize = 0;
    for (self.items.items, 0..) |item, i| {
        const is_selected = item.id == self.selected;
        storage[i] = .{ .id = item.id, .title = item.title, .active = is_selected, .attention = item.attention, .attention_kind = item.attention_kind, .progress = item.progress };
        if (is_selected) current = i;
    }
    strip.tabs = storage[0..self.items.items.len];
    strip.leading = self.leading;
    return current;
}

/// The committed tabs as one member's part of a tab group's strip, written
/// from `out[0]` on with ids packed with the member's `slot`. Only the shown
/// member's selected tab is active. Stops when `out` is full.
pub fn fillMember(self: *const TitlebarTabs, out: []chrome_tabs.Tab, slot: u32, shown: bool) struct { count: usize, selected: usize } {
    const title_tabs = @import("ui").widgets.title_tabs;
    var selected: usize = 0;
    const count = @min(out.len, self.items.items.len);
    for (self.items.items[0..count], 0..) |item, i| {
        const is_selected = item.id == self.selected;
        out[i] = .{ .id = title_tabs.memberTabId(slot, item.id), .title = item.title, .active = shown and is_selected, .attention = item.attention, .attention_kind = item.attention_kind, .progress = item.progress };
        if (is_selected) selected = i;
    }
    return .{ .count = count, .selected = selected };
}

/// The id of the tab the application has selected.
pub fn selectedId(self: *const TitlebarTabs) u64 {
    return self.selected;
}

/// Tells clients apart within one strip (`title_tabs.Segment.owner`).
pub fn clientKey(self: *const TitlebarTabs) u32 {
    return @truncate(@intFromPtr(self.resource.getClient()));
}

pub fn sendSelect(self: *TitlebarTabs, id: u64) void {
    self.resource.sendSelect(@intCast(id));
}

pub fn sendClose(self: *TitlebarTabs, id: u64) void {
    self.resource.sendClose(@intCast(id));
}

/// Asks the client to move `id` into a new window. `x`, `y` are layout
/// coordinates of the pointer; with `join`, the new window joins that tab
/// group instead (`toplevel/lifecycle.zig`). The event is the same either
/// way: the client never learns about the group. False when the client
/// cannot be asked.
pub fn sendTearOff(self: *TitlebarTabs, manager: *Manager, id: u64, x: f64, y: f64, join: ?Join) bool {
    if (!self.detachable or self.resource.getVersion() < 2 or self.items.items.len < 2) return false;
    manager.tear_off = .{ .client = self.resource.getClient(), .x = x, .y = y, .join = join, .deadline_ms = Toplevel.nowMs() + tear_off_window_ms };
    self.resource.sendTearOff(@intCast(id), @intFromFloat(@round(x)), @intFromFloat(@round(y)));
    return true;
}

/// Asks the client to move `id` into `target`, another strip of the same client.
pub fn sendDropOn(self: *TitlebarTabs, id: u64, target: *TitlebarTabs, index: usize) bool {
    if (!self.detachable or self.resource.getVersion() < 2) return false;
    if (self.resource.getClient() != target.resource.getClient()) return false;
    self.resource.sendDropOn(@intCast(id), target.resource, @intCast(index));
    return true;
}

pub fn sendNewTab(self: *TitlebarTabs) void {
    self.resource.sendNewTab();
}

pub fn sendMove(self: *TitlebarTabs, id: u64, index: usize) void {
    self.resource.sendMove(@intCast(id), @intCast(index));
}

/// `rect` is in the frame's coordinates (the titlebar's top left corner is
/// the origin); the client wants them relative to its surface.
pub fn sendLeadingActivated(self: *TitlebarTabs, x: f32, y: f32, width: f32, height: f32, surface_x: i32, surface_y: i32) void {
    self.resource.sendLeadingActivated(
        @as(i32, @intFromFloat(@round(x))) - surface_x,
        @as(i32, @intFromFloat(@round(y))) - surface_y,
        @intFromFloat(@round(width)),
        @intFromFloat(@round(height)),
    );
}

/// Sends the window's Always on Top state if it changed since the last send.
pub fn syncAlwaysOnTop(self: *TitlebarTabs) void {
    if (self.resource.getVersion() < 5) return;
    const toplevel = self.toplevel orelse return;
    const on_top = @import("window_stacking.zig").alwaysOnTop(toplevel);
    if (self.sent_on_top == on_top) return;
    self.sent_on_top = on_top;
    self.resource.sendAlwaysOnTop(@intFromBool(on_top));
}

/// The application's menu asked to change Always on Top. Honored only for a
/// window that has the keyboard, which is where its menu is used, so a
/// background client cannot lift itself over other windows.
fn requestAlwaysOnTop(self: *TitlebarTabs, enabled: bool) void {
    const toplevel = self.toplevel orelse return;
    const server = toplevel.server;
    if (!toplevel.in_world or toplevel.minimized) return;
    const focused = server.input.seat.keyboard_state.focused_surface orelse return;
    if (Toplevel.fromSurface(server, focused) != toplevel) return;
    const stacking = @import("window_stacking.zig");
    const before = stacking.alwaysOnTop(toplevel);
    stacking.set(toplevel, enabled);
    // A change was published by `set`. Unchanged or refused: answer once with
    // the current state, so each request gets exactly one event.
    if (stacking.alwaysOnTop(toplevel) != before) return;
    self.sent_on_top = null;
    self.syncAlwaysOnTop();
}

/// Asks the application to select the neighboring tab, wrapping around.
pub fn step(self: *TitlebarTabs, forward: bool) void {
    const count = self.items.items.len;
    if (count < 2) return;
    for (self.items.items, 0..) |item, i| {
        if (item.id != self.selected) continue;
        const next = if (forward) (i + 1) % count else (i + count - 1) % count;
        self.resource.sendSelect(self.items.items[next].id);
        return;
    }
}

fn handleStripRequest(resource: *Resource, request: Resource.Request, self: *TitlebarTabs) void {
    switch (request) {
        .destroy => resource.destroy(),
        .add_tab => |args| self.addTab(args.id, std.mem.span(args.title), args.flags),
        .set_selected => |args| self.pending_selected = args.id,
        .set_leading_button => |args| self.pending_leading = args.enabled != 0,
        .set_detachable => |args| self.detachable = args.enabled != 0,
        .set_cycle_shortcut => |args| self.cycle_shortcut = args.enabled != 0,
        .set_always_on_top => |args| self.requestAlwaysOnTop(args.enabled != 0),
        .commit => self.commit(),
        .set_tab_progress => |args| {
            const progress = chrome_tabs.Progress.fromReport(args.state, args.percent) orelse return;
            for (self.pending.items) |*item| {
                if (item.id != args.id) continue;
                item.progress = progress;
                break;
            }
        },
    }
}

fn addTab(self: *TitlebarTabs, id: u32, raw: []const u8, flags: u32) void {
    if (id == 0) {
        self.resource.postError(.invalid_id, "tab ids must not be zero");
        return;
    }
    if (self.pending.items.len >= max_tabs) {
        self.resource.postError(.too_many_tabs, "too many tabs");
        return;
    }
    for (self.pending.items) |item| {
        if (item.id == id) {
            self.resource.postError(.duplicate_id, "duplicate tab id");
            return;
        }
    }
    const title = displayTitle(raw, flags & flag_modified != 0) catch {
        self.resource.getClient().postNoMemory();
        return;
    };
    const attention_kind: @import("ui").widgets.title_tabs.Attention = if (flags & flag_attention_success != 0)
        .success
    else if (flags & flag_attention_failure != 0)
        .failure
    else if (flags & flag_attention != 0)
        .neutral
    else
        .none;
    self.pending.append(gpa, .{ .id = id, .title = title, .attention = flags & flag_attention != 0, .attention_kind = attention_kind }) catch {
        gpa.free(title);
        self.resource.getClient().postNoMemory();
    };
}

/// The text a tab shows: cut to `max_title` bytes on a character boundary,
/// replaced when not valid UTF-8, behind a bullet when modified. A bullet
/// leads so that a long title never pushes it out of the tab.
fn displayTitle(raw: []const u8, modified: bool) std.mem.Allocator.Error![]u8 {
    var end = @min(raw.len, max_title);
    while (end > 0 and end < raw.len and (raw[end] & 0xC0) == 0x80) end -= 1;
    var text = raw[0..end];
    if (!std.unicode.utf8ValidateSlice(text)) text = "?";
    return std.fmt.allocPrint(gpa, "{s}{s}", .{ if (modified) "\u{2022} " else "", text });
}

fn commit(self: *TitlebarTabs) void {
    if (self.pending.items.len > 0) {
        const wanted = self.pending_selected orelse {
            self.resource.postError(.unknown_selected, "commit without a selected tab");
            return;
        };
        var found = false;
        for (self.pending.items) |item| {
            if (item.id == wanted) found = true;
        }
        if (!found) {
            self.resource.postError(.unknown_selected, "selected tab is not in the strip");
            return;
        }
        self.selected = wanted;
    }
    const had_tabs = self.active();
    freeItems(&self.items);
    self.items.deinit(gpa);
    self.items = self.pending;
    self.pending = .empty;
    self.pending_selected = null;
    self.leading = self.pending_leading;
    self.pending_leading = false;
    if (self.toplevel) |toplevel| {
        if (had_tabs != self.active()) toplevel.refreshTheme() else toplevel.syncChrome(false, Toplevel.nowMs()) catch {};
        // A member behind the front shows its tabs in the front's titlebar.
        if (toplevel.tab_group) |group| if (group.front != toplevel) group.front.syncChrome(false, Toplevel.nowMs()) catch {};
    }
}

fn freeItems(list: *std.ArrayList(Item)) void {
    for (list.items) |item| gpa.free(item.title);
    list.clearRetainingCapacity();
}

fn detach(self: *TitlebarTabs) void {
    if (self.toplevel) |toplevel| toplevel.titlebar_tabs = null;
    self.toplevel = null;
}

fn handleSurfaceDestroy(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
    const self: *TitlebarTabs = @fieldParentPtr("surface_destroy", listener);
    self.surface_destroy.link.remove();
    self.surface = null;
    self.detach();
    // The protocol resource may outlive the wl_surface; leave it inert.
}

fn handleDestroy(_: *Resource, self: *TitlebarTabs) void {
    const toplevel = self.toplevel;
    self.detach();
    if (self.surface != null) self.surface_destroy.link.remove();
    self.link.remove();
    freeItems(&self.items);
    self.items.deinit(gpa);
    freeItems(&self.pending);
    self.pending.deinit(gpa);
    gpa.destroy(self);
    if (toplevel) |top| top.refreshTheme();
}
