//! Audio > Event sounds: the sound theme, what is heard, and a preview of
//! each. The compositor plays the previews, so they sound exactly like the
//! event. The themes are read on the config lane, never while drawing.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const Server = @import("../Host.zig");
const panel = @import("../panel.zig");
const catalog = @import("../../audio/sound_catalog.zig");
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const save = @import("config").setting_save;
const Event = catalog.Event;
const W = ui.layout.Widget;
const gpa = @import("memory").gpa;

/// The sounds RediWM plays by itself, in the order of the page. The others
/// of the catalog are for `play_sound`.
const rows = [_]struct { event: Event, title: i18n.Message }{
    .{ .event = .bell, .title = i18n.msg("System bell") },
    .{ .event = .@"desktop-login", .title = i18n.msg("Sign in") },
    .{ .event = .@"desktop-logout", .title = i18n.msg("Sign out") },
    .{ .event = .@"screen-lock", .title = i18n.msg("Screen locked") },
    .{ .event = .@"screen-unlock", .title = i18n.msg("Screen unlocked") },
    .{ .event = .@"window-open", .title = i18n.msg("Window opened") },
    .{ .event = .@"window-close", .title = i18n.msg("Window closed") },
    .{ .event = .@"window-maximize", .title = i18n.msg("Window maximized") },
    .{ .event = .@"window-minimize", .title = i18n.msg("Window minimized") },
    .{ .event = .@"dialog-information", .title = i18n.msg("Notification") },
    .{ .event = .@"message-new-instant", .title = i18n.msg("New chat message") },
    .{ .event = .@"message-new-email", .title = i18n.msg("New email") },
    .{ .event = .complete, .title = i18n.msg("Transfer finished") },
    .{ .event = .@"dialog-warning", .title = i18n.msg("Urgent notification") },
    .{ .event = .@"dialog-error", .title = i18n.msg("Error") },
    .{ .event = .@"battery-low", .title = i18n.msg("Low battery") },
    .{ .event = .@"power-plug", .title = i18n.msg("Charger connected") },
    .{ .event = .@"power-unplug", .title = i18n.msg("Charger disconnected") },
    .{ .event = .@"device-added", .title = i18n.msg("Device connected") },
    .{ .event = .@"device-removed", .title = i18n.msg("Device disconnected") },
    .{ .event = .@"audio-volume-change", .title = i18n.msg("Volume changed") },
};

/// One reading of the disk.
const Listing = struct {
    arena: std.heap.ArenaAllocator,
    theme: []const u8,
    themes: []const catalog.Installed = &.{},
    player: bool = false,
    found: std.EnumSet(Event) = .empty,
};

pub const Section = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    root: W = undefined,
    listing: ?Listing = null,
    loading: bool = false,
    /// Read again: the page was closed, so a theme may have been installed.
    stale: bool = true,
    /// The ids behind the theme menu, in its order.
    values: []const []const u8 = &.{},
    message: []const u8 = "",

    pub fn deinit(section: *Section) void {
        if (section.listing) |*listing| listing.arena.deinit();
        section.arena.deinit();
    }

    /// Another page is shown.
    pub fn leave(section: *Section) void {
        section.stale = true;
        section.message = "";
    }
};

pub fn build(section: *Section, cc: *panel.ControlCenter) void {
    refresh(section, cc.server);
    _ = section.arena.reset(.retain_capacity);
    section.values = &.{};
    section.root = tree(section, cc, section.arena.allocator()) catch panel.outOfMemory();
}

