//! The client inspection snapshot (`ui/client_inspection.zig` wire types):
//! one bounded, read-only description of the window's actionable regions,
//! built from the same geometry painting and hit testing call. Every rect
//! below comes from a shared function — `header.rect`, `placeRect`,
//! `itemAt`'s inverse, `controlRect`, `menuRowRect`, `chooserRect`,
//! `terminalControl` — never from a second layout rule. Building a snapshot
//! changes no state: it only reads (a throwaway measurement surface for
//! breadcrumb widths is the only allocation of its own).
const std = @import("std");
const App = @import("app.zig").App;
const c = @import("c_gfx");
const header = @import("header.zig");
const app_layout = @import("app_layout.zig");
const app_places = @import("app_places.zig");
const app_sidebar_paint = @import("app_sidebar_paint.zig");
const app_git_sidebar = @import("app_git_sidebar.zig");
const app_audio_bar = @import("app_audio_bar.zig");
const app_audio_playlist = @import("app_audio_playlist.zig");
const app_menu = @import("app_menu.zig");
const app_dialog_buttons = @import("app_dialog_buttons.zig");
const app_model = @import("app_model.zig");
const app_terminal = @import("app_terminal.zig");
const inspection = @import("ui").client_inspection;

const Rect = inspection.Rect;
const Control = inspection.Control;
const Crumb = inspection.Crumb;
const SidebarRow = inspection.SidebarRow;
const Entry = inspection.Entry;
const MenuRow = inspection.MenuRow;
const DialogButton = inspection.DialogButton;
const PlayerControl = inspection.PlayerControl;
const PlaylistRow = inspection.PlaylistRow;
const Snapshot = inspection.Snapshot;

/// Rows of margin around the viewport the default entry window includes, so
/// a target one scroll step away is already described.
const viewport_margin_rows = 2;

fn conv(area: header.Rect) Rect {
    return .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h };
}

/// `text` duplicated into the snapshot's arena, cut to the wire bound on a
/// character boundary. Snapshots own every string they carry.
fn dup(allocator: std.mem.Allocator, text: []const u8) []const u8 {
    var end = @min(text.len, inspection.max_name);
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    const slice = text[0..end];
    const len = std.mem.indexOfScalar(u8, slice, 0) orelse slice.len;
    return allocator.dupe(u8, slice[0..len]) catch "";
}

/// Builds the snapshot into `allocator` (an arena the caller owns and frees
/// with the payload built from it). `entry_offset`/`entry_count` pick the
/// entry window; 0/0 asks for the viewport's visible rows with a small
/// margin. A large folder is a windowed view: `entries_total` is always the
/// whole count, `entries_offset` where the window starts.
pub fn build(self: *App, allocator: std.mem.Allocator, entry_offset: u32, entry_count: u32) ?Snapshot {
    var snapshot = Snapshot{
        .width = self.w,
        .height = self.h,
        .scale = self.scale,
        .folder = dup(allocator, self.history.current),
        .list_view = self.list_view,
        .location_field = conv(header.field(self.w, self.trashContext())),
        .toolbar = buildToolbar(self, allocator) catch return null,
        .breadcrumbs = buildCrumbs(self, allocator) catch return null,
        .sidebar_rows = buildSidebar(self, allocator) catch return null,
        .viewport = .{
            .x = @floatFromInt(self.sidebarWidth()),
            .y = @floatFromInt(self.viewTop()),
            .w = @floatFromInt(self.w - self.sidebarWidth()),
            .h = @floatFromInt(self.contentBottom() - self.viewTop()),
        },
        .entries = &.{},
        .entries_offset = 0,
        .entries_total = @intCast(self.items.items.len),
    };
    const window = entryWindow(self, entry_offset, entry_count);
    snapshot.entries = buildEntries(self, allocator, window) catch return null;
    snapshot.entries_offset = window.offset;

    buildAudioButtons(self, allocator, window, &snapshot) catch return null;
    buildPlayer(self, allocator, &snapshot) catch return null;
    buildPlaylist(self, allocator, &snapshot) catch return null;
    buildStatus(self, allocator, &snapshot) catch return null;
    buildTerminal(self, allocator, &snapshot) catch return null;
    buildMenu(self, allocator, &snapshot) catch return null;
    buildDialog(self, allocator, &snapshot) catch return null;
    buildChooser(self, allocator, &snapshot) catch return null;
    return snapshot;
}

