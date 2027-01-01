const std = @import("std");
const kit = @import("app_kit");
const tr = kit.i18n.tr;
const c = kit.c;
const a = std.heap.c_allocator;
const form = @import("../utility.zig");
const Panel = form.Panel;
const eq = form.eq;
const journal = @import("journal.zig");
const filters = @import("filters.zig");
const clock = @import("platform").clock;

pub const List = struct {
    name: []const u8,
    state: kit.ui.layout.ScrollState = .{},
    unit: f32 = 1,

    area: kit.ui.widgets.scrollbar.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    offset: usize = 0,
    limit: usize = 0,
    page: usize = 0,
    delta: f64 = 0,

    fn capture(self: *List, panel: *Panel) void {
        self.state = if (panel.find(self.name)) |node| node.kind.scroll_container else .{};
    }

    fn update(self: *List, panel: *Panel) bool {
        const node = panel.find(self.name) orelse return false;
        const offset: usize = @intFromFloat(@round(node.kind.scroll_container.scroll_offset / self.unit));
        if (offset == self.offset) return false;
        self.offset = @min(offset, self.limit);
        return true;
    }

    pub fn gutter(self: *const List) f32 {
        return if (self.limit == 0) 0 else kit.ui.widgets.scrollbar.gutter(kit.ui.theme.global.scrollbar_width);
    }

    pub fn bar(self: *List, panel: *Panel) void {
        if (self.limit == 0 or self.page == 0) return;
        self.unit = self.area.h / @as(f32, @floatFromInt(self.page));
        self.state.content_size = self.area.h + self.unit * @as(f32, @floatFromInt(self.limit));
        self.state.scroll_offset = self.unit * @as(f32, @floatFromInt(self.offset));
        panel.listBar(self.name, form.box(self.area.x + self.area.w - self.gutter(), self.area.y, self.gutter(), self.area.h), self.state);
    }

    pub fn place(self: *List, area: form.Rect, height: f32, count: usize, cap: usize) void {
        self.area = .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h };
        self.page = @min(cap, @as(usize, @intFromFloat(@max(0, area.h / height))));
        self.limit = count -| self.page;
        self.offset = @min(self.offset, self.limit);
    }

    fn move(self: *List, steps: isize) bool {
        const old = self.offset;
        if (steps < 0) self.offset -|= @abs(steps) else self.offset = @min(self.limit, self.offset +| @as(usize, @intCast(steps)));
        return self.offset != old;
    }

    fn wheel(self: *List, x: f32, y: f32, dy: f64) bool {
        if (!self.area.contains(x, y)) return false;
        self.delta += dy;
        const steps: isize = @intFromFloat(self.delta / 10);
        self.delta -= @as(f64, @floatFromInt(steps)) * 10;
        return self.move(steps);
    }
};

