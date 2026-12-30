//! Opt-in native host for the production Start menu view and search model.
//! The retained widget tree, cursor editing, pin controls, sizing and palette
//! are shared with the default compositor; native only owns the host routing.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const native = @import("c_native");
const groups = @import("native_start_windows.zig");
const band = @import("../start_menu/preview_band_shared.zig");
const preview_card = @import("../start_menu/preview_card_paint.zig");
const preview_geometry = @import("../switcher/preview_geometry.zig");
const i18n = @import("i18n");
const view = @import("../start_menu/menu_view.zig");
const size = @import("../start_menu/size.zig");
const Model = @import("../start_menu/model.zig").Model;
const History = @import("../start_menu/history.zig").History;
const App = @import("../desktop/app.zig").App;
const Box = @import("native.zig").Box;
const placement = @import("native_popup.zig");
const geometry = @import("../popup_geometry.zig");
const Inspection = ui.client_inspection;
const Widget = ui.layout.Widget;
const Scroll = ui.widgets.scroll_container;
const Start = @This();
const a = std.heap.c_allocator;
const icons = @import("../icon_service.zig");

pub const Mode = enum { start, launcher };

const Action = union(enum) { open_app: usize, launch: usize, pin: usize, forget: usize, show: view.View, power, settings, drill_back, drill_focus: usize, drill_float: usize, drill_close: usize, drill_action: usize };

open: bool = false,
mode: Mode = .start,
raster_scale: f32 = 1,
ime_epoch: u64 = 0,
power_available: bool = false,
power_requested: bool = false,
settings_available: bool = false,
settings_requested: bool = false,
icon_service: ?*icons.IconService = null,
model: Model = .init(a),
history: History = .{},
writer: @import("../compositor_state_writes.zig").Writer = .{},
io: ?std.Io = null,
environment: std.process.Environ = .empty,
catalog_ptr: ?*const @import("../start_menu/applications.zig").AppEntry = null,
catalog_len: usize = 0,
view_mode: view.View = .all,
root: ?Widget = null,
arena: std.heap.ArenaAllocator = .init(a),
dispatcher: ui.input.Dispatcher = .{},
indices: []usize = &.{},
pinned_count: usize = 0,
/// Home has no default selection. Keep an owned History-sized desktop ID:
/// a refresh can reorder both results and tiles, or drop the app entirely.
tile_id: [512]u8 = undefined,
tile_len: usize = 0,
box: Box = .{},
/// The tail pointing at the start button; empty when there is none.
tip: Box = .{},
position: @import("config").types.TaskbarPosition = .bottom,
columns: usize = 4,
cursor: usize = 0,
anchor_pos: ?usize = null,
pointer: ?[2]f32 = null,
hover_item: ?usize = null,
pending: ?Action = null,
rebuild: bool = true,
reset_scroll: bool = true,
ensure_selection: bool = true,
active_until: i64 = 0,
caret_shown: bool = true,
launch_token: u64 = 0,
launch_id: [512]u8 = undefined,
launch_id_len: usize = 0,
window_server: ?*anyopaque = null,
window_snapshot: groups.Snapshot = .{},
drill: ?groups.Drill = null,
drill_picks: []const groups.Pick = &.{},
drill_actions: []const view.windows_view.ActionRow = &.{},
window_counts: [][]const u8 = &.{},
tree_generation: u64 = 0,
painted_generation: u64 = 0,
band_hover: ?band.Target = null,
band_press: ?struct { target: band.Target, generation: u64 } = null,
band_capture: bool = false,
painted_preview_box: Box = .{},
painted_preview_revision: ?u64 = null,
painted_preview_count: usize = 0,
painted_previews: [preview_geometry.max_start_visible]PaintedPreview = undefined,

pub fn init(self: *Start, io: std.Io, env: std.process.Environ) void {
    self.io = io;
    self.environment = env;
    self.history.loadFor(io, env);
    self.writer.start(io) catch |err| std.log.warn("native Start state writer unavailable: {t}", .{err});
}

pub fn deinit(self: *Start) void {
    if (self.io) |io| self.writer.finish(io);
    self.dispatcher.reset();
    self.arena.deinit();
    self.window_snapshot.deinit();
    self.model.deinit();
}

fn saveHistory(self: *Start) void {
    if (self.io) |io| self.history.saveFor(io, self.environment, &self.writer);
}

pub fn launchAccepted(self: *Start, token: u64) bool {
    if (token == 0 or token != self.launch_token or self.launch_id_len == 0) return false;
    self.history.remember(self.launch_id[0..self.launch_id_len]);
    self.launch_token = 0;
    self.launch_id_len = 0;
    self.saveHistory();
    if (self.open) {
        self.rebuild = true;
        if (self.tile_len != 0) self.ensure_selection = true;
    }
    return self.open;
}

fn rememberCatalog(self: *Start, app: *const App) void {
    self.catalog_ptr = if (app.catalog.len != 0) &app.catalog[0] else null;
    self.catalog_len = app.catalog.len;
}

pub fn show(self: *Start, app: *App) void {
    self.showMode(app, .start);
}

pub fn showMode(self: *Start, app: *App, mode: Mode) void {
    self.resetBand(true);
    self.painted_preview_count = 0;
    self.window_snapshot.clear();
    self.drill = null;
    self.drill_picks = &.{};
    self.drill_actions = &.{};
    self.painted_generation = 0;
    if (self.window_server) |server| _ = self.window_snapshot.refresh(server) catch {
        self.dismiss();
        return;
    };
    self.model.category = .apps; // Search only the actual app catalog.
    self.settings_requested = false;
    self.model.history = &self.history;
    self.model.setQuery("", app.catalog) catch return;
    self.rememberCatalog(app);
    if (app.catalog.len == 0) app.worker.enqueue(.{ .kind = .catalog, .path = "" });
    self.mode = mode;
    self.tile_len = 0;
    self.indices = &.{};
    self.view_mode = if (self.history.isEmpty()) .all else .home;
    self.ime_epoch +%= 1;
    _ = self.dispatcher.setPreedit("", 0);
    self.dispatcher.caret.place = null;
    self.open = true;
    self.cursor = 0;
    self.anchor_pos = null;
    self.pointer = null;
    self.hover_item = null;
    self.pending = null;
    self.rebuild = true;
    self.reset_scroll = true;
    self.ensure_selection = true;
    self.dispatcher.reset();
    self.dispatcher.caret.noteJump(ui.anim.nowMs());
    self.noteActivity();
}

pub fn dismiss(self: *Start) void {
    self.resetBand(true);
    self.painted_preview_count = 0;
    if (self.open) self.ime_epoch +%= 1;
    _ = self.dispatcher.setPreedit("", 0);
    self.dispatcher.caret.place = null;
    self.open = false;
    self.box = .{};
    self.tip = .{};
    self.drill = null;
    self.drill_picks = &.{};
    self.drill_actions = &.{};
    self.window_counts = &.{};
    self.window_snapshot.clear();
    self.painted_generation = 0;
    self.pointer = null;
    self.pending = null;
    self.dispatcher.reset();
    self.rebuild = true;
}

pub fn sync(self: *Start, app: *App) bool {
    if (!self.open) return false;
    const ptr = if (app.catalog.len != 0) &app.catalog[0] else null;
    if (self.catalog_len == app.catalog.len and self.catalog_ptr == ptr) return self.rebuild;
    self.model.update(app.catalog, true) catch return false;
    self.indices = &.{};
    self.rememberCatalog(app);
    self.rebuild = true;
    self.ensure_selection = true;
    return true;
}

/// Called by the existing shell window-revision publication, not a timer.
pub fn syncWindows(self: *Start, server: *anyopaque, revision: u64) bool {
    self.window_server = server;
    if (!self.open or self.window_snapshot.revision == revision) return false;
    if (self.window_snapshot.refresh(server) catch {
        self.dismiss();
        return true;
    }) {
        self.rebuild = true;
        self.ensure_selection = true;
        return true;
    }
    return false;
}

/// A row must belong to the current painted tree and snapshot. A change
/// that arrives between paint and release refreshes, not activates/spawns.
fn actionCurrent(self: *Start, keyboard: bool) bool {
    const server = self.window_server orelse return false;
    if (self.window_snapshot.refresh(server) catch {
        self.dismiss();
        return false;
    }) {
        self.rebuild = true;
        self.ensure_selection = true;
        return false;
    }
    return native.desktop_launcher_action_allowed(server, keyboard) and !self.rebuild and self.painted_generation == self.tree_generation;
}

fn searching(self: *const Start) bool {
    return self.model.query.items.len != 0;
}

fn showingHome(self: *const Start) bool {
    return self.view_mode == .home and !self.searching();
}

fn pairedRows(self: *const Start) bool {
    return self.mode == .launcher and !self.searching() and !self.showingHome();
}

fn noteActivity(self: *Start) void {
    // Give shared hover animations time to settle, without an idle frame loop.
    self.active_until = ui.anim.nowMs() + 180;
}

pub fn tick(self: *Start, delay: *c_int) bool {
    if (!self.open or self.root == null) return false;
    const now = ui.anim.nowMs();
    const caret = &self.dispatcher.caret;
    const shown = caret.visible(now);
    var changed = self.caret_shown != shown;
    self.caret_shown = shown;
    if (now < self.active_until or caret.moving(now)) {
        changed = true;
        nextDelay(delay, 16);
    } else if (caret.animating(now)) {
        const half: i64 = @max(1, @as(i64, @intCast(ui.input.caret_config.blink_ms / 2)));
        const elapsed = @max(0, now - caret.last_edit_ms);
        nextDelay(delay, @intCast(half - @mod(elapsed, half)));
    }
    return changed;
}

fn nextDelay(delay: *c_int, value: c_int) void {
    delay.* = if (delay.* == 0) value else @min(delay.*, value);
}

pub fn layout(self: *Start, work: Box, anchor: Box, output: Box) void {
    if (!self.open or work.width <= 0 or work.height <= 0) {
        if (self.open and self.mode == .launcher) self.dismiss() else self.box = .{};
        return;
    }
    self.tip = .{};
    const next: Box = if (self.mode == .launcher) blk: {
        const wanted = size.launcherWanted(ui.theme.global);
        const rect = @import("../start_menu/launcher_geometry.zig").centered(
            .{ .x = work.x, .y = work.y, .width = work.width, .height = work.height },
            .{ .x = output.x, .y = output.y, .width = output.width, .height = output.height },
            wanted.width,
            wanted.height,
        );
        break :blk .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height };
    } else blk: {
        const wanted = size.wanted(ui.theme.global, @floatFromInt(output.width), @floatFromInt(output.height));
        const side = self.position.vertical();
        const room: f32 = @floatFromInt(if (side) work.width - 2 * placement.gap else output.width - 40);
        const width = @min(work.width, @as(i32, @intFromFloat(@max(@as(f32, if (side) 1 else 320), @min(wanted.width, room)))));
        const height = @min(work.height, @as(i32, @intFromFloat(@max(@as(f32, if (side) 1 else 240), @min(wanted.height, @as(f32, @floatFromInt(output.height)) * 0.85)))));
        if (geometry.sideTaskbarPopup(work, self.position, anchor.y + @divTrunc(anchor.height, 2), width, height, placement.gap)) |box| break :blk box;
        // Above or below its tail, which has a picture of its own.
        const y = geometry.taskbarPopupY(work, self.position, height + geometry.start_tail, placement.gap);
        const left = ui.theme.global.start_menu_left_pad + @as(f32, @floatFromInt(anchor.x - output.x - @import("metrics.zig").startButtonLeft()));
        const box: Box = .{
            .x = output.x + @as(i32, @intFromFloat(std.math.clamp(left, 0, @as(f32, @floatFromInt(@max(0, output.width - width)))))),
            .y = if (self.position == .top) y + geometry.start_tail else y,
            .width = width,
            .height = height,
        };
        self.tip = geometry.startTail(box, anchor.x, anchor.width, ui.theme.global.start_menu_radius, self.position == .top);
        break :blk box;
    };
    if (next.width <= 0 or next.height <= 0) {
        self.dismiss();
        return;
    }
    const width = next.width;
    const height = next.height;
    const changed_size = self.box.width != width or self.box.height != height;
    if (!std.meta.eql(self.box, next)) self.resetBand(false);
    self.box = next;
    if (!changed_size and !self.rebuild and self.root != null) return;
    self.buildTree() catch |err| {
        std.log.warn("build native Start view: {t}", .{err});
        self.dismiss();
    };
}