const EntryWindow = struct { offset: u32, count: u32 };

/// Which entries one snapshot describes. An explicit range is taken as
/// asked (already bounded by the query's parser); the default window is the
/// viewport's rows plus a margin, clamped to one payload.
fn entryWindow(self: *App, entry_offset: u32, entry_count: u32) EntryWindow {
    const total: u32 = @intCast(self.items.items.len);
    if (entry_count > 0) {
        const offset = @min(entry_offset, total);
        return .{ .offset = offset, .count = @min(entry_count, total - offset) };
    }
    const rows: i32 = self.rowHeight();
    if (rows <= 0 or total == 0) return .{ .offset = 0, .count = @min(total, inspection.max_entries) };
    // The first row the viewport shows, from `itemAt`'s own arithmetic.
    const columns: i32 = @max(1, self.columns());
    const scrolled = @max(0, self.scroll_y - self.itemInset());
    const first_row = @divTrunc(scrolled, rows);
    const first = @min(@as(u32, @intCast(@as(usize, @intCast(first_row * columns)))), total);
    // Rows the viewport can hold, with a margin so a target one scroll step
    // away is already described.
    const viewport_rows: i32 = @divTrunc(self.contentBottom() - self.viewTop() + rows - 1, rows) + 2 * viewport_margin_rows;
    const count: u32 = @intCast(@as(usize, @intCast(viewport_rows * columns)));
    return .{ .offset = first, .count = @min(@min(count, inspection.max_entries), total - first) };
}

fn buildToolbar(self: *App, allocator: std.mem.Allocator) ![]Control {
    var list = std.ArrayList(Control).empty;
    errdefer list.deinit(allocator);
    const trash = self.trashContext();
    for (std.meta.tags(header.Action)) |action| {
        if (action == .trash and !header.trashInline(self.w, trash)) continue;
        if (action == .overflow and !header.overflowShown(self.w, trash)) continue;
        const area = header.rect(self.w, trash, action);
        if (area.w <= 0) continue;
        var body = conv(area);
        // The split buttons' chevron ends are their own targets (published
        // below): the chevron zones open the View and search-scope menus
        // instead of the body's action, so a body publishes without its
        // chevron — two actionable controls never share a rect.
        if ((action == .list and header.split_details) or action == .search) {
            body.w -= header.chevron_w;
        }
        try list.append(allocator, .{
            .id = try allocator.dupe(u8, @tagName(action)),
            .rect = body,
            .enabled = self.toolbarButtonEnabled(action),
        });
    }
    // The split buttons' chevron ends are their own targets: the View menu
    // and the search-scope menu open from them, not from the button body.
    if (header.split_details and header.band(self.w, trash) != .split) {
        const area = header.rect(self.w, trash, .list);
        try list.append(allocator, .{
            .id = "details_chevron",
            .rect = .{ .x = area.x + area.w - header.chevron_w, .y = area.y, .w = header.chevron_w, .h = area.h },
        });
    }
    const search = header.rect(self.w, trash, .search);
    try list.append(allocator, .{
        .id = "search_chevron",
        .rect = .{ .x = search.x + search.w - header.chevron_w, .y = search.y, .w = header.chevron_w, .h = search.h },
    });
    return list.toOwnedSlice(allocator);
}

