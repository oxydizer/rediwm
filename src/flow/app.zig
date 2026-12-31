const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const rules = @import("rules.zig");
const draft = @import("draft.zig");
const Choices = @import("choices.zig").Choices;
const form = @import("../utility.zig");
const Panel = form.Panel;
const eq = form.eq;
const history = @import("history.zig");
const filters = @import("conditions.zig");
const library = @import("library.zig");
const editor = @import("editor.zig");
const tr = kit.i18n.tr;
const a = std.heap.c_allocator;

const Shelf = enum { triggers, actions };
pub const Page = enum { editor, flows, examples, history, settings };
const Job = struct {
    worker: form.Worker = .{},
    stop: @import("actions.zig").Stop = .init(false),
    snapshot: draft.Draft,
    failure: ?anyerror = null,
    outcome: history.Status = .succeeded,
    arena: std.heap.ArenaAllocator = .init(a),
    event: history.Event = .{},

    fn run(self: *Job, io: std.Io, env: std.process.Environ) void {
        var steps: [rules.max_steps]rules.Step = undefined;
        var conditions: [filters.limit]filters.Condition = undefined;
        self.outcome = @import("actions.zig").run(io, env, self.snapshot.ruleView(&steps, &conditions), self.event, &self.stop) catch |err| {
            self.failure = err;
            return;
        };
    }
    fn deinit(self: *Job) void {
        self.stop.store(true, .release);
        self.worker.finish();
        self.arena.deinit();
        a.destroy(self);
    }
};