fn callbackOwner(ctx: ?*anyopaque) *Start {
    return @ptrCast(@alignCast(ctx.?));
}
fn openClick(ctx: ?*anyopaque, index: usize) void {
    callbackOwner(ctx).pending = .{ .open_app = index };
}
fn launchClick(ctx: ?*anyopaque, index: usize) void {
    callbackOwner(ctx).pending = .{ .launch = index };
}
fn pinClick(ctx: ?*anyopaque, index: usize) void {
    callbackOwner(ctx).pending = .{ .pin = index };
}
fn forgetClick(ctx: ?*anyopaque, index: usize) void {
    callbackOwner(ctx).pending = .{ .forget = index };
}
fn homeClick(ctx: ?*anyopaque, _: usize) void {
    callbackOwner(ctx).pending = .{ .show = .home };
}
fn allClick(ctx: ?*anyopaque, _: usize) void {
    callbackOwner(ctx).pending = .{ .show = .all };
}
fn powerClick(ctx: ?*anyopaque, _: usize) void {
    const self = callbackOwner(ctx);
    if (self.power_available) self.pending = .power;
}
fn settingsClick(ctx: ?*anyopaque, _: usize) void {
    const self = callbackOwner(ctx);
    if (self.settings_available) self.pending = .settings;
}
fn queryChanged(_: ?*anyopaque, _: usize, _: []const u8) void {
    // The dispatcher still owns its tree while this callback runs. Sync the
    // model and rebuild only after dispatch returns.
}
fn callbacks(self: *Start) view.Callbacks {
    return .{
        .owner = self,
        .open_tile = openClick,
        .launch_tile = launchClick,
        .open_row = openClick,
        .toggle_pin = pinClick,
        .forget = forgetClick,
        .show_home = homeClick,
        .show_all = allClick,
        .settings = settingsClick,
        .power = powerClick,
        .query_changed = queryChanged,
    };
}

fn drillIndex(self: *const Start) ?usize {
    const drill = &(self.drill orelse return null);
    for (self.model.results, 0..) |result, index| {
        if (result.app_entry != null and std.mem.eql(u8, result.id, drill.desktopId())) return index;
    }
    return null;
}

fn drillChanged(self: *Start) void {
    self.resetBand(false);
    // Retire a composed search edit when replacing its widget with a drill.
    self.ime_epoch +%= 1;
    _ = self.dispatcher.setPreedit("", 0);
    self.rebuild = true;
    self.reset_scroll = true;
    self.ensure_selection = true;
    self.hover_item = null;
}

fn endDrill(self: *Start) void {
    if (self.drill == null) return;
    self.drill = null;
    self.drill_picks = &.{};
    self.drill_actions = &.{};
    self.drillChanged();
}

/// Return true when any running window belongs to the result, even if its
/// identity cannot fit the bounded drill. Never launch as a fallback.
fn beginDrill(self: *Start, index: usize) bool {
    const result = self.model.results[index];
    const entry = result.app_entry orelse return false;
    for (self.window_snapshot.rows) |row| {
        if (!row.matches(entry)) continue;
        self.drill = groups.Drill.init(result.id, row.id) orelse return true;
        self.drillChanged();
        // As in Classic it opens at the top: a card can be taller than the list.
        self.ensure_selection = false;
        return true;
    }
    return false;
}

fn openResult(self: *Start, app: *App, index: usize, keyboard: bool) void {
    if (index >= self.model.results.len or !self.actionCurrent(keyboard)) return;
    if (!self.beginDrill(index)) self.launch(app, index);
}

fn drillBackClick(ctx: ?*anyopaque, _: usize) void {
    callbackOwner(ctx).pending = .drill_back;
}
fn drillFocusClick(ctx: ?*anyopaque, index: usize) void {
    callbackOwner(ctx).pending = .{ .drill_focus = index };
}
fn drillActionClick(ctx: ?*anyopaque, index: usize) void {
    callbackOwner(ctx).pending = .{ .drill_action = index };
}
fn drillFloatClick(ctx: ?*anyopaque, index: usize) void {
    callbackOwner(ctx).pending = .{ .drill_float = index };
}
fn drillCloseClick(ctx: ?*anyopaque, index: usize) void {
    callbackOwner(ctx).pending = .{ .drill_close = index };
}

const drill_model = @import("../start_menu/drill_model.zig");

fn drillPosition(self: *const Start) usize {
    const drill = self.drill orelse return 0;
    return drill.position(self.drill_picks, self.drill_actions);
}

/// The workspace in view, while they are numbered.
fn hereWorkspace(self: *const Start) ?u32 {
    var state: native.struct_desktop_workspace_state = .{};
    native.desktop_workspace_state(self.window_server orelse return null, &state);
    return if (state.enabled) state.current else null;
}

fn drillSpec(self: *Start, mem: std.mem.Allocator) !?view.windows_view.Spec {
    const index = self.drillIndex() orelse {
        self.endDrill();
        return null;
    };
    const result = self.model.results[index];
    const entry = result.app_entry.?;
    const count = self.window_snapshot.countFor(entry);
    if (count == 0) {
        self.endDrill();
        return null;
    }
    const picks = try mem.alloc(groups.Pick, count);
    const windows = try mem.alloc(view.windows_view.Window, count);
    var used: usize = 0;
    const here = self.hereWorkspace();
    var elsewhere = false;
    var split: ?bool = null; // Of the window in use, or else the first.
    for (self.window_snapshot.rows) |row| {
        if (!row.matches(entry) or self.drill.?.isClosing(row.id)) continue;
        const mask = if (self.window_server) |server| if (self.window_snapshot.revision) |revision|
            native.desktop_launcher_band_mask(server, row.id, row.app_id.ptr, row.app_id.len, revision)
        else
            0 else 0;
        picks[used] = .{ .id = row.id, .app_id = try mem.dupe(u8, row.app_id), .band_mask = mask };
        var detail: [96]u8 = undefined;
        windows[used] = .{
            .id = row.id,
            .title = try mem.dupe(u8, if (row.title.len != 0) row.title else result.name),
            .detail = try mem.dupe(u8, view.windows_view.detail(&detail, row.workspace, if (row.tiling) row.floats else null, row.minimized, row.active)),
            .focused = row.active,
            .floating = if (row.can_float) row.floats else null,
        };
        if (here) |number| if (row.workspace) |own| if (own != number) {
            elsewhere = true;
        };
        if (split == null or row.active) split = row.can_split;
        used += 1;
    }
    if (used == 0) {
        self.endDrill();
        return null;
    }
    self.drill_picks = picks[0..used];
    const actions = try view.windows_view.actionRows(mem, if (elsewhere) here else null, split orelse false);
    self.drill_actions = actions;
    const position = self.drill.?.reconcile(self.drill_picks, actions);
    return .{
        .app_index = index,
        .app_name = result.name,
        .windows = windows[0..used],
        .actions = actions,
        .selected = position,
        .preview_columns = if (self.mode == .launcher) 2 else 1,
        .preview_band = .{ .owner = self, .paint = paintBand },
        .callbacks = .{
            .back = drillBackClick,
            .focus = drillFocusClick,
            .toggle_float = drillFloatClick,
            .close = drillCloseClick,
            .action = drillActionClick,
        },
    };
}

fn focusDrill(self: *Start, index: usize, keyboard: bool) void {
    if (!self.actionCurrent(keyboard) or index >= self.drill_picks.len) return;
    const server = self.window_server orelse return;
    const result_index = self.drillIndex() orelse return;
    const entry = self.model.results[result_index].app_entry orelse return;
    const pick = self.drill_picks[index];
    const found = for (self.window_snapshot.rows) |row| {
        if (row.id == pick.id and std.mem.eql(u8, row.app_id, pick.app_id) and row.matches(entry)) break true;
    } else false;
    if (!found) return;
    const revision = self.window_snapshot.revision orelse return;
    // The workspace/focus path can synchronously republish the scene.
    // Copy the exact raw identity before dismissing any UI model storage.
    var raw: [1024]u8 = undefined;
    if (pick.app_id.len > raw.len) return;
    @memcpy(raw[0..pick.app_id.len], pick.app_id);
    self.dismiss();
    _ = native.desktop_launcher_activate(server, pick.id, &raw, pick.app_id.len, revision, keyboard);
}

fn command(self: *Start, index: usize, revision: u64, keyboard: bool, what: native.enum_desktop_launcher_command) bool {
    const server = self.window_server orelse return false;
    const pick = self.drill_picks[index];
    return native.desktop_launcher_command(server, pick.id, pick.app_id.ptr, pick.app_id.len, revision, keyboard, what);
}

/// The menu stays open and shows what came of it.
fn commandOne(self: *Start, index: usize, keyboard: bool, what: native.enum_desktop_launcher_command) void {
    if (!self.actionCurrent(keyboard) or self.drill == null or index >= self.drill_picks.len) return;
    if (!self.command(index, self.window_snapshot.revision orelse return, keyboard, what)) return;
    // Closing: the list goes on without it, also while its client asks.
    if (what == native.LAUNCHER_CLOSE) self.drill.?.markClosing(self.drill_picks[index].id);
    self.commanded();
}

fn commandAll(self: *Start, keyboard: bool, what: native.enum_desktop_launcher_command) void {
    if (!self.actionCurrent(keyboard) or self.drill == null) return;
    const server = self.window_server orelse return;
    var revision = self.window_snapshot.revision orelse return;
    for (0..self.drill_picks.len) |index| {
        _ = self.command(index, revision, keyboard, what);
        // Each can change the list. The others are still found by their own
        // identity.
        if (native.desktop_launcher_windows(server, null, 0, &revision) == std.math.maxInt(usize)) break;
    }
    self.commanded();
}

/// Whether it floats is no part of the list's revision.
fn commanded(self: *Start) void {
    self.window_snapshot.revision = null;
    if (self.window_server) |server| _ = self.window_snapshot.refresh(server) catch return self.dismiss();
    self.rebuild = true;
}

fn runDrillAction(self: *Start, app: *App, index: usize, keyboard: bool) void {
    if (index >= self.drill_actions.len) return;
    switch (self.drill_actions[index].action) {
        .new_window => self.newDrillWindow(app, keyboard),
        .move_here => self.commandAll(keyboard, native.LAUNCHER_MOVE_HERE),
        .toggle_split => {
            const target = for (self.drill_picks, 0..) |pick, at| {
                if (self.isActive(pick.id)) break at;
            } else 0;
            self.commandOne(target, keyboard, native.LAUNCHER_TOGGLE_SPLIT);
        },
        .close_all => {
            self.commandAll(keyboard, native.LAUNCHER_CLOSE);
            self.endDrill();
        },
    }
}

fn isActive(self: *const Start, id: u64) bool {
    for (self.window_snapshot.rows) |row| if (row.id == id) return row.active;
    return false;
}

fn newDrillWindow(self: *Start, app: *App, keyboard: bool) void {
    if (!self.actionCurrent(keyboard)) return;
    const index = self.drillIndex() orelse return;
    self.launch(app, index);
}