fn buildCrumbs(self: *App, allocator: std.mem.Allocator) ![]Crumb {
    // The same throwaway measurement surface `breadcrumbs` uses when it has
    // no target: measuring never changes state.
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 1, 1) orelse return &.{};
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return &.{};
    defer c.cairo_destroy(cr);
    c.cairo_scale(cr, @floatFromInt(self.scale), @floatFromInt(self.scale));
    const layout = app_layout.crumbLayout(self, cr) orelse return &.{};

    var list = std.ArrayList(Crumb).empty;
    errdefer list.deinit(allocator);
    var x = layout.area.x - app_layout.crumb_padding;
    for (layout.first..layout.count) |i| {
        const right = @min(x + layout.widths[i] - @as(f64, if (i + 1 < layout.count) app_layout.crumb_separator_width else 0), layout.area.x + layout.area.w);
        try list.append(allocator, .{
            .index = @intCast(i),
            .path = try allocator.dupe(u8, layout.path[0..layout.ends[i]]),
            .rect = .{ .x = x, .y = layout.field.y + header.field_pad_y, .w = right - x, .h = layout.field.h - 2 * header.field_pad_y },
        });
        x += layout.widths[i];
    }
    return list.toOwnedSlice(allocator);
}

/// A sidebar row's on-screen rect: `placeRect`'s legacy per-section space
/// translated by the accordion card, exactly as `sidebarBodyY` maps pointer
/// positions back. Devices sit in the Drives card; the Places card holds
/// built-ins and pins.
fn translated(self: *App, index: usize, card: app_model.SidebarCardGeometry, source_top: i32) header.Rect {
    const area = self.placeRect(index);
    const ty: f64 = @floatFromInt(card.y + card.header_height - source_top);
    return .{ .x = area.x, .y = area.y + ty, .w = area.w, .h = area.h };
}

fn buildSidebar(self: *App, allocator: std.mem.Allocator) ![]SidebarRow {
    var list = std.ArrayList(SidebarRow).empty;
    errdefer list.deinit(allocator);
    const layout = self.sidebarLayout();
    const viewport = self.sidebarViewport();

    // Section headers and the Places bookmark lock.
    const section_ids = [_][]const u8{ "places", "disks", "git" };
    for (layout.cards, 0..) |card, i| {
        const bounds = app_sidebar_paint.sidebarHeaderBounds(self, card) orelse continue;
        try list.append(allocator, .{
            .kind = .section_header,
            .id = section_ids[i],
            .rect = conv(bounds),
            .visible = card.visible,
        });
    }
    if (self.bookmarkLockRect()) |lock| {
        try list.append(allocator, .{
            .kind = .bookmark_lock,
            .id = "bookmarks_lock",
            .rect = conv(lock),
        });
    }

    // Built-ins and pins in the Places card's translated space.
    const places_card = layout.cards[@backingInt(app_model.SidebarSection.places)];
    const places_source: i32 = self.contentTop() - self.sidebar_scroll;
    for (0..self.deviceBase()) |i| {
        if (!self.placeVisible(i)) continue;
        const rect = translated(self, i, places_card, places_source);
        const kind: inspection.RowKind = switch (self.rowKind(i)) {
            .builtin => .builtin,
            .pin => .pin,
            .device => continue, // devices live in the Drives card below
        };
        const id = switch (self.rowKind(i)) {
            .builtin => App.places[i],
            .pin => |j| self.pins.items.items[j].path,
            .device => unreachable,
        };
        try list.append(allocator, .{
            .kind = kind,
            .id = dup(allocator, id),
            .rect = conv(rect),
            .visible = intersects(rect, viewport),
        });
    }

    // Devices and their eject buttons in the Drives card's space.
    const disks_card = layout.cards[@backingInt(app_model.SidebarSection.disks)];
    const disks_source: i32 = self.deviceBodyOrigin();
    for (self.deviceBase()..self.rowCount()) |i| {
        if (!self.placeVisible(i)) continue;
        const rect = translated(self, i, disks_card, disks_source);
        const volume = self.deviceAt(i) orelse continue;
        try list.append(allocator, .{
            .kind = .device,
            .id = dup(allocator, volume.id),
            .rect = conv(rect),
            .visible = intersects(rect, viewport),
        });
        if (volume.mount != null) {
            const eject = self.ejectRect(i);
            try list.append(allocator, .{
                .kind = .eject,
                .id = dup(allocator, volume.id),
                .rect = .{ .x = eject.x, .y = eject.y + (rect.y - self.placeRect(i).y), .w = eject.w, .h = eject.h },
                .visible = intersects(rect, viewport),
            });
        }
    }

    // The Git card, already in accordion coordinates.
    if (app_git_sidebar.gitCardShown(self)) {
        for (0..self.gitRowCount()) |i| {
            const rect = self.gitRowRect(i);
            const kind = app_git_sidebar.gitRowKind(self, i);
            const id: []const u8 = switch (kind) {
                .repository => blk: {
                    const repo = self.foundRepository() orelse break :blk "";
                    break :blk repo.root;
                },
                .branch => |row| blk: {
                    const repo = self.foundRepository() orelse break :blk "";
                    break :blk app_git_sidebar.gitBranchRow(repo, row).name;
                },
                .reason => "",
            };
            try list.append(allocator, .{
                .kind = switch (kind) {
                    .repository => .git_repository,
                    .branch => .git_branch,
                    .reason => .git_reason,
                },
                .id = dup(allocator, id),
                .rect = conv(rect),
                .visible = intersects(rect, viewport),
            });
        }
    }
    return list.toOwnedSlice(allocator);
}

