//! Paint's command palette. Commands are app actions, not callbacks owned by
//! the widget. The host dispatches the result in its usual edit transaction.
//! State and layout are independent of the renderer, and paint, pointer and
//! inspection consume the same Layout.
const std = @import("std");

pub const Command = enum {
    new,
    open,
    import_layer,
    rename_document,
    rename_layer,
    save_project,
    export_png,
    undo,
    redo,
    reset_view,
    toggle_grid,
    toggle_rulers,
    toggle_snap,
    zoom_in,
    zoom_out,
    crop,
    flip_h,
    flip_v,
    rotate_cw,
    rotate_ccw,
    invert,
    grayscale,
    warm,
    resize,
    select_all,
    deselect,
    cut,
    copy,
    paste,
    erase_selection,
    tool_select,
    tool_pan,
    tool_pencil,
    tool_brush,
    tool_calligraphy,
    tool_airbrush,
    tool_eraser,
    tool_fill,
    tool_eyedropper,
    tool_text,
    tool_line,
    tool_arrow,
    tool_rect,
    tool_rounded_rect,
    tool_ellipse,
    tool_polygon,
    tool_zoom,

    pub fn info(command: Command) Info {
        return switch (command) {
            .new => .{ .title = "New canvas", .group = "Document", .terms = "create blank tab" },
            .open => .{ .title = "Open file", .group = "Document", .terms = "load image project" },
            .import_layer => .{ .title = "Import PNG as layer", .group = "Layers", .terms = "image load insert" },
            .rename_document => .{ .title = "Rename document", .group = "Document", .terms = "tab title" },
            .rename_layer => .{ .title = "Rename layer", .group = "Layers", .terms = "name active" },
            .save_project => .{ .title = "Save project", .group = "Document", .terms = "write layers" },
            .export_png => .{ .title = "Export image", .group = "Document", .terms = "save image flatten PNG JPEG WebP" },
            .undo => .{ .title = "Undo", .group = "Edit", .terms = "history back" },
            .redo => .{ .title = "Redo", .group = "Edit", .terms = "history forward" },
            .reset_view => .{ .title = "Fit canvas", .group = "View", .terms = "reset view fit to window center" },
            .toggle_grid => .{ .title = "Toggle grid", .group = "View", .terms = "draw guides document pixels" },
            .toggle_rulers => .{ .title = "Toggle rulers", .group = "View", .terms = "coordinates measure canvas" },
            .toggle_snap => .{ .title = "Snap to grid", .group = "View", .terms = "align draw points guides" },
            .zoom_in => .{ .title = "Zoom in", .group = "View", .terms = "enlarge magnify plus" },
            .zoom_out => .{ .title = "Zoom out", .group = "View", .terms = "reduce shrink minus" },
            .crop => .{ .title = "Crop to selection", .group = "Canvas", .terms = "trim cut bounds" },
            .flip_h => .{ .title = "Flip horizontally", .group = "Canvas", .terms = "mirror left right horizontal" },
            .flip_v => .{ .title = "Flip vertically", .group = "Canvas", .terms = "mirror top bottom vertical" },
            .rotate_cw => .{ .title = "Rotate clockwise", .group = "Canvas", .terms = "turn right 90 cw" },
            .rotate_ccw => .{ .title = "Rotate counterclockwise", .group = "Canvas", .terms = "turn left 90 ccw anticlockwise" },
            .invert => .{ .title = "Invert colors", .group = "Filters", .terms = "negative reverse" },
            .grayscale => .{ .title = "Grayscale", .group = "Filters", .terms = "black white monochrome desaturate" },
            .warm => .{ .title = "Warm colors", .group = "Filters", .terms = "temperature tint" },
            .resize => .{ .title = "Resize canvas", .group = "Canvas", .terms = "dimensions width height scale" },
            .select_all => .{ .title = "Select all", .group = "Selection", .terms = "whole canvas" },
            .deselect => .{ .title = "Deselect", .group = "Selection", .terms = "clear selection none" },
            .cut => .{ .title = "Cut selection", .group = "Selection", .terms = "clipboard remove" },
            .copy => .{ .title = "Copy selection", .group = "Selection", .terms = "clipboard duplicate" },
            .paste => .{ .title = "Paste selection", .group = "Selection", .terms = "clipboard insert" },
            .erase_selection => .{ .title = "Erase selection", .group = "Selection", .terms = "delete clear transparent" },
            .tool_select => .{ .title = "Select tool", .group = "Tools", .terms = "selection rectangle marquee" },
            .tool_pan => .{ .title = "Pan tool", .group = "Tools", .terms = "hand move view" },
            .tool_pencil => .{ .title = "Pencil", .group = "Tools", .terms = "draw pixel" },
            .tool_brush => .{ .title = "Brush", .group = "Tools", .terms = "paint freehand" },
            .tool_calligraphy => .{ .title = "Calligraphy", .group = "Tools", .terms = "pen nib angle" },
            .tool_airbrush => .{ .title = "Airbrush", .group = "Tools", .terms = "spray paint" },
            .tool_eraser => .{ .title = "Eraser", .group = "Tools", .terms = "transparent remove" },
            .tool_fill => .{ .title = "Fill bucket", .group = "Tools", .terms = "flood paint" },
            .tool_eyedropper => .{ .title = "Eyedropper", .group = "Tools", .terms = "pick sample color" },
            .tool_text => .{ .title = "Text", .group = "Tools", .terms = "type font label" },
            .tool_line => .{ .title = "Line", .group = "Tools", .terms = "straight segment shape" },
            .tool_arrow => .{ .title = "Arrow", .group = "Tools", .terms = "pointer head shape" },
            .tool_rect => .{ .title = "Rectangle", .group = "Tools", .terms = "square shape box" },
            .tool_rounded_rect => .{ .title = "Rounded rectangle", .group = "Tools", .terms = "square shape corner radius" },
            .tool_ellipse => .{ .title = "Ellipse", .group = "Tools", .terms = "circle oval shape" },
            .tool_polygon => .{ .title = "Polygon or star", .group = "Tools", .terms = "sides triangle shape" },
            .tool_zoom => .{ .title = "Zoom tool", .group = "Tools", .terms = "magnify view" },
        };
    }

    pub fn inspectionId(command: Command) []const u8 {
        return switch (command) {
            inline else => |tag| "palette_" ++ @tagName(tag),
        };
    }
};