fn drillKey(self: *Start, app: *App, sym: u32) bool {
    if (self.drill == null) return false;
    switch (sym) {
        c.XKB_KEY_Escape, c.XKB_KEY_Left => self.endDrill(),
        c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down, c.XKB_KEY_Home, c.XKB_KEY_End => {
            const direction: drill_model.Direction = switch (sym) {
                c.XKB_KEY_Up => .previous,
                c.XKB_KEY_Down => .next,
                c.XKB_KEY_Page_Up, c.XKB_KEY_Home => .first,
                else => .last,
            };
            if (self.drill.?.navigate(direction, self.drill_picks, self.drill_actions)) {
                self.rebuild = true;
                self.ensure_selection = true;
            }
        },
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => {
            switch (self.drill.?.activation(self.drill_picks, self.drill_actions) orelse return true) {
                .focus => |index| self.focusDrill(index, true),
                .action => |index| self.runDrillAction(app, index, true),
            }
        },
        else => return false,
    }
    return true;
}

fn itemFor(self: *Start, index: usize) view.Item {
    const item = self.model.results[index];
    const count = if (item.app_entry) |entry| self.window_snapshot.countFor(entry) else 0;
    const label = if (count == 0) "" else std.fmt.allocPrint(self.arena.allocator(), "{d}", .{count}) catch "";
    self.window_counts[index] = label;
    return .{
        .index = index,
        .desktop_id = item.id,
        .name = item.name,
        .detail = item.description,
        .pinned = self.history.pinned(item.id),
        .pinnable = item.app_entry != null,
        .window_count_label = label,
    };
}

fn buildTree(self: *Start) !void {
    self.resetBand(false);
    self.painted_preview_count = 0;
    const old_scroll: f32 = if (self.reset_scroll) 0 else if (self.resultsWidget()) |list| Scroll.restingOffset(list) else 0;
    self.dispatcher.reset();
    self.root = null;
    self.indices = &.{};
    self.pinned_count = 0;
    self.drill_picks = &.{};
    self.drill_actions = &.{};
    self.window_counts = &.{};
    self.hover_item = null;
    _ = self.arena.reset(.retain_capacity);
    const mem = self.arena.allocator();
    const width: f32 = @floatFromInt(self.box.width);
    const height: f32 = @floatFromInt(self.box.height);
    self.columns = view.columnsFor(width, self.mode == .launcher);
    var spec: view.Spec = .{
        .width = width,
        .columns = self.columns,
        .view = self.view_mode,
        .query = self.model.query.items,
        .cursor = self.cursor,
        .anchor = self.anchor_pos,
        .settings_available = self.settings_available,
        .power_available = self.power_available,
        .tab_hint = self.mode == .launcher,
        .two_column_rows = self.pairedRows(),
        .callbacks = self.callbacks(),
    };
    const results = self.model.results;
    self.window_counts = try mem.alloc([]const u8, results.len);
    @memset(self.window_counts, "");
    spec.windows = try self.drillSpec(mem);
    const indices = try mem.alloc(usize, results.len);
    if (spec.windows != null) {
        // Drill rows have their own stable map-id selection.
        self.tile_len = 0;
    } else if (self.showingHome()) {
        const pins = self.history.resolve(results, true, indices);
        const recents = self.history.resolve(results, false, indices[pins..][0..@min(self.columns * @as(usize, if (self.mode == .launcher) 2 else 3), results.len - pins)]);
        self.indices = indices[0 .. pins + recents];
        const items = try mem.alloc(view.Item, self.indices.len);
        for (self.indices, items) |index, *item| item.* = self.itemFor(index);
        spec.pinned = items[0..pins];
        spec.recent = items[pins..];
        self.pinned_count = pins;
        spec.selected_tile = self.selectedTile();
        if (spec.selected_tile == null) self.tile_len = 0;
    } else {
        var count: usize = 0;
        for (results, 0..) |result, index| {
            if (result.app_entry == null) continue;
            indices[count] = index;
            count += 1;
        }
        self.indices = indices[0..count];
        const items = try mem.alloc(view.Item, count);
        for (self.indices, items) |index, *item| item.* = self.itemFor(index);
        spec.rows = items;
        if (count != 0) {
            if (std.mem.indexOfScalar(usize, self.indices, self.model.selected_index) == null)
                self.model.selected_index = self.indices[0];
            spec.selected_row = std.mem.indexOfScalar(usize, self.indices, self.model.selected_index);
        }
    }
    self.root = try view.build(mem, spec, @import("../start_menu/panel.zig").menuPalette());
    const root = &self.root.?;
    root.width = .{ .fixed = width };
    root.height = .{ .fixed = height };
    root.linkParents();
    ui.measure.measureAtScale(root, width, height, self.raster_scale);
    ui.arrange.arrange(root, 0, 0, width, height);
    self.dispatcher.tree = root;
    self.dispatcher.focused = findNamed(root, "search_input");
    if (self.resultsWidget()) |viewport| {
        Scroll.scrollBy(viewport, old_scroll);
        if (self.ensure_selection) {
            if (spec.windows) |windows| {
                if (windows.selected) |selected| {
                    var cards: view.windows_view.CardIterator = .{ .lines = viewport.children };
                    while (cards.next()) |card| {
                        if (view.windows_view.cardIndex(card) != selected) continue;
                        const parent = card.parent orelse card;
                        Scroll.ensureVisibleChild(viewport, if (parent == viewport) card else parent);
                        break;
                    }
                }
            } else if (self.showingHome()) {
                if (spec.selected_tile) |pos| {
                    if (findItem(root, self.indices[pos])) |item| Scroll.ensureVisibleChild(viewport, item.parent orelse item);
                }
            } else if (findItem(root, self.model.selected_index)) |item| {
                Scroll.ensureVisibleChild(viewport, if (self.pairedRows()) item.parent orelse item else item);
            }
        }
    }
    if (self.pointer) |point| {
        self.dispatcher.pointerMotion(root, point[0], point[1]);
        self.updateHover(root);
    }
    self.rebuild = false;
    self.reset_scroll = false;
    self.ensure_selection = false;
    self.tree_generation +%= 1;
}

fn findNamed(root: *Widget, name: []const u8) ?*Widget {
    if (std.mem.eql(u8, root.name orelse "", name)) return root;
    for (root.children) |*child| if (findNamed(child, name)) |found| return found;
    return null;
}

fn findItem(root: *Widget, index: usize) ?*Widget {
    if (root.kind == .row and root.kind.row.id == index and view.itemOf(root) == root) return root;
    for (root.children) |*child| if (findItem(child, index)) |found| return found;
    return null;
}

fn resultsWidget(self: *Start) ?*Widget {
    const root = if (self.root) |*root| root else return null;
    return findNamed(root, "results");
}

fn syncQuery(self: *Start, app: *const App) void {
    const root = if (self.root) |*root| root else return;
    const field = findNamed(root, "search_input") orelse return;
    const input = field.kind.text_input;
    self.cursor = input.cursor_pos;
    self.anchor_pos = input.selection_anchor;
    if (std.mem.eql(u8, self.model.query.items, input.value)) return;
    self.endDrill();
    self.tile_len = 0;
    self.indices = &.{};
    self.model.setQuery(input.value, app.catalog) catch {
        self.dismiss();
        return;
    };
    self.rebuild = true;
    self.reset_scroll = true;
    self.ensure_selection = true;
}

/// Borrow pixels only within paint. The shared cache can evict them on the
/// next event-loop completion, so no pointer is retained in our tree.
fn prepareIcons(self: *Start, viewport: *const Widget, node: *Widget, clear: bool) void {
    const name = node.name orelse "";
    const is_row = node.kind == .row and std.mem.eql(u8, name, "app_row");
    const is_tile = node.kind == .row and std.mem.eql(u8, name, "app_tile");
    if (is_row or is_tile) {
        const image = &node.children[if (is_row) 0 else 1];
        const data = &image.kind.image;
        data.pixels = null;
        data.width = 0;
        data.height = 0;
        if (!clear and node.computed_y + node.computed_height > viewport.computed_y and
            node.computed_y < viewport.computed_y + viewport.computed_height and
            node.kind.row.id < self.model.results.len)
        {
            if (self.icon_service) |service| if (self.model.results[node.kind.row.id].icon) |icon| {
                const logical = if (is_row) view.row_icon else view.tile_icon;
                switch (service.request(icon, @intFromFloat(@max(1, @round(logical * self.raster_scale))))) {
                    .ready => |entry| {
                        data.pixels = entry.pixels;
                        data.width = entry.size;
                        data.height = entry.size;
                    },
                    else => {},
                }
            };
        }
        image.markPaintDirty();
        return;
    }
    for (node.children) |*child| self.prepareIcons(viewport, child, clear);
}

pub fn paint(self: *Start, ptr: [*c]u32) bool {
    return self.paintAtScale(ptr, self.box.width, self.box.height, 1);
}

/// The scene owns a physical-pixel image and a separate logical destination.
/// Rebuild the measured tree once when its raster density changes, keeping
/// the existing logical menu box, selection, scroll and pointer coordinates.
pub fn paintAtScale(self: *Start, ptr: [*c]u32, width: i32, height: i32, scale: f32) bool {
    if (ptr == null or width <= 0 or height <= 0 or scale <= 0 or !std.math.isFinite(scale)) return false;
    const count = std.math.mul(usize, @intCast(width), @intCast(height)) catch return false;
    const pixels = ptr[0..count];
    @memset(pixels, 0);
    if (self.raster_scale != scale) {
        self.raster_scale = scale;
        self.buildTree() catch {
            self.dismiss();
            return true;
        };
    }
    const root = if (self.root) |*root| root else return false;
    const viewport = self.resultsWidget();
    if (viewport) |list| self.prepareIcons(list, list, false);
    defer if (viewport) |list| self.prepareIcons(list, list, true);
    var renderer = ui.paint.Renderer.init(pixels, width, height, scale);
    renderer.palette = @import("../start_menu/panel.zig").menuPalette();
    renderer.animate_text_caret = true;
    const old = ui.input.active_dispatcher;
    ui.input.active_dispatcher = &self.dispatcher;
    defer ui.input.active_dispatcher = old;
    self.updateBandHover();
    ui.paint.paintTree(root, &renderer);
    self.painted_generation = self.tree_generation;
    self.collectPaintedPreviews();
    self.clearCardControls(&renderer);
    return true;
}

pub fn paintTip(self: *const Start, ptr: [*c]u32, width: i32, height: i32, scale: f32) bool {
    if (ptr == null or width <= 0 or height <= 0) return false;
    const palette = @import("../start_menu/panel.zig").menuPalette();
    const tail: f32 = @floatFromInt(geometry.start_tail);
    @import("../popup_background.zig").paintTail(ptr[0 .. @as(usize, @intCast(width)) * @as(usize, @intCast(height))], width, height, scale, tail + 1, tail, tail + 1, palette.start_menu_bg, palette.start_menu_border, self.position == .top);
    return true;
}

const PaintedPreview = struct {
    pick: usize,
    card: native.struct_desktop_preview_card,
};

fn widgetRect(widget: *const Widget, inset: i32) ?preview_geometry.Rect {
    return preview_geometry.inwardRect(widget.computed_x, widget.computed_y, widget.computed_width, widget.computed_height, inset);
}

/// The picture has the whole card inside its rim, as in Classic. The caption and
/// the buttons lie on it (`paintCards`).
fn previewSlot(row: *const Widget) ?preview_geometry.Rect {
    return widgetRect(row, band.width);
}

/// `paintCards` draws them above the picture. Their ground is translucent, so
/// they must not be beneath it as well where the picture does not reach.
fn clearCardControls(self: *Start, renderer: *ui.paint.Renderer) void {
    if (self.painted_preview_count == 0) return;
    const list = self.resultsWidget() orelse return;
    var cards: view.windows_view.CardIterator = .{ .lines = list.children };
    while (cards.next()) |row| {
        const index = view.windows_view.cardIndex(row) orelse continue;
        const controls = findNamed(row, "preview_controls") orelse continue;
        for (self.painted_previews[0..self.painted_preview_count]) |painted| if (painted.pick == index) {
            renderer.clip = clipTo(painted.card);
            renderer.fillRect(controls.computed_x, controls.computed_y, controls.computed_width, controls.computed_height, .{ .color = preview_card.backing });
        };
    }
    renderer.clip = null;
}