fn intersects(area: header.Rect, viewport: header.Rect) bool {
    return area.x < viewport.x + viewport.w and area.x + area.w > viewport.x and
        area.y < viewport.y + viewport.h and area.y + area.h > viewport.y;
}

/// One entry's hit rectangle — the exact region `itemAt` resolves to this
/// index: the cell minus the 20 px gutters painting leaves between cards.
fn entryRect(self: *App, index: usize) header.Rect {
    const cols = self.columns();
    const cell = self.cellWidth();
    const i: i32 = @intCast(index);
    return .{
        .x = @floatFromInt(self.sidebarWidth() + self.itemLeftInset() + @mod(i, cols) * cell),
        .y = @floatFromInt(self.viewTop() + self.itemInset() + @divTrunc(i, cols) * self.rowHeight() - self.scroll_y),
        .w = @floatFromInt(cell - 20),
        .h = @floatFromInt(self.cardHeight()),
    };
}

fn buildEntries(self: *App, allocator: std.mem.Allocator, window: EntryWindow) ![]Entry {
    var list = std.ArrayList(Entry).empty;
    errdefer list.deinit(allocator);
    const viewport: header.Rect = .{
        .x = @floatFromInt(self.sidebarWidth()),
        .y = @floatFromInt(self.viewTop()),
        .w = @floatFromInt(self.w - self.sidebarWidth()),
        .h = @floatFromInt(self.contentBottom() - self.viewTop()),
    };
    var index: u32 = window.offset;
    while (index < window.offset + window.count) : (index += 1) {
        const item = self.items.items[index];
        const rect = entryRect(self, index);
        try list.append(allocator, .{
            .name = dup(allocator, item.text()),
            .path = dup(allocator, item.path),
            .rect = conv(rect),
            .is_dir = item.is_dir,
            .selected = item.selected,
            .enabled = !item.missing,
            // An explicit range may describe rows off screen; the flag says
            // which rows the viewport currently shows.
            .visible = intersects(rect, viewport),
        });
    }
    return list.toOwnedSlice(allocator);
}

/// The play/pause overlay on an audio row (`app_audio.buttonRect`, the only
/// hit function for it), published for the rows the entry window already
/// describes. Identity is the entry's own name and path.
fn buildAudioButtons(self: *App, allocator: std.mem.Allocator, window: EntryWindow, snapshot: *Snapshot) !void {
    var list = std.ArrayList(inspection.AudioButton).empty;
    errdefer list.deinit(allocator);
    const viewport: header.Rect = .{
        .x = @floatFromInt(self.sidebarWidth()),
        .y = @floatFromInt(self.viewTop()),
        .w = @floatFromInt(self.w - self.sidebarWidth()),
        .h = @floatFromInt(self.contentBottom() - self.viewTop()),
    };
    var index: u32 = window.offset;
    while (index < window.offset + window.count) : (index += 1) {
        const rect = self.audioButtonRect(index) orelse continue;
        const item = self.items.items[index];
        try list.append(allocator, .{
            .name = dup(allocator, item.text()),
            .path = dup(allocator, item.path),
            .rect = conv(rect),
            .visible = intersects(rect, viewport),
        });
    }
    snapshot.audio_buttons = try list.toOwnedSlice(allocator);
}

