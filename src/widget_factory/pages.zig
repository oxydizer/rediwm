//! The widget factory's pages, one per group of controls (matching the theme
//! editor's token groups), built into an arena as `gallery.Page`s. Columns
//! are the states a control can be in; a control without a state leaves that
//! cell empty. Only depends on `ui`, so the theme editor can show the same
//! cells for the item it edits.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const gallery = @import("gallery.zig");
const W = ui.layout.Widget;
const Cell = gallery.Cell;
const Row = gallery.Row;
const Section = gallery.Section;
const Page = gallery.Page;
const theme = ui.theme;
const tr = i18n.tr;
const A = std.mem.Allocator;

pub const Id = enum {
    buttons,
    text,
    choice,
    ranges,
    lists,
    misc,
    relief,

    pub fn title(id: Id) []const u8 {
        return switch (id) {
            .buttons => tr("Buttons"),
            .text => tr("Text"),
            .choice => tr("Choice"),
            .ranges => tr("Ranges"),
            .lists => tr("Lists"),
            .misc => tr("Miscellaneous"),
            .relief => tr("Relief"),
        };
    }
};

/// A column of a state page. `live` takes real input.
pub const State = enum { live, default, hover, pressed, focused, disabled, selected };
const states = std.enums.values(State);

fn stateLabels(arena: A) ![]const []const u8 {
    return arena.dupe([]const u8, &.{ tr("Try it"), tr("Default"), tr("Hover"), tr("Pressed"), tr("Focused"), tr("Disabled"), tr("Selected") });
}

/// Builds page `id` in `arena`, which owns everything it returns. `palette`
/// is the theme the Relief page varies.
pub fn build(arena: A, id: Id, palette: theme.Theme) !*Page {
    const page = try arena.create(Page);
    page.* = .{ .title = id.title(), .columns = try stateLabels(arena), .sections = &.{} };
    var b: Builder = .{ .arena = arena, .page = page };
    switch (id) {
        .buttons => try buttons(&b),
        .text => try textPage(&b),
        .choice => try choice(&b),
        .ranges => try ranges(&b),
        .lists => try lists(&b),
        .misc => try misc(&b),
        .relief => try relief(&b, palette),
    }
    try b.endSection();
    page.sections = try b.sections.toOwnedSlice(arena);
    page.live = try b.live.toOwnedSlice(arena);
    // Live cells were numbered as they were added; their widgets now sit in
    // `page.live` for good.
    page.finish();
    return page;
}

const Builder = struct {
    arena: A,
    page: *Page,
    sections: std.ArrayList(Section) = .empty,
    rows: std.ArrayList(Row) = .empty,
    title: []const u8 = "",
    note: []const u8 = "",
    live: std.ArrayList(W) = .empty,

    fn section(b: *Builder, title: []const u8, note: []const u8) !void {
        try b.endSection();
        b.title = title;
        b.note = note;
    }

    fn endSection(b: *Builder) !void {
        if (b.rows.items.len == 0) return;
        try b.sections.append(b.arena, .{ .title = b.title, .note = b.note, .rows = try b.rows.toOwnedSlice(b.arena) });
    }

    /// A row of one control in every state: `make(b, state)` gives each cell.
    fn stateRow(b: *Builder, label: []const u8, height: f32, context: anytype, comptime make: fn (*Builder, State, @TypeOf(context)) anyerror!?Cell) !void {
        const cells = try b.arena.alloc(?Cell, states.len);
        for (states, cells) |state, *slot| {
            slot.* = try make(b, state, context);
            if (state == .live) if (slot.*) |*cell| {
                try b.live.append(b.arena, cell.widget);
                cell.live = b.live.items.len - 1;
                cell.widget = .{ .kind = .container };
            };
        }
        try b.rows.append(b.arena, .{ .label = label, .height = height, .cells = cells });
    }

    /// A row of fixed cells under the page's own columns.
    fn plainRow(b: *Builder, label: []const u8, height: f32, cells: []const ?Cell) !void {
        try b.rows.append(b.arena, .{ .label = label, .height = height, .cells = try b.arena.dupe(?Cell, cells) });
    }

    fn text(b: *Builder, value: []const u8) ![]u8 {
        return b.arena.dupe(u8, value);
    }

    fn labels(b: *Builder, items: []const []const u8) ![]const []const u8 {
        return b.arena.dupe([]const u8, items);
    }

    /// A list row with its label, as Settings builds them; radio rows leave
    /// room for their indicator.
    fn row(b: *Builder, data: ui.layout.RowData, label: []const u8) !W {
        const pal = theme.global;
        const children = try b.arena.alloc(W, 1);
        children[0] = .{ .kind = .{ .text = .{ .content = label, .font_size = pal.app_text_size, .color = if (data.state == .disabled) pal.faint else pal.window_fg } } };
        return .{ .kind = .{ .row = data }, .children = children, .@"align" = .center, .padding = .{ .left = if (data.radio) 34 else 12, .right = 10 } };
    }
};