fn clipTo(card: native.struct_desktop_preview_card) @typeInfo(@FieldType(ui.paint.Renderer, "clip")).optional.child {
    const shown = card.shown;
    return .{ .x = @floatFromInt(shown.x), .y = @floatFromInt(shown.y), .w = @floatFromInt(shown.width), .h = @floatFromInt(shown.height) };
}

/// Classic's captions and buttons for the cards with a picture, in a raster as
/// large as the menu. False when there are none.
pub fn paintCards(self: *Start, ptr: [*c]u32, width: i32, height: i32, scale: f32) bool {
    if (self.painted_preview_count == 0 or ptr == null or width <= 0 or height <= 0 or scale <= 0 or !std.math.isFinite(scale)) return false;
    const pixels = ptr[0 .. std.math.mul(usize, @intCast(width), @intCast(height)) catch return false];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, width, height, scale);
    renderer.palette = @import("../start_menu/panel.zig").menuPalette();
    const list = self.resultsWidget() orelse return false;
    var cards: view.windows_view.CardIterator = .{ .lines = list.children };
    while (cards.next()) |row| {
        const index = view.windows_view.cardIndex(row) orelse continue;
        for (self.painted_previews[0..self.painted_preview_count]) |painted| {
            if (painted.pick != index) continue;
            const card = painted.card;
            renderer.clip = clipTo(card);
            preview_card.paintAt(&renderer, row, card, @floatFromInt(card.x), @floatFromInt(card.y), self.dispatcher.focused);
        }
    }
    return true;
}

// Record exact logical slots only after the backing panel has actually
// painted. Scroll can move current widgets before that raster is replaced;
// the scene consumes this immutable painted geometry, not speculative layout.
fn collectPaintedPreviews(self: *Start) void {
    self.painted_preview_count = 0;
    self.painted_preview_box = self.box;
    self.painted_preview_revision = self.window_snapshot.revision;
    if (!self.open or self.drill == null) return;
    const list = self.resultsWidget() orelse return;
    var viewport = widgetRect(list, 0) orelse return;
    if (Scroll.geometry(list)) |bar| {
        const right = @floor(bar.track.x);
        if (!std.math.isFinite(right) or right <= @as(f32, @floatFromInt(viewport.x))) return;
        if (right < @as(f32, @floatFromInt(@as(i64, viewport.x) + viewport.width))) {
            viewport.width = @as(i32, @intFromFloat(right)) - viewport.x;
        }
    }
    var cards: view.windows_view.CardIterator = .{ .lines = list.children };
    while (cards.next()) |row| {
        if (self.painted_preview_count == self.painted_previews.len) break;
        const index = view.windows_view.cardIndex(row) orelse continue;
        if (index >= self.drill_picks.len) continue;
        const region = previewSlot(row) orelse continue;
        const shown = preview_geometry.intersection(region, viewport) orelse continue;
        const id = self.drill_picks[index].id;
        if (id == 0) continue;
        for (self.painted_previews[0..self.painted_preview_count]) |previous| {
            const p = previous.card;
            if (p.id == id or preview_geometry.intersection(region, .{ .x = p.x, .y = p.y, .width = p.width, .height = p.height }) != null) break;
        } else {
            self.painted_previews[self.painted_preview_count] = .{
                .pick = index,
                .card = .{ .id = id, .x = region.x, .y = region.y, .width = region.width, .height = region.height, .shown = .{ .x = shown.x, .y = shown.y, .width = shown.width, .height = shown.height } },
            };
            self.painted_preview_count += 1;
        }
    }
}

/// Private shell-order callback, not IPC. Copy only map IDs and bounded
/// geometry after rechecking the painted generation, exact raw identity,
/// current window revision, and live seat protection.
pub fn previewCards(self: *const Start, expected: Box, out: []native.struct_desktop_preview_card) usize {
    if (!self.open or self.drill == null or self.rebuild or self.painted_generation != self.tree_generation or
        !std.meta.eql(expected, self.box) or !std.meta.eql(expected, self.painted_preview_box)) return 0;
    const revision = self.window_snapshot.revision orelse return 0;
    if (self.painted_preview_revision != revision) return 0;
    const server = self.window_server orelse return 0;
    const result_index = self.drillIndex() orelse return 0;
    const entry = self.model.results[result_index].app_entry orelse return 0;
    var count: usize = 0;
    for (self.painted_previews[0..self.painted_preview_count]) |painted| {
        if (count == out.len) break;
        if (painted.pick >= self.drill_picks.len) continue;
        const pick = self.drill_picks[painted.pick];
        if (pick.id != painted.card.id) continue;
        const found = for (self.window_snapshot.rows) |row| {
            if (row.id == pick.id and std.mem.eql(u8, row.app_id, pick.app_id) and row.matches(entry)) break true;
        } else false;
        if (!found or !native.desktop_launcher_preview_valid(server, pick.id, pick.app_id.ptr, pick.app_id.len, revision)) continue;
        out[count] = painted.card;
        count += 1;
    }
    return count;
}

fn localPoint(self: *const Start, x: f64, y: f64) ?[2]f32 {
    const lx = x - @as(f64, @floatFromInt(self.box.x));
    const ly = y - @as(f64, @floatFromInt(self.box.y));
    if (lx < 0 or ly < 0 or lx >= @as(f64, @floatFromInt(self.box.width)) or ly >= @as(f64, @floatFromInt(self.box.height))) return null;
    return .{ @floatCast(lx), @floatCast(ly) };
}

fn updateHover(self: *Start, root: *Widget) void {
    if (self.dispatcher.pressed != null) return;
    const hovered = if (self.dispatcher.hovered) |widget| view.itemOf(widget) else null;
    const index = if (hovered) |item| item.kind.row.id else null;
    if (self.hover_item == index) return;
    if (self.hover_item) |old| if (findItem(root, old)) |item| view.revealActions(item, null, self.callbacks());
    self.hover_item = index;
    if (hovered) |item| if (index.? < self.model.results.len) {
        const result = self.model.results[index.?];
        if (result.app_entry != null) view.revealActions(item, .{
            .index = index.?,
            .pinned = self.history.pinned(result.id),
            .forgettable = self.showingHome(),
            .window_count_label = self.window_counts[index.?],
        }, self.callbacks());
    };
}

pub fn motion(self: *Start, x: f64, y: f64, inside: bool) bool {
    if (!self.open) return false;
    const root = if (self.root) |*root| root else return false;
    const next = if (inside) self.localPoint(x, y) else null;
    const changed = !std.meta.eql(self.pointer, next);
    if (!changed) return false;
    self.pointer = next;
    if (next) |point| {
        self.dispatcher.pointerMotion(root, point[0], point[1]);
    } else {
        self.dispatcher.pointerLeave(root);
        self.dispatcher.setHovered(null);
    }
    self.updateHover(root);
    self.updateBandHover();
    self.noteActivity();
    return true;
}

/// A stable, compositor-owned vertical viewport. Never include a window
/// drill, launcher, search field, or a widget tree that is being replaced.
pub fn kineticTarget(self: *Start, reason: *u64) ?native.struct_desktop_kinetic_target {
    // These diagnostics describe the same gates, in their original order.
    reason.* = 10;
    if (!self.open or self.mode != .start or self.drill != null) return null;
    reason.* = 11;
    if (self.rebuild or self.painted_generation != self.tree_generation) return null;
    reason.* = 12;
    const point = self.pointer orelse return null;
    reason.* = 13;
    const viewport = self.resultsWidget() orelse return null;
    if (viewport.kind != .scroll_container or viewport.direction != .column) return null;
    reason.* = 14;
    if (!viewport.contains(point[0], point[1])) return null;
    reason.* = 15;
    if (viewport.kind.scroll_container.glide.active()) return null;
    reason.* = 16;
    if (!Scroll.canScroll(viewport, -1) and !Scroll.canScroll(viewport, 1)) return null;
    reason.* = 0;
    return .{ .popup = self.ime_epoch, .tree = self.tree_generation, .geometry = 0, .panel = native.REDIWM_KINETIC_PANEL_START, .offset = viewport.kind.scroll_container.scroll_offset };
}

pub fn scroll(self: *Start, delta: f32) bool {
    if (!self.open) return false;
    const root = if (self.root) |*root| root else return false;
    const point = self.pointer orelse return false;
    const viewport = self.resultsWidget() orelse return false;
    const before = Scroll.restingOffset(viewport);
    // The dispatcher return value means a glide is active, not that an
    // immediate scroll changed the offset.
    _ = self.dispatcher.scrollWheel(root, point[0], point[1], delta, null);
    if (Scroll.restingOffset(viewport) == before) return false;
    self.band_press = null;
    self.updateBandHover();
    self.dispatcher.pointerMotion(root, point[0], point[1]);
    self.updateHover(root);
    self.noteActivity();
    return true;
}

fn launch(self: *Start, app: *App, index: usize) void {
    if (index >= self.model.results.len) return;
    const entry = self.model.results[index].app_entry orelse return;
    const token = app.beginLaunch();
    self.launch_token = token;
    self.launch_id_len = if (entry.id.len <= self.launch_id.len) entry.id.len else 0;
    @memcpy(self.launch_id[0..self.launch_id_len], entry.id[0..self.launch_id_len]);
    app.worker.enqueue(.{ .kind = .catalog_launch, .path = entry.desktop_file_path, .value = entry.id, .token = token });
    self.dismiss();
}

fn apply(self: *Start, app: *App) void {
    self.syncQuery(app);
    const action = self.pending orelse return;
    self.pending = null;
    switch (action) {
        .settings => {
            self.settings_requested = true;
            self.dismiss();
        },
        .power => {
            self.power_requested = true;
            self.dismiss();
        },
        .open_app => |index| self.openResult(app, index, false),
        .launch => |index| if (self.actionCurrent(false)) self.launch(app, index),
        .drill_back => self.endDrill(),
        .drill_focus => |index| self.focusDrill(index, false),
        .drill_float => |index| self.commandOne(index, false, native.LAUNCHER_TOGGLE_FLOATING),
        .drill_close => |index| self.commandOne(index, false, native.LAUNCHER_CLOSE),
        .drill_action => |index| self.runDrillAction(app, index, false),
        .show => |mode| {
            self.endDrill();
            self.tile_len = 0;
            self.indices = &.{};
            self.view_mode = mode;
            self.rebuild = true;
            self.reset_scroll = true;
            self.ensure_selection = true;
        },
        .pin, .forget => |index| {
            if (index >= self.model.results.len) return;
            const id = self.model.results[index].id;
            const changed = if (action == .pin) self.history.toggle(id) else self.history.forgetEntry(id);
            if (changed) {
                self.saveHistory();
                self.model.update(app.catalog, true) catch return;
                self.indices = &.{};
                self.ensure_selection = true;
                self.rebuild = true;
            }
        },
    }
}

const BandHit = struct { target: band.Target, available: bool };

fn maskAllows(mask: u32, slot: band.Slot) bool {
    return mask & (@as(u32, 1) << @intCast(@backingInt(slot))) != 0;
}

fn resetBand(self: *Start, retire_capture: bool) void {
    self.band_hover = null;
    self.band_press = null;
    // A rebuilt tree must still consume the release owned by an old rim.
    if (retire_capture) self.band_capture = false;
}

fn bandHit(self: *Start) ?BandHit {
    if (!self.open or self.drill == null) return null;
    const point = self.pointer orelse return null;
    const root = if (self.root) |*root| root else return null;
    // Exactly the same picker as Classic: viewport clipping and children
    // such as the scrollbar take priority over the row's rim.
    const row = ui.input.hitTest(root, point[0], point[1]) orelse return null;
    const index = view.windows_view.cardIndex(row) orelse return null;
    if (index >= self.drill_picks.len) return null;
    const pick = self.drill_picks[index];
    if (pick.band_mask == 0) return null;
    const w: i32 = @intFromFloat(@floor(row.computed_width));
    const h: i32 = @intFromFloat(@floor(row.computed_height));
    const radius = if (row.kind.row.background) |style| style.radius else 0;
    const slot = band.slotAt(w, h, radius, point[0] - row.computed_x, point[1] - row.computed_y) orelse return null;
    return .{ .target = .{ .id = pick.id, .slot = slot }, .available = maskAllows(pick.band_mask, slot) };
}