fn buildPlayer(self: *App, allocator: std.mem.Allocator, snapshot: *Snapshot) !void {
    const area = app_audio_bar.rect(self) orelse return;
    snapshot.player_section = conv(area);
    var list = std.ArrayList(PlayerControl).empty;
    errdefer list.deinit(allocator);
    for (std.meta.tags(app_audio_bar.Id)) |id| {
        const rect = app_audio_bar.controlRect(self, id) orelse continue;
        try list.append(allocator, .{
            .id = try allocator.dupe(u8, @tagName(id)),
            .rect = conv(rect),
            .enabled = app_audio_bar.enabled(self, id),
        });
    }
    snapshot.player_controls = try list.toOwnedSlice(allocator);
}

fn buildPlaylist(self: *App, allocator: std.mem.Allocator, snapshot: *Snapshot) !void {
    const area = app_audio_playlist.region(self) orelse return;
    snapshot.playlist_close = if (app_audio_playlist.closeRect(self)) |rect| conv(rect) else null;
    // The visible row `visible` draws the queue entry `first + visible`,
    // exactly as `rowAt` reads clicks back: a scrolled queue describes the
    // tracks a click at each row would actually play, never the queue's
    // first entries at those positions.
    const visible_rows = app_audio_playlist.rows(self);
    const first = self.audio_bar.playlist_first;
    const list = self.audio_bar.playlist orelse return;
    var rows = std.ArrayList(PlaylistRow).empty;
    errdefer rows.deinit(allocator);
    var visible: usize = 0;
    while (visible < visible_rows and first + visible < list.count()) : (visible += 1) {
        const index = first + visible;
        try rows.append(allocator, .{
            .id = dup(allocator, list.id(index)),
            .path = dup(allocator, list.path(index)),
            .rect = conv(app_audio_playlist.rowRect(self, area, visible)),
            .selected = self.audio_bar.playlist_selected == index,
        });
    }
    snapshot.playlist = try rows.toOwnedSlice(allocator);
}

fn buildStatus(self: *App, allocator: std.mem.Allocator, snapshot: *Snapshot) !void {
    var list = std.ArrayList(Control).empty;
    errdefer list.deinit(allocator);
    if (self.statusMediaRect()) |rect| {
        try list.append(allocator, .{ .id = "playlist_media", .rect = conv(rect) });
    }
    snapshot.status_segments = try list.toOwnedSlice(allocator);
}

fn buildTerminal(self: *App, allocator: std.mem.Allocator, snapshot: *Snapshot) !void {
    if (!self.terminal.visible) return;
    var list = std.ArrayList(Control).empty;
    errdefer list.deinit(allocator);
    const ids = [_][]const u8{ "terminal_toggle", "terminal_collapse", "terminal_external", "terminal_restart" };
    for (ids, 0..) |id, index| {
        const rect = app_terminal.terminalControl(self, index);
        if (rect.w <= 0) continue;
        try list.append(allocator, .{ .id = try allocator.dupe(u8, id), .rect = conv(rect) });
    }
    snapshot.terminal_controls = try list.toOwnedSlice(allocator);
}

fn buildMenu(self: *App, allocator: std.mem.Allocator, snapshot: *Snapshot) !void {
    const kind = self.menu orelse return;
    var rows = std.ArrayList(MenuRow).empty;
    errdefer rows.deinit(allocator);
    // `menuLabels`' count, not `validatedMenuCount`: building a snapshot
    // must not change state, and the validation's only other act is
    // dismissing a menu whose rows changed under it. The ids below come
    // from the same action lists `runMenu` dispatches on, so a stale row
    // reports what a click would do (nothing, after its own fence).
    for (0..self.menuLabels().len) |row| {
        const id = app_menu.menuActionId(self, row) orelse continue;
        try rows.append(allocator, .{
            .id = dup(allocator, id),
            .rect = conv(self.menuRowRect(row)),
            .enabled = !self.menuDisabled(row),
        });
    }
    snapshot.menu = .{ .kind = try allocator.dupe(u8, @tagName(kind)), .rows = try rows.toOwnedSlice(allocator) };
}