// ---- Callbacks of live controls. Every control updates its own data before
// calling back, so most have nothing left to do.
fn noClick(_: ?*anyopaque, _: usize) void {}
fn noBool(_: ?*anyopaque, _: usize, _: bool) void {}
fn noFloat(_: ?*anyopaque, _: usize, _: f32) void {}
fn noIndex(_: ?*anyopaque, _: usize, _: usize) void {}
fn noText(_: ?*anyopaque, _: usize, _: []const u8) void {}
/// Swatches only report a click: select the clicked live swatch.
fn pickSwatch(owner: ?*anyopaque, id: usize, _: [4]f32) void {
    const page: *Page = @ptrCast(@alignCast(owner.?));
    for (page.live) |*widget| if (widget.kind == .swatch) {
        widget.kind.swatch.selected = widget.kind.swatch.id == id;
        widget.markPaintDirty();
    };
}

// ---- Buttons

const ButtonSpec = struct { variant: ui.widgets.button.Variant, label: []const u8, destructive: bool = false, icon: ?ui.layout.IconId = null };

fn buttonCell(b: *Builder, state: State, spec: ButtonSpec) !?Cell {
    var data: ui.layout.ButtonData = .{ .variant = spec.variant, .label = spec.label, .destructive = spec.destructive, .leading_icon = spec.icon, .owner = b.page, .on_click = noClick };
    var cell: Cell = .{ .width = 150 };
    switch (state) {
        .live, .default => {},
        .hover => {
            data.state = .hover;
            data.hover_elevation.cancel(1);
            cell.hover = true;
        },
        .pressed => data.state = .press,
        .focused => cell.focus = true,
        .disabled => data.state = .disabled,
        .selected => {
            // Primary buttons have no selected look.
            if (spec.variant == .primary) return null;
            data.selected = true;
        },
    }
    cell.widget = .{ .kind = .{ .button = data } };
    return cell;
}

fn buttons(b: *Builder) !void {
    try b.section(tr("Variants"), tr("Each variant in every state; the first column takes real input."));
    try b.stateRow(tr("Secondary"), 34, ButtonSpec{ .variant = .secondary, .label = tr("Cancel") }, buttonCell);
    try b.stateRow(tr("Primary"), 34, ButtonSpec{ .variant = .primary, .label = tr("Save") }, buttonCell);
    try b.stateRow(tr("Destructive"), 34, ButtonSpec{ .variant = .secondary, .label = tr("Delete"), .destructive = true }, buttonCell);
    try b.stateRow(tr("Ghost"), 34, ButtonSpec{ .variant = .ghost, .label = tr("More") }, buttonCell);
    try b.stateRow(tr("With icon"), 34, ButtonSpec{ .variant = .secondary, .label = tr("Settings"), .icon = .settings }, buttonCell);
}

// ---- Text

const FieldSpec = struct { value: []const u8, icon: ?ui.layout.IconId = null };

fn fieldCell(b: *Builder, state: State, spec: FieldSpec) !?Cell {
    var data: ui.layout.TextInputData = .{ .owner = b.page, .placeholder = tr("Type here"), .value = try b.text(spec.value), .on_change = noText, .field = .{ .leading_icon = spec.icon } };
    data.cursor_pos = data.value.len;
    var cell: Cell = .{};
    switch (state) {
        .live, .default => {},
        .hover => cell.hover = true,
        .focused => cell.focus = true,
        .selected => {
            // Focused, with the whole value selected.
            if (data.value.len == 0) return null;
            cell.focus = true;
            data.selection_anchor = 0;
        },
        .pressed, .disabled => return null,
    }
    cell.widget = .{ .kind = .{ .text_input = data } };
    return cell;
}