fn updateBandHover(self: *Start) void {
    const hover: ?band.Target = if (self.bandHit()) |hit| if (hit.available) hit.target else null else null;
    if (self.band_press) |press| {
        if (!std.meta.eql(hover, @as(?band.Target, press.target)) or press.generation != self.tree_generation) self.band_press = null;
    }
    self.band_hover = hover;
}

fn paintBand(owner: ?*anyopaque, row: *const Widget, renderer: *ui.paint.Renderer) void {
    const self: *Start = @ptrCast(@alignCast(owner orelse return));
    const index = view.windows_view.cardIndex(row) orelse return;
    if (index >= self.drill_picks.len) return;
    // What the picture leaves of the card.
    if (previewSlot(row)) |slot| renderer.fillRect(@floatFromInt(slot.x), @floatFromInt(slot.y), @floatFromInt(slot.width), @floatFromInt(slot.height), .{ .color = preview_card.backing });
    if (self.drill_picks[index].band_mask == 0) return;
    const id = self.drill_picks[index].id;
    const hovered = if (self.band_hover) |target| if (target.id == id) target.slot else null else null;
    band.paint(row, renderer, hovered);
}

fn pressBand(self: *Start) bool {
    const hit = self.bandHit() orelse return false;
    // Disabled segments consume the click, as do stale painted rims.
    self.band_capture = true;
    self.band_press = if (hit.available and !self.rebuild and self.painted_generation == self.tree_generation)
        .{ .target = hit.target, .generation = self.tree_generation }
    else
        null;
    self.updateBandHover();
    return true;
}

fn releaseBand(self: *Start) bool {
    if (!self.band_capture) return false;
    self.band_capture = false;
    const held = self.band_press;
    self.band_press = null;
    const press = held orelse return true;
    if (press.generation != self.tree_generation) return true;
    const hit = self.bandHit() orelse return true;
    if (!hit.available or !std.meta.eql(hit.target, press.target) or !self.actionCurrent(false)) return true;
    const server = self.window_server orelse return true;
    const revision = self.window_snapshot.revision orelse return true;
    const result_index = self.drillIndex() orelse return true;
    const entry = self.model.results[result_index].app_entry orelse return true;
    const pick = for (self.drill_picks) |candidate| {
        if (candidate.id == press.target.id) break candidate;
    } else return true;
    const found = for (self.window_snapshot.rows) |row| {
        if (row.id == pick.id and std.mem.eql(u8, row.app_id, pick.app_id) and row.matches(entry)) break true;
    } else false;
    if (!found) return true;
    // The command may synchronously republish the menu or retire the tree.
    // The scene receives only this owned local identity for the call.
    var raw: [1024]u8 = undefined;
    const length = pick.app_id.len;
    if (length == 0 or length > raw.len) return true;
    @memcpy(raw[0..length], pick.app_id);
    if (native.desktop_launcher_band_action(server, pick.id, &raw, length, revision, @backingInt(press.target.slot)) and self.open) {
        self.rebuild = true;
        self.ensure_selection = true;
    }
    return true;
}

pub fn button(self: *Start, app: *App, pressed: bool) void {
    // This route is invoked only for the primary panel gesture. Never send
    // an owned rim release through the generic row focus dispatcher.
    if (if (pressed) self.pressBand() else self.releaseBand()) {
        self.noteActivity();
        return;
    }
    const root = if (self.root) |*root| root else return;
    const point = self.pointer orelse {
        if (!pressed) self.dismiss();
        return;
    };
    if (pressed) {
        self.dispatcher.pointerButtonDownWithMods(root, point[0], point[1], .{ .shift = app.shift });
    } else {
        self.dispatcher.pointerButtonUp(root, point[0], point[1]);
        self.updateHover(root);
    }
    self.apply(app);
    self.noteActivity();
}

fn navigate(self: *Start, delta: isize) void {
    if (self.indices.len == 0) return;
    const current = std.mem.indexOfScalar(usize, self.indices, self.model.selected_index) orelse 0;
    const next = std.math.clamp(@as(isize, @intCast(current)) + delta, 0, @as(isize, @intCast(self.indices.len - 1)));
    self.model.selected_index = self.indices[@intCast(next)];
    self.rebuild = true;
    self.ensure_selection = true;
}

fn selectedTile(self: *const Start) ?usize {
    if (self.tile_len == 0) return null;
    for (self.indices, 0..) |index, pos| {
        if (index < self.model.results.len and std.mem.eql(u8, self.model.results[index].id, self.tile_id[0..self.tile_len])) return pos;
    }
    return null;
}

fn moveTile(self: *Start, direction: view.Move) void {
    if (self.indices.len == 0) return;
    const current = self.selectedTile();
    const next = view.gridMove(self.pinned_count, self.indices.len - self.pinned_count, self.columns, current, direction) orelse return;
    if (current == next) return;
    const id = self.model.results[self.indices[next]].id;
    if (id.len > self.tile_id.len) return;
    @memcpy(self.tile_id[0..id.len], id);
    self.tile_len = id.len;
    self.rebuild = true;
    self.ensure_selection = true;
}

pub fn key(self: *Start, app: *App, sym: u32, text: []const u8, ctrl: bool, shift: bool) void {
    self.band_press = null;
    const root = if (self.root) |*root| root else return;
    self.noteActivity();
    if (!ctrl and !shift and self.drill != null and self.drillKey(app, sym)) return;
    if (self.showingHome() and self.drill == null) switch (sym) {
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => {
            const pos = self.selectedTile() orelse return;
            return self.openResult(app, self.indices[pos], true);
        },
        c.XKB_KEY_Up, c.XKB_KEY_Down => {
            if (!ctrl) self.moveTile(if (sym == c.XKB_KEY_Up) .up else .down);
            return;
        },
        c.XKB_KEY_Left, c.XKB_KEY_Right => if (!ctrl and !shift) return self.moveTile(if (sym == c.XKB_KEY_Left) .left else .right),
        c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down => return,
        else => {},
    };
    if (self.pairedRows() and !ctrl and !shift and (sym == c.XKB_KEY_Left or sym == c.XKB_KEY_Right)) {
        self.navigate(if (sym == c.XKB_KEY_Left) -1 else 1);
        return;
    }
    const list_stride: isize = if (self.pairedRows()) 2 else 1;
    switch (sym) {
        c.XKB_KEY_Escape => if (self.mode == .launcher and self.searching()) {
            self.tile_len = 0;
            self.indices = &.{};
            self.model.setQuery("", app.catalog) catch {
                self.dismiss();
                return;
            };
            self.cursor = 0;
            self.anchor_pos = null;
            self.rebuild = true;
            self.reset_scroll = true;
            self.ensure_selection = true;
        } else self.dismiss(),
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => if (std.mem.indexOfScalar(usize, self.indices, self.model.selected_index) != null) self.openResult(app, self.model.selected_index, true),
        c.XKB_KEY_Up => self.navigate(-list_stride),
        c.XKB_KEY_Down => self.navigate(list_stride),
        c.XKB_KEY_Page_Up => self.navigate(-5 * list_stride),
        c.XKB_KEY_Page_Down => self.navigate(5 * list_stride),
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => {
            self.pending = .{ .show = if (self.view_mode == .home) .all else .home };
            self.apply(app);
        },
        else => {
            const edit: ui.input.Key = switch (sym) {
                c.XKB_KEY_BackSpace => .backspace,
                c.XKB_KEY_Delete => .delete,
                c.XKB_KEY_Left => .left,
                c.XKB_KEY_Right => .right,
                c.XKB_KEY_Home => .home,
                c.XKB_KEY_End => .end,
                c.XKB_KEY_a, c.XKB_KEY_A => if (ctrl) .select_all else if (text.len != 0) .{ .char = text } else return,
                else => if (!ctrl and text.len > 0 and text[0] >= ' ' and text[0] != 127) .{ .char = text } else return,
            };
            const field = findNamed(root, "search_input") orelse return;
            if (edit == .char and field.kind.text_input.value.len - field.kind.text_input.selectedText().len + edit.char.len > 4096) return;
            self.dispatcher.focus(root, field);
            _ = self.dispatcher.keyEvent(self.arena.allocator(), edit, .{ .shift = shift }) catch return;
            self.apply(app);
        },
    }
}

pub fn selectedText(self: *Start) []const u8 {
    const root = if (self.root) |*root| root else return "";
    const field = findNamed(root, "search_input") orelse return "";
    return field.kind.text_input.selectedText();
}

/// Called only after the native seat accepted the clipboard publication.
pub fn cutSelected(self: *Start, app: *App) void {
    if (self.selectedText().len == 0) return;
    const root = if (self.root) |*root| root else return;
    self.dispatcher.focus(root, findNamed(root, "search_input"));
    _ = self.dispatcher.keyEvent(self.arena.allocator(), .delete, .{}) catch return;
    self.apply(app);
    self.noteActivity();
}

pub fn insertPasted(self: *Start, app: *App, bytes: []const u8) bool {
    // Search fields are single-line. Bound the query before expensive
    // catalog ranking, even if a client offers a very large clipboard.
    if (bytes.len == 0 or bytes.len > 4096 or !std.unicode.utf8ValidateSlice(bytes)) return false;
    for (bytes) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    const root = if (self.root) |*root| root else return false;
    const field = findNamed(root, "search_input") orelse return false;
    const selection = field.kind.text_input.selectedText();
    if (field.kind.text_input.value.len - selection.len + bytes.len > 4096) return false;
    self.dispatcher.focus(root, field);
    _ = self.dispatcher.keyEvent(self.arena.allocator(), .{ .paste = bytes }, .{}) catch return false;
    self.apply(app);
    self.noteActivity();
    return true;
}

fn appendWidgetRow(self: *const Start, widget: *const Widget, viewport: *const Widget, mem: std.mem.Allocator, rows: *std.ArrayList(Inspection.MenuRow), id: []const u8) !void {
    const x0 = @max(widget.computed_x, viewport.computed_x);
    const y0 = @max(widget.computed_y, viewport.computed_y);
    const x1 = @min(widget.computed_x + widget.computed_width, viewport.computed_x + viewport.computed_width);
    const y1 = @min(widget.computed_y + widget.computed_height, viewport.computed_y + viewport.computed_height);
    if (x1 <= x0 or y1 <= y0) return;
    try rows.append(mem, .{
        .id = id,
        .rect = .{ .x = x0 + @as(f64, @floatFromInt(self.box.x)), .y = y0 + @as(f64, @floatFromInt(self.box.y)), .w = x1 - x0, .h = y1 - y0 },
    });
}

fn appendRows(self: *const Start, root: *const Widget, viewport: *const Widget, mem: std.mem.Allocator, rows: *std.ArrayList(Inspection.MenuRow)) !void {
    const name = root.name orelse "";
    if (root.kind == .row and (std.mem.eql(u8, name, "app_row") or std.mem.eql(u8, name, "app_tile"))) {
        const index = root.kind.row.id;
        if (index >= self.model.results.len) return;
        try self.appendWidgetRow(root, viewport, mem, rows, try std.fmt.allocPrint(mem, "start/app/{s}", .{self.model.results[index].id}));
        return;
    }
    if (view.windows_view.cardIndex(root)) |index| {
        if (index >= self.drill_picks.len) return;
        try self.appendWidgetRow(root, viewport, mem, rows, try std.fmt.allocPrint(mem, "start/window/{d}", .{self.drill_picks[index].id}));
        return;
    }
    for (root.children) |*child| try self.appendRows(child, viewport, mem, rows);
}

