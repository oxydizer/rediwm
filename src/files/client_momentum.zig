//! Explicitly opted-in Files main vertical content viewport. All physics,
//! lease and physical-frame timing are shared AppKit code; all eligibility
//! and applying real scroll displacement belong to Files.
const std = @import("std");
const kinetic = @import("app_kit").touchpad_momentum;
const model = @import("touchpad_viewport.zig");
const clock = @import("platform").clock;
const Client = @import("Client.zig");

pub const State = struct {
    engine: kinetic.Client = .{},
    tracker: model.Tracker = .{},
    pixels: model.Pixels = .{},
    vertical_seen: bool = false,
    vertical_invalid: bool = false,
    first_vertical: f64 = 0,

    pub fn global(self: *State, path: ?[]const u8, name: u32, interface: []const u8, version: u32) void {
        const was = self.engine.enabled();
        self.engine.global(path, name, interface, version);
        if (!was and self.engine.enabled())
            std.log.scoped(.files_touchpad).info("enabled: Files main folder viewport only", .{});
    }

    pub fn globalRemove(self: *State, name: u32) void {
        if (self.engine.marker != null and self.engine.marker.? == name) {
            self.interrupt();
            self.vertical_seen = false;
            self.vertical_invalid = false;
            self.first_vertical = 0;
        }
        self.engine.globalRemove(name);
    }

    pub fn interrupt(self: *State) void {
        self.engine.interrupt();
        // A vertical event may be waiting for Files' frame aggregation.
        // Do not let its later delivery acquire a different viewport.
        if (self.vertical_seen) self.vertical_invalid = true;
        self.pixels.clear();
        _ = self.tracker.observe(null);
    }

    pub fn scope(self: *State, client: *Client) ?kinetic.Scope {
        if (!self.engine.enabled()) return null;
        const app = &client.app;
        const snap = app.snapshot orelse return self.unavailable();
        const pointer = client.pointer orelse return self.unavailable();
        const excluded: model.Exclusions = .{
            .unavailable = !client.inside or !client.focused or !client.configured or !client.running or
                app.closed or app.loading or app.restore_view or app.error_message != null or pointer.getVersion() < 5 or
                @import("ui").anim.reducedMotion(),
            .nonfolder = app.chooser != null or app.conflict_host or app.isRecent() or app.history.archive_len != 0 or
                app.transfer_browse_root != null or app.torrent_browse != null or
                (app.trash_dir != null and std.mem.eql(u8, app.history.current, app.trash_dir.?)) or !std.mem.eql(u8, snap.dir, app.history.current),
            .modifiers = app.ctrl or app.shift or app.alt or app.focus != .file_view,
            .selection = client.left_button_held or app.selection_band != null or app.drag_origin != null or
                app.collapse_on_release != null or app.deselect_on_release != null or app.open_on_release != null or app.text_dragging,
            .drag = client.drag_here or client.drag_offer != null or client.foreign_offer != null or
                client.drag_source != null or client.drop_offer != null or client.drop_receiving != null or
                client.pending_archive_drag != null or app.drag_ready or app.bookmark_press != null or app.folder_dwell.progress != null,
            .menu = app.menu != null or app.dialog != null or @import("app_search_filter_ui.zig").popupOpen(app),
            .preview = app.preview_return_fd != null,
            .scrollbar = app.scroll_drag.active or app.sidebar_scroll_drag.active or app.horizontal_drag.active or
                app.overSidebarDivider(app.mouse_x, app.mouse_y),
            .wheel = app.wheel_glide.active(),
            .layout = app.layout_active or app.sidebar_resize != null or app.column_resize != null,
            .search = app.search_visible or app.recursive_search_active or app.recursive_search_running or app.search_filters.hasAny(),
            .terminal = app.terminal.visible or app.terminal.active or app.terminalHeight() != 0,
        };
        if (excluded.any()) return self.unavailable();
        const tab: usize = if (app.tabs.items.len == 0) 0 else if (app.tab_selected < app.tabs.items.len)
            app.tabs.items[app.tab_selected].id
        else
            return self.unavailable();
        const tbh = client.titlebarHeight();
        // Pointer coordinates and app content coordinates must still belong
        // to the same mapped surface, not a clamped/header-owned pointer.
        if (client.pointer_x != app.mouse_x or client.pointer_y != app.mouse_y + @as(f64, @floatFromInt(tbh)))
            return self.unavailable();
        const view: model.View = .{
            .revision = app.view_revision,
            .snapshot = @intFromPtr(snap),
            .request = snap.request_id,
            .tab = tab,
            .w = app.w,
            .h = app.h,
            .scale = client.scale,
            .titlebar = tbh,
            .left = app.sidebarWidth(),
            .right = app.w - app.scrollbarGutter(),
            .top = app.viewTop(),
            .bottom = app.contentBottom(),
            .max_y = app.maxScroll(),
            .horizontal = app.horizontalOffset(),
            .row_height = app.rowHeight(),
            .columns = app.columns(),
            .list = app.list_view,
        };
        if (!view.admits(app.mouse_x, app.mouse_y, app.scroll_y, excluded)) return self.unavailable();
        return .{ .viewport = @intFromPtr(&app.scroll_y), .generation = self.tracker.observe(view).?, .x = app.mouse_x, .y = app.mouse_y, .offset = @floatFromInt(app.scroll_y) };
    }

    fn unavailable(self: *State) ?kinetic.Scope {
        _ = self.tracker.observe(null);
        return null;
    }

    pub fn axisSource(self: *State, finger: bool) void {
        if (!finger) {
            self.pixels.clear();
            if (self.vertical_seen) self.vertical_invalid = true;
        }
        self.engine.axisSource(finger);
    }

    /// Called only for actual wl_pointer.axis events, never the app's internal
    /// scrolling or thumbnail/worker updates.
    pub fn axis(self: *State, time: u32, horizontal: bool, delta: f64, finger: bool) void {
        if (!self.engine.enabled()) return;
        self.engine.axisTime(time);
        if (delta == 0 or !finger) return;
        if (self.engine.coasting()) self.pixels.clear();
        if (horizontal) {
            self.engine.axis(true, delta, null);
        } else {
            if (!self.vertical_seen) self.first_vertical = delta;
            self.vertical_seen = true;
        }
    }

    /// Files already combines axis deltas at wl_pointer.frame. Observe the
    /// displacement of its normal active content operation after it returns.
    pub fn flushVertical(self: *State, client: *Client, delta: f64) void {
        const observe = self.engine.enabled() and self.vertical_seen;
        const valid = observe and !self.vertical_invalid and delta != 0;
        const before = if (valid) self.scope(client) else null;
        if (delta != 0) client.app.handleScroll(delta);
        if (!observe) return;
        self.vertical_seen = false;
        self.vertical_invalid = false;
        // A zero sum of actual nonzero motions or a revoked pending frame
        // still occupies the physical axis, but cannot launch momentum.
        if (!valid) {
            self.engine.axis(false, self.first_vertical, null);
            return;
        }
        const after = self.scope(client);
        self.engine.axis(false, delta, if (before != null and after != null)
            .{ .before = before.?, .after = after.? }
        else
            null);
    }

    pub fn stop(self: *State, time: u32, horizontal: bool) void {
        self.engine.axisTime(time);
        self.engine.stop(horizontal);
    }

    pub fn frame(self: *State, client: *Client) void {
        defer {
            self.vertical_seen = false;
            self.vertical_invalid = false;
            self.first_vertical = 0;
        }
        if (!self.engine.enabled()) return;
        const was = self.engine.coasting();
        self.engine.frame(clock.monotonicNs(), if (self.engine.hasScope()) self.scope(client) else null);
        if (!was and self.engine.coasting()) self.pixels.clear();
    }

    pub fn step(self: *State, client: *Client) void {
        if (!self.engine.hasScope() and !self.engine.coasting()) return;
        const current = self.scope(client);
        const delta = self.engine.tick(clock.monotonicNs(), current) orelse {
            if (!self.engine.coasting()) self.pixels.clear();
            return;
        };
        const app = &client.app;
        const amount = self.pixels.take(delta, !self.engine.coasting());
        if (amount == 0) return;
        // The lease verified the exact viewport/offset just before the tick.
        // Direct offset update only: not handleScroll, wheel, menu or navigation.
        const moved = model.applyStep(app.scroll_y, app.maxScroll(), amount);
        if (moved.offset != app.scroll_y) {
            app.scroll_y = moved.offset;
            app.invalidate();
        }
        if (moved.clipped) self.interrupt() else if (self.engine.coasting()) self.engine.advance(self.scope(client));
    }

    pub fn timeoutMs(self: *const State) ?i64 {
        return self.engine.timeoutMs(clock.monotonicNs());
    }

    pub fn deinit(self: *State) void {
        self.engine.deinit();
        self.* = .{};
    }
};