fn textPage(b: *Builder) !void {
    try b.section(tr("Text fields"), tr("Selected is a focused field with its text selected."));
    try b.stateRow(tr("Empty"), 34, FieldSpec{ .value = "" }, fieldCell);
    try b.stateRow(tr("With text"), 34, FieldSpec{ .value = tr("Report") }, fieldCell);
    try b.stateRow(tr("Search"), 34, FieldSpec{ .value = "", .icon = .search }, fieldCell);
}

// ---- Choice

fn checkboxCell(b: *Builder, state: State, _: void) !?Cell {
    var data: ui.layout.CheckboxData = .{ .owner = b.page, .label = tr("Wrap"), .checked = false, .on_change = noBool };
    var cell: Cell = .{};
    switch (state) {
        .live, .default => {},
        .hover => cell.hover = true,
        .focused => cell.focus = true,
        .disabled => data.disabled = true,
        .selected => data.checked = true,
        .pressed => return null,
    }
    cell.widget = .{ .kind = .{ .checkbox = data } };
    return cell;
}

fn radioCell(b: *Builder, state: State, _: void) !?Cell {
    var data: ui.layout.RowData = .{ .owner = b.page, .label = tr("Automatic"), .radio = true, .on_click = noClick };
    var cell: Cell = .{};
    switch (state) {
        .live, .default => {},
        .hover => data.state = .hover,
        .pressed => data.state = .press,
        .focused => cell.focus = true,
        .disabled => data.state = .disabled,
        .selected => data.selected = true,
    }
    cell.widget = try b.row(data, tr("Automatic"));
    return cell;
}

const ToggleStyle = @FieldType(ui.layout.ToggleData, "style");

fn toggleCell(b: *Builder, state: State, style: ToggleStyle) !?Cell {
    var data: ui.layout.ToggleData = .{ .owner = b.page, .style = style, .on = false, .on_change = noBool };
    var cell: Cell = .{ .width = 46 };
    switch (state) {
        .live, .default => {},
        .hover => cell.hover = true,
        .focused => cell.focus = true,
        .disabled => data.disabled = true,
        .selected => data.on = true,
        .pressed => return null,
    }
    cell.widget = .{ .kind = .{ .toggle = data } };
    return cell;
}

fn segmentedCell(b: *Builder, state: State, _: void) !?Cell {
    const data: ui.layout.SegmentedData = .{ .owner = b.page, .labels = try b.labels(&.{ "1", "2", "3" }), .selected = 1, .on_change = noIndex };
    var cell: Cell = .{ .width = 120 };
    switch (state) {
        .live, .default => {},
        .hover => cell.hover = true,
        .focused => cell.focus = true,
        .pressed, .disabled, .selected => return null,
    }
    cell.widget = .{ .kind = .{ .segmented = data } };
    return cell;
}

fn selectCell(b: *Builder, state: State, _: void) !?Cell {
    var data: ui.layout.SelectData = .{ .owner = b.page, .labels = try b.labels(&.{ tr("Auto"), tr("Light"), tr("Dark") }), .selected = 0, .on_change = noIndex };
    var cell: Cell = .{ .width = 190 };
    switch (state) {
        .live, .default => {},
        .hover => cell.hover = true,
        // Pressed opens the list, with the next choice highlighted.
        .pressed => {
            data.open = true;
            data.highlighted = 1;
        },
        .focused => cell.focus = true,
        .disabled => data.disabled = true,
        .selected => return null,
    }
    cell.widget = .{ .kind = .{ .select = data } };
    return cell;
}

fn choice(b: *Builder) !void {
    try b.section(tr("Choosing"), tr("Selected is checked or on. Pressed opens a dropdown."));
    try b.stateRow(tr("Checkbox"), 30, {}, checkboxCell);
    try b.stateRow(tr("Radio row"), 32, {}, radioCell);
    try b.stateRow(tr("Switch"), 26, ToggleStyle.standard, toggleCell);
    try b.stateRow(tr("Settings switch"), 26, ToggleStyle.settings, toggleCell);
    try b.stateRow(tr("Segmented"), 32, {}, segmentedCell);
    try b.stateRow(tr("Dropdown"), 34, {}, selectCell);
}

// ---- Ranges

