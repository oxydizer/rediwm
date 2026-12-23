//! Retained source model for the actual native keyboard keymap. The parent
//! keymap is authoritative in nested sessions; only a managed direct seat
//! uses configured labels and permits changing its groups.
const std = @import("std");
const c = @import("c_gfx");
const wl = @import("wayland").server.wl;
const config = @import("config");
const config_sources = config.input_sources;
const registry = @import("registry.zig");
const model = @import("model.zig");
const a = std.heap.c_allocator;
const Self = @This();

pub const Port = struct {
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    change_group: *const fn (*anyopaque, u32) bool,
};

port: ?Port = null,
loop: ?*wl.EventLoop = null,
layout_storage: std.heap.ArenaAllocator = .init(a),
list_storage: std.heap.ArenaAllocator = .init(a),
layouts: [config_sources.max_layouts]config_sources.Layout = undefined,
layout_count: usize = 0,
group: ?u32 = null,
list: []const model.Source = &.{},
generation: u64 = 0,
managed: bool = false,
can_change: bool = false,
catalog: ?registry.Catalog = null,
job: ?*registry.Job = null,
job_source: ?*wl.EventSource = null,
catalog_failed: bool = false,

pub fn init(self: *Self, loop: *wl.EventLoop, port: Port) void {
    self.loop = loop;
    self.port = port;
}

pub fn deinit(self: *Self) void {
    if (self.job_source) |source| source.remove();
    if (self.job) |job| if (job.finish()) |found| {
        var catalog = found;
        catalog.deinit();
    };
    if (self.catalog) |*catalog| catalog.deinit();
    self.list_storage.deinit();
    self.layout_storage.deinit();
    self.* = .{};
}

fn notify(self: *Self) void {
    if (self.port) |port| port.changed(port.context);
}

pub fn setKeymap(self: *Self, map: ?*c.xkb_keymap, managed: bool, configured: config_sources.List) void {
    self.list = &.{};
    _ = self.layout_storage.reset(.retain_capacity);
    const mem = self.layout_storage.allocator();
    self.layout_count = 0;
    self.group = null;
    self.managed = managed;
    // On the direct path the configured groups were compiled into this very
    // map. For nested sessions use the real parent names, never guess based
    // on our own configuration merely because the group counts happen to fit.
    if (map) |keymap| {
        const count = @min(c.xkb_keymap_num_layouts(keymap), config_sources.max_layouts);
        const trusted_names = managed and configured.len == count;
        for (0..count) |i| {
            const layout = if (trusted_names) configured.items[i] else blk: {
                const name = c.xkb_keymap_layout_get_name(keymap, @intCast(i));
                break :blk config_sources.Layout{ .layout = if (name) |found| std.mem.span(found) else "?" };
            };
            self.layouts[i] = .{
                .layout = mem.dupe(u8, layout.layout) catch break,
                .variant = mem.dupe(u8, layout.variant) catch break,
                .label = mem.dupe(u8, layout.label) catch break,
            };
            self.layout_count += 1;
        }
        if (trusted_names and self.layout_count > 1) self.wantCatalog();
    }
    self.rebuild();
}

fn rebuild(self: *Self) void {
    self.list = &.{};
    _ = self.list_storage.reset(.retain_capacity);
    self.list = model.build(self.list_storage.allocator(), if (self.catalog) |*found| found else null, self.layouts[0..self.layout_count], &.{}) catch &.{};
    self.generation +%= 1;
    self.notify();
}

fn wantCatalog(self: *Self) void {
    const loop = self.loop orelse return;
    if (self.job != null or self.catalog != null or self.catalog_failed) return;
    const job = registry.Job.start() catch {
        self.catalog_failed = true;
        return;
    };
    self.job_source = loop.addFd(*Self, job.fd, .{ .readable = true }, catalogReady, self) catch {
        if (job.finish()) |found| self.catalog = found else self.catalog_failed = true;
        return;
    };
    self.job = job;
}

