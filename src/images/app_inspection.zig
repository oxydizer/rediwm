//! Read-only inspection of the same filmstrip tiles painted and hit by Images.
const std = @import("std");
const inspection = @import("ui").client_inspection;
const App = @import("app.zig").App;

pub fn snapshot(app: *const App, allocator: std.mem.Allocator, titlebar_height: i32, _: u32, _: u32) !inspection.Snapshot {
    const empty: inspection.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    var result: inspection.Snapshot = .{
        .width = app.w,
        .height = app.h + titlebar_height,
        .scale = app.scale,
        .folder = "",
        .list_view = false,
        .location_field = empty,
        .toolbar = &.{},
        .breadcrumbs = &.{},
        .sidebar_rows = &.{},
        .viewport = empty,
        .entries = &.{},
        .entries_offset = 0,
        .entries_total = 0,
    };
    if (app.closed or app.suspended or app.dialog != .none or app.operation != null or app.crop_mode) return result;
    const thumbs = try allocator.alloc(inspection.Entry, app.thumbCount());
    const first = app.thumbStart();
    const title: f64 = @floatFromInt(titlebar_height);
    var count: usize = 0;
    for (0..thumbs.len) |slot| {
        const index = app.indexAt(first + slot);
        const name = std.fs.path.basename(app.paths[index]);
        // Do not serialize paths or invalid UTF-8. Names match the viewer's
        // title, and ambiguous names must fail when selected by identity.
        if (!std.unicode.utf8ValidateSlice(name) or name.len > inspection.max_name) continue;
        const rect = app.thumbRect(slot);
        if (rect.w <= 0 or rect.h <= 0) continue;
        thumbs[count] = .{
            .name = name,
            .path = "",
            .rect = .{ .x = rect.x, .y = rect.y + title, .w = rect.w, .h = rect.h },
            .selected = app.selected == index,
        };
        count += 1;
    }
    result.filmstrip = thumbs[0..count];
    return result;
}
