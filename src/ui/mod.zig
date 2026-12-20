//! Shared UI, rendering and interaction. No compositor imports.
pub const value_format = @import("value_format.zig");
pub const ToolbarEnd = @import("widget_toolkit").ToolbarEnd;
pub const layout = @import("layout.zig");
pub const measure = @import("measure.zig");
pub const arrange = @import("arrange.zig");
pub const paint = @import("paint.zig");
pub const window_chrome = @import("window_chrome.zig");
pub const theme = @import("theme.zig");
pub const border_glow = @import("border_glow");
pub const text_selection = @import("text_selection.zig");
pub const filename_selection = @import("filename_selection.zig");
pub const input = @import("input.zig");
pub const button_interaction = @import("button_interaction.zig");
pub const interaction_surface = @import("interaction_surface.zig");
pub const trackpad_navigation = @import("widget_toolkit").trackpad_navigation;

pub const folder_dwell = @import("widget_toolkit").FolderDwell;

pub const widgets = struct {
    pub const SegmentedMeter = @import("widget_toolkit").SegmentedMeter;
    pub const progressFillWidth = @import("widget_toolkit").progressFillWidth;
    pub const radio_list = @import("widgets/radio_list.zig");
    pub const highlight = @import("widgets/highlight.zig");
    pub const row = @import("widgets/row.zig");
    pub const tooltip = @import("widgets/tooltip.zig");
    pub const scrollbar = @import("widgets/scrollbar.zig");
    pub const splitter = @import("widgets/splitter.zig");
    pub const select = @import("widgets/select.zig");
    pub const button = @import("widgets/button.zig");
    pub const checkbox = @import("widgets/checkbox.zig");
    pub const checkbox_list = @import("widgets/checkbox_list.zig");
    pub const field = @import("widgets/field.zig");
    pub const avatar = @import("widgets/avatar.zig");
    pub const dialog = @import("widgets/dialog.zig");
    pub const dialog_footer = struct {
        const core = @import("widget_toolkit").dialog_footer;
        pub const Rect = core.Rect;
        pub const Order = core.Order;
        pub const Role = core.Role;
        pub const max_actions = core.max_actions;
        pub const Arrangement = core.Arrangement;
        pub const Options = core.Options;
        pub const Footer = core.Footer;

        /// RediWM's process preference after configuration load or reload.
        pub var preferred: Order = .trailing;
    };
    pub const secret_input = @import("widgets/secret_input.zig");
    pub const text_input = @import("widgets/text_input.zig");
    pub const scroll_container = @import("widgets/scroll_container.zig");
    pub const toggle = @import("widgets/toggle.zig");
    pub const battery = @import("widgets/battery.zig");
    pub const slider = @import("widgets/slider.zig");
    pub const segmented = @import("widgets/segmented.zig");
    pub const swatch = @import("widgets/swatch.zig");
    pub const stepper = @import("widgets/stepper.zig");
    pub const arrangement = @import("widgets/arrangement.zig");
    pub const clock_face = @import("widgets/clock_face.zig");
    pub const color_picker = @import("widgets/color_picker.zig");
    pub const progress_ring = @import("widgets/progress_ring.zig");
    pub const title_rail = @import("widgets/title_rail.zig");
    pub const title_tabs = @import("widgets/title_tabs.zig");
};
pub const anim = @import("anim.zig");
pub const blend = @import("blend.zig");
pub const cairo = @import("cairo.zig");
pub const repaint = @import("repaint.zig");
pub const window_buffer = @import("window_buffer.zig");
pub const xcursor = @import("xcursor.zig");
pub const client_cursor = @import("client_cursor.zig");
pub const client_tabs = @import("client_tabs.zig");
pub const client_inspection = @import("client_inspection.zig");
pub const tab_strip = @import("tab_strip.zig");
pub const compose = @import("compose.zig");
pub const context_menu = @import("context_menu.zig");
pub const font_fallback = @import("font_fallback.zig");
pub const fold = @import("fold.zig");
pub const hover_glide = @import("hover_glide.zig");
pub const menu_glide = @import("menu_glide.zig");
pub const key_repeat = @import("key_repeat.zig");
pub const light = @import("light.zig");
pub const relief = @import("relief.zig");
pub const sdf = @import("sdf.zig");
pub const shell_icons = @import("shell_icons.zig");
pub const text = @import("text.zig");
pub const text_area = @import("text_area.zig");
pub const text_area_paint = @import("text_area_paint.zig");
pub const theme_presets = @import("theme_presets.zig");
pub const theme_catalog = @import("theme_catalog.zig");
pub const wheel = @import("wheel.zig");
pub const window_shape = @import("window_shape.zig");

test {
    @import("std").testing.refAllDecls(@This());
    @import("std").testing.refAllDecls(widgets);
}
