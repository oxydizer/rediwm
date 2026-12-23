//! Shared input-source presentation model. All strings belong to the caller's
//! arena; both compositor adapters use the same names, labels and numbering.
const std = @import("std");
const config_sources = @import("config").input_sources;
const registry = @import("registry.zig");
const labels = @import("labels.zig");
const fcitx = @import("fcitx.zig");

pub const Kind = enum { xkb, fcitx };
pub const Source = struct {
    kind: Kind,
    id: []const u8,
    name: []const u8,
    label: []const u8,
    group: u32 = 0,
};
pub const max_sources = config_sources.max_layouts + 32;

pub fn describe(a: std.mem.Allocator, catalog: ?*const registry.Catalog, layout: config_sources.Layout) []const u8 {
    if (catalog) |found| if (found.find(layout.layout, layout.variant)) |entry| {
        if (entry.description.len > 0) return entry.description;
    };
    var buf: [160]u8 = undefined;
    return a.dupe(u8, layout.format(&buf)) catch layout.layout;
}

pub fn build(a: std.mem.Allocator, catalog: ?*const registry.Catalog, layouts: []const config_sources.Layout, methods: []const fcitx.Method) ![]Source {
    const count = @min(layouts.len + methods.len, max_sources);
    const list = try a.alloc(Source, count);
    var texts: [max_sources]labels.Text = undefined;
    var explicit: [max_sources]bool = @splat(false);
    for (layouts[0..@min(layouts.len, count)], 0..) |layout, i| {
        if (layout.label.len > 0) {
            texts[i] = .{};
            texts[i].set(layout.label);
            explicit[i] = true;
        } else {
            const brief = if (catalog) |found| (if (found.find(layout.layout, layout.variant)) |entry| entry.brief else "") else "";
            texts[i] = labels.base(brief, layout.layout);
        }
        var buf: [160]u8 = undefined;
        list[i] = .{
            .kind = .xkb,
            .id = a.dupe(u8, layout.format(&buf)) catch layout.layout,
            .name = describe(a, catalog, layout),
            .label = "",
            .group = @intCast(i),
        };
    }
    for (methods, 0..) |method, j| {
        const i = layouts.len + j;
        if (i >= count) break;
        if (method.label.len > 0) {
            texts[i] = .{};
            texts[i].set(method.label);
            explicit[i] = true;
        } else texts[i] = labels.base(method.language, method.name);
        list[i] = .{ .kind = .fcitx, .id = a.dupe(u8, method.name) catch "", .name = a.dupe(u8, method.display) catch "", .label = "" };
    }
    labels.disambiguate(texts[0..count], explicit[0..count]);
    for (list, 0..) |*source, i| source.label = a.dupe(u8, texts[i].slice()) catch "";
    return list;
}

test "native input source model uses the same explicit labels and bounded Fcitx identities" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const layouts = [_]config_sources.Layout{ .{ .layout = "us", .label = "EN" }, .{ .layout = "de" }, .{ .layout = "de", .variant = "nodeadkeys" } };
    const methods = [_]fcitx.Method{.{ .name = "pinyin", .display = "Pinyin", .label = "拼", .language = "zh_CN" }};
    const sources = try build(arena.allocator(), null, &layouts, &methods);
    try std.testing.expectEqual(@as(usize, 4), sources.len);
    try std.testing.expectEqualStrings("EN", sources[0].label);
    try std.testing.expectEqualStrings("DE₁", sources[1].label);
    try std.testing.expectEqualStrings("DE₂", sources[2].label);
    try std.testing.expectEqualStrings("de(nodeadkeys)", sources[2].id);
    try std.testing.expectEqualStrings("拼", sources[3].label);
    try std.testing.expectEqual(Kind.fcitx, sources[3].kind);
}