pub fn appendFooterControls(self: *Start, mem: std.mem.Allocator, controls: *std.ArrayList(Inspection.Control)) !void {
    if (!self.open) return;
    const root = if (self.root) |*r| r else return;
    for ([_][]const u8{ "settings", "power" }) |name| {
        const item = findNamed(root, name) orelse continue;
        if (item.kind != .button) continue;
        try controls.append(mem, .{
            .id = try std.fmt.allocPrint(mem, "start/{s}", .{name}),
            .enabled = item.kind.button.state != .disabled,
            .rect = .{
                .x = item.computed_x + @as(f64, @floatFromInt(self.box.x)),
                .y = item.computed_y + @as(f64, @floatFromInt(self.box.y)),
                .w = item.computed_width,
                .h = item.computed_height,
            },
        });
    }
}

/// Of the buttons in the header, whose number varies.
fn newWindowButton(root: *Widget) ?*Widget {
    const buttons = findNamed(root, "drill_actions") orelse return null;
    for (buttons.children) |*item| if (item.kind.button.id == 0) return item;
    return null;
}

pub fn snapshot(self: *Start, mem: std.mem.Allocator) ?Inspection.MenuState {
    if (!self.open) return null;
    const viewport = self.resultsWidget() orelse return null;
    var rows: std.ArrayList(Inspection.MenuRow) = .empty;
    self.appendRows(viewport, viewport, mem, &rows) catch return null;
    if (self.drill != null) {
        const root = if (self.root) |*r| r else return null;
        if (findNamed(root, "drill_back")) |back| self.appendWidgetRow(back, root, mem, &rows, "start/drill/back") catch return null;
        if (newWindowButton(root)) |action| self.appendWidgetRow(action, root, mem, &rows, "start/drill/new") catch return null;
    }
    return .{ .kind = if (self.mode == .launcher) "launcher" else "start", .rows = rows.items };
}

test "native Start view uses production controls, query, clipped rows and history tiles" {
    const entries = [_]@import("../start_menu/applications.zig").AppEntry{
        .{ .id = "alpha.desktop", .desktop_file_path = "/alpha.desktop", .name = "Alpha", .exec = "alpha" },
        .{ .id = "beta.desktop", .desktop_file_path = "/beta.desktop", .name = "Beta", .exec = "beta" },
    };
    var app: App = .{ .worker = undefined, .catalog = &entries };
    defer app.deinit();
    var menu: Start = .{};
    defer menu.deinit();
    const work: Box = .{ .x = 0, .y = 0, .width = 800, .height = 560 };
    const anchor: Box = .{ .x = 10, .y = 560, .width = 40, .height = 40 };
    const output: Box = .{ .width = 800, .height = 600 };
    menu.show(&app);
    menu.layout(work, anchor, output);
    try std.testing.expect(menu.open and menu.root != null);
    try std.testing.expectEqual(@as(usize, 4), menu.columns);
    const root = &menu.root.?;
    try std.testing.expectEqual(view.View.all, menu.view_mode);
    for ([_][]const u8{ "search_input", "results", "view_home", "view_all", "settings", "power" }) |name|
        try std.testing.expect(findNamed(root, name) != null);
    try std.testing.expectEqual(ui.layout.ButtonState.disabled, findNamed(root, "settings").?.kind.button.state);
    try std.testing.expectEqual(ui.layout.ButtonState.disabled, findNamed(root, "power").?.kind.button.state);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var info = menu.snapshot(mem).?;
    try std.testing.expectEqual(@as(usize, 2), info.rows.len);
    try std.testing.expectEqualStrings("start/app/alpha.desktop", info.rows[0].id);
    menu.key(&app, c.XKB_KEY_b, "b", false, false);
    menu.layout(work, anchor, output);
    try std.testing.expectEqualStrings("b", menu.model.query.items);
    info = menu.snapshot(mem).?;
    try std.testing.expectEqual(@as(usize, 1), info.rows.len);
    try std.testing.expectEqualStrings("start/app/beta.desktop", info.rows[0].id);
    menu.key(&app, c.XKB_KEY_a, "", true, false);
    try std.testing.expectEqualStrings("b", menu.selectedText());
    try std.testing.expect(!menu.insertPasted(&app, "invalid\nquery"));
    menu.cutSelected(&app);
    menu.layout(work, anchor, output);
    try std.testing.expectEqualStrings("", menu.model.query.items);
    try std.testing.expect(menu.insertPasted(&app, "b"));
    menu.layout(work, anchor, output);
    try std.testing.expectEqualStrings("b", menu.model.query.items);
    menu.key(&app, c.XKB_KEY_BackSpace, "", false, false);
    menu.layout(work, anchor, output);
    try std.testing.expectEqual(@as(usize, 2), menu.snapshot(mem).?.rows.len);
    menu.pending = .{ .pin = 0 };
    menu.apply(&app);
    menu.layout(work, anchor, output);
    const home = findNamed(&menu.root.?, "view_home").?;
    const hx = @as(f64, @floatFromInt(menu.box.x)) + home.computed_x + home.computed_width / 2;
    const hy = @as(f64, @floatFromInt(menu.box.y)) + home.computed_y + home.computed_height / 2;
    try std.testing.expect(menu.motion(hx, hy, true));
    menu.button(&app, true);
    menu.button(&app, false);
    menu.layout(work, anchor, output);
    try std.testing.expectEqual(view.View.home, menu.view_mode);
    try std.testing.expect(menu.history.pinned("alpha.desktop"));
    try std.testing.expectEqual(@as(usize, 1), menu.snapshot(mem).?.rows.len);
    try std.testing.expect(findNamed(&menu.root.?, "app_tile") != null);
    const pixels = try mem.alloc(u32, @intCast(menu.box.width * menu.box.height));
    try std.testing.expect(menu.paint(pixels.ptr));
    try std.testing.expect(pixels[@intCast(menu.box.width * 40 + @divTrunc(menu.box.width, 2))] != 0);
    menu.dismiss();
    try std.testing.expect(menu.snapshot(mem) == null);
}

test "native Start view wheel scroll clips inspection rows and keyboard navigation reveals them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    const entries = try mem.alloc(@import("../start_menu/applications.zig").AppEntry, 30);
    for (entries, 0..) |*entry, index| {
        const name = try std.fmt.allocPrint(mem, "App {d:0>2}", .{index});
        entry.* = .{ .id = try std.fmt.allocPrint(mem, "app-{d:0>2}.desktop", .{index}), .desktop_file_path = "/app.desktop", .name = name, .exec = "app" };
    }
    var app: App = .{ .worker = undefined, .catalog = entries };
    defer app.deinit();
    var menu: Start = .{};
    defer menu.deinit();
    const work: Box = .{ .width = 620, .height = 360 };
    const anchor: Box = .{ .x = 12, .y = 360, .width = 40, .height = 40 };
    const output: Box = .{ .width = 620, .height = 400 };
    menu.show(&app);
    menu.layout(work, anchor, output);
    const before = menu.snapshot(mem).?;
    try std.testing.expect(before.rows.len < entries.len);
    try std.testing.expectEqualStrings("start/app/app-00.desktop", before.rows[0].id);
    const list = menu.resultsWidget().?;
    const x = @as(f64, @floatFromInt(menu.box.x)) + list.computed_x + 20;
    const y = @as(f64, @floatFromInt(menu.box.y)) + list.computed_y + 40;
    try std.testing.expect(menu.motion(x, y, true));
    try std.testing.expect(menu.scroll(220));
    try std.testing.expect(Scroll.restingOffset(list) >= 200);
    const after = menu.snapshot(mem).?;
    try std.testing.expect(!std.mem.eql(u8, before.rows[0].id, after.rows[0].id));
    // A keyboard Page Up changes the result and reveals it with the same
    // clipping geometry the inspection client reports.
    menu.key(&app, c.XKB_KEY_Page_Up, "", false, false);
    menu.layout(work, anchor, output);
    const first = menu.snapshot(mem).?;
    try std.testing.expectEqualStrings("start/app/app-00.desktop", first.rows[0].id);
}

test "native Start view borrows only visible app artwork during paint and drops stale pixels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    const entries = try mem.alloc(@import("../start_menu/applications.zig").AppEntry, 30);
    for (entries, 0..) |*entry, index| {
        const name = try std.fmt.allocPrint(mem, "App {d:0>2}", .{index});
        entry.* = .{ .id = try std.fmt.allocPrint(mem, "app-{d:0>2}.desktop", .{index}), .desktop_file_path = "/app.desktop", .name = name, .exec = "app", .icon = if (index == 0) "first-art" else if (index == 29) "last-art" else null };
    }
    var app: App = .{ .worker = undefined, .catalog = entries };
    defer app.deinit();
    var service: icons.IconService = .{
        .allocator = std.testing.allocator,
        .pixel_allocator = std.testing.allocator,
        .cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .io = undefined,
    };
    defer icons.IconService.testing.freeFieldsForTest(&service);
    const cache_key = try std.testing.allocator.dupe(u8, "28:first-art");
    const pixels = try std.testing.allocator.dupe(u32, &.{0xffaabbcc});
    icons.IconService.testing.publish(&service, cache_key, .{ .ready = .{ .pixels = pixels, .size = 1 } }, 0);
    var menu: Start = .{ .icon_service = &service };
    defer menu.deinit();
    menu.show(&app);
    menu.layout(.{ .width = 620, .height = 360 }, .{ .x = 12, .y = 360, .width = 40, .height = 40 }, .{ .width = 620, .height = 400 });
    const list = menu.resultsWidget().?;
    const first = findItem(&menu.root.?, 0).?;
    const last = findItem(&menu.root.?, 29).?;
    menu.prepareIcons(list, list, false);
    try std.testing.expectEqual(pixels.ptr, first.children[0].kind.image.pixels.?.ptr);
    try std.testing.expect(last.children[0].kind.image.pixels == null);
    try std.testing.expect(!service.in_flight.contains("28:last-art"));
    menu.prepareIcons(list, list, true);
    try std.testing.expect(first.children[0].kind.image.pixels == null);
    const output = try mem.alloc(u32, @intCast(menu.box.width * menu.box.height));
    try std.testing.expect(menu.paint(output.ptr));
    try std.testing.expect(first.children[0].kind.image.pixels == null);
    service.invalidateAll();
    menu.prepareIcons(list, list, false);
    try std.testing.expect(first.children[0].kind.image.pixels == null);
    try std.testing.expect(service.in_flight.contains("28:first-art"));
    menu.prepareIcons(list, list, true);
}

test "native Start view opens the configured production power footer" {
    const entries = [_]@import("../start_menu/applications.zig").AppEntry{
        .{ .id = "alpha.desktop", .desktop_file_path = "/alpha.desktop", .name = "Alpha", .exec = "alpha" },
    };
    var app: App = .{ .worker = undefined, .catalog = &entries };
    defer app.deinit();
    var start: Start = .{ .power_available = true };
    defer start.deinit();
    start.show(&app);
    start.layout(.{ .width = 800, .height = 560 }, .{ .x = 0, .y = 560, .width = 40, .height = 40 }, .{ .width = 800, .height = 600 });
    const control = findNamed(&start.root.?, "power").?;
    try std.testing.expect(control.kind.button.state != .disabled);
    const x = @as(f64, @floatFromInt(start.box.x)) + control.computed_x + control.computed_width / 2;
    const y = @as(f64, @floatFromInt(start.box.y)) + control.computed_y + control.computed_height / 2;
    _ = start.motion(x, y, true);
    start.button(&app, true);
    start.button(&app, false);
    try std.testing.expect(start.power_requested and !start.open);
}

test "native Start view opens the available Settings footer" {
    const entries = [_]@import("../start_menu/applications.zig").AppEntry{
        .{ .id = "alpha.desktop", .desktop_file_path = "/alpha.desktop", .name = "Alpha", .exec = "alpha" },
    };
    var app: App = .{ .worker = undefined, .catalog = &entries };
    defer app.deinit();
    var start: Start = .{ .settings_available = true };
    defer start.deinit();
    start.show(&app);
    start.layout(.{ .width = 800, .height = 560 }, .{ .x = 0, .y = 560, .width = 40, .height = 40 }, .{ .width = 800, .height = 600 });
    const control = findNamed(&start.root.?, "settings").?;
    try std.testing.expect(control.kind.button.state != .disabled);
    const x = @as(f64, @floatFromInt(start.box.x)) + control.computed_x + control.computed_width / 2;
    const y = @as(f64, @floatFromInt(start.box.y)) + control.computed_y + control.computed_height / 2;
    _ = start.motion(x, y, true);
    start.button(&app, true);
    start.button(&app, false);
    try std.testing.expect(start.settings_requested and !start.open);
}