fn tree(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    const cfg = &cc.server.config.compositor;
    const prefs: catalog.Prefs = .of(cfg, "C");
    var children: std.ArrayList(W) = .empty;
    try children.append(a, panel.sectionTitle(i18n.tr("Event sounds")));
    try children.append(a, try switchRow(cc, a, i18n.tr("Allow event sounds"), i18n.tr("Turned off, the bell is silent too."), "sound_enabled", cfg.sound_enabled, allowChanged));
    try children.append(a, try switchRow(cc, a, i18n.tr("Play sounds for desktop events"), i18n.tr("Signing in and out, power, devices, volume and notifications. Do not disturb keeps them silent."), "automatic_sounds", cfg.automatic_sounds, automaticChanged));
    try children.append(a, try themeRow(section, cc, a, cfg.sound_theme));
    if (try status(section, a)) |text| {
        var note = panel.description(text);
        note.name = "event_sounds_status";
        try children.append(a, note);
    }
    for (rows, 0..) |row, i| {
        const found = if (section.listing) |*listing| listing.found.contains(row.event) else true;
        const controls = try a.create([2]W);
        controls.* = .{
            .{ .kind = .{ .button = .{
                .label = i18n.tr("Play"),
                .leading_icon = .play,
                .owner = cc,
                .id = i,
                .on_click = preview,
                .state = if (found) .idle else .disabled,
            } }, .height = .{ .fixed = panel.metrics.control_height } },
            .{ .name = try std.fmt.allocPrint(a, "sound_{t}", .{row.event}), .kind = .{ .toggle = .{ .on = !prefs.mutes(row.event), .owner = cc, .id = i, .on_change = eventChanged } }, .width = .{ .fixed = panel.metrics.switch_width }, .height = .{ .fixed = panel.metrics.control_height } },
        };
        controls[0].name = try std.fmt.allocPrint(a, "preview_{t}", .{row.event});
        try children.append(a, try panel.allocatedRow(a, row.title.get(), .{ .kind = .container, .direction = .row, .@"align" = .center, .gap = panel.metrics.row_gap, .children = controls }));
    }
    var result = panel.card(children.items);
    result.name = "event_sounds";
    return result;
}

fn switchRow(cc: *panel.ControlCenter, a: std.mem.Allocator, title: []const u8, detail: []const u8, name: []const u8, on: bool, changed: *const fn (?*anyopaque, usize, bool) void) !W {
    const text = try a.create([2]W);
    const children = try a.create([2]W);
    children.* = .{ panel.rowText(text, title, detail), .{ .name = name, .kind = .{ .toggle = .{ .on = on, .owner = cc, .on_change = changed } } } };
    return panel.settingRow(children);
}

fn themeRow(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator, chosen: []const u8) !W {
    var labels: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    var selected: ?usize = null;
    // Copied: a new reading replaces the listing while this tree is shown.
    if (section.listing) |*listing| for (listing.themes) |theme| {
        if (std.mem.eql(u8, theme.id, chosen)) selected = values.items.len;
        try labels.append(a, try a.dupe(u8, theme.name));
        try values.append(a, try a.dupe(u8, theme.id));
    };
    if (selected == null) {
        selected = values.items.len;
        try labels.append(a, if (section.listing == null) try a.dupe(u8, chosen) else try i18n.allocPrint(a, i18n.tr("Unavailable: {name}"), .{ .name = chosen }));
        try values.append(a, try a.dupe(u8, chosen));
    }
    section.values = values.items;
    return panel.allocatedRow(a, i18n.tr("Sound theme"), .{
        .name = "sound_theme",
        .kind = .{ .select = .{ .labels = labels.items, .selected = selected.?, .owner = cc, .on_change = themeChanged } },
    });
}

fn status(section: *const Section, a: std.mem.Allocator) !?[]const u8 {
    if (section.message.len > 0) return section.message;
    const listing = if (section.listing) |*value| value else return null;
    if (!listing.player) return try i18n.allocPrint(a, i18n.tr("No sound can be played: the program {name} is not installed."), .{ .name = "paplay" });
    for (rows) |row| {
        if (listing.found.contains(row.event)) return null;
    }
    return i18n.tr("This theme has no sounds for these events, and no other theme replaces them.");
}

// ----- reading the themes -----

fn refresh(section: *Section, server: *Server) void {
    if (section.loading) return;
    const chosen = server.config.compositor.sound_theme;
    if (!section.stale) if (section.listing) |*listing| if (std.mem.eql(u8, listing.theme, chosen)) return;
    const disk = server.config_disk orelse return;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    submit(server, disk, &arena, chosen) catch return arena.deinit();
    section.loading = true;
    section.stale = false;
}

fn submit(server: *Server, disk: anytype, arena: *std.heap.ArenaAllocator, chosen: []const u8) !void {
    const a = arena.allocator();
    const theme = try a.dupe(u8, chosen);
    const locale = try a.dupe(u8, i18n.chosen(server.config.region.language, server.environ));
    try disk.submit(Reading, .{ .environ = server.environ, .locale = locale, .listing = .{ .arena = arena.*, .theme = theme } });
}

