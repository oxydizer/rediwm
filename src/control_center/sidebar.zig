//! Scrollable Settings navigation in the same order as keyboard traversal.

const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const panel = @import("panel.zig");
const metrics = panel.metrics;
const Page = panel.Page;
const ControlCenter = panel.ControlCenter;

const Category = struct { title: i18n.Message, pages: []const Page };
const categories = [_]Category{
    .{ .title = i18n.msg("Personalization"), .pages = &.{ .appearance, .desktop, .shortcuts } },
    .{ .title = i18n.msg("Hardware"), .pages = &.{ .displays, .input, .audio, .bluetooth, .printers } },
    .{ .title = i18n.msg("System"), .pages = &.{ .general, .network, .power, .region, .users } },
    .{ .title = i18n.msg("Administration"), .pages = &.{ .services, .keys } },
};
pub const capacity = panel.page_names.len + categories.len;

comptime {
    var seen = std.EnumSet(Page).empty;
    for (categories) |category| for (category.pages) |page| {
        if (seen.contains(page)) @compileError("Duplicate settings page");
        seen.insert(page);
    };
    if (seen.count() != panel.page_names.len) @compileError("Missing settings page");
}

pub fn compact(cc: *const ControlCenter) bool {
    return cc.panel_box.width < metrics.sidebar_narrow_breakpoint;
}

pub fn width(cc: *const ControlCenter) f32 {
    if (compact(cc)) return 72;
    var preferred: f32 = 218;
    // What a row holds besides its label: see `build`.
    const label_room = 2 * metrics.sidebar_padding + ui.widgets.scrollbar.gutter(ui.theme.global.scrollbar_width) + 3 * metrics.sidebar_gap + metrics.sidebar_icon;
    for (panel.page_labels) |message| {
        const natural = ui.measure.textNaturalAtScale(message.get(), .sans, metrics.label_weight, metrics.sidebar_size, cc.toplevel.render_scale);
        preferred = @max(preferred, natural.w + label_room);
    }
    // The search field above the rows shows its whole prompt.
    const field: ui.widgets.field.Options = .{ .leading_icon = .search, .leading_icon_size = metrics.sidebar_icon };
    const prompt = ui.measure.textNaturalAtScale(i18n.tr("Search settings…"), .sans, 400, ui.widgets.field.metrics(field.size, ui.theme.global).font_size, cc.toplevel.render_scale);
    preferred = @max(preferred, ui.widgets.field.naturalSize(field, ui.theme.global, prompt.w).w + 2 * metrics.sidebar_padding);
    return @min(@ceil(preferred), 310);
}

fn shown(cc: *const ControlCenter, page: Page, has_services: bool) bool {
    return (page != .services or has_services) and (!cc.search.active or cc.search.firstInPage(page) != null);
}

pub fn build(cc: *ControlCenter, has_services: bool) Widget {
    const narrow = compact(cc);
    const colors = panel.palette();
    const nav_fg = colors.sidebarForeground();
    var count: usize = 0;
    for (categories) |category| {
        var heading_pending = !narrow and !cc.search.active;
        for (category.pages) |page| {
            if (!shown(cc, page, has_services)) continue;
            if (heading_pending) {
                var heading = panel.label(category.title.get(), metrics.sidebar_heading_size, true);
                heading.margin.left = metrics.sidebar_gap;
                heading.width = .{ .percent = 1 };
                heading.height = .{ .fixed = 24 };
                cc.nav_rows[count] = heading;
                count += 1;
                heading_pending = false;
            }
            const index = @backingInt(page);
            const row = &cc.nav_rows[count];
            const selected = page == cc.page;
            if (selected) {
                const position: f32 = @floatFromInt(count);
                if (cc.nav_selection.to != position) cc.nav_selection.cancel(position);
                cc.nav_selected_row = cc.nav_selection.value(ui.anim.nowMs());
            }
            const title = if (page == .power and !cc.server.power_policy.state.present) i18n.tr("Power") else panel.pageLabel(index);
            cc.nav_children[index] = .{
                .{ .kind = .{ .icon = .{ .id = panel.page_icons[index], .color = if (selected) colors.accent else nav_fg } }, .width = .{ .fixed = metrics.sidebar_icon }, .height = .{ .fixed = metrics.sidebar_icon } },
                panel.label(title, metrics.sidebar_size, false),
            };
            cc.nav_children[index][1].kind.text.color = nav_fg;
            cc.nav_children[index][1].width = .{ .flex = 1 };
            row.* = .{
                .name = panel.page_names[index],
                .kind = .{ .row = .{ .label = title, .owner = cc, .id = index, .selected = selected, .underlay = true, .on_click = panel.pageClicked } },
                .width = .{ .percent = 1 },
                .height = .{ .fixed = metrics.sidebar_row },
                .padding = if (narrow) layout.Edges.all(0) else layout.Edges.xy(metrics.sidebar_gap, 0),
                .gap = metrics.sidebar_gap,
                .@"align" = .center,
                .justify = if (narrow) .center else .start,
                .children = cc.nav_children[index][0..if (narrow) @as(usize, 1) else 2],
            };
            count += 1;
        }
    }
    cc.sidebar_children = .{
        if (narrow)
            .{ .name = "settings_search_open", .kind = .{ .button = .{ .icon = .search, .label = i18n.tr("Search settings"), .owner = cc, .on_click = @import("search.zig").focusClicked } }, .height = .{ .fixed = metrics.control_height }, .width = .{ .percent = 1 } }
        else
            .{ .kind = .container, .height = .{ .fixed = metrics.control_height }, .width = .{ .percent = 1 }, .children = (&cc.search.toolbar)[0..1] },
        .{ .name = "nav", .kind = .{ .scroll_container = .{ .underlay = .{ .owner = cc, .paint = ControlCenter.paintNavHighlights } } }, .direction = .column, .width = .{ .percent = 1 }, .height = .{ .flex = 1 }, .padding = .{ .right = ui.widgets.scrollbar.gutter(ui.theme.global.scrollbar_width) }, .children = cc.nav_rows[0..count] },
    };
    return .{
        .name = "settings_sidebar",
        .kind = .{ .rect = .{ .color = colors.app_sidebar, .replace = colors.app_sidebar[3] < 1 } },
        .direction = .column,
        .width = .{ .fixed = width(cc) },
        .height = .{ .percent = 1 },
        .padding = layout.Edges.all(metrics.sidebar_padding),
        .gap = metrics.row_gap,
        .children = &cc.sidebar_children,
    };
}