test "native Start view launcher is centered, paired rows and separate from Start" {
    const t = std.testing;
    const old_width = ui.theme.global.start_menu_width;
    const old_height = ui.theme.global.start_menu_max_height;
    defer {
        ui.theme.global.start_menu_width = old_width;
        ui.theme.global.start_menu_max_height = old_height;
    }
    ui.theme.global.start_menu_width = 0;
    ui.theme.global.start_menu_max_height = 0;
    const entries = [_]@import("../start_menu/applications.zig").AppEntry{
        .{ .id = "alpha.desktop", .desktop_file_path = "/alpha.desktop", .name = "Alpha", .exec = "alpha" },
        .{ .id = "beta.desktop", .desktop_file_path = "/beta.desktop", .name = "Beta", .exec = "beta" },
        .{ .id = "gamma.desktop", .desktop_file_path = "/gamma.desktop", .name = "Gamma", .exec = "gamma" },
    };
    var app: App = .{ .worker = undefined, .catalog = &entries };
    defer app.deinit();
    var menu: Start = .{};
    defer menu.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    const output: Box = .{ .width = 1200, .height = 800 };
    const work: Box = .{ .width = 1200, .height = 760 };
    const anchor: Box = .{ .x = 12, .y = 760, .width = 40, .height = 40 };
    menu.showMode(&app, .launcher);
    menu.layout(work, anchor, output);
    try t.expectEqual(Mode.launcher, menu.mode);
    try t.expectEqual(Box{ .x = 216, .y = 130, .width = 768, .height = 540 }, menu.box);
    try t.expectEqual(@as(usize, 6), menu.columns);
    try t.expect(findNamed(&menu.root.?, "row_pair") != null);
    try t.expectEqualStrings("launcher", menu.snapshot(mem).?.kind);
    try t.expectEqualStrings("Alpha", menu.model.results[menu.model.selected_index].name);
    menu.key(&app, c.XKB_KEY_Down, "", false, false);
    menu.layout(work, anchor, output);
    try t.expectEqualStrings("Gamma", menu.model.results[menu.model.selected_index].name);
    menu.key(&app, c.XKB_KEY_Up, "", false, false);
    menu.layout(work, anchor, output);
    try t.expectEqualStrings("Alpha", menu.model.results[menu.model.selected_index].name);
    menu.key(&app, c.XKB_KEY_Right, "", false, false);
    menu.layout(work, anchor, output);
    try t.expectEqual(@as(usize, 1), menu.model.selected_index);
    // A search renders a single column: arrow keys step one result and
    // Left returns to caret editing rather than changing result selection.
    menu.key(&app, c.XKB_KEY_a, "a", false, false);
    menu.layout(work, anchor, output);
    try t.expectEqual(@as(usize, 3), menu.indices.len);
    try t.expect(findNamed(&menu.root.?, "row_pair") == null);
    try t.expectEqual(menu.indices[0], menu.model.selected_index);
    menu.key(&app, c.XKB_KEY_Down, "", false, false);
    menu.layout(work, anchor, output);
    try t.expectEqual(menu.indices[1], menu.model.selected_index);
    menu.key(&app, c.XKB_KEY_Up, "", false, false);
    menu.layout(work, anchor, output);
    try t.expectEqual(menu.indices[0], menu.model.selected_index);
    menu.key(&app, c.XKB_KEY_Left, "", false, false);
    try t.expectEqual(@as(usize, 0), menu.cursor);
    try t.expectEqual(menu.indices[0], menu.model.selected_index);
    menu.key(&app, c.XKB_KEY_a, "", true, false);
    menu.key(&app, c.XKB_KEY_g, "g", false, false);
    menu.layout(work, anchor, output);
    try t.expectEqualStrings("g", menu.model.query.items);
    try t.expect(findNamed(&menu.root.?, "row_pair") == null);
    try t.expectEqualStrings("start/app/gamma.desktop", menu.snapshot(mem).?.rows[0].id);
    menu.key(&app, c.XKB_KEY_Escape, "", false, false);
    menu.layout(work, anchor, output);
    try t.expect(menu.open);
    try t.expectEqualStrings("", menu.model.query.items);
    menu.key(&app, c.XKB_KEY_Escape, "", false, false);
    try t.expect(!menu.open);
    menu.show(&app);
    menu.layout(work, anchor, output);
    try t.expectEqual(Mode.start, menu.mode);
    try t.expectEqual(@as(i32, @intFromFloat(ui.theme.global.start_menu_left_pad)) + anchor.x - @import("metrics.zig").startButtonLeft(), menu.box.x);
    try t.expectEqualStrings("start", menu.snapshot(mem).?.kind);
    try t.expect(findNamed(&menu.root.?, "row_pair") == null);
}

test "native Start view paints fractional glyphs at physical density without changing logical targets" {
    const t = std.testing;
    ui.anim.setNowMs(1000);
    defer ui.anim.setNowMs(null);
    const entries = [_]@import("../start_menu/applications.zig").AppEntry{
        .{ .id = "alpha.desktop", .desktop_file_path = "/alpha.desktop", .name = "Minimum pixels fi", .exec = "alpha" },
    };
    var app: App = .{ .worker = undefined, .catalog = &entries };
    defer app.deinit();
    var menu: Start = .{};
    defer menu.deinit();
    menu.show(&app);
    menu.layout(.{ .width = 620, .height = 360 }, .{ .x = 12, .y = 360, .width = 40, .height = 40 }, .{ .width = 620, .height = 400 });
    const logical = menu.box;
    const count: usize = @intCast(logical.width * logical.height);
    const baseline = try t.allocator.alloc(u32, count);
    defer t.allocator.free(baseline);
    const blank = try t.allocator.alloc(u32, count);
    defer t.allocator.free(blank);
    try t.expect(menu.paint(baseline.ptr));
    {
        const label = &findItem(&menu.root.?, 0).?.children[1].children[0];
        const name = label.kind.text.content;
        label.kind.text.content = "";
        label.markPaintDirty();
        try t.expect(menu.paint(blank.ptr));
        label.kind.text.content = name;
        label.markPaintDirty();
    }
    for ([_]f32{ 1.25, 1.5, 1 }) |scale| {
        const width: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical.width)) * scale));
        const height: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical.height)) * scale));
        const size_pixels: usize = @intCast(width * height);
        const physical = try t.allocator.alloc(u32, size_pixels + 1);
        defer t.allocator.free(physical);
        const without = try t.allocator.alloc(u32, size_pixels);
        defer t.allocator.free(without);
        physical[size_pixels] = 0x12345678;
        try t.expect(menu.paintAtScale(physical.ptr, width, height, scale));
        try t.expectEqual(@as(u32, 0x12345678), physical[size_pixels]);
        try t.expectEqual(logical, menu.box);
        try t.expectEqual(scale, menu.raster_scale);
        const item = findItem(&menu.root.?, 0).?;
        const label = &item.children[1].children[0];
        const name = label.kind.text.content;
        const x0: usize = @intFromFloat(@max(0, @floor(label.computed_x * scale)));
        const y0: usize = @intFromFloat(@max(0, @floor(label.computed_y * scale)));
        const x1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(width)), @ceil((label.computed_x + label.computed_width) * scale)));
        const y1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(height)), @ceil((label.computed_y + label.computed_height) * scale)));
        label.kind.text.content = "";
        label.markPaintDirty();
        try t.expect(menu.paintAtScale(without.ptr, width, height, scale));
        label.kind.text.content = name;
        label.markPaintDirty();
        var ink: usize = 0;
        var mismatch: usize = 0;
        for (y0..y1) |y| for (x0..x1) |x| {
            const at = y * @as(usize, @intCast(width)) + x;
            const previous_x = @min(@as(usize, @intCast(logical.width - 1)), @as(usize, @intFromFloat((@as(f32, @floatFromInt(x)) + 0.5) / scale)));
            const previous_y = @min(@as(usize, @intCast(logical.height - 1)), @as(usize, @intFromFloat((@as(f32, @floatFromInt(y)) + 0.5) / scale)));
            const previous = previous_y * @as(usize, @intCast(logical.width)) + previous_x;
            const now_ink = physical[at] != without[at];
            const old_ink = baseline[previous] != blank[previous];
            ink += @intFromBool(now_ink);
            mismatch += @intFromBool(now_ink != old_ink);
        };
        // Comparing actual glyph ink with a text-free paint excludes the
        // rounded background and caret. Fractional masks are not just a
        // nearest enlargement of the original low-resolution glyphs.
        try t.expect(ink > 0);
        if (scale != 1) try t.expect(mismatch > 0);
        const px = @as(f64, @floatFromInt(logical.x)) + item.computed_x + item.computed_width / 2;
        const py = @as(f64, @floatFromInt(logical.y)) + item.computed_y + item.computed_height / 2;
        try t.expect(menu.motion(px, py, true));
        try t.expectEqual(@as(?usize, 0), menu.hover_item);
        _ = menu.motion(0, 0, false);
    }
}