const Reading = struct {
    environ: std.process.Environ,
    locale: []const u8,
    listing: ?Listing,

    pub fn run(self: *Reading, io: std.Io) void {
        const listing = &self.listing.?;
        read(listing, .{ .io = io, .environ = self.environ, .prefs = .{ .theme = listing.theme, .locale = self.locale } }) catch {};
    }

    fn read(listing: *Listing, context: catalog.Context) !void {
        const a = listing.arena.allocator();
        listing.themes = try catalog.installed(context, a);
        const result = try catalog.inspect(context, a);
        listing.player = result.player_available;
        for (std.enums.values(Event), result.events) |event, row| if (row.available) listing.found.insert(event);
    }

    pub fn complete(self: *Reading, server: *Server) void {
        const cc = server.input.open_control_center orelse return;
        const section = &cc.event_sounds;
        section.loading = false;
        if (section.listing) |*old| old.arena.deinit();
        section.listing = self.listing;
        self.listing = null;
        if (cc.showingPage(.audio)) cc.refresh();
    }

    pub fn deinit(self: *Reading) void {
        if (self.listing) |*listing| listing.arena.deinit();
    }
};

// ----- changes -----

fn fromOwner(owner: ?*anyopaque) ?*panel.ControlCenter {
    return @ptrCast(@alignCast(owner orelse return null));
}

fn say(server: *Server, message: []const u8) void {
    const cc = server.input.open_control_center orelse return;
    cc.event_sounds.message = message;
    cc.refresh();
}

/// Shown at once, as the next change is made from it; taken back if the file
/// could not be written.
fn change(server: *Server, comptime key: []const u8, value: anytype) void {
    const Value = @TypeOf(value);
    const Saved = struct {
        fn done(target: *Server, before: Value, result: anyerror!void) void {
            result catch |err| {
                std.log.warn("could not save {s}: {}", .{ key, err });
                @field(target.config.compositor, key) = save_jobs.copy(target.config.arena.allocator(), before) catch return;
                return say(target, i18n.tr("Could not save the sound setting."));
            };
            say(target, "");
        }
    };
    const cfg = &server.config.compositor;
    const before = @field(cfg, key);
    @field(cfg, key) = save_jobs.copy(server.config.arena.allocator(), value) catch return say(server, i18n.tr("Could not save the sound setting."));
    save_jobs.queueWith(server, save.saveCompositor, .{ key, value }, .{}, before, Saved.done) catch |err| Saved.done(server, before, err);
}

fn allowChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const cc = fromOwner(owner) orelse return;
    change(cc.server, "sound_enabled", on);
}

fn automaticChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const cc = fromOwner(owner) orelse return;
    change(cc.server, "automatic_sounds", on);
}

fn themeChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc = fromOwner(owner) orelse return;
    if (index >= cc.event_sounds.values.len) return;
    change(cc.server, "sound_theme", cc.event_sounds.values[index]);
    cc.refresh();
}

fn eventChanged(owner: ?*anyopaque, id: usize, on: bool) void {
    const cc = fromOwner(owner) orelse return;
    if (id >= rows.len) return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const names = without(arena.allocator(), cc.server.config.compositor.sound_disabled_events, rows[id].event, on) catch return;
    change(cc.server, "sound_disabled_events", names);
}

/// The list with `event` left out once, or not at all. Other names stay,
/// also those this version does not know.
fn without(a: std.mem.Allocator, listed: []const []const u8, event: Event, on: bool) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (listed) |name| if (Event.parse(name) != event) try names.append(a, name);
    if (!on) try names.append(a, @tagName(event));
    return names.items;
}

fn preview(owner: ?*anyopaque, id: usize) void {
    const cc = fromOwner(owner) orelse return;
    if (id >= rows.len) return;
    cc.server.link.act(.{ .preview_sound = @tagName(rows[id].event) }, previewed);
}

fn previewed(server: *Server, result: anyerror!void) void {
    say(server, if (result) |_| "" else |err| switch (err) {
        error.SoundPlayersBusy, error.SoundQueueFull => i18n.tr("Wait until a sound has ended."),
        error.SoundEventDisabled => i18n.tr("The theme keeps this event silent."),
        error.SoundEventUnavailable => i18n.tr("The theme has no sound for this event."),
        else => i18n.tr("The sound could not be played."),
    });
}

test "event sound switches keep other names and both spellings of the bell" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const off = try without(a, &.{ "complete", "from-the-future" }, .bell, false);
    try t.expectEqual(3, off.len);
    try t.expectEqualStrings("bell", off[2]);
    const on = try without(a, &.{ "bell-terminal", "bell", "from-the-future" }, .bell, true);
    try t.expectEqual(1, on.len);
    try t.expectEqualStrings("from-the-future", on[0]);
}
