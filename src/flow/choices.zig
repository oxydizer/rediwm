//! Use the same desktop entry and theme catalogs as Start and Settings.
//! Directory reads and theme parsing stay on a worker.
const std = @import("std");
const config = @import("config");
const kit = @import("app_kit");
const form = @import("../utility.zig");
const box = form.box;
const tr = kit.i18n.tr;
const a = std.heap.c_allocator;

pub const For = enum { application, launch, theme };
const Entry = struct {
    id: []const u8,
    name: []const u8,
    value: []const u8,

    fn less(_: void, first: Entry, second: Entry) bool {
        return std.ascii.lessThanIgnoreCase(first.name, second.name);
    }
};

pub const Choices = struct {
    arena: std.heap.ArenaAllocator = .init(a),
    work: form.Worker = .{},
    target: For,
    block: usize,
    query: form.Text = .{},
    first: usize = 0,
    page: usize = 1,
    count: usize = 0,
    items: std.ArrayList(Entry) = .empty,
    failure: ?anyerror = null,

    pub fn start(io: std.Io, env: std.process.Environ, target: For, block: usize) !*Choices {
        const self = try a.create(Choices);
        errdefer a.destroy(self);
        self.* = .{ .target = target, .block = block };
        try self.work.start(worker, .{ self, io, env });
        return self;
    }

    pub fn deinit(self: *Choices) void {
        self.work.finish();
        self.arena.deinit();
        a.destroy(self);
    }

    fn worker(self: *Choices, io: std.Io, env: std.process.Environ) void {
        self.scan(io, env) catch |err| {
            self.failure = err;
        };
    }

    fn scan(self: *Choices, io: std.Io, env: std.process.Environ) !void {
        const allocator = self.arena.allocator();
        if (self.target == .theme) {
            const path = try config.path.resolvePath(env, allocator);
            for (try config.theme_pack.pickerList(allocator, io, env, path, "")) |pack| {
                try self.items.append(allocator, .{ .id = pack.id, .name = pack.name, .value = pack.id });
            }
        } else {
            const catalog = try @import("../start_menu/scan.zig").scanAll(allocator, io, env);
            for (catalog.entries) |entry| {
                const app_id = entry.startup_wm_class orelse std.fs.path.stem(entry.id);
                const value = if (self.target == .application) app_id else entry.id;
                if (value.len > 4096 or std.mem.indexOfAny(u8, value, "\x00\r\n") != null) continue;
                try self.items.append(allocator, .{ .id = entry.id, .name = entry.name, .value = value });
            }
        }
        std.mem.sort(Entry, self.items.items, {}, Entry.less);
    }

    pub fn edit(self: *Choices, query: []const u8) !void {
        try self.query.set(query);
        self.first = 0;
    }

    pub fn scroll(self: *Choices, forward: bool) void {
        if (forward) self.first = @min(self.first + self.page, self.count -| 1) else self.first -|= self.page;
    }

    pub fn find(self: *const Choices, id: []const u8) ?[]const u8 {
        if (self.work.thread != null) return null;
        for (self.items.items) |entry| if (form.eq(entry.id, id)) return entry.value;
        return null;
    }

    pub fn layout(self: *Choices, panel: *form.Panel) void {
        const width = panel.w - 40;
        panel.label(box(20, 14, width - 112, 34), switch (self.target) {
            .application => tr("Choose the app that starts the workflow"),
            .launch => tr("Choose an app to open"),
            .theme => tr("Choose a theme"),
        }, .heading);
        panel.button(box(panel.w - 124, 14, 104, 34), "close-picker", tr("Cancel"), .{});
        panel.field(box(20, 60, width, 36), "filter", self.query.get(), tr("Search by name or ID"));
        if (self.work.thread != null) return panel.label(box(20, 108, width, 36), tr("Loading…"), .body);
        if (self.failure != null) return panel.label(box(20, 108, width, 36), tr("Could not load the list"), .body);
        self.page = @min(48, @as(usize, @intFromFloat(@max(1, @floor((panel.h - 195) / 44)))));
        var count: usize = 0;
        for (self.items.items) |entry| {
            if (self.query.len > 0 and !kit.ui.fold.contains(entry.name, self.query.get(), .{}) and
                !kit.ui.fold.contains(entry.value, self.query.get(), .{})) continue;
            if (count >= self.first and count < self.first + self.page) {
                const y = 108 + @as(f32, @floatFromInt(count - self.first)) * 44;
                panel.button(box(20, y, width * 0.52, 38), panel.fmt("pick-{s}", .{entry.id}), entry.name, .{});
                panel.label(box(36 + width * 0.52, y, width * 0.48 - 16, 38), entry.value, .detail);
            }
            count += 1;
        }
        self.count = count;
        const y = panel.h - 76;
        panel.button(box(20, y, 90, 34), "picker-prev", tr("Previous"), .{ .enabled = self.first > 0 });
        panel.label(box(128, y, width - 236, 34), panel.fmt("{d}–{d} / {d}", .{ @min(count, self.first + 1), @min(count, self.first + self.page), count }), .body);
        panel.button(box(panel.w - 110, y, 90, 34), "picker-next", tr("Next"), .{ .enabled = self.first + self.page < count });
    }
};
