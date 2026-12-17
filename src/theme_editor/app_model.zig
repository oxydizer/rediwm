//! The theme editor's state changes: packs (list, open, save, delete),
//! the Save As / Delete / Discard prompts, edits to the draft and the preview
//! session. Methods of `App` (`app.zig`).
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const c = @import("c_gfx");
const theme_pack = @import("config").theme_pack;
const cairo = ui.cairo;
const theme = ui.theme;
const catalogue = ui.theme_catalogue;
const W = ui.layout.Widget;
const tr = i18n.tr;
const packs = @import("packs.zig");
const material = @import("material.zig");
const items = @import("items.zig");
const toml_view = @import("toml_view.zig");
const preview_session = @import("preview_session.zig");
const pages = @import("../widget_factory/pages.zig");
const gallery = @import("../widget_factory/gallery.zig");
const app = @import("app.zig");
const App = app.App;
const Tab = app.Tab;
const Prompt = app.Prompt;
const Action = app.Action;
const a = app.a;
const bar_height = app.bar_height;
const tabs_height = app.tabs_height;
const prompt_height = app.prompt_height;
const margin = app.margin;
const panel_share = app.panel_share;
const preview_delay_ms = app.preview_delay_ms;

pub fn reloadPacks(self: *App) void {
    // The opened pack's strings live here too: keep them in a fresh copy.
    var next = std.heap.ArenaAllocator.init(a);
    const pa = next.allocator();
    const list: []theme_pack.Pack = @constCast(theme_pack.list(pa, self.io, self.env, self.config_path) catch &.{});
    std.mem.sort(theme_pack.Pack, list, {}, struct {
        fn less(_: void, x: theme_pack.Pack, y: theme_pack.Pack) bool {
            if (x.user_installed != y.user_installed) return x.user_installed;
            return std.ascii.lessThanIgnoreCase(x.name, y.name);
        }
    }.less);
    const labels = pa.alloc([]const u8, list.len) catch {
        next.deinit();
        return;
    };
    for (labels, list) |*label, pack| label.* = if (pack.user_installed) (std.fmt.allocPrint(pa, "{s} — {s}", .{ pack.name, tr("yours") }) catch pack.name) else pack.name;
    if (self.source) |source| self.source = copySource(pa, source) catch null;
    self.packs_arena.deinit();
    self.packs_arena = next;
    self.list = list;
    self.labels = labels;
    if (self.source) |source| self.selected = self.indexOf(source.meta.id) orelse self.selected;
    self.rebuild_chrome = true;
}

pub fn indexOf(self: *const App, id: []const u8) ?usize {
    for (self.list, 0..) |pack, index| if (std.mem.eql(u8, pack.id, id)) return index;
    return null;
}

pub fn open(self: *App, index: usize) void {
    if (index >= self.list.len) return;
    const pack = self.list[index];
    self.selected = index;
    self.closePicker();
    self.source = packs.Source.of(self.packs_arena.allocator(), pack) catch null;
    self.draft.reset(pack.tokens);
    self.saved_revision = self.draft.revision;
    self.toml.set("", true);
    self.rebuild_panel = true;
    self.rebuild_chrome = true;
    self.scheduleSession();
    self.setStatus(false, "");
}

pub fn unsaved(self: *const App) bool {
    return self.draft.revision != self.saved_revision and self.draft.dirty();
}

/// The pack text for the draft, as Save writes it (`meta` given).
pub fn packText(self: *App, out: *std.ArrayList(u8), meta: packs.Meta, root: []const u8) !void {
    const source = self.source orelse return error.NothingOpen;
    try packs.write(a, out, meta, self.draft.tokens, source.carried, root);
}

pub fn save(self: *App) void {
    const source = self.source orelse return;
    if (!source.user_installed) return self.openPrompt(.save_as);
    self.saveAs(source.meta);
}

pub fn saveAs(self: *App, meta: packs.Meta) void {
    const source = self.source orelse return;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const sa = arena.allocator();
    const dir = packs.userPackDir(sa, self.env, meta.id) catch |err| return self.failed(tr("Could not save"), err);
    var text: std.ArrayList(u8) = .empty;
    // Assets stay where they were until the copy below; the icon is
    // written relative to the pack it came from.
    self.packText(&text, meta, source.root) catch |err| return self.failed(tr("Could not save"), err);
    _ = packs.save(sa, self.io, self.env, meta.id, text.items, source.root) catch |err| return self.failed(tr("Could not save"), err);
    // From now on the draft belongs to the saved pack.
    var moved = source;
    moved.meta = meta;
    moved.root = dir;
    moved.user_installed = true;
    self.source = moved;
    self.reloadPacks();
    self.saved_revision = self.draft.revision;
    self.draft.opened = self.draft.tokens;
    self.rebuild_panel = true;
    self.setStatus(false, std.fmt.allocPrint(sa, "{s} {s}", .{ tr("Saved to"), dir }) catch "");
}