/// The shared small-dialog footers (`app_dialog_buttons.Footer`); the hosts
/// with their own geometry (Open With, Git commit, the archive dialogs, the
/// rename card) publish their own controls in the stage that migrates their
/// tests. Properties publishes now: its tests drive the title drag, the
/// permission cells and the footer by identity.
fn buildDialog(self: *App, allocator: std.mem.Allocator, snapshot: *Snapshot) !void {
    const dlg = self.dialog orelse return;
    if (dlg.kind == .properties) {
        const state = &(self.dialog.?.properties orelse return);
        try buildPropertiesDialog(self, state, allocator, snapshot);
        return;
    }
    if (dlg.kind == .open_with) {
        const state = &(self.dialog.?.applications orelse return);
        try buildOpenWithDialog(self, state, allocator, snapshot);
        return;
    }
    switch (dlg.kind) {
        .open_with, .trash_properties, .trash_confirm, .git_commit, .create_archive, .archive_password, .rename, .git_switch => {
            snapshot.dialog = .{ .kind = try allocator.dupe(u8, @tagName(dlg.kind)), .buttons = &.{} };
            return;
        },
        else => {},
    }
    const footer = app_dialog_buttons.Footer.init(self);
    var buttons = std.ArrayList(DialogButton).empty;
    errdefer buttons.deinit(allocator);
    for (std.meta.tags(app_dialog_buttons.FooterAction)) |action| {
        const rect = footer.box(action) orelse continue;
        try buttons.append(allocator, .{
            .id = try allocator.dupe(u8, @tagName(action)),
            .rect = conv(rect),
        });
    }
    snapshot.dialog = .{ .kind = try allocator.dupe(u8, @tagName(dlg.kind)), .buttons = try buttons.toOwnedSlice(allocator) };
}

/// The Properties card's actionable regions, from its own geometry: the
/// title drag band (without the close button it carries), the footer and
/// the nine permission cells by their Unix meaning (the same cell order
/// the dialog's hit testing reads). A cell scrolled off the card is
/// absent, never invisible — a strict helper must refuse it.
fn buildPropertiesDialog(self: *App, state: *const @import("properties.zig").State, allocator: std.mem.Allocator, snapshot: *Snapshot) !void {
    const geo = state.geometry(self.w, self.h);
    const box = geo.box;
    const metrics: @import("ui").window_chrome.Metrics = .{};
    var buttons = std.ArrayList(DialogButton).empty;
    errdefer buttons.deinit(allocator);
    // The card's geometry is local to its box (that is how `hit` reads
    // pointers back); published rects are translated to window space.
    try buttons.append(allocator, .{
        .id = "title",
        .rect = .{
            .x = box.x,
            .y = box.y,
            .w = geo.close.x,
            .h = @floatFromInt(metrics.titlebarHeight()),
        },
    });
    try buttons.append(allocator, .{
        .id = "close",
        .rect = .{ .x = box.x + geo.close.x, .y = box.y + geo.close.y, .w = geo.close.w, .h = geo.close.h },
    });
    if (state.selection.len == 0) {
        try buttons.append(allocator, .{
            .id = "open",
            .rect = .{ .x = box.x + geo.open.x, .y = box.y + geo.open.y, .w = geo.open.w, .h = geo.open.h },
        });
    }
    const permission_ids = [9][]const u8{
        "owner_read",    "group_read",    "others_read",
        "owner_write",   "group_write",   "others_write",
        "owner_execute", "group_execute", "others_execute",
    };
    for (permission_ids, 0..) |id, cell| {
        const rect = geo.permission(cell);
        // A cell scrolled off the card is absent, never invisible — a
        // strict helper must refuse it.
        if (rect.y + rect.h <= 0 or rect.y >= box.h) continue;
        // A published centre must reach the same cell through the real
        // modal hit test (which also excludes its header and footer).
        const hit = state.hit(self.w, self.h, box.x + rect.x + rect.w / 2, box.y + rect.y + rect.h / 2);
        if (hit != .permission or hit.permission != cell) continue;
        try buttons.append(allocator, .{
            .id = id,
            .rect = .{ .x = box.x + rect.x, .y = box.y + rect.y, .w = rect.w, .h = rect.h },
            .enabled = state.permissionActionEnabled(),
        });
    }
    snapshot.dialog = .{ .kind = "properties", .buttons = try buttons.toOwnedSlice(allocator) };
}