pub const App = struct {
    pub const title = "RediLogs";
    pub const options: kit.window.Options = .{ .app_id = "rediwm-logs", .default_width = 1120, .default_height = 730, .output_margin = .{ 108, 150 }, .min_width = 780, .min_height = 510 };
    pub const layout = @import("view.zig").layout;
    io: std.Io,
    home: []const u8,
    path: ?[]const u8,
    icon_config: @import("../icon_theme.zig").Config,
    stream: journal.Journal,
    local: @import("local.zig").Logs,
    store: filters.Store,
    filter: filters.Filter = .{},
    query: form.Text = .{},
    process: form.Text = .{},
    context_process: form.Text = .{},
    find_app: form.Text = .{},
    name: form.Text = .{},
    destination: form.Text = .{},
    mode: enum { normal, save, exporting, settings } = .normal,
    redact: bool = true,
    following: bool = true,
    selected: ?usize = null,
    reveal_selection: bool = false,
    message_layout: kit.ui.text_area.Layout = .{},
    rows: List = .{ .name = "rows-scroll" },
    apps: List = .{ .name = "apps-scroll" },
    saved: List = .{ .name = "saved-scroll" },
    details: List = .{ .name = "details-scroll" },
    ids: std.ArrayList(usize) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    invalid_regex: bool = false,
    problem: ?[]const u8 = null,
    expires: ?i64 = null,

    pub fn init(start: std.process.Init, path: ?[]const u8) !App {
        const env = start.minimal.environ;
        var self: App = .{
            .io = start.io,
            .home = env.getPosix("HOME") orelse "",
            .path = path,
            .icon_config = try @import("../icon_theme.zig").resolveConfig(start.arena.allocator(), env),
            .stream = try journal.Journal.init(start.io),
            .local = try @import("local.zig").Logs.init(env),
            .store = .{ .path = try kit.state.path(a, env, "logs-filters.json") },
        };
        errdefer self.deinit();
        try self.ids.ensureTotalCapacity(a, journal.capacity);
        try self.names.ensureTotalCapacity(a, journal.capacity + 1);
        self.restart();
        try self.refresh();
        self.store.load(self.io) catch {
            self.problem = tr("Could not read saved filters");
        };
        return self;
    }

    pub fn deinit(self: *App) void {
        @import("../icon_cache.zig").deinit();
        self.message_layout.deinit(a);
        self.local.deinit();
        self.stream.deinit();
        self.ids.deinit(a);
        self.names.deinit(a);
        self.store.deinit();
    }

    fn restart(self: *App) void {
        self.following = self.path == null and !self.filter.previous;
        self.selected = null;
        self.problem = null;
        defer self.local.start(&self.stream, self.live());
        self.stream.start(self.path, self.filter.previous) catch |err| {
            self.problem = if (err == error.NoJournal) tr("journalctl is unavailable") else tr("Could not open logs");
        };
    }

    fn live(self: *const App) bool {
        return self.path == null and !self.filter.previous;
    }

    pub fn holdUpdates(_: *App, panel: *Panel) bool {
        return panel.input.pressed != null or panel.input.scroll_drag != null or kit.ui.input.openSelect(&panel.root) != null;
    }

    pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
        if ((self.live() and !self.following) or self.mode == .exporting) return 0;
        var count: usize = 0;
        if (self.local.watcher.fd >= 0) {
            fds[count] = .{ .fd = self.local.watcher.fd, .events = c.POLLIN, .revents = 0 };
            count += 1;
        }
        if (self.stream.fd()) |fd| {
            fds[count] = .{ .fd = fd, .events = c.POLLIN, .revents = 0 };
            count += 1;
        }
        return count;
    }

    pub fn timeoutMs(self: *App, now: i64) ?i64 {
        if (!self.following or self.mode == .exporting) return null;
        return @max(0, (self.expires orelse return null) - now);
    }

    pub fn pollReady(self: *App, panel: *Panel, fds: []const c.struct_pollfd) bool {
        // Wayland input runs before the callback and can pause or replace
        // the producer, including reusing the descriptor for another boot.
        if ((self.live() and !self.following) or self.mode == .exporting or self.holdUpdates(panel)) return false;
        const due = (self.timeoutMs(clock.monotonicMs()) orelse -1) == 0;
        var changed = due;
        for (fds) |descriptor| {
            if (descriptor.revents == 0) continue;
            if (descriptor.fd == self.local.watcher.fd) {
                if (self.local.drain(&self.stream)) changed = true;
                continue;
            }
            if (descriptor.fd != self.stream.fd()) continue;
            changed = true;
            // Drain one burst before rebuilding; keep a busy producer from
            // starving Wayland input. Always check readiness before reading.
            var ready = descriptor;
            const deadline = clock.monotonicMs() + 16;
            while (c.poll(&ready, 1, 0) > 0) {
                self.stream.read() catch {
                    self.problem = if (self.filter.previous) tr("Previous boot unavailable") else tr("Could not read the journal");
                    break;
                };
                if (self.stream.fd() == null or clock.monotonicMs() >= deadline) break;
            }
        }
        if (!changed) return false;
        self.refresh() catch |err| panel.report(App, err);
        return true;
    }

    fn before(_: void, left: []const u8, right: []const u8) bool {
        return std.ascii.lessThanIgnoreCase(left, right);
    }

    fn refresh(self: *App) !void {
        self.ids.clearRetainingCapacity();
        self.names.clearRetainingCapacity();
        self.expires = null;
        self.filter.query = self.query.get();
        self.filter.process = self.process.get();
        var unique: std.StringHashMapUnmanaged(void) = .empty;
        defer unique.deinit(a);
        // Imported journals can be in reverse order. Anchor ranges to the
        // entire retained window, independent of the selected source.
        var newest: i64 = std.math.minInt(i64);
        const app_list = self.filter.source == .applications;
        for (0..self.stream.count) |i| {
            const entry = self.stream.get(self.stream.total - 1 - i).?;
            newest = @max(newest, entry.time);
            if (!entry.matches(self.filter.source)) continue;
            if (app_list and self.find_app.len > 0 and !kit.ui.fold.contains(entry.process, self.find_app.get(), .{})) continue;
            if (!(try unique.getOrPut(a, entry.process)).found_existing) self.names.appendAssumeCapacity(entry.process);
        }
        if (!app_list and self.process.len != 0 and !unique.contains(self.process.get())) self.names.appendAssumeCapacity(self.process.get());
        std.mem.sort([]const u8, self.names.items, {}, before);
        self.invalid_regex = false;
        var pattern = if (self.filter.regex and self.query.len != 0) filters.Regex.init(self.query.get()) catch {
            self.invalid_regex = true;
            self.selected = null;
            return;
        } else null;
        defer if (pattern) |*value| value.deinit();
        const now = if (self.live()) c.time(null) else newest;
        var keep = false;
        for (0..self.stream.count) |i| {
            const entry = self.stream.get(self.stream.total - 1 - i).?;
            if (!self.filter.accepts(entry, now, if (pattern) |*value| value else null)) continue;
            self.ids.appendAssumeCapacity(entry.id);
            if (self.selected == entry.id) keep = true;
            if (self.filter.range != .boot and self.live()) {
                const wait = std.math.clamp(entry.time -| now +| self.filter.range.seconds() +| 1, 1, 86401);
                self.expires = @min(self.expires orelse std.math.maxInt(i64), clock.monotonicMs() + wait * 1000);
            }
        }
        std.mem.sort(usize, self.ids.items, &self.stream, newer);
        if (!keep) self.selected = null;
    }

    fn newer(stream: *journal.Journal, left: usize, right: usize) bool {
        const first = stream.get(left).?.time;
        const second = stream.get(right).?.time;
        return if (first == second) left > right else first > second;
    }

    pub fn edit(self: *App, id: []const u8, value: []const u8) !void {
        if (eq(id, "filter-name")) return self.name.set(value);
        if (eq(id, "destination")) return self.destination.set(value);
        if (eq(id, "app-search")) {
            try self.find_app.set(value);
            self.apps.offset = 0;
        } else {
            try self.query.set(value);
            self.rows.offset = 0;
        }
        try self.refresh();
    }

    pub fn running(self: *App) bool {
        if (!self.live() or self.process.len == 0) return false;
        for (self.ids.items) |id| {
            const entry = self.stream.get(id).?;
            const pid = std.fmt.parseInt(i32, entry.pid, 10) catch continue;
            var buffer: [4096]u8 = undefined;
            const stat = @import("../system_monitor/proc.zig").readStat(pid, &buffer) orelse return false;
            return stat.state != 'Z' and std.ascii.eqlIgnoreCase(entry.process, stat.name);
        }
        return false;
    }

    pub fn context(self: *App, id: []const u8) ?form.Menu.Action {
        const entry = self.stream.get(form.indexOf(id, "entry-") orelse return null) orelse return null;
        self.context_process.set(entry.process) catch return null;
        return .{ .id = "only-process", .label = tr("Show only this process"), .icon = .filter };
    }

    fn loadFilter(self: *App, value: filters.Filter) !void {
        const previous = self.filter.previous;
        self.filter = value;
        if (self.path != null) self.filter.previous = false;
        try self.query.set(value.query);
        try self.process.set(value.process);
        self.find_app.len = 0;
        self.apps.offset = 0;
        self.selected = null;
        if (previous != self.filter.previous) self.restart();
    }

    pub fn explain(err: anyerror) []const u8 {
        return switch (err) {
            error.InvalidFilterName => tr("Use a filter name of 1 to 128 bytes"),
            error.TooManyFilters => tr("Remove a saved filter first"),
            error.NoHome => tr("Home directory unavailable"),
            error.InvalidDestination => tr("Enter an absolute file path"),
            error.InvalidRegex => tr("Invalid regular expression"),
            else => @errorName(err),
        };
    }

    fn savedById(self: *App, token: []const u8) !filters.Saved {
        const hash = try std.fmt.parseInt(u64, token, 16);
        for (self.store.items()) |item| if (std.hash.Wyhash.hash(0, item.name) == hash) return item;
        return error.InvalidFilter;
    }

    pub fn action(self: *App, panel: *Panel, id: []const u8) !void {
        panel.status.len = 0;
        if (form.indexOf(id, "entry-")) |entry| {
            self.selected = if (self.selected == entry) null else entry;
            self.reveal_selection = self.selected != null;
            self.details.offset = 0;
            return;
        }
        if (eq(id, "close-details")) {
            self.selected = null;
            return;
        }
        if (eq(id, "copy")) {
            const entry = self.stream.get(self.selected orelse return) orelse return;
            var output = std.Io.Writer.Allocating.init(panel.arena.allocator());
            try filters.writeEntry(&output.writer, entry, null);
            panel.copy = output.written();
            panel.message(tr("Entry copied"), .{});
            return;
        }
        if (eq(id, "save-filter")) {
            if (self.invalid_regex) return error.InvalidRegex;
            self.mode = .save;
            self.name.len = 0;
            panel.focus_after = "filter-name";
            return;
        }
        if (eq(id, "confirm-save")) {
            const name = std.mem.trim(u8, self.name.get(), " \t");
            if (self.invalid_regex) return error.InvalidRegex;
            try self.store.update(self.io, name, self.filter);
            self.saved.offset = 0;
            self.mode = .normal;
            panel.message(tr("Filter saved"), .{});
            return;
        }
        if (form.suffix(id, "delete-")) |token| {
            try self.store.update(self.io, (try self.savedById(token)).name, null);
            return;
        }
        if (eq(id, "export")) {
            if (self.home.len == 0) return error.NoHome;
            self.mode = .exporting;
            try self.destination.set(panel.fmt("{s}/RediLogs-{d}.txt", .{ self.home, c.time(null) }));
            panel.focus_after = "destination";
            return;
        }
        if (eq(id, "confirm-export")) {
            if (!std.fs.path.isAbsolute(self.destination.get())) return error.InvalidDestination;
            try filters.exportText(self.io, self.destination.get(), &self.stream, self.ids.items, self.redact);
            panel.message(tr("Exported to {path}"), .{ .path = self.destination.get() });
            self.mode = .normal;
            return;
        }
        if (eq(id, "redact")) {
            self.redact = !self.redact;
            return;
        }
        if (eq(id, "settings") or eq(id, "cancel")) {
            self.mode = if (eq(id, "settings") and self.mode != .settings) .settings else .normal;
            return;
        }
        self.mode = .normal;
        if (form.suffix(id, "source-")) |source| {
            self.filter.source = std.meta.stringToEnum(journal.Source, source) orelse return;
            self.process.len = 0;
            self.find_app.len = 0;
            self.apps.offset = 0;
            self.selected = null;
        } else if (form.suffix(id, "saved-")) |token| {
            try self.loadFilter((try self.savedById(token)).filter);
        } else if (eq(id, "reset")) {
            try self.loadFilter(.{ .source = self.filter.source, .previous = self.filter.previous });
        } else if (eq(id, "only-process")) {
            try self.process.set(self.context_process.get());
        } else if (eq(id, "all-apps")) {
            self.process.len = 0;
        } else if (form.suffix(id, "app-")) |token| {
            for (self.names.items) |name| {
                if (std.hash.Wyhash.hash(0, name) == try std.fmt.parseInt(u64, token, 16)) {
                    try self.process.set(name);
                    break;
                }
            }
        } else if (eq(id, "regex")) {
            self.filter.regex = !self.filter.regex;
        } else if (eq(id, "follow")) {
            self.following = !self.following;
            if (!self.following) return;
            if (self.stream.fd() == null and self.local.watcher.fd < 0) self.restart();
        } else if (eq(id, "reload")) {
            self.restart();
        } else {
            const index = (panel.find(id) orelse return).kind.select.selected orelse return;
            if (eq(id, "level")) self.filter.level = @fromBackingInt(@intCast(index));
            if (eq(id, "range")) self.filter.range = @fromBackingInt(@intCast(index));
            if (eq(id, "process")) try self.process.set(if (index == 0) "" else self.names.items[index - 1]);
            if (eq(id, "boot")) {
                self.filter.previous = index == 1;
                self.restart();
            }
        }
        self.rows.offset = 0;
        try self.refresh();
    }

    pub fn shortcut(self: *App, panel: *Panel, sym: u32, ctrl: bool) bool {
        if (ctrl and sym == c.XKB_KEY_f) {
            panel.focus_after = "search";
            return true;
        }
        if (sym == c.XKB_KEY_Escape and (self.mode != .normal or self.selected != null)) {
            if (self.mode != .normal) self.mode = .normal else self.selected = null;
            return true;
        }
        if (panel.input.focused) |node| if (node.kind == .select) return false;
        const page: isize = @intCast(self.rows.page);
        if (!self.rows.move(switch (sym) {
            c.XKB_KEY_Page_Up => -page,
            c.XKB_KEY_Page_Down => page,
            else => return false,
        })) return false;
        if (self.rows.offset > 0) self.following = false;
        return true;
    }

    pub fn captureBars(self: *App, panel: *Panel) void {
        for ([_]*List{ &self.rows, &self.apps, &self.saved, &self.details }) |list| list.capture(panel);
    }

    pub fn updateBars(self: *App, panel: *Panel) bool {
        if (self.rows.update(panel)) {
            if (self.rows.offset > 0) self.following = false;
            return true;
        }
        return self.apps.update(panel) or self.saved.update(panel) or self.details.update(panel);
    }

    pub fn scroll(self: *App, x: f32, y: f32, dy: f64) bool {
        if (self.saved.wheel(x, y, dy) or self.apps.wheel(x, y, dy) or self.details.wheel(x, y, dy)) return true;
        if (!self.rows.wheel(x, y, dy)) return false;
        if (self.rows.offset > 0) self.following = false;
        return true;
    }
};