test "native Start view opens running app choices instead of launching and retains stable selection" {
    const t = std.testing;
    const entries = [_]@import("../start_menu/applications.zig").AppEntry{
        .{ .id = "org.example.App.desktop", .desktop_file_path = "/app.desktop", .name = "App", .exec = "example" },
        .{ .id = "unrelated.desktop", .desktop_file_path = "/unrelated.desktop", .name = "Unrelated", .exec = "different" },
    };
    const rows = [_]groups.Row{
        .{ .id = 23, .app_id = "org.example.App", .title = "Alpha", .workspace = 1, .active = true, .minimized = false },
        .{ .id = 42, .app_id = "App", .title = "Beta", .workspace = 2, .active = false, .minimized = true },
        .{ .id = 56, .app_id = "unrelated", .title = "Other", .workspace = 1, .active = false, .minimized = false },
    };
    var app: App = .{ .worker = undefined, .catalog = &entries };
    defer app.deinit();
    var menu: Start = .{};
    defer menu.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    const output: Box = .{ .width = 1200, .height = 800 };
    const work: Box = .{ .width = 1200, .height = 760 };
    const anchor: Box = .{ .x = 12, .y = 760, .width = 40, .height = 40 };
    menu.showMode(&app, .launcher);
    menu.window_snapshot.rows = &rows;
    menu.layout(work, anchor, output);
    try t.expectEqualStrings("2", menu.window_counts[0]);
    // Shared production grouping decision: a running mapping claims the
    // app result. The actual entry point/authority has its own tests.
    try t.expect(menu.beginDrill(0));
    menu.layout(work, anchor, output);
    try t.expect(menu.open and menu.drill != null);
    try t.expectEqual(@as(usize, 2), menu.drill_picks.len);
    try t.expectEqual(@as(u64, 23), menu.drill_picks[0].id);
    try t.expectEqual(@as(u64, 42), menu.drill_picks[1].id);
    // Exercise the real retained card hit path. A source fixture supplies
    // only availability; it never calls the privileged window action.
    const viewport = menu.resultsWidget().?;
    var cards: view.windows_view.CardIterator = .{ .lines = viewport.children };
    const first = cards.next().?;
    // Actual retained row geometry, not a hand-written card size: paint the
    // backing panel and require a central, viewport-contained image slot.
    const pixels = try mem.alloc(u32, @intCast(menu.box.width * menu.box.height));
    try t.expect(menu.paint(pixels.ptr));
    try t.expect(menu.painted_preview_count > 0);
    const painted = menu.painted_previews[0];
    try t.expectEqual(menu.drill_picks[painted.pick].id, painted.card.id);
    const captured = preview_geometry.Rect{ .x = painted.card.x, .y = painted.card.y, .width = painted.card.width, .height = painted.card.height };
    // The whole card inside its rim: a 16:9 picture reaches both sides.
    try t.expectEqual(widgetRect(first, band.width).?, captured);
    // The caption lies on it, and nothing is drawn outside the cards in view.
    const above = try mem.alloc(u32, @intCast(menu.box.width * menu.box.height));
    try t.expect(menu.paintCards(above.ptr, menu.box.width, menu.box.height, 1));
    const caption_rect = widgetRect(findNamed(first, "preview_caption").?, 0).?;
    const stride: usize = @intCast(menu.box.width);
    try t.expect(above[@as(usize, @intCast(caption_rect.y - 1)) * stride + @as(usize, @intCast(captured.x + 1))] >> 24 == 235);
    try t.expectEqual(@as(u32, 0), above[@as(usize, @intCast(captured.y + 1)) * stride + @as(usize, @intCast(captured.x + 1))]);
    try t.expectEqual(@as(u32, 0), above[@as(usize, @intCast(caption_rect.y - 1)) * stride + @as(usize, @intCast(captured.x - 1))]);
    // Scrolled partly away, it keeps its place and shows what is in view.
    const list = widgetRect(viewport, 0).?;
    viewport.computed_y = first.computed_y + first.computed_height / 2;
    menu.collectPaintedPreviews();
    const cut = menu.painted_previews[0].card;
    try t.expectEqual(painted.card.y, cut.y);
    try t.expectEqual(painted.card.height, cut.height);
    try t.expect(cut.shown.y > cut.y and cut.shown.y + cut.shown.height == cut.y + cut.height);
    viewport.computed_y = @floatFromInt(list.y);
    menu.collectPaintedPreviews();
    try t.expectEqual(painted.card, menu.painted_previews[0].card);
    var requests: [preview_geometry.max_start_visible]native.struct_desktop_preview_card = undefined;
    // The UI-only fixture must not manufacture a private scene lease.
    try t.expectEqual(@as(usize, 0), menu.previewCards(menu.box, &requests));
    const x = first.computed_x + first.computed_width / 2;
    const y = first.computed_y + 2;
    menu.pointer = .{ x, y };
    menu.painted_generation = menu.tree_generation;
    const eligible: u32 = @as(u32, 1) << 31;
    const top: u32 = @as(u32, 1) << @backingInt(band.Slot.top);
    @constCast(menu.drill_picks)[0].band_mask = eligible; // disabled segment
    try t.expect(menu.pressBand());
    try t.expect(menu.band_capture and menu.band_press == null);
    try t.expect(menu.releaseBand()); // must not fall through to card focus
    @constCast(menu.drill_picks)[0].band_mask = eligible | top;
    try t.expect(menu.pressBand());
    try t.expect(menu.band_press != null and menu.band_press.?.target.slot == .top);
    menu.pointer = null;
    menu.updateBandHover();
    try t.expect(menu.band_press == null and menu.releaseBand());
    menu.pointer = .{ x, y };
    try t.expect(menu.pressBand());
    try t.expect(menu.band_press != null);
    // Rebuilding invalidates the action, but still owns the release.
    menu.resetBand(false);
    try t.expect(menu.band_capture and menu.band_press == null);
    try t.expect(menu.releaseBand());
    menu.pointer = null;
    try t.expect(findNamed(first, "window_close") != null);
    try t.expect(findNamed(&menu.root.?, "drill_window_action") != null);
    const inspected = menu.snapshot(mem).?;
    try t.expect(for (inspected.rows) |row| {
        if (std.mem.eql(u8, row.id, "start/drill/new")) break true;
    } else false);
    menu.key(&app, c.XKB_KEY_Down, "", false, false);
    menu.layout(work, anchor, output);
    try t.expectEqual(drill_model.Selection{ .window = 42 }, menu.drill.?.selected);
    // Retire Alpha while Beta is selected: identity survives its new index.
    menu.window_snapshot.rows = rows[1..];
    menu.rebuild = true;
    menu.layout(work, anchor, output);
    try t.expectEqual(@as(usize, 1), menu.drill_picks.len);
    try t.expectEqual(drill_model.Selection{ .window = 42 }, menu.drill.?.selected);
    try t.expectEqual(@as(usize, 0), menu.drillPosition());
    // Last window gone: return to the application list without launching.
    menu.window_snapshot.rows = rows[2..];
    menu.rebuild = true;
    menu.layout(work, anchor, output);
    try t.expect(menu.open and menu.drill == null and menu.drill_picks.len == 0);
}

test "native Start view refuses an unavailable snapshot instead of spawning an app" {
    const t = std.testing;
    const entries = [_]@import("../start_menu/applications.zig").AppEntry{
        .{ .id = "org.example.App.desktop", .desktop_file_path = "/app.desktop", .name = "App", .exec = "example" },
    };
    var app: App = .{ .worker = undefined, .catalog = &entries };
    defer app.deinit();
    var menu: Start = .{};
    defer menu.deinit();
    // The actual linked seat front has no active seat. Begin with a
    // previously painted empty snapshot at the same reported revision:
    // denial must take priority over that cached zero count.
    var front: @import("native_scene").struct_server = .{};
    menu.showMode(&app, .start);
    menu.layout(.{ .width = 1200, .height = 760 }, .{ .x = 12, .y = 760, .width = 40, .height = 40 }, .{ .width = 1200, .height = 800 });
    menu.window_snapshot.revision = front.windows_revision;
    menu.painted_generation = menu.tree_generation;
    menu.window_server = &front;
    menu.key(&app, c.XKB_KEY_Return, "", false, false);
    try t.expect(!menu.open and menu.drill == null and menu.launch_token == 0);
    // No worker is initialized, so accidentally choosing the launch path
    // above is a failure, not a successful stubbed request.
}

test "native Start view stands where Classic's does, its tail over the button" {
    const t = std.testing;
    const entries = [_]@import("../start_menu/applications.zig").AppEntry{.{ .id = "alpha.desktop", .desktop_file_path = "/alpha.desktop", .name = "Alpha", .exec = "alpha" }};
    var app: App = .{ .worker = undefined, .catalog = &entries };
    defer app.deinit();
    var menu: Start = .{};
    defer menu.deinit();
    menu.show(&app);
    const output: Box = .{ .width = 1920, .height = 1080 };
    const inset = @import("metrics.zig").startButtonLeft();
    const pad: i32 = @intFromFloat(ui.theme.global.start_menu_left_pad);
    menu.position = .bottom;
    menu.layout(.{ .width = 1920, .height = 1032 }, .{ .x = inset, .y = 1038, .width = 36, .height = 36 }, output);
    // 12 px and the 16 px tail above the taskbar.
    try t.expectEqual(pad, menu.box.x);
    try t.expectEqual(@as(i32, 1032 - 12 - 16), menu.box.y + menu.box.height);
    try t.expectEqual(menu.box.y + menu.box.height - 1, menu.tip.y);
    var pixels: [34 * 17]u32 = @splat(0);
    try t.expect(menu.paintTip(&pixels, 34, 17, 1));
    // Wide at the panel, a point at the taskbar.
    try t.expect(pixels[34 + 4] != 0 and pixels[16 * 34 + 4] == 0 and pixels[16 * 34 + 17] != 0);
    menu.position = .top;
    menu.layout(.{ .y = 48, .width = 1920, .height = 1032 }, .{ .x = 900, .y = 6, .width = 36, .height = 36 }, output);
    try t.expectEqual(@as(i32, 48 + 12 + 16), menu.box.y);
    try t.expectEqual(pad + 900 - inset, menu.box.x);
    try t.expectEqual(menu.box.y - 16, menu.tip.y);
    menu.position = .left;
    menu.layout(.{ .x = 48, .width = 1872, .height = 1080 }, .{ .x = 6, .y = 6, .width = 36, .height = 36 }, output);
    try t.expectEqual(@as(i32, 60), menu.box.x);
    try t.expectEqual(@as(i32, 0), menu.tip.width);
}

test "native Start view Home follows visual sections and never selects a default launch" {
    const t = std.testing;
    const names = [_][]const u8{ "Files", "Firefox", "RediTerm", "Calculator", "Text Editor", "Maps", "Notes", "Clock", "Signal", "Photos", "Video", "LocalSend" };
    var entries: [names.len]@import("../start_menu/applications.zig").AppEntry = undefined;
    for (&entries, names) |*entry, name| entry.* = .{ .id = name, .name = name, .exec = "unused", .desktop_file_path = "/unused" };
    var app: App = .{ .worker = undefined, .catalog = &entries };
    defer app.deinit();
    var menu: Start = .{};
    defer menu.deinit();
    for (names[0..3]) |name| try t.expect(menu.history.toggle(name));
    for (0..9) |i| menu.history.remember(names[11 - i]);
    const work: Box = .{ .width = 800, .height = 560 };
    const anchor: Box = .{ .x = 10, .y = 560, .width = 40, .height = 40 };
    const output: Box = .{ .width = 800, .height = 600 };
    menu.show(&app);
    menu.layout(work, anchor, output);
    try t.expectEqual(@as(usize, 4), menu.columns);
    try t.expectEqual(names.len, menu.indices.len);
    for (menu.indices) |index| try t.expect(!findItem(&menu.root.?, index).?.kind.row.selected);
    try t.expect(menu.selectedTile() == null);
    menu.key(&app, c.XKB_KEY_Return, "", false, false);
    try t.expect(menu.open and menu.launch_token == 0 and menu.drill == null);
    const keys = [_]u32{ c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Down, c.XKB_KEY_Down, c.XKB_KEY_Up, c.XKB_KEY_Up, c.XKB_KEY_Up, c.XKB_KEY_Right, c.XKB_KEY_Left };
    for (keys, [_]usize{ 0, 3, 7, 11, 7, 3, 0, 1, 0 }) |sym, expected| {
        menu.key(&app, sym, "", false, false);
        menu.layout(work, anchor, output);
        for (menu.indices, 0..) |index, pos| {
            const tile = findItem(&menu.root.?, index).?;
            try t.expectEqual(pos == expected, tile.kind.row.selected);
            if (pos == expected) try t.expectEqualStrings(names[expected], menu.model.results[index].id);
        }
    }
    // Move Calculator below another recent, then remove its catalog entry.
    menu.key(&app, c.XKB_KEY_Down, "", false, false);
    menu.layout(work, anchor, output);
    menu.history.remember("Signal");
    menu.rebuild = true;
    menu.layout(work, anchor, output);
    try t.expectEqual(@as(?usize, 4), menu.selectedTile());
    var reduced: [11]@TypeOf(entries[0]) = undefined;
    @memcpy(reduced[0..3], entries[0..3]);
    @memcpy(reduced[3..], entries[4..]);
    app.catalog = &reduced;
    try t.expect(menu.sync(&app));
    menu.layout(work, anchor, output);
    try t.expect(menu.selectedTile() == null);
    menu.key(&app, c.XKB_KEY_Down, "", false, false);
    menu.layout(work, anchor, output);
    try t.expectEqual(@as(?usize, 0), menu.selectedTile());
    menu.key(&app, c.XKB_KEY_Tab, "", false, false);
    menu.layout(work, anchor, output);
    menu.key(&app, c.XKB_KEY_Tab, "", false, false);
    menu.layout(work, anchor, output);
    try t.expect(menu.showingHome() and menu.selectedTile() == null);
    menu.key(&app, c.XKB_KEY_Right, "", false, false);
    menu.layout(work, anchor, output);
    try t.expectEqual(@as(?usize, 0), menu.selectedTile());
    menu.key(&app, c.XKB_KEY_a, "a", false, false);
    menu.layout(work, anchor, output);
    menu.key(&app, c.XKB_KEY_BackSpace, "", false, false);
    menu.layout(work, anchor, output);
    try t.expect(menu.showingHome() and menu.selectedTile() == null);
}