const SliderStyle = @FieldType(ui.layout.SliderData, "style");

/// A slider's hover and drag feedback, held still at its end values.
fn feel(accent: f32, wide: f32, shine: f32) ui.widgets.scrollbar.Appearance {
    return .{ .accent = accent, .wide = wide, .shine = shine };
}

fn sliderCell(b: *Builder, state: State, style: SliderStyle) !?Cell {
    var data: ui.layout.SliderData = .{ .owner = b.page, .style = style, .value = 0.4, .min = 0, .max = 1, .on_change = noFloat };
    var cell: Cell = .{ .width = 200 };
    switch (state) {
        .live, .default => {},
        .hover => {
            data.hovered = true;
            data.feel = feel(1, 1, 0.38);
            cell.hover = true;
        },
        .pressed => {
            data.hovered = true;
            data.dragging = true;
            data.feel = feel(1, 1, 1);
            data.glow.cancel(1);
        },
        .focused => cell.focus = true,
        .disabled => data.disabled = true,
        .selected => return null,
    }
    cell.widget = .{ .kind = .{ .slider = data } };
    return cell;
}

fn stepperCell(b: *Builder, state: State, _: void) !?Cell {
    const data: ui.layout.StepperData = .{ .owner = b.page, .value = 12, .min = 0, .max = 40, .step = 1, .unit = "px", .on_change = noFloat };
    var cell: Cell = .{ .width = 150 };
    switch (state) {
        .live, .default => {},
        .hover => cell.hover = true,
        .focused => cell.focus = true,
        .pressed, .disabled, .selected => return null,
    }
    cell.widget = .{ .kind = .{ .stepper = data } };
    return cell;
}

fn ranges(b: *Builder) !void {
    try b.section(tr("Sliders and steppers"), tr("Pressed is a drag in progress."));
    try b.stateRow(tr("Slider"), 24, SliderStyle.standard, sliderCell);
    try b.stateRow(tr("Settings slider"), 28, SliderStyle.settings, sliderCell);
    try b.stateRow(tr("Stepper"), 32, {}, stepperCell);
}

// ---- Lists

fn listRowCell(b: *Builder, state: State, _: void) !?Cell {
    var data: ui.layout.RowData = .{ .owner = b.page, .label = tr("Documents"), .on_click = noClick };
    switch (state) {
        .live, .default => {},
        .hover => data.state = .hover,
        .pressed => data.state = .press,
        .disabled => data.state = .disabled,
        .selected => data.selected = true,
        // Only radio rows show keyboard focus.
        .focused => return null,
    }
    return .{ .widget = try b.row(data, tr("Documents")) };
}

fn scrollCell(b: *Builder, state: State, _: void) !?Cell {
    var data: ui.layout.ScrollState = .{};
    switch (state) {
        .live, .default => {},
        .hover => {
            data.thumb_hover = true;
            data.bar = feel(1, 1, 0.38);
        },
        .pressed => {
            data.drag.active = true;
            data.bar = feel(1, 1, 1);
        },
        // Just scrolled: the faint tint a wheel leaves.
        .selected => {
            data.scroll_offset = 40;
            data.bar = feel(0.35, 0, 1);
        },
        .focused, .disabled => return null,
    }
    const items = try b.arena.alloc(W, 8);
    const pal = theme.global;
    for (items, 0..) |*item, i| item.* = .{
        .kind = .{ .text = .{ .content = try std.fmt.allocPrint(b.arena, "{s} {d}", .{ tr("Item"), i + 1 }), .font_size = pal.app_text_size, .color = pal.window_fg } },
        .height = .{ .fixed = 26 },
        .padding = .{ .left = 8 },
    };
    return .{ .widget = .{ .kind = .{ .scroll_container = data }, .direction = .column, .children = items } };
}

fn lists(b: *Builder) !void {
    try b.section(tr("Rows and scrolling"), tr("Selected rows carry the accent marker. For the scrollbar, Selected is just after a scroll."));
    try b.stateRow(tr("List row"), 32, {}, listRowCell);
    try b.stateRow(tr("Scroll area"), 92, {}, scrollCell);
}

// ---- Miscellaneous: things without states, in a few variants.