fn catalogReady(_: c_int, _: wl.EventMask, self: *Self) c_int {
    if (self.job_source) |source| source.remove();
    self.job_source = null;
    const job = self.job orelse return 0;
    self.job = null;
    if (job.finish()) |found| self.catalog = found else self.catalog_failed = true;
    self.rebuild();
    return 0;
}

pub fn observe(self: *Self, group: u32) void {
    const next: ?u32 = if (group < self.layout_count) group else null;
    if (self.group == next) return;
    self.group = next;
    self.notify();
}

pub fn authorize(self: *Self, allowed: bool) void {
    if (self.can_change == allowed) return;
    self.can_change = allowed;
    self.notify();
}

pub fn activeIndex(self: *const Self) ?usize {
    const group = self.group orelse return null;
    return if (group < self.list.len) group else null;
}

pub fn activeLabel(self: *const Self) []const u8 {
    return self.list[self.activeIndex() orelse return ""].label;
}

pub fn activeLayoutLabel(self: *const Self) []const u8 {
    const group = self.group orelse return "";
    return if (group < self.layout_count and group < self.list.len) self.list[group].label else "";
}

pub fn enabled(self: *const Self, index: usize) bool {
    return self.managed and self.can_change and index < self.layout_count;
}

pub fn select(self: *Self, index: usize) bool {
    if (!self.enabled(index)) return false;
    const port = self.port orelse return false;
    // No optimistic group state: only the actual modifier event changes it.
    return port.change_group(port.context, @intCast(index));
}

pub fn cycle(self: *Self, forward: bool) bool {
    if (self.layout_count < 2) return false;
    const current = self.group orelse return false;
    const count = self.layout_count;
    return self.select(if (forward) (current + 1) % count else (current + count - 1) % count);
}

test "native input source model follows actual keymap and does not pretend nested or failed switches work" {
    const t = std.testing;
    const context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContext;
    defer c.xkb_context_unref(context);
    const names: c.struct_xkb_rule_names = .{ .layout = "us,de" };
    const map = c.xkb_keymap_new_from_names(context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.Keymap;
    defer c.xkb_keymap_unref(map);
    const Fixture = struct {
        requested: ?u32 = null,
        accept: bool = true,
        fn changed(_: *anyopaque) void {}
        fn change(ctx: *anyopaque, group: u32) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.requested = group;
            return self.accept;
        }
    };
    var fixture: Fixture = .{};
    var sources: Self = .{ .port = .{ .context = &fixture, .changed = Fixture.changed, .change_group = Fixture.change } };
    defer sources.deinit();
    const configured = config_sources.split(.{ .xkb_layout = "us,de", .xkb_variant = "", .xkb_labels = "EN,DE" });
    sources.setKeymap(map, true, configured);
    sources.authorize(true);
    try t.expect(sources.activeIndex() == null);
    sources.observe(0);
    try t.expectEqualStrings("EN", sources.activeLabel());
    try t.expect(sources.select(1));
    try t.expectEqual(@as(?u32, 1), fixture.requested);
    try t.expectEqualStrings("EN", sources.activeLabel());
    sources.observe(1);
    try t.expectEqualStrings("DE", sources.activeLabel());
    fixture.accept = false;
    try t.expect(!sources.cycle(true));
    try t.expectEqualStrings("DE", sources.activeLabel());
    sources.authorize(false);
    try t.expect(!sources.select(0));
    const wrong = config_sources.split(.{ .xkb_layout = "ru,jp", .xkb_variant = "", .xkb_labels = "RU,JP" });
    sources.setKeymap(map, false, wrong);
    sources.observe(1);
    sources.authorize(true);
    try t.expect(!sources.enabled(0));
    try t.expect(std.mem.indexOf(u8, sources.list[1].name, "German") != null);
    try t.expect(!std.mem.eql(u8, sources.activeLabel(), "JP"));
    sources.setKeymap(null, false, wrong);
    try t.expectEqual(@as(usize, 0), sources.list.len);
    try t.expectEqualStrings("", sources.activeLabel());
}