pub fn deletePack(self: *App) void {
    const source = self.source orelse return;
    if (!source.user_installed) return;
    packs.delete(a, self.io, self.env, source.meta.id) catch |err| return self.failed(tr("Could not delete"), err);
    self.source = null;
    self.reloadPacks();
    self.open(self.indexOf("rediwm-dark") orelse 0);
    self.setStatus(false, tr("Theme deleted"));
}

pub fn failed(self: *App, what: []const u8, err: anyerror) void {
    var buf: [256]u8 = undefined;
    self.setStatus(true, std.fmt.bufPrint(&buf, "{s}: {s}", .{ what, @errorName(err) }) catch what);
}

pub fn setStatus(self: *App, is_error: bool, message: []const u8) void {
    self.status.clearRetainingCapacity();
    self.status.appendSlice(a, message) catch {};
    self.status_error = is_error;
    self.dirty = true;
}

pub fn openPrompt(self: *App, kind: Prompt) void {
    self.prompt = kind;
    if (kind == .save_as) {
        self.prompt_name.clearRetainingCapacity();
        const name = if (self.source) |source| source.meta.name else "Theme";
        self.prompt_name.print(a, "{s} {s}", .{ name, tr("copy") }) catch {};
    }
    self.rebuild_chrome = true;
}

/// The ID Save As would use, or null with why not.
pub fn promptId(self: *const App, buf: *[64]u8) union(enum) { ok: []const u8, bad: []const u8 } {
    const name = std.mem.trim(u8, self.prompt_name.items, " ");
    if (name.len == 0) return .{ .bad = tr("Type a name") };
    if (!packs.plainText(name) or name.len > 256) return .{ .bad = tr("The name cannot hold quotes or backslashes") };
    const id = packs.idFromName(buf, name);
    if (!theme_pack.validId(id) or std.mem.eql(u8, id, preview_session.pack_id)) return .{ .bad = tr("Use letters or digits in the name") };
    if (self.indexOf(id) != null) return .{ .bad = tr("A theme with this ID exists") };
    return .{ .ok = id };
}

pub fn confirmPrompt(self: *App) void {
    switch (self.prompt) {
        .none => {},
        .save_as => {
            var buf: [64]u8 = undefined;
            switch (self.promptId(&buf)) {
                .bad => return,
                .ok => |id| {
                    const source = self.source orelse return;
                    var meta = source.meta;
                    // Owned by the packs arena, which the reload copies.
                    const pa = self.packs_arena.allocator();
                    meta.id = pa.dupe(u8, id) catch return;
                    meta.name = pa.dupe(u8, std.mem.trim(u8, self.prompt_name.items, " ")) catch return;
                    self.prompt = .none;
                    self.saveAs(meta);
                },
            }
        },
        .delete => {
            self.prompt = .none;
            self.deletePack();
        },
        .close => {
            self.prompt = .none;
            self.closed = true;
        },
        .discard => {
            self.prompt = .none;
            if (self.pending_scheme) |index| self.open(index);
            self.pending_scheme = null;
        },
    }
    self.rebuild_chrome = true;
}

/// After any change to the draft: refresh what shows it.
pub fn draftChanged(self: *App, rows_changed: bool) void {
    self.pickerFollow();
    if (rows_changed) self.rebuild_panel = true else {
        self.panel.refresh();
        self.showStyle();
    }
    self.scheduleSession();
    self.dirty = true;
}

/// The Material tab's Flat/Neumorphic switch follows the depth slider.
pub fn showStyle(self: *App) void {
    for (self.panel.lines.items) |*line| for (line.children) |*child| {
        if (child.kind != .segmented or child.kind.segmented.owner != @as(?*anyopaque, self) or child.kind.segmented.id != @backingInt(Action.style)) continue;
        child.kind.segmented.selected = @intFromBool(material.neumorphic(self.draft.tokens));
        child.markPaintDirty();
    };
}

pub fn undo(self: *App) void {
    if (self.draft.undo()) self.draftChanged(true);
}

pub fn redo(self: *App) void {
    if (self.draft.redo()) self.draftChanged(true);
}

