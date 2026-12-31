//! Classic panel inventory, backed by the native shell's applied leaves.
//! Only panels Clint actually has are registered here. No alternate layout,
//! client content, rendering or state mutation.
const std = @import("std");
const c = @import("native_scene");
const p = @import("ipc/protocol.zig");
const Bar = @import("taskbar/native.zig");
const Host = @import("native_desktop.zig").Host;
const options = @import("native_options");
const Box = Bar.Box;

const Panel = enum { input_sources, start_menu, power_menu, volume_popup, toast, capture_picker, calendar, taskbar };

fn rect(box: c.struct_rediwm_snap) p.RectData {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

fn nonempty(b: Box) bool {
    return b.width > 0 and b.height > 0;
}

/// Match the already-applied shell leaf and its owning output origin.
/// Coordinates are layout pixels, including the actual head offset, not a
/// scaled raster size or a guessed default output.
pub fn applied(scene: *c.struct_server, head_index: u32, box: Box, kind: c.enum_desktop_scene_hit_kind) ?p.RectData {
    if (head_index >= scene.head_count or !nonempty(box)) return null;
    const head = scene.heads[head_index].box;
    var link: *c.struct_wl_list = scene.stack.prev;
    while (link != &scene.stack) : (link = link.prev) {
        const view: *c.struct_scene_view = @fieldParentPtr("link", link);
        if (view.outputs == 0 or c.desktop_scene_hit_kind(scene, view) != kind) continue;
        const b = view.box;
        if (b.x == @as(i64, head.x) + box.x and b.y == @as(i64, head.y) + box.y and
            b.width == box.width and b.height == box.height) return rect(b);
    }
    return null;
}

const Menu = struct {
    name: Panel,
    box: Box,
    head: u32 = 0,
};

/// Independent of model text, an open panel maps to its actual retained
/// layout. Menus for other native features do not impersonate Classic's
/// window picker, dock, or the external Settings application's widget tree.
fn menu(bar: *const Bar) !?Menu {
    switch (bar.activeMenu()) {
        .start => {
            if (bar.start.rebuild or bar.start.root == null or bar.start.tree_generation != bar.start.painted_generation) return error.Busy;
            return .{ .name = .start_menu, .box = bar.start.box };
        },
        .emoji => {
            if (bar.emoji.rebuild or bar.emoji.root == null) return error.Busy;
            // Classic hosts its emoji picker under Start's panel name.
            return .{ .name = .start_menu, .box = bar.emoji.box };
        },
        .power_menu => return .{ .name = .power_menu, .box = bar.power_menu.box },
        .volume => {
            if (bar.volume.layout_dirty or bar.volume.tree == null) return error.Busy;
            return .{ .name = .volume_popup, .box = bar.volume.box };
        },
        .calendar => return .{ .name = .calendar, .box = bar.calendar.box },
        .sources => {
            const model = bar.sources.model orelse return error.Busy;
            if (bar.sources.generation != model.generation) return error.Busy;
            return .{ .name = .input_sources, .box = bar.sources.box };
        },
        .picker => return if (bar.picker.retiring) null else .{ .name = .capture_picker, .box = bar.picker.box, .head = (bar.picker.output orelse return error.Busy).head },
        .none => {
            const manager = bar.notices.manager orelse return null;
            // Match Classic resolveToast: fading/retiring preview is not
            // an interactive toast panel. The history is not inspected.
            if (manager.preview.phase != .showing or manager.preview.retiring or manager.locked) return null;
            if (manager.preview.id == null or manager.history_revision != bar.notices.paint_revision) return error.Busy;
            return .{ .name = .toast, .box = bar.notices.box };
        },
        else => return null,
    }
}

/// The capture picker is a full-output scene leaf, but Classic's public
/// panel rectangle describes the already-laid-out toolbar, not the shade.
fn toolbarRect(bounds: p.RectData, toolbar: @import("screenshot/toolbar.zig").Box) !p.RectData {
    if (toolbar.x < 0 or toolbar.y < 0 or toolbar.width <= 0 or toolbar.height <= 0 or
        @as(i64, toolbar.x) + toolbar.width > bounds.width or @as(i64, toolbar.y) + toolbar.height > bounds.height) return error.Busy;
    return .{ .x = bounds.x + toolbar.x, .y = bounds.y + toolbar.y, .width = toolbar.width, .height = toolbar.height };
}

const Shown = struct { name: Panel, box: p.RectData };

fn inventory(a: std.mem.Allocator, taskbar: ?p.RectData, shown: ?Shown) !p.ListPanelsResult {
    const names = std.enums.values(Panel);
    const result = try a.alloc(p.PanelData, names.len);
    for (names, result) |name, *entry| {
        const bounds: ?p.RectData = if (name == .taskbar) taskbar else if (shown) |popup| (if (popup.name == name) popup.box else null) else null;
        entry.* = .{ .name = @tagName(name), .open = bounds != null, .box = bounds };
    }
    return .{ .panels = result };
}

pub fn query(host: *Host, scene: *c.struct_server, a: std.mem.Allocator) !p.Response {
    if (!options.kms or !options.test_waits or !options.test_input) return error.Unsupported;
    if (!@import("native_test_motion.zig").fixtureReads(host)) return error.PermissionDenied;
    if (host.session_locked or scene.locker != null or scene.guard_view != null) return error.SessionLocked;
    _ = try @import("native_ipc.zig").windowEpoch(host);
    const bar = &host.bar;
    if (bar.dirty) return error.Busy;
    const taskbar: ?p.RectData = if (bar.visible)
        (applied(scene, 0, bar.box, c.DESKTOP_HIT_PANEL) orelse return error.Busy)
    else
        null;
    const visible: ?Shown = if (try menu(bar)) |candidate| blk: {
        if (!bar.menuVisible()) return error.Busy;
        if (candidate.name == .capture_picker and !host.pickerStillValid()) return error.Busy;
        const bounds = applied(scene, candidate.head, candidate.box, c.DESKTOP_HIT_MENU) orelse return error.Busy;
        break :blk .{ .name = candidate.name, .box = if (candidate.name == .capture_picker) try toolbarRect(bounds, bar.picker.toolbar.box) else bounds };
    } else null;
    return .{ .ok = .{ .list_panels = try inventory(a, taskbar, visible) } };
}

test "panel inventory includes only actual implemented registered panel names" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const taskbar = p.RectData{ .x = -200, .y = 570, .width = 800, .height = 42 };
    const bounds = p.RectData{ .x = -190, .y = 50, .width = 400, .height = 520 };
    const result = try inventory(a, taskbar, .{ .name = .start_menu, .box = bounds });
    var open: usize = 0;
    for (result.panels) |entry| {
        if (entry.open) {
            open += 1;
            if (std.mem.eql(u8, entry.name, "taskbar")) {
                try t.expectEqual(taskbar, entry.box.?);
            } else {
                try t.expectEqualStrings("start_menu", entry.name);
                try t.expectEqual(bounds, entry.box.?);
            }
        } else try t.expect(entry.box == null);
        try t.expect(!std.mem.eql(u8, entry.name, "dock") and !std.mem.eql(u8, entry.name, "window_picker"));
    }
    try t.expectEqual(@as(usize, 2), open);
    const toolbar = @import("screenshot/toolbar.zig").layoutScreenshot(960, .{}).box;
    const projected = try toolbarRect(.{ .x = 1200, .y = -40, .width = 960, .height = 720 }, toolbar);
    try t.expectEqual(@as(i32, 1200) + toolbar.x, projected.x);
    try t.expectEqual(@as(i32, -40) + toolbar.y, projected.y);
    try t.expectEqual(toolbar.width, projected.width);
}