pub const Info = struct { title: []const u8, group: []const u8, terms: []const u8 = "" };
const commands = std.enums.values(Command);

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |offset| {
        if (std.ascii.eqlIgnoreCase(haystack[offset..][0..needle.len], needle)) return true;
    }
    return false;
}

fn matches(command: Command, query: []const u8) bool {
    const info = command.info();
    var words = std.mem.tokenizeAny(u8, query, " \t");
    while (words.next()) |word| {
        if (!containsIgnoreCase(info.title, word) and !containsIgnoreCase(info.group, word) and
            !containsIgnoreCase(info.terms, word) and !containsIgnoreCase(@tagName(command), word)) return false;
    }
    return true;
}

pub const Point = struct { x: f64, y: f64 };
pub const Rect = struct {
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,

    pub fn contains(box: Rect, x: f64, y: f64) bool {
        return box.w > 0 and box.h > 0 and x >= box.x and y >= box.y and x < box.x + box.w and y < box.y + box.h;
    }
    fn valid(box: Rect) bool {
        return box.w > 0 and box.h > 0;
    }
    fn local(box: Rect, origin: Rect) Rect {
        return .{ .x = box.x - origin.x, .y = box.y - origin.y, .w = box.w, .h = box.h };
    }
    fn native(box: Rect) @import("app_kit").ui.cairo.Rect {
        return .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) };
    }
    fn inspected(box: Rect, title: f64) @import("app_kit").ui.client_inspection.Rect {
        return .{ .x = box.x, .y = box.y + title, .w = box.w, .h = box.h };
    }
};

pub const Layout = struct {
    panel: Rect = .{},
    query: Rect = .{},
    clear: Rect = .{},
    close: Rect = .{},
    rows: Rect = .{},
    footer: Rect = .{},
    heading: Rect = .{},
    first: usize = 0,
    count: usize = 0,
    capacity: usize = 0,
    total: usize = 0,

    pub const row_height: f64 = 36;

    pub fn row(layout: Layout, visible_index: usize) Rect {
        if (visible_index >= layout.count) return .{};
        return .{ .x = layout.rows.x, .y = layout.rows.y + @as(f64, @floatFromInt(visible_index)) * row_height, .w = layout.rows.w, .h = row_height };
    }
};