pub const App = struct {
    pub const title = "RediFlow";
    pub const explain = rules.explain;
    pub const options: kit.window.Options = .{ .app_id = "rediwm-flow", .default_width = 1080, .default_height = 700, .min_width = 780, .min_height = 555 };
    io: std.Io,
    env: std.process.Environ,
    path: []const u8,
    store: rules.Store,
    log: history.Log,
    page: Page = .editor,
    library: library.State = .{},
    search: form.Text = .{},
    folder_open: bool = false,
    more: ?usize = null,
    sidebar: f32 = 0,
    filter_bottom: f32 = 0,
    filter_start: usize = 0,
    filter_visible: usize = 0,
    selected: usize = 0,
    draft: draft.Draft = .{},
    shelf: Shelf = .triggers,
    changed: bool = false,
    confirm: form.Text = .{},
    start: usize = 0,
    visible: usize = 0,
    job: ?*Job = null,
    choices: ?*Choices = null,

    pub fn init(process: std.process.Init, path: []const u8) !App {
        var store = try rules.Store.load(process.io, process.minimal.environ, path);
        const log = history.Log.init(process.io, process.minimal.environ) catch |err| {
            store.deinit();
            return err;
        };
        var self = App{
            .io = process.io,
            .env = process.minimal.environ,
            .path = path,
            .store = store,
            .log = log,
        };
        errdefer self.deinit();
        try self.select(0);
        return self;
    }

    pub fn deinit(self: *App) void {
        if (self.job) |job| job.deinit();
        if (self.choices) |choices| choices.deinit();
        self.log.deinit();
        self.store.deinit();
    }

    fn select(self: *App, index: usize) !void {
        const items = self.store.data.value.workflows;
        self.selected = @min(index, items.len);
        if (self.selected < items.len) {
            try self.draft.load(items[self.selected]);
        } else {
            try self.draft.load(.{ .name = "", .actions = &.{} });
        }
        self.page = .editor;
        self.filter_start = 0;
        self.more = null;
        self.folder_open = false;
        self.search.len = 0;
        self.changed = false;
        self.start = 0;
        self.confirm.len = 0;
    }

    fn save(self: *App, panel: *Panel, remove: bool) !void {
        var steps: [rules.max_steps]rules.Step = undefined;
        var conditions: [filters.limit]filters.Condition = undefined;
        const rule = if (remove) null else self.draft.ruleView(&steps, &conditions);
        try self.store.save(self.io, self.env, self.path, self.selected, rule);
        const book = self.store.data.value;
        try self.select(@min(self.selected, book.workflows.len -| 1));
        if (book.automatic()) @import("watch.zig").start(self.env) catch {
            panel.message(tr("Saved. Could not start the desktop listener."), .{});
            return;
        };
        if (remove) return panel.message(tr("Workflow deleted"), .{});
        if (self.draft.enabled and self.draft.trigger != .manual) {
            panel.message(tr("Saved and enabled · {name}"), .{ .name = self.draft.name.get() });
        } else panel.message(tr("Saved · {name}"), .{ .name = self.draft.name.get() });
    }

    fn run(self: *App, panel: *Panel, retry: ?history.Entry) !void {
        if (self.job != null) return error.AlreadyRunning;
        const job = try a.create(Job);
        job.* = .{ .snapshot = self.draft };
        errdefer job.deinit();
        if (retry) |entry| {
            const index = self.saved(entry.name) orelse return error.NoSuchWorkflow;
            const rule = self.store.data.value.workflows[index];
            if (rule.trigger != entry.trigger) return error.TriggerChanged;
            try job.snapshot.load(rule);
            inline for (@typeInfo(history.Event).@"struct".field_names) |field| {
                @field(job.event, field) = try job.arena.allocator().dupe(u8, @field(entry.event, field));
            }
        }
        try job.worker.start(Job.run, .{ job, self.io, self.env });
        self.job = job;
        panel.message(tr("Running {name}…"), .{ .name = job.snapshot.name.get() });
    }

    pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
        fds[0] = .{ .fd = if (self.job) |job| job.worker.fd else -1, .events = c.POLLIN };
        fds[1] = .{ .fd = if (self.choices) |choices| choices.work.fd else -1, .events = c.POLLIN };
        fds[2] = .{ .fd = self.log.watcher.fd, .events = c.POLLIN };
        return 3;
    }
    pub fn pollReady(self: *App, panel: *Panel, fds: []const c.struct_pollfd) bool {
        const updated = fds[2].revents != 0 and self.log.ready(self.io);
        const loaded = fds[1].revents != 0;
        if (loaded) {
            if (self.choices) |choices| choices.work.finish();
        }
        if (fds[0].revents == 0) return loaded or updated;
        const job = self.job orelse return false;
        self.job = null;
        job.worker.finish();
        self.log.refresh(self.io);
        if (self.page == .history) self.library.resetList();
        if (job.failure) |err| {
            panel.message(tr("Stopped · {reason}"), .{ .reason = explain(err) });
        } else if (job.outcome == .skipped) {
            panel.message(tr("Skipped · Conditions did not match"), .{});
        } else panel.message(tr("Completed · {name}"), .{ .name = job.snapshot.name.get() });
        job.deinit();
        return true;
    }

    pub fn allowClose(self: *App, panel: *Panel) bool {
        if (!self.changed or eq(self.confirm.get(), "close")) {
            // Stop at acceptance, before Wayland teardown can unblock a step.
            if (self.job) |job| job.stop.store(true, .release);
            return true;
        }
        self.confirm.set("close") catch unreachable;
        panel.message(tr("Unsaved changes. Save or close again to discard them."), .{});
        return false;
    }

    pub fn edit(self: *App, id: []const u8, value: []const u8) !void {
        if (self.choices) |choices| return choices.edit(value);
        if (eq(id, "search")) return self.search.set(value);
        if (eq(id, "query")) {
            self.library.resetList();
            return self.library.query.set(value);
        }
        if (eq(id, "collection")) {
            try self.draft.collection.set(value);
        } else if (form.indexOf(id, "condition-")) |key| {
            const i = self.draft.filterIndex(key) orelse return;
            try self.draft.filters_list[i].value.set(value);
        } else if (eq(id, "name")) {
            try self.draft.name.set(value);
        } else if (eq(id, "match")) {
            try self.draft.match.set(value);
        } else if (form.indexOf(id, "value-")) |block| {
            const i = self.draft.index(block) orelse return error.MissingBlock;
            try self.draft.blocks[i].value.set(value);
        }
        self.changed = true;
        self.confirm.len = 0;
    }

    fn setTrigger(self: *App, trigger: rules.Trigger) void {
        if (self.draft.trigger != trigger) {
            self.draft.trigger = trigger;
            self.draft.match.len = 0;
            self.draft.enabled = false;
            self.changed = true;
        }
        self.search.len = 0;
        self.shelf = .actions;
    }

    fn add(self: *App, kind: rules.Kind, at: usize) !void {
        try self.draft.insert(at, .{ .kind = kind, .value = kind.initial() });
        if (at >= self.start + self.visible) self.start = self.draft.len -| self.visible;
        self.changed = true;
    }

    pub fn drag(self: *App, panel: *Panel, source: []const u8, target: []const u8) bool {
        if (form.suffix(source, "if-")) |name| {
            if (!eq(target, "add-condition") and !eq(target, "trigger") and !eq(target, "match")) return false;
            self.addCondition(std.meta.stringToEnum(filters.Kind, name) orelse return false) catch |err| panel.report(App, err);
            return true;
        }
        if (form.suffix(source, "when-")) |name| {
            if (!eq(target, "trigger") and !eq(target, "match")) return false;
            self.setTrigger(std.meta.stringToEnum(rules.Trigger, name) orelse return false);
            return true;
        }
        const to = if (eq(target, "append")) self.draft.len else blk: {
            const id = form.indexOf(target, "step-") orelse form.indexOf(target, "value-") orelse form.indexOf(target, "cycle-") orelse form.indexOf(target, "more-") orelse return false;
            break :blk self.draft.index(id) orelse return false;
        };
        if (form.suffix(source, "add-")) |name| {
            const kind = std.meta.stringToEnum(rules.Kind, name) orelse return false;
            self.add(kind, to) catch |err| panel.report(App, err);
        } else {
            const from = self.draft.index(form.indexOf(source, "step-") orelse return false) orelse return false;
            self.draft.move(from, @min(to, self.draft.len - 1));
            self.changed = true;
        }
        self.confirm.len = 0;
        return true;
    }

    fn changing(self: *App, panel: *Panel, id: []const u8) bool {
        if (!eq(self.confirm.get(), id) and (self.changed or eq(id, "delete"))) {
            self.confirm.set(id) catch return false;
            if (eq(id, "delete")) panel.message(tr("Choose Delete again to remove this workflow"), .{}) else panel.message(tr("Choose again to discard unsaved edits"), .{});
            return false;
        }
        self.confirm.len = 0;
        return true;
    }

    pub fn dropTarget(self: *App, name: ?[]const u8) ?u64 {
        if (self.choices != null) return null;
        const id = name orelse return null;
        const block = form.indexOf(id, "value-") orelse form.indexOf(id, "step-") orelse form.indexOf(id, "cycle-") orelse return null;
        const i = self.draft.index(block) orelse return null;
        return if (self.draft.blocks[i].kind == .music) block else null;
    }

    pub fn receive(self: *App, _: *Panel, token: u64, paths: []const []const u8) !void {
        if (paths.len != 1) return error.DropOneSongAtATime;
        const index = self.draft.index(@intCast(token)) orelse return error.MissingBlock;
        if (self.draft.blocks[index].kind != .music) return error.MissingBlock;
        try self.draft.blocks[index].value.set(paths[0]);
        self.changed = true;
    }

    fn choose(self: *App, choices: *Choices, id: []const u8) !void {
        if (eq(id, "picker-prev") or eq(id, "picker-next")) {
            choices.scroll(eq(id, "picker-next"));
            return;
        }
        if (form.suffix(id, "pick-")) |key| {
            const value = choices.find(key) orelse return;
            if (choices.target == .application and choices.block != 0) {
                const i = self.draft.filterIndex(choices.block) orelse return;
                try self.draft.filters_list[i].value.set(value);
            } else if (choices.target == .application) {
                try self.draft.match.set(value);
            } else {
                const i = self.draft.index(choices.block) orelse return error.MissingBlock;
                try self.draft.blocks[i].value.set(value);
            }
            self.changed = true;
        }
        choices.deinit();
        self.choices = null;
    }

    pub fn saved(self: *const App, name: []const u8) ?usize {
        for (self.store.data.value.workflows, 0..) |rule, i| if (eq(rule.name, name)) return i;
        return null;
    }

    fn addCondition(self: *App, kind: filters.Kind) !void {
        try self.draft.addFilter(.{ .kind = kind, .value = switch (kind) {
            .weekday => "Saturday",
            .time_range => "09:00-17:00",
            else => "",
        } });
        self.filter_start = self.draft.filter_count -| @max(1, self.filter_visible);
        self.changed = true;
    }

    fn conditionControl(self: *App, id: []const u8, selection: usize) !bool {
        const key = form.indexOf(id, "day-") orelse form.indexOf(id, "negate-") orelse form.indexOf(id, "join-") orelse form.indexOf(id, "omit-") orelse form.indexOf(id, "app-filter-") orelse return false;
        const i = self.draft.filterIndex(key) orelse return false;
        const item = &self.draft.filters_list[i];
        if (form.suffix(id, "app-filter-") != null) {
            self.choices = try Choices.start(self.io, self.env, .application, key);
            return true;
        }
        if (form.suffix(id, "day-") != null) {
            try item.value.set(filters.days[selection]);
        } else if (form.suffix(id, "negate-") != null) {
            item.negate = selection == 1;
        } else if (form.suffix(id, "join-") != null) {
            item.join = if (selection == 0) .all else .any;
        } else self.draft.removeFilter(i);
        self.changed = true;
        return true;
    }

    fn navigate(self: *App, panel: *Panel, id: []const u8, selection: usize) !bool {
        const count = self.store.data.value.workflows.len;
        if (eq(id, "new") or eq(id, "new-collection")) {
            if (self.changing(panel, id)) {
                try self.select(count);
                self.shelf = .triggers;
                self.folder_open = eq(id, "new-collection") or self.library.collection.len > 0;
                panel.focus_after = if (eq(id, "new-collection")) "collection" else "name";
                if (!eq(id, "new-collection")) try self.draft.collection.set(self.library.collection.get());
            }
        } else if (eq(id, "back")) {
            self.page = .editor;
        } else if (eq(id, "flows") or eq(id, "examples") or eq(id, "history") or eq(id, "settings")) {
            self.page = std.meta.stringToEnum(Page, id).?;
            self.library = .{};
            if (self.page == .history) self.log.refresh(self.io);
        } else if (form.suffix(id, "collection-")) |name| {
            self.page = .flows;
            self.library.resetList();
            self.library.query.len = 0;
            try self.library.collection.set(name);
        } else if (form.indexOf(id, "open-")) |key| {
            const index = for (self.store.data.value.workflows, 0..) |rule, i| {
                if (key == rule.identifier()) break i;
            } else return error.NoSuchWorkflow;
            if (index == self.selected) self.page = .editor else if (self.changing(panel, id)) try self.select(index);
        } else if (eq(id, "retry") or eq(id, "edit-flow")) {
            const entry = self.library.current(self.log.entries()) orelse return true;
            if (eq(id, "retry")) {
                try self.run(panel, entry);
            } else if (self.saved(entry.name)) |index| {
                if (index == self.selected) self.page = .editor else if (self.changing(panel, id)) try self.select(index);
            }
        } else if (eq(id, "clear-history")) {
            if (!eq(self.confirm.get(), id)) {
                try self.confirm.set(id);
                panel.message(tr("Choose Clear history again to delete all run records"), .{});
            } else {
                try history.write(self.io, self.env, null);
                self.log.refresh(self.io);
                self.confirm.len = 0;
            }
        } else if (eq(id, "start-listener")) {
            try @import("watch.zig").start(self.env);
            panel.message(tr("Requested desktop listener startup"), .{});
        } else if (self.page != .editor) {
            try self.library.action(panel, id, selection);
        } else return false;
        return true;
    }

    pub fn action(self: *App, panel: *Panel, id: []const u8) !void {
        panel.status.len = 0;
        const count = self.store.data.value.workflows.len;
        if (!eq(id, self.confirm.get())) self.confirm.len = 0;
        if (self.choices) |choices| return self.choose(choices, id);
        const node = panel.find(id) orelse return;
        const selection = if (node.kind == .select) node.kind.select.selected orelse 0 else 0;
        if (form.suffix(id, "example-")) |kind| {
            const chosen = for (draft.recipes, 0..) |recipe, i| {
                if (eq(kind, library.recipeKey(i))) break recipe;
            } else return;
            if (!self.changing(panel, id)) return;
            try self.select(count);
            try self.draft.load(chosen);
            self.changed = true;
            self.shelf = .triggers;
            panel.message(tr("Edit the example, then enable and save it"), .{});
            return;
        }
        if (try self.navigate(panel, if (eq(id, "flows-menu")) "flows" else id, selection)) return;
        if (try self.conditionControl(id, selection)) return;
        if (eq(id, "folder")) {
            self.folder_open = !self.folder_open;
            if (self.folder_open) panel.focus_after = "collection";
        } else if (eq(id, "add-condition")) {
            try self.addCondition(std.enums.values(filters.Kind)[selection]);
        } else if (form.suffix(id, "if-")) |name| {
            try self.addCondition(std.meta.stringToEnum(filters.Kind, name) orelse return);
        } else if (form.indexOf(id, "more-")) |key| {
            self.more = if (self.more == key) null else key;
        } else if (eq(id, "choose-app")) {
            self.choices = try Choices.start(self.io, self.env, .application, 0);
        } else if (form.indexOf(id, "choose-")) |block| {
            const i = self.draft.index(block) orelse return error.MissingBlock;
            const kind = self.draft.blocks[i].kind;
            self.choices = try Choices.start(self.io, self.env, if (kind == .launch) .launch else .theme, block);
        } else if (form.indexOf(id, "cycle-")) |block| {
            const item = &self.draft.blocks[self.draft.index(block) orelse return];
            const value: []const u8 = switch (item.kind) {
                .dnd, .night_light => if (eq(item.value.get(), "off")) "on" else "off",
                .power_profile => ([_][]const u8{ "balanced", "performance", "power-saver" })[selection],
                .music => ([_][]const u8{ "", "Play", "Pause" })[selection],
                else => return,
            };
            try item.value.set(value);
            self.changed = true;
        } else if (form.suffix(id, "when-")) |name| {
            self.setTrigger(std.meta.stringToEnum(rules.Trigger, name) orelse return);
        } else if (form.suffix(id, "add-")) |name| {
            try self.add(std.meta.stringToEnum(rules.Kind, name) orelse return, self.draft.len);
        } else if (form.indexOf(id, "remove-")) |block| {
            self.draft.remove(self.draft.index(block) orelse return);
            self.changed = true;
        } else if (form.indexOf(id, "step-")) |_| {
            panel.message(tr("Drag this block onto another block to reorder the steps"), .{});
        } else if (eq(id, "save")) {
            try self.save(panel, false);
        } else if (eq(id, "run")) {
            try self.run(panel, null);
        } else if (eq(id, "enabled")) {
            self.draft.enabled = !self.draft.enabled;
            self.changed = true;
            panel.message(tr("Save to apply this change"), .{});
        } else if (eq(id, "trigger") or eq(id, "triggers") or eq(id, "actions") or eq(id, "append")) {
            self.search.len = 0;
            self.shelf = if (eq(id, "actions") or eq(id, "append")) .actions else .triggers;
        } else if (eq(id, "scroll-up")) {
            self.start -|= 1;
        } else if (eq(id, "scroll-down")) {
            self.start += 1;
        } else if (eq(id, "filter-up")) {
            self.filter_start -|= 1;
        } else if (eq(id, "filter-down")) {
            self.filter_start += 1;
        } else if (eq(id, "delete") and self.changing(panel, id)) try self.save(panel, true);
    }

    pub fn scroll(self: *App, x: f32, y: f32, dy: f64) bool {
        if (self.choices) |choices| {
            choices.scroll(dy > 0);
        } else if (self.page != .editor) {
            self.library.scroll(x, dy > 0);
        } else if (x < self.sidebar) {
            return false;
        } else if (y < self.filter_bottom and self.draft.filter_count > self.filter_visible) {
            if (dy < 0) self.filter_start -|= 1 else self.filter_start += 1;
        } else if (dy < 0) self.start -|= 1 else self.start += 1;
        return true;
    }

    pub fn layout(self: *App, panel: *Panel) void {
        if (self.choices) |choices| return choices.layout(panel);
        if (self.page == .editor) editor.layout(self, panel) else library.layout(self, panel);
    }

    pub fn paint(self: *App, panel: *Panel, cr: *c.cairo_t) void {
        if (self.choices == null) @import("style.zig").paint(panel, cr, self.sidebar, self.page == .editor);
    }
};