/// The Open With card's pointer controls, from its own geometry: the title
/// drag band, the header close and the footer actions. The app rows and the
/// search field stay keyboard-driven in the suites that use them.
fn buildOpenWithDialog(self: *App, state: *const @import("open_with.zig").State, allocator: std.mem.Allocator, snapshot: *Snapshot) !void {
    const geo = state.geometry(self.w, self.h);
    const box = geo.box;
    const metrics: @import("ui").window_chrome.Metrics = .{};
    var buttons = std.ArrayList(DialogButton).empty;
    errdefer buttons.deinit(allocator);
    // The card's geometry is local to its box (that is how its hit testing
    // reads pointers back); published rects are translated to window space.
    try buttons.append(allocator, .{
        .id = "title",
        .rect = .{
            .x = box.x,
            .y = box.y,
            .w = geo.close.x,
            .h = @floatFromInt(metrics.titlebarHeight()),
        },
    });
    const translateRect = struct {
        fn rect(base: @import("ui").cairo.Rect, at: @import("ui").cairo.Rect) ?inspection.Rect {
            if (at.w <= 0 or at.h <= 0) return null;
            return .{ .x = base.x + at.x, .y = base.y + at.y, .w = at.w, .h = at.h };
        }
    }.rect;
    if (translateRect(box, geo.close)) |rect| {
        try buttons.append(allocator, .{ .id = "close", .rect = rect });
    }
    if (translateRect(box, geo.cancel)) |rect| {
        try buttons.append(allocator, .{ .id = "cancel", .rect = rect });
    }
    if (translateRect(box, geo.open)) |rect| {
        try buttons.append(allocator, .{ .id = "open", .rect = rect, .enabled = state.hasSelection() });
    }
    if (state.shortcut_catalog == null and geo.rows > 0) {
        if (translateRect(box, geo.remember)) |rect| {
            try buttons.append(allocator, .{ .id = "remember", .rect = rect, .enabled = state.canRemember() });
        }
        if (translateRect(box, geo.more)) |rect| {
            try buttons.append(allocator, .{ .id = "more", .rect = rect });
        }
    }
    snapshot.dialog = .{ .kind = "open_with", .buttons = try buttons.toOwnedSlice(allocator) };
}

fn buildChooser(self: *App, allocator: std.mem.Allocator, snapshot: *Snapshot) !void {
    const opts = self.chooser orelse return;
    var controls = std.ArrayList(inspection.ChooserControl).empty;
    errdefer controls.deinit(allocator);
    const names = [_][]const u8{ "filename", "accept", "cancel", "filter" };
    for (names, 0..) |name, index| {
        const rect = self.chooserRect(index);
        if (rect.w <= 0) continue;
        try controls.append(allocator, .{ .id = try allocator.dupe(u8, name), .rect = conv(rect) });
    }
    for (opts.choices, 0..) |choice, i| {
        const rect = self.chooserRect(4 + i);
        if (rect.w <= 0) continue;
        try controls.append(allocator, .{ .id = try allocator.dupe(u8, choice.id), .rect = conv(rect) });
    }
    snapshot.chooser = .{ .controls = try controls.toOwnedSlice(allocator) };
}
