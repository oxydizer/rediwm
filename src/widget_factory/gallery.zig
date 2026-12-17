//! A gallery of the shared controls in every state at once: the widget
//! factory's pages, and later the theme editor's preview.
//!
//! A pointer can hover one thing and the keyboard focus one, so the forced
//! states cannot come from the host's dispatcher. Each cell instead paints its
//! control under a `Dispatcher` of its own whose `focused`/`hovered` name that
//! control (a focused field even gets its own caret); the other states are
//! plain widget data (`ButtonData.state`, `selected`, `disabled`, an open
//! select). Hover on controls that show it only as a proximity glow is a
//! pointer sample at the cell's centre. A cell may also carry its own palette
//! (the Relief page). The live column is ordinary: its controls sit under one
//! root, `Page.live_root`, which the host's dispatcher drives.
//!
//! Nothing here touches shared input state except `ui.input.active_dispatcher`,
//! set around each cell's paint and restored after.
const std = @import("std");
const ui = @import("ui");
const W = ui.layout.Widget;
const Renderer = ui.paint.Renderer;
const theme = ui.theme;

pub const Cell = struct {
    /// The control. Unused for a live cell, whose control is `Page.live[live.?]`.
    widget: W = .{ .kind = .container },
    live: ?usize = null,
    /// Painted as keyboard focus would show it.
    focus: bool = false,
    /// Painted as the pointer would show it over the cell's centre.
    hover: bool = false,
    /// The theme this cell paints with; null is the page's.
    palette: ?theme.Theme = null,
    /// Preferred width; 0 fills the column, and wider than the column shrinks.
    width: f32 = 0,
    /// Holds `focus`/`hover` for this cell alone; set up by `Page.finish`.
    dispatcher: ui.input.Dispatcher = .{},
    box: Box = .{},

    pub fn control(cell: *Cell, page: *Page) *W {
        return if (cell.live) |index| &page.live[index] else &cell.widget;
    }

    fn popupOpen(cell: *Cell, page: *Page) bool {
        const widget = cell.control(page);
        return widget.kind == .select and widget.kind.select.open;
    }
};

pub const Row = struct {
    label: []const u8,
    /// Logical px of the control's own height.
    height: f32 = 34,
    /// One per page column; null leaves a column empty (a state the control
    /// does not have).
    cells: []?Cell,
    label_box: Box = .{},
};

pub const Section = struct {
    title: []const u8,
    /// One line under the title, or empty.
    note: []const u8 = "",
    rows: []Row,
    title_box: Box = .{},
    note_box: Box = .{},
    header_y: f32 = 0,
};

pub const Box = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };

pub const metrics = struct {
    pub const label_width: f32 = 156;
    pub const column_min: f32 = 116;
    pub const title_height: f32 = 30;
    pub const note_height: f32 = 22;
    pub const header_height: f32 = 26;
    pub const row_gap: f32 = 12;
    pub const section_gap: f32 = 26;
    pub const cell_pad: f32 = 8;
};