pub fn setStyle(self: *App, neumorphic: bool) void {
    const now = ui.anim.nowMs();
    const current = self.draft.tokens;
    if (neumorphic == material.neumorphic(current)) return;
    const depth = if (self.source) |source| source.tokens.relief_depth else 0;
    var next = if (neumorphic) material.toNeumorphic(current, depth) else material.toFlat(current);
    // Shadow colours never chosen (the defaults suit dark surfaces only):
    // derive them from this theme's surface.
    const defaults: theme.Theme = .{};
    if (neumorphic and std.meta.eql(next.relief_light, defaults.relief_light) and std.meta.eql(next.relief_dark, defaults.relief_dark)) {
        const pair = material.derive(material.surfaceOf(next));
        next.relief_light = pair.light;
        next.relief_dark = pair.dark;
    }
    self.draft.replace(next, now);
    self.draftChanged(true);
}

pub fn deriveRelief(self: *App) void {
    const pair = material.derive(material.surfaceOf(self.draft.tokens));
    var next = self.draft.tokens;
    next.relief_light = pair.light;
    next.relief_dark = pair.dark;
    self.draft.replace(next, ui.anim.nowMs());
    self.draftChanged(false);
}

pub fn applyToml(self: *App) void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const source = self.source orelse return;
    var line: usize = 0;
    const pack = packs.parseText(self.draft.strings.allocator(), self.toml.text.items, source.meta.id, source.root, &line) catch |err| {
        var buf: [160]u8 = undefined;
        const message = if (line > 0) std.fmt.bufPrint(&buf, "{s} {d}: {s}", .{ tr("Line"), line, @errorName(err) }) else std.fmt.bufPrint(&buf, "{s}", .{@errorName(err)});
        return self.setStatus(true, message catch tr("The text is not a valid theme"));
    };
    // Meta and the carried sections follow the text too.
    var next = source;
    const pa = self.packs_arena.allocator();
    next.meta = .{ .id = source.meta.id, .name = pa.dupe(u8, pack.name) catch source.meta.name, .version = pa.dupe(u8, pack.version) catch "", .author = pa.dupe(u8, pack.author) catch "", .license = pa.dupe(u8, pack.license) catch "", .description = pa.dupe(u8, pack.description) catch "" };
    next.carried = packs.carried(pa, self.toml.text.items) catch source.carried;
    self.source = next;
    self.draft.replace(pack.tokens, ui.anim.nowMs());
    self.toml.edited = false;
    self.toml_revision = std.math.maxInt(u64);
    self.draftChanged(true);
    self.setStatus(false, tr("Applied"));
}

pub fn togglePreview(self: *App) void {
    if (self.session.running()) {
        self.session.stop();
        self.setStatus(false, tr("Preview session ended"));
    } else {
        const source = self.source orelse return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        self.packText(&text, .{ .id = preview_session.pack_id, .name = source.meta.name }, source.root) catch return;
        self.session.start(self.env, self.exe_dir, text.items, source.root) catch |err| return self.failed(tr("Could not start the preview session"), err);
        self.session_revision = self.draft.revision;
        self.setStatus(false, tr("Starting the preview session…"));
    }
    self.rebuild_chrome = true;
}

pub fn scheduleSession(self: *App) void {
    if (!self.session.running() or self.session_due != null) return;
    self.session_due = ui.anim.nowMs() + preview_delay_ms;
}

pub fn sendSession(self: *App) void {
    self.session_due = null;
    if (!self.session.running() or self.session_revision == self.draft.revision) return;
    const source = self.source orelse return;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    self.packText(&text, .{ .id = preview_session.pack_id, .name = source.meta.name }, source.root) catch return;
    self.session.update(text.items) catch |err| return self.failed(tr("Could not update the preview session"), err);
    self.session_revision = self.draft.revision;
}

pub fn checkSession(self: *App) void {
    const was_running = self.session.running();
    if (self.session.check()) {
        if (was_running and !self.session.running()) self.setStatus(false, tr("Preview session ended"));
        if (self.session.ready) self.setStatus(false, tr("Preview session running: edits show there as you make them"));
        self.rebuild_chrome = true;
        self.dirty = true;
    }
}

fn copySource(pa: std.mem.Allocator, source: packs.Source) !packs.Source {
    var out = source;
    inline for (.{ "id", "name", "version", "author", "license", "description" }) |field| @field(out.meta, field) = try pa.dupe(u8, @field(source.meta, field));
    out.root = try pa.dupe(u8, source.root);
    out.carried = try pa.dupe(u8, source.carried);
    out.tokens = try @import("draft.zig").ownStrings(pa, source.tokens);
    return out;
}