pub const Key = enum { text, backspace, delete, left, right, home, end, up, down, page_up, page_down, select_all, enter, escape };
pub const Action = union(enum) { none, closed, execute: Command };
pub const Hit = union(enum) { outside, blank, query, clear, close, command: Command };

pub const Palette = struct {
    visible: bool = false,
    bytes: [256]u8 = undefined,
    len: usize = 0,
    cursor: usize = 0,
    anchor: ?usize = null,
    selected: usize = 0,
    enabled: std.EnumSet(Command) = .full,

    pub fn open(self: *Palette) void {
        self.reset();
        self.visible = true;
    }
    pub fn close(self: *Palette) void {
        self.visible = false;
    }
    pub fn reset(self: *Palette) void {
        self.len = 0;
        self.cursor = 0;
        self.anchor = null;
        self.selected = 0;
    }
    pub fn text(self: *const Palette) []const u8 {
        return self.bytes[0..self.len];
    }
    pub fn selection(self: *const Palette) ?struct { start: usize, end: usize } {
        const anchor = self.anchor orelse return null;
        if (anchor == self.cursor) return null;
        return .{ .start = @min(anchor, self.cursor), .end = @max(anchor, self.cursor) };
    }

    pub fn setEnabled(self: *Palette, command: Command, enabled: bool) void {
        const was_selected = self.selectedCommand();
        if (enabled) self.enabled.insert(command) else self.enabled.remove(command);
        if (was_selected) |wanted| {
            var index: usize = 0;
            for (commands) |candidate| {
                if (!self.enabled.contains(candidate) or !matches(candidate, self.text())) continue;
                if (candidate == wanted) {
                    self.selected = index;
                    return;
                }
                index += 1;
            }
        }
        self.selected = @min(self.selected, self.matchCount() -| 1);
    }

    pub fn matchCount(self: *const Palette) usize {
        var count: usize = 0;
        for (commands) |command| {
            if (self.enabled.contains(command) and matches(command, self.text())) count += 1;
        }
        return count;
    }
    pub fn matchAt(self: *const Palette, wanted: usize) ?Command {
        var index: usize = 0;
        for (commands) |command| {
            if (!self.enabled.contains(command) or !matches(command, self.text())) continue;
            if (index == wanted) return command;
            index += 1;
        }
        return null;
    }
    pub fn selectedCommand(self: *const Palette) ?Command {
        return self.matchAt(self.selected);
    }

    fn previousBoundary(bytes: []const u8, position: usize) usize {
        if (position == 0) return 0;
        var index = position - 1;
        while (index > 0 and bytes[index] & 0xc0 == 0x80) index -= 1;
        return index;
    }

    fn nextBoundary(bytes: []const u8, position: usize) usize {
        if (position >= bytes.len) return bytes.len;
        var index = position + 1;
        while (index < bytes.len and bytes[index] & 0xc0 == 0x80) index += 1;
        return index;
    }

    pub fn setCursor(self: *Palette, offset: usize, extend: bool) void {
        if (extend) {
            if (self.anchor == null) self.anchor = self.cursor;
        } else self.anchor = null;
        var index = @min(offset, self.len);
        while (index > 0 and index < self.len and self.bytes[index] & 0xc0 == 0x80) index -= 1;
        self.cursor = index;
    }

    fn replace(self: *Palette, start: usize, end: usize, input: []const u8) void {
        const suffix = self.bytes[end..self.len];
        const next_len = self.len - (end - start) + input.len;
        if (next_len > self.bytes.len) return;
        const next_suffix = self.bytes[start + input.len .. next_len];
        if (input.len > end - start) {
            std.mem.copyBackwards(u8, next_suffix, suffix);
        } else {
            std.mem.copyForwards(u8, next_suffix, suffix);
        }
        @memcpy(self.bytes[start..][0..input.len], input);
        self.len = next_len;
        self.cursor = start + input.len;
        self.anchor = null;
        self.selected = 0;
    }

    /// Reject malformed UTF-8 or controls and never cut a code point when the
    /// fixed-capacity query fills. A failed paste keeps the old selection.
    pub fn insert(self: *Palette, input: []const u8) void {
        if (input.len == 0 or input.len > self.bytes.len or !std.unicode.utf8ValidateSlice(input)) return;
        for (input) |byte| if (byte < 0x20 or byte == 0x7f) return;
        if (self.selection()) |range| self.replace(range.start, range.end, input) else self.replace(self.cursor, self.cursor, input);
    }

    fn delete(self: *Palette, backward: bool) void {
        if (self.selection()) |range| {
            self.replace(range.start, range.end, "");
        } else {
            const start = if (backward) previousBoundary(self.text(), self.cursor) else self.cursor;
            const end = if (backward) self.cursor else nextBoundary(self.text(), self.cursor);
            if (start != end) self.replace(start, end, "") else self.anchor = null;
        }
    }

    fn moveSelection(self: *Palette, delta: i32) void {
        const count = self.matchCount();
        if (count == 0) {
            self.selected = 0;
            return;
        }
        const value = @as(i64, @intCast(self.selected)) + delta;
        self.selected = @intCast(std.math.clamp(value, 0, @as(i64, @intCast(count - 1))));
    }

    /// Keep the selected result visible. No stale scroll index survives a
    /// query change, a disabled action or a shorter resized window.
    pub fn layout(self: *const Palette, width: i32, height: i32) Layout {
        const w: f64 = @floatFromInt(@max(0, width));
        const h: f64 = @floatFromInt(@max(0, height));
        const panel_w = std.math.clamp(w - 16, 0, 620);
        const panel_h = std.math.clamp(h - 16, 0, 448);
        if (panel_w < 120 or panel_h < 132) return .{};
        const x = (w - panel_w) / 2;
        const y = std.math.clamp(h * 0.10, 8, @max(8, h - panel_h - 8));
        const inset: f64 = 12;
        const query = Rect{ .x = x + inset, .y = y + 42, .w = panel_w - inset * 2, .h = 44 };
        const rows_y = query.y + query.h + 8;
        const footer_h: f64 = 26;
        const available = @max(0, y + panel_h - inset - footer_h - rows_y);
        const capacity: usize = @intFromFloat(@floor(available / Layout.row_height));
        const total = self.matchCount();
        const count = @min(capacity, total);
        const first = if (count == 0) 0 else @min(total - count, self.selected + 1 -| count);
        const rows_height = @as(f64, @floatFromInt(capacity)) * Layout.row_height;
        return .{
            .panel = .{ .x = x, .y = y, .w = panel_w, .h = panel_h },
            .heading = .{ .x = x + inset, .y = y + 8, .w = panel_w - 60, .h = 30 },
            .query = query,
            .clear = if (self.len == 0) .{} else .{ .x = query.x + query.w - 38, .y = query.y + 6, .w = 32, .h = 32 },
            .close = .{ .x = x + panel_w - 40, .y = y + 7, .w = 28, .h = 28 },
            .rows = .{ .x = x + inset, .y = rows_y, .w = panel_w - 2 * inset, .h = rows_height },
            .footer = .{ .x = x + inset, .y = y + panel_h - inset - footer_h, .w = panel_w - 2 * inset, .h = footer_h },
            .first = first,
            .count = count,
            .capacity = capacity,
            .total = total,
        };
    }

    pub fn key(self: *Palette, geometry: Layout, pressed: Key, utf8: []const u8, extend: bool) Action {
        if (!self.visible) return .none;
        switch (pressed) {
            .text => self.insert(utf8),
            .backspace => self.delete(true),
            .delete => self.delete(false),
            .left => {
                const target = if (!extend and self.selection() != null) self.selection().?.start else previousBoundary(self.text(), self.cursor);
                self.setCursor(target, extend);
            },
            .right => {
                const target = if (!extend and self.selection() != null) self.selection().?.end else nextBoundary(self.text(), self.cursor);
                self.setCursor(target, extend);
            },
            .home => self.setCursor(0, extend),
            .end => self.setCursor(self.len, extend),
            .select_all => {
                self.anchor = 0;
                self.cursor = self.len;
            },
            .up => self.moveSelection(-1),
            .down => self.moveSelection(1),
            .page_up => self.moveSelection(-@as(i32, @intCast(@max(1, geometry.capacity)))),
            .page_down => self.moveSelection(@intCast(@max(1, geometry.capacity))),
            .enter => {
                if (geometry.capacity > 0) if (self.selectedCommand()) |command| {
                    self.close();
                    return .{ .execute = command };
                };
            },
            .escape => {
                self.close();
                return .closed;
            },
        }
        return .none;
    }

    /// Wheel units are result rows. Positive moves toward later matches.
    pub fn wheel(self: *Palette, _: Layout, delta: i32) void {
        if (self.visible) self.moveSelection(delta);
    }

    pub fn hit(self: *const Palette, geometry: Layout, x: f64, y: f64) Hit {
        if (!geometry.panel.contains(x, y)) return .outside;
        if (geometry.close.contains(x, y)) return .close;
        if (geometry.clear.contains(x, y)) return .clear;
        if (geometry.query.contains(x, y)) return .query;
        for (0..geometry.count) |index| {
            if (!geometry.row(index).contains(x, y)) continue;
            if (self.matchAt(geometry.first + index)) |command| return .{ .command = command };
        }
        return .blank;
    }

    pub fn click(self: *Palette, geometry: Layout, x: f64, y: f64) Action {
        if (!self.visible) return .none;
        switch (self.hit(geometry, x, y)) {
            .outside, .close => {
                self.close();
                return .closed;
            },
            .clear => self.reset(),
            .query => self.setCursor(self.len, false),
            .blank => {},
            .command => |command| {
                self.close();
                return .{ .execute = command };
            },
        }
        return .none;
    }

    pub fn inspectionControls(self: *const Palette, allocator: std.mem.Allocator, geometry: Layout, titlebar_height: i32) ![]@import("app_kit").ui.client_inspection.Control {
        const Control = @import("app_kit").ui.client_inspection.Control;
        if (!self.visible or !geometry.panel.valid()) return &.{};
        const title: f64 = @floatFromInt(titlebar_height);
        const clear_count: usize = if (geometry.clear.valid()) 1 else 0;
        const controls = try allocator.alloc(Control, geometry.count + 2 + clear_count);
        controls[0] = .{ .id = "palette_query", .rect = geometry.query.inspected(title) };
        controls[1] = .{ .id = "palette_close", .rect = geometry.close.inspected(title) };
        if (clear_count != 0) controls[2] = .{ .id = "palette_clear", .rect = geometry.clear.inspected(title) };
        for (controls[2 + clear_count ..], 0..) |*control, index| {
            const command = self.matchAt(geometry.first + index) orelse unreachable;
            control.* = .{ .id = command.inspectionId(), .rect = geometry.row(index).inspected(title) };
        }
        return controls;
    }

    pub fn paint(self: *const Palette, cr: *anyopaque, geometry: Layout, focused: bool, pointer: ?Point) void {
        if (!self.visible or !geometry.panel.valid()) return;
        const kit = @import("app_kit");
        const ui = kit.ui;
        const c = kit.c;
        ui.cairo.setSource(cr, ui.widgets.dialog.backdropColor());
        c.cairo_paint(@ptrCast(cr));
        var layer = ui.cairo.Layer.beginVisible(cr, geometry.panel.native()) orelse return;
        defer layer.finish();
        const palette = ui.theme.shellPalette();
        layer.renderer.palette = palette;
        const renderer = &layer.renderer;
        ui.widgets.dialog.paintFrame(renderer, layer.local());

        const heading = geometry.heading.local(geometry.panel).native();
        renderer.drawText(heading.x, heading.y, heading.w, heading.h, .{
            .content = "Command Palette",
            .font_size = palette.title_size,
            .weight = 600,
            .color = palette.fg,
        });
        const query = geometry.query.local(geometry.panel).native();
        const field = ui.widgets.field.paintFrame(renderer, query, .{
            .leading_icon = .search,
            .trailing = if (self.len != 0) .accessory else .none,
        }, .{ .focused = focused });
        paintQuery(self, renderer, field, focused);

        const hover = pointer orelse Point{ .x = -1, .y = -1 };
        if (geometry.clear.valid()) paintClose(renderer, geometry.clear.local(geometry.panel).native(), geometry.clear.contains(hover.x, hover.y));
        paintClose(renderer, geometry.close.local(geometry.panel).native(), geometry.close.contains(hover.x, hover.y));

        if (geometry.total == 0) {
            const box = geometry.rows.local(geometry.panel).native();
            renderer.drawText(box.x, box.y, box.w, box.h, .{
                .content = "No matching commands",
                .font_size = palette.font_size,
                .color = palette.dim,
                .centered = true,
            });
        }
        for (0..geometry.count) |index| {
            const command = self.matchAt(geometry.first + index) orelse continue;
            const row = geometry.row(index);
            const box = row.local(geometry.panel).native();
            const selected = geometry.first + index == self.selected;
            ui.widgets.row.paint(renderer, box, .{
                .hover = row.contains(hover.x, hover.y),
                .selected = selected,
                .focused = focused and selected,
            }, box.h);
            const info = command.info();
            const category_w = if (box.w >= 280) @min(100, box.w / 3) else 0;
            const icon_size: f32 = 16;
            renderer.drawIcon(box.x + 13, box.y + (box.h - icon_size) / 2, icon_size, icon_size, .{
                .id = commandIcon(command),
                .color = if (selected) palette.accent else palette.dim,
            });
            renderer.drawText(box.x + 40, box.y, @max(0, box.w - 48 - category_w), box.h, .{
                .content = info.title,
                .font_size = palette.font_size,
                .color = palette.fg,
            });
            renderer.drawText(box.x + box.w - category_w - 8, box.y, category_w, box.h, .{
                .content = info.group,
                .font_size = palette.app_status_size,
                .color = palette.dim,
                .right_aligned = true,
            });
        }
        const footer = geometry.footer.local(geometry.panel).native();
        var status_buf: [96]u8 = undefined;
        const status = std.fmt.bufPrint(&status_buf, "{d} of {d}  ·  ↑ ↓ Navigate  ·  Enter Run  ·  Esc Close", .{
            if (geometry.total == 0) 0 else @min(self.selected + 1, geometry.total), geometry.total,
        }) catch "";
        renderer.drawText(footer.x, footer.y, footer.w, footer.h, .{
            .content = status,
            .font_size = palette.app_status_size,
            .color = palette.dim,
        });
    }
};