fn misc(b: *Builder) !void {
    b.page.columns = try b.labels(&.{ "", "", "", "" });
    try b.section(tr("Colour swatches"), tr("Click a swatch to select it."));
    var swatches: [4]?Cell = undefined;
    const pal = theme.global;
    for (&swatches, [_][4]f32{ pal.accent, pal.danger, pal.surface_hover, pal.window_fg }, 0..) |*slot, color, i| {
        const widget: W = .{ .kind = .{ .swatch = .{ .owner = b.page, .id = i, .color = color, .selected = i == 0, .on_select = pickSwatch } } };
        try b.live.append(b.arena, widget);
        slot.* = .{ .live = b.live.items.len - 1, .width = 32 };
    }
    try b.plainRow(tr("Swatches"), 32, &swatches);
    try b.section(tr("Status"), "");
    var batteries: [4]?Cell = undefined;
    for (&batteries, [_]u8{ 100, 60, 15, 45 }, [_]bool{ false, false, false, true }) |*slot, percent, plugged| {
        slot.* = .{ .widget = .{ .kind = .{ .battery = .{ .percent = percent, .plugged = plugged } } } };
    }
    try b.plainRow(tr("Battery"), 24, &batteries);
    try b.plainRow(tr("Avatar"), 40, &.{ .{ .widget = .{ .kind = .avatar }, .width = 40 }, null, null, null });
}

// ---- Relief: every relief-bearing control raised, inset and flat.

/// Theme keys a relief row sets, with the widget it applies to.
const ReliefRow = struct {
    label: i18n.Message,
    keys: []const []const u8,
    height: f32 = 34,
    width: f32 = 0,
    make: *const fn (*Builder) anyerror!W,
};

fn reliefButton(b: *Builder) !W {
    return .{ .kind = .{ .button = .{ .label = tr("Cancel"), .owner = b.page, .on_click = noClick } } };
}
fn reliefPressedButton(b: *Builder) !W {
    return .{ .kind = .{ .button = .{ .label = tr("Cancel"), .state = .press, .owner = b.page, .on_click = noClick } } };
}
fn reliefField(b: *Builder) !W {
    return .{ .kind = .{ .text_input = .{ .owner = b.page, .placeholder = tr("Type here"), .value = try b.text(""), .on_change = noText } } };
}
fn reliefSelect(b: *Builder) !W {
    return .{ .kind = .{ .select = .{ .owner = b.page, .labels = try b.labels(&.{tr("Auto")}), .selected = 0, .on_change = noIndex } } };
}
fn reliefCheckbox(b: *Builder) !W {
    return .{ .kind = .{ .checkbox = .{ .owner = b.page, .label = tr("Wrap"), .checked = true, .on_change = noBool } } };
}
fn reliefToggle(b: *Builder) !W {
    return .{ .kind = .{ .toggle = .{ .owner = b.page, .on = true, .on_change = noBool } } };
}
fn reliefSlider(b: *Builder) !W {
    return .{ .kind = .{ .slider = .{ .owner = b.page, .value = 0.6, .min = 0, .max = 1, .on_change = noFloat } } };
}
fn reliefSegmented(b: *Builder) !W {
    return .{ .kind = .{ .segmented = .{ .owner = b.page, .labels = try b.labels(&.{ "1", "2" }), .selected = 0, .on_change = noIndex } } };
}
fn reliefStepper(b: *Builder) !W {
    return .{ .kind = .{ .stepper = .{ .owner = b.page, .value = 3, .min = 0, .max = 9, .step = 1, .on_change = noFloat } } };
}
fn reliefSwatch(b: *Builder) !W {
    return .{ .kind = .{ .swatch = .{ .owner = b.page, .color = theme.global.accent, .selected = false, .on_select = struct {
        fn call(_: ?*anyopaque, _: usize, _: [4]f32) void {}
    }.call } } };
}
fn reliefHoverRow(b: *Builder) !W {
    return b.row(.{ .owner = b.page, .label = tr("Documents"), .state = .hover, .on_click = noClick }, tr("Documents"));
}
fn reliefSelectedRow(b: *Builder) !W {
    return b.row(.{ .owner = b.page, .label = tr("Documents"), .selected = true, .on_click = noClick }, tr("Documents"));
}