pub const Page = struct {
    title: []const u8,
    columns: []const []const u8,
    sections: []Section,
    /// The live column's controls, children of `live_root` for the host's
    /// dispatcher; their callbacks get the page as owner.
    live: []W = &.{},
    live_root: W = .{ .kind = .container },
    /// The root every forced cell hangs from, sized to the visible content:
    /// a dropdown's list fits itself within its tree's root.
    frame: W = .{ .kind = .container },
    /// Height of everything `arrange` laid out, logical px.
    content_height: f32 = 0,
    column_width: f32 = metrics.column_min,
    origin_x: f32 = 0,

    /// Points the forced cells' dispatchers at their controls and the live
    /// root at its children. Call once the page sits where it stays (cells
    /// and live widgets are referenced by address).
    pub fn finish(page: *Page) void {
        page.live_root = .{ .kind = .container, .children = page.live };
        page.live_root.linkParents();
        for (page.sections) |*section| for (section.rows) |*row| for (row.cells) |*slot| {
            const cell = &(slot.* orelse continue);
            if (cell.live != null) continue;
            cell.widget.linkParents();
            cell.widget.parent = &page.frame;
            const widget = target(&cell.widget);
            cell.dispatcher = .{};
            if (cell.focus) cell.dispatcher.focused = widget;
            if (cell.hover) cell.dispatcher.hovered = widget;
        };
    }

    /// Lays every section out from (`x`, `y`) in a column `width` wide, moved up
    /// by `scroll`, of which `height` is visible. Returns the content height.
    pub fn arrange(page: *Page, x: f32, y: f32, width: f32, height: f32, scroll: f32) f32 {
        for ([_]*W{ &page.frame, &page.live_root }) |root| {
            root.computed_x = x;
            root.computed_y = y;
            root.computed_width = width;
            root.computed_height = height;
        }
        const count: f32 = @floatFromInt(@max(1, page.columns.len));
        page.column_width = @max(metrics.column_min, (width - metrics.label_width) / count);
        page.origin_x = x;
        var top = y - scroll;
        for (page.sections) |*section| {
            section.title_box = .{ .x = x, .y = top, .w = width, .h = metrics.title_height };
            top += metrics.title_height;
            if (section.note.len > 0) {
                section.note_box = .{ .x = x, .y = top, .w = width, .h = metrics.note_height };
                top += metrics.note_height;
            } else section.note_box = .{};
            section.header_y = top;
            top += metrics.header_height;
            for (section.rows) |*row| {
                row.label_box = .{ .x = x, .y = top, .w = metrics.label_width - metrics.cell_pad, .h = row.height };
                for (row.cells, 0..) |*slot, column| {
                    const cell = &(slot.* orelse continue);
                    const left = x + metrics.label_width + @as(f32, @floatFromInt(column)) * page.column_width;
                    const room = page.column_width - 2 * metrics.cell_pad;
                    const w = if (cell.width > 0) @min(cell.width, room) else room;
                    cell.box = .{ .x = left + metrics.cell_pad, .y = top, .w = w, .h = row.height };
                    const widget = cell.control(page);
                    ui.measure.measure(widget, cell.box.w, cell.box.h);
                    ui.arrange.arrange(widget, cell.box.x, cell.box.y, cell.box.w, cell.box.h);
                    if (cell.hover) pointAtCentre(target(widget));
                }
                top += row.height + metrics.row_gap;
            }
            top += metrics.section_gap;
        }
        page.content_height = top + scroll - y;
        return page.content_height;
    }

    /// Paints the page into `renderer` with its palette (or `theme.global`),
    /// under `live_dispatcher` for the live column.
    pub fn paint(page: *Page, renderer: *Renderer, live_dispatcher: *ui.input.Dispatcher) void {
        const base = renderer.palette orelse theme.global;
        const previous = ui.input.active_dispatcher;
        defer {
            ui.input.active_dispatcher = previous;
            renderer.palette = base;
        }
        for (page.sections) |*section| {
            text(renderer, section.title_box, section.title, base.settings_title_size, 600, base.window_fg);
            if (section.note.len > 0) text(renderer, section.note_box, section.note, base.settings_description_size, 400, base.window_dim);
            for (page.columns, 0..) |column, index| {
                const left = page.origin_x + metrics.label_width + @as(f32, @floatFromInt(index)) * page.column_width + metrics.cell_pad;
                text(renderer, .{ .x = left, .y = section.header_y, .w = page.column_width - 2 * metrics.cell_pad, .h = metrics.header_height }, column, base.settings_description_size, 600, base.window_dim);
            }
            for (section.rows) |row| text(renderer, row.label_box, row.label, base.app_text_size, 400, base.window_fg);
        }
        // Open popups last, so the next cell does not paint over them, and the
        // live column after the forced ones for the same reason.
        for ([_]bool{ false, true }) |open_pass| {
            for (page.sections) |*section| for (section.rows) |*row| for (row.cells) |*slot| {
                const cell = &(slot.* orelse continue);
                if (cell.live != null or cell.popupOpen(page) != open_pass) continue;
                renderer.palette = cell.palette orelse base;
                ui.input.active_dispatcher = &cell.dispatcher;
                ui.paint.paint(&cell.widget, renderer);
            };
        }
        renderer.palette = base;
        ui.input.active_dispatcher = live_dispatcher;
        ui.paint.paint(&page.live_root, renderer);
    }
};

/// The interactive widget of a cell's tree: the cell itself, or its first
/// interactive descendant when the control sits in a container.
fn target(widget: *W) *W {
    if (widget.kind != .container) return widget;
    for (widget.children) |*child| {
        const found = target(child);
        if (found.kind != .container) return found;
    }
    return widget;
}

/// A pointer sample at the widget's centre, as `ui.input` records one.
fn pointAtCentre(widget: *W) void {
    const w = widget.computed_width;
    const h = widget.computed_height;
    widget.proximity = .{ .rect = .{ .x = widget.computed_x, .y = widget.computed_y, .w = w, .h = h }, .distance = 0, .x = w / 2, .y = h / 2 };
    if (widget.kind == .button) {
        widget.kind.button.proximity_distance = 0;
        widget.kind.button.proximity_x = w / 2;
        widget.kind.button.proximity_y = h / 2;
    }
}

fn text(renderer: *Renderer, box: Box, content: []const u8, size: f32, weight: u32, color: [4]f32) void {
    if (content.len == 0 or box.w <= 0) return;
    renderer.drawText(box.x, box.y, box.w, box.h, .{ .content = content, .font_size = size, .weight = weight, .color = color });
}

test "forced states stay with their own cell" {
    var cells = [_]?Cell{
        .{ .widget = .{ .kind = .{ .toggle = .{ .on = true, .on_change = noToggle } } }, .focus = true },
        .{ .widget = .{ .kind = .{ .toggle = .{ .on = false, .on_change = noToggle } } } },
    };
    var rows = [_]Row{.{ .label = "Switch", .cells = &cells }};
    var sections = [_]Section{.{ .title = "Choice", .rows = &rows }};
    var page: Page = .{ .title = "Test", .columns = &.{ "Focused", "Default" }, .sections = &sections };
    page.finish();
    const height = page.arrange(0, 0, 600, 400, 0);
    try std.testing.expect(height > rows[0].height);
    try std.testing.expectEqual(@as(?*W, &page.frame), focused_parent(&cells[0].?));
    const focused = &cells[0].?;
    try std.testing.expectEqual(@as(?*W, &focused.widget), focused.dispatcher.focused);
    try std.testing.expectEqual(@as(?*W, null), cells[1].?.dispatcher.focused);
    // Columns share the width after the label column.
    try std.testing.expectEqual(metrics.label_width + metrics.cell_pad, focused.box.x);
    try std.testing.expectEqual(metrics.label_width + page.column_width + metrics.cell_pad, cells[1].?.box.x);
}

fn focused_parent(cell: *Cell) ?*W {
    return cell.widget.parent;
}

fn noToggle(_: ?*anyopaque, _: usize, _: bool) void {}