fn commandIcon(command: Command) @import("app_kit").ui.layout.IconId {
    return switch (command) {
        .new => .plus,
        .open => .open,
        .save_project, .export_png => .save,
        .undo => .undo,
        .redo => .refresh,
        .reset_view => .fit,
        .zoom_in, .tool_zoom => .zoom_in,
        .zoom_out => .zoom_out,
        .crop => .crop,
        .rotate_cw, .rotate_ccw => .rotate,
        .select_all, .tool_select => .region,
        .deselect => .close,
        .cut => .cut,
        .copy => .copy,
        .paste => .paste,
        .erase_selection, .tool_eraser => .trash,
        else => .edit,
    };
}

fn paintClose(renderer: anytype, box: @import("app_kit").ui.cairo.Rect, hovered: bool) void {
    @import("app_kit").ui.widgets.button.paint(renderer, box, .{ .variant = .ghost, .size = .sm, .icon = .close }, .{
        .pointer = if (hovered) .hover else .idle,
    });
}

fn paintQuery(self: *const Palette, renderer: anytype, field: anytype, focused: bool) void {
    const ui = @import("app_kit").ui;
    const palette = renderer.palette orelse ui.theme.global;
    const box = field.text;
    if (box.w <= 0 or box.h <= 0) return;
    if (self.len == 0) {
        renderer.drawText(box.x, box.y, box.w, box.h, .{
            .content = "Search tools and commands…",
            .font_size = field.font_size,
            .color = palette.dim,
        });
        if (focused) renderer.fillRect(box.x, box.y + 8, 1, @max(0, box.h - 16), .{ .color = palette.accent });
        return;
    }
    const style: ui.layout.TextStyle = .{ .content = self.text(), .font_size = field.font_size, .color = palette.fg };
    var prefix = style;
    prefix.content = self.text()[0..self.cursor];
    const caret = renderer.textWidth(prefix);
    const scroll = @max(0, caret - box.w + 2);
    const x = box.x - scroll;
    const old_clip = renderer.clip;
    defer renderer.clip = old_clip;
    renderer.clip = ui.paint.intersectClip(old_clip, box);
    if (focused) if (self.selection()) |range| {
        prefix.content = self.text()[0..range.start];
        const start = renderer.textWidth(prefix);
        prefix.content = self.text()[0..range.end];
        const end = renderer.textWidth(prefix);
        renderer.fillRect(x + start, box.y + 8, end - start, @max(0, box.h - 16), .{
            .color = palette.surface_hover,
            .radius = palette.radius,
        });
    };
    renderer.drawText(x, box.y, @max(box.w + scroll, renderer.textWidth(style) + 2), box.h, style);
    if (focused) renderer.fillRect(x + caret, box.y + 8, 1, @max(0, box.h - 16), .{ .color = palette.accent });
}