const relief_rows = [_]ReliefRow{
    .{ .label = i18n.msg("Button"), .keys = &.{"button_relief"}, .width = 140, .make = reliefButton },
    .{ .label = i18n.msg("Pressed button"), .keys = &.{"button_pressed_relief"}, .width = 140, .make = reliefPressedButton },
    .{ .label = i18n.msg("Text field"), .keys = &.{"field_relief"}, .make = reliefField },
    .{ .label = i18n.msg("Dropdown"), .keys = &.{"select_relief"}, .width = 180, .make = reliefSelect },
    .{ .label = i18n.msg("Checkbox"), .keys = &.{"checkbox_relief"}, .height = 30, .make = reliefCheckbox },
    .{ .label = i18n.msg("Switch"), .keys = &.{ "toggle_track_relief", "toggle_thumb_relief" }, .height = 26, .width = 46, .make = reliefToggle },
    .{ .label = i18n.msg("Slider"), .keys = &.{ "slider_track_relief", "slider_thumb_relief" }, .height = 24, .make = reliefSlider },
    .{ .label = i18n.msg("Segmented"), .keys = &.{ "segmented_relief", "segmented_selected_relief" }, .width = 180, .make = reliefSegmented },
    .{ .label = i18n.msg("Stepper"), .keys = &.{"stepper_relief"}, .width = 140, .make = reliefStepper },
    .{ .label = i18n.msg("Swatch"), .keys = &.{"swatch_relief"}, .height = 32, .width = 32, .make = reliefSwatch },
    .{ .label = i18n.msg("Hovered row"), .keys = &.{"row_hover_relief"}, .height = 32, .make = reliefHoverRow },
    .{ .label = i18n.msg("Selected row"), .keys = &.{"row_selected_relief"}, .height = 32, .make = reliefSelectedRow },
};

/// Depth the Relief page shows when the theme has none, logical px.
const demo_depth: f32 = 2;

fn relief(b: *Builder, palette: theme.Theme) !void {
    const shapes = [_]theme.Relief{ .raised, .inset, .flat };
    b.page.columns = try b.labels(&.{ tr("Raised"), tr("Inset"), tr("Flat") });
    var base = palette;
    const note = if (base.relief_depth > 0)
        tr("Each control's relief keys set to raised, inset or flat, lit from relief_light_angle.")
    else blk: {
        base.relief_depth = demo_depth;
        break :blk tr("This theme has no relief (relief_depth is 0), so it is shown at depth 2.");
    };
    try b.section(tr("Shapes"), note);
    for (relief_rows) |spec| {
        var cells: [shapes.len]?Cell = undefined;
        for (&cells, shapes) |*slot, shape| {
            var tokens = base;
            for (spec.keys) |key| inline for (@typeInfo(theme.Theme).@"struct".field_names) |name| {
                if (@FieldType(theme.Theme, name) == theme.Relief and std.mem.eql(u8, name, key)) @field(tokens, name) = shape;
            };
            slot.* = .{ .widget = try spec.make(b), .palette = tokens, .width = spec.width };
        }
        try b.plainRow(spec.label.get(), spec.height, &cells);
    }
}

test "every state page has a cell per column and the live controls under one root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (std.enums.values(Id)) |id| {
        const page = try build(arena.allocator(), id, .{});
        try std.testing.expect(page.sections.len > 0);
        for (page.sections) |section| for (section.rows) |row| {
            try std.testing.expectEqual(page.columns.len, row.cells.len);
        };
        try std.testing.expectEqual(page.live.len, page.live_root.children.len);
        for (page.live_root.children) |*child| try std.testing.expectEqual(@as(?*W, &page.live_root), child.parent);
        _ = page.arrange(0, 0, 1000, 700, 0);
    }
}

test "the relief page varies only the row's own keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const page = try build(arena.allocator(), .relief, .{ .relief_depth = 1.5 });
    const row = page.sections[0].rows[0];
    try std.testing.expectEqual(theme.Relief.raised, row.cells[0].?.palette.?.button_relief);
    try std.testing.expectEqual(theme.Relief.inset, row.cells[1].?.palette.?.button_relief);
    try std.testing.expectEqual(theme.Relief.flat, row.cells[0].?.palette.?.field_relief);
    try std.testing.expectEqual(@as(f32, 1.5), row.cells[0].?.palette.?.relief_depth);
    const flat = try build(arena.allocator(), .relief, .{});
    try std.testing.expectEqual(demo_depth, flat.sections[0].rows[0].cells[0].?.palette.?.relief_depth);
}
