//! Small, host-independent parts of the RediWM widget toolkit.
//! This package is experimental. Keep consumers pinned to a commit.
pub const menu_highlight = @import("menu_highlight.zig");
pub const Rect = @import("geometry.zig").Rect;
pub const axisFraction = @import("geometry.zig").axisFraction;
pub const SelectRows = @import("select.zig").SelectRows;
pub const ScrollViewport = @import("scroll_viewport.zig").ScrollViewport;
pub const ArrangementView = @import("arrangement_view.zig").ArrangementView;
pub const Grid = @import("grid.zig").Grid;
pub const CardGrid = @import("grid.zig").CardGrid;
pub const trackpad_navigation = @import("trackpad_navigation.zig");

test "trackpad navigation" {
    _ = trackpad_navigation;
}
pub const bevel = @import("bevel.zig");

test "beveled highlights" {
    _ = bevel;
}

pub const avatar = @import("avatar.zig");
pub const button = @import("button.zig");
pub const checkbox = @import("checkbox.zig");
pub const dialog_footer = @import("dialog_footer.zig");
pub const splitter = @import("splitter.zig");
pub const field = @import("field.zig");
pub const menu_row = @import("menu_row.zig");
pub const scrollbar = @import("scrollbar.zig");

pub const segmented = @import("segmented.zig");
pub const SegmentedMeter = @import("segmented_meter.zig").SegmentedMeter;
pub const slider = @import("slider.zig");
pub const stepper = @import("stepper.zig");
pub const tooltip = @import("tooltip.zig");
pub const trailing_icon = @import("trailing_icon.zig");

pub const ClickRun = @import("click_run.zig").ClickRun;

test "multi-click input" {
    _ = ClickRun;
}

pub const DialogPlacement = @import("dialog_placement.zig").DialogPlacement;

test "embedded dialog placement" {
    _ = DialogPlacement;
}

pub const FlexLine = @import("flex_line.zig").FlexLine;

test "flex line layout" {
    _ = FlexLine;
}

test {
    _ = avatar;
    _ = button;
    _ = toggle;
    _ = checkbox;
    _ = segmented;
    _ = @import("segmented_meter.zig");
    _ = slider;
    _ = stepper;
    _ = dialog_footer;
    _ = splitter;
    _ = @import("geometry.zig");
    _ = menu_row;
    _ = tooltip;
    _ = trailing_icon;
    _ = field;
    _ = SelectRows;
    _ = scrollbar;
    _ = ScrollViewport;
    _ = ArrangementView;
    _ = @import("grid.zig");
    _ = menu_highlight;
}

pub const toggle = @import("toggle.zig");

pub const setting_row = @import("setting_row.zig");

test {
    _ = setting_row;
}

pub const radio_list = @import("radio_list.zig");

test {
    _ = radio_list;
}

pub const TabViewport = @import("tab_viewport.zig").TabViewport;

test {
    _ = @import("tab_viewport.zig");
}

pub const TabCells = @import("tab_cells.zig").TabCells;

test {
    _ = TabCells;
}

pub const FolderDwell = @import("folder_dwell.zig");

test {
    _ = FolderDwell;
}

pub const ProgressArc = @import("progress_arc.zig");

test {
    _ = ProgressArc;
}

pub const ToolbarEnd = @import("toolbar_end.zig").ToolbarEnd;

test {
    _ = @import("toolbar_end.zig");
}

pub const text_area = @import("text_area.zig");

test {
    _ = text_area;
}

pub const progressFillWidth = @import("geometry.zig").progressFillWidth;

test {
    _ = @import("geometry.zig");
}

pub const clock_dial = @import("clock_dial.zig");

test {
    _ = clock_dial;
}

pub const KeyRepeat = @import("key_repeat.zig").KeyRepeat;

test {
    _ = KeyRepeat;
}

pub const WheelRate = @import("wheel.zig").WheelRate;

test {
    _ = WheelRate;
}