test "query ignores ASCII case, accepts multiple search words and filters disabled commands" {
    var state: Palette = .{};
    state.open();
    state.insert("CANVAS clockwise");
    try std.testing.expectEqual(@as(usize, 2), state.matchCount());
    try std.testing.expectEqual(Command.rotate_cw, state.selectedCommand().?);
    state.setEnabled(.rotate_cw, false);
    try std.testing.expectEqual(Command.rotate_ccw, state.selectedCommand().?);
    state.reset();
    state.insert("polygon star");
    try std.testing.expectEqual(@as(usize, 1), state.matchCount());
    try std.testing.expectEqual(Command.tool_polygon, state.selectedCommand().?);
}

test "UTF-8 edits preserve codepoint boundaries, selection and invalid paste" {
    var state: Palette = .{};
    state.open();
    state.insert("aé中b");
    const geometry = state.layout(800, 600);
    _ = state.key(geometry, .left, "", false);
    _ = state.key(geometry, .backspace, "", false);
    try std.testing.expectEqualStrings("aéb", state.text());
    state.setCursor(2, false);
    try std.testing.expectEqual(@as(usize, 1), state.cursor);
    _ = state.key(geometry, .right, "", true);
    state.insert("x");
    try std.testing.expectEqualStrings("axb", state.text());
    _ = state.key(geometry, .select_all, "", false);
    state.insert("\xff");
    try std.testing.expectEqualStrings("axb", state.text());
    try std.testing.expect(state.selection() != null);
    state.insert("fill");
    try std.testing.expectEqualStrings("fill", state.text());
}

test "navigation scrolls the selected row into the same geometry click uses" {
    var state: Palette = .{};
    state.open();
    var geometry = state.layout(900, 650);
    try std.testing.expect(geometry.capacity > 0 and geometry.count < geometry.total);
    for (0..25) |_| _ = state.key(geometry, .down, "", false);
    geometry = state.layout(900, 650);
    try std.testing.expect(geometry.first > 0 and state.selected >= geometry.first and state.selected < geometry.first + geometry.count);
    const target = geometry.row(state.selected - geometry.first);
    const want = state.selectedCommand().?;
    const action = state.click(geometry, target.x + target.w / 2, target.y + target.h / 2);
    try std.testing.expectEqual(want, action.execute);
    try std.testing.expect(!state.visible);
}

test "empty query result cannot execute and outside click never falls through" {
    var state: Palette = .{};
    state.open();
    state.insert("does not exist");
    const geometry = state.layout(800, 600);
    try std.testing.expectEqual(@as(usize, 0), geometry.count);
    try std.testing.expectEqual(Action.none, state.key(geometry, .enter, "", false));
    try std.testing.expectEqual(Action.closed, state.click(geometry, 0, 0));
    try std.testing.expect(!state.visible);
}

test "tiny window has no clickable rows and ordinary bounds stay inside the content" {
    var state: Palette = .{};
    state.open();
    const small = state.layout(20, 40);
    try std.testing.expectEqual(@as(usize, 0), small.count);
    try std.testing.expectEqual(Action.none, state.key(small, .enter, "", false));
    const geometry = state.layout(480, 360);
    try std.testing.expect(geometry.panel.x >= 8 and geometry.panel.y >= 8);
    try std.testing.expect(geometry.panel.x + geometry.panel.w <= 472 and geometry.panel.y + geometry.panel.h <= 352);
    try std.testing.expect(geometry.query.y + geometry.query.h <= geometry.rows.y);
    try std.testing.expect(geometry.rows.y + geometry.rows.h <= geometry.footer.y);
    try std.testing.expectEqualStrings("palette_rotate_ccw", Command.rotate_ccw.inspectionId());
}
