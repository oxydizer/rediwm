//! Building the widget tree, keeping the results' scroll offset across rebuilds.
//! The start menu's own tree is `menu_start.zig`; this builds the launcher's.

const i18n = @import("i18n");
const std = @import("std");
const wlr = @import("wlroots");
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const theme = ui.theme;
const panel = @import("panel.zig");
const menuPalette = panel.menuPalette;
const StartMenu = @import("StartMenu.zig");
const paintHighlights = StartMenu.paintHighlights;
const onQueryChanged = StartMenu.onQueryChanged;
const onRowClick = StartMenu.onRowClick;
const menu_start = @import("menu_start.zig");

pub fn refreshCatalog(menu: *StartMenu) void {
    const snap = menu.server.start_menu_catalog.retainSnapshot();
    defer snap.release();
    const scroll = menu.currentScrollOffset();
    menu.model.bindSnapshot(snap, true) catch return;
    // The item under the pointer may be another app now.
    menu.hover_item = null;
    menu.buildTree();
    menu.relayout();
    menu.restoreScrollOffset(scroll);
}

pub fn currentScrollOffset(menu: *StartMenu) f32 {
    for (menu.root.children) |*viewport| {
        if (viewport.kind == .scroll_container) return ui.widgets.scroll_container.restingOffset(viewport);
    }
    return 0;
}

pub fn restoreScrollOffset(menu: *StartMenu, offset: f32) void {
    for (menu.root.children) |*viewport| {
        if (viewport.kind == .scroll_container) {
            ui.widgets.scroll_container.scrollBy(viewport, offset - viewport.kind.scroll_container.scroll_offset);
            return;
        }
    }
}

pub fn buildTree(menu: *StartMenu) void {
    menu.dispatcher.reset();
    // Fresh rows carry no pointer state; let the hover fill fade out.
    menu.setHoverRow(null);
    menu.syncSelectionGlide();
    if (menu.mode == .start) {
        menu_start.build(menu);
        finish(menu);
        return;
    }
    buildLauncher(menu);
    finish(menu);
}

/// Focus, parents and, once the panel has a size, layout.
fn finish(menu: *StartMenu) void {
    // Typing always goes to the search box.
    menu.dispatcher.focused = findNamed(&menu.root, "search_input");
    menu.root.linkParents();
    // Bind before the opening click release, which otherwise clears search focus.
    menu.dispatcher.tree = &menu.root;
    if (menu.panel_box.width > 0 and menu.panel_box.height > 0) {
        const width: f32 = @floatFromInt(menu.panel_box.width);
        const height: f32 = @floatFromInt(menu.panel_box.height);
        menu.root.width = .{ .fixed = width };
        menu.root.height = .{ .fixed = height };
        ui.measure.measureAtScale(&menu.root, width, height, menu.wlr_output.scale);
        ui.arrange.arrange(&menu.root, 0, 0, width, height);
    }
}

fn findNamed(widget: *Widget, name: []const u8) ?*Widget {
    if (std.mem.eql(u8, widget.name orelse "", name)) return widget;
    for (widget.children) |*child| if (findNamed(child, name)) |hit| return hit;
    return null;
}

fn buildLauncher(menu: *StartMenu) void {
    _ = menu.tree_arena.reset(.retain_capacity);
    const a = menu.tree_arena.allocator();

    const t = menuPalette();
    // 1. Search Box
    const sw_children = a.alloc(Widget, 1) catch return;
    const query_val = a.dupe(u8, menu.model.query.items) catch return;
    sw_children[0] = .{
        .name = "search_input",
        .kind = .{ .text_input = .{
            .placeholder = i18n.tr("Search applications…"),
            .field = .{ .leading_icon = .search, .leading_icon_size = 24, .leading_icon_color = t.window_fg },
            .value = query_val,
            .cursor_pos = @min(menu.query_cursor, query_val.len),
            .selection_anchor = if (menu.query_anchor) |anchor| @min(anchor, query_val.len) else null,
            .on_change = onQueryChanged,
        } },
        .width = .{ .percent = 1 },
    };

    const search_wrapper = a.create(Widget) catch return;
    search_wrapper.* = .{
        .name = "search",
        .kind = .container,
        .width = .{ .percent = 1 },
        .padding = layout.Edges{ .top = 20, .left = 20, .right = 20, .bottom = 10 },
        .children = sw_children,
    };

    // 2. Heading: Grid glyph + "Applications" + count
    const grid_icon = a.create(Widget) catch return;
    grid_icon.* = .{
        .kind = .{ .icon = .{ .id = .grid, .color = t.dim } },
        .width = .{ .fixed = 14 },
        .height = .{ .fixed = 14 },
    };

    const heading_label = a.create(Widget) catch return;
    heading_label.* = .{
        .kind = .{ .text = .{
            .content = i18n.tr("Applications"),
            .font_size = 12,
            .weight = 600,
            .color = t.dim,
        } },
    };

    const count_str: []const u8 = if (menu.model.isLoading())
        "…"
    else
        std.fmt.allocPrint(a, "{d}", .{menu.model.countApplications()}) catch "0";
    const heading_count = a.create(Widget) catch return;
    heading_count.* = .{
        .kind = .{ .text = .{
            .content = count_str,
            .font_size = 11,
            .weight = 400,
            .color = t.faint,
        } },
    };

    const heading_children = a.alloc(Widget, 3) catch return;
    heading_children[0] = grid_icon.*;
    heading_children[1] = heading_label.*;
    heading_children[2] = heading_count.*;

    const heading_wrapper = a.create(Widget) catch return;
    heading_wrapper.* = .{
        .kind = .container,
        .direction = .row,
        .@"align" = .center,
        .gap = 8,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = 24 },
        .padding = layout.Edges{ .top = 0, .left = 24, .right = 24, .bottom = 4 },
        .children = heading_children,
    };

    // 3. Results scroll container
    const row_count = menu.model.results.len;
    const row_widgets = a.alloc(Widget, row_count) catch return;
    menu.visible_icon_ids = a.alloc(?u64, row_count) catch return;
    @memset(menu.visible_icon_ids, null);

    for (menu.model.results, 0..) |res, idx| {
        const is_sel = (idx == menu.model.selected_index);

        // Resolve icons only after layout, for rows in the viewport.
        const img_widget = a.create(Widget) catch return;
        img_widget.* = .{
            .kind = .{ .image = .{
                .pixels = null,
                .width = 0,
                .height = 0,
                .radius = 8,
                .fallback_icon = if (res.is_settings) .settings else .generic,
            } },
            .width = .{ .fixed = 38 },
            .height = .{ .fixed = 38 },
        };

        // Text column (title + description)
        const title_widget = a.create(Widget) catch return;
        title_widget.* = .{
            .kind = .{ .text = .{
                .content = res.name,
                .font_size = t.app_text_size,
                .weight = 600,
                .color = t.fg,
            } },
        };

        const desc_widget = a.create(Widget) catch return;
        desc_widget.* = .{
            .kind = .{ .text = .{
                .content = res.description,
                .font_size = t.app_status_size,
                .weight = 400,
                .color = t.dim,
            } },
        };

        const col_children = a.alloc(Widget, 2) catch return;
        col_children[0] = title_widget.*;
        col_children[1] = desc_widget.*;

        const col_widget = a.create(Widget) catch return;
        col_widget.* = .{
            .kind = .container,
            .direction = .column,
            .gap = 2,
            .@"align" = .stretch,
            .width = .{ .flex = 1 },
            .children = col_children,
        };

        // Row children: image, text column, the id on wide launchers, pin, chevron
        var row_kids: []Widget = undefined;
        {
            var output_box: wlr.Box = undefined;
            menu.server.output_layout.getBox(menu.wlr_output, &output_box);
            const show_id = @min(menu.wantedSize().width, @as(f32, @floatFromInt(output_box.width)) - 40) >= 700;
            row_kids = a.alloc(Widget, if (show_id) 5 else 4) catch return;
            row_kids[0] = img_widget.*;
            row_kids[1] = col_widget.*;
            if (show_id) row_kids[2] = .{
                .kind = .{ .text = .{ .content = res.id, .font_size = t.app_status_size, .color = t.dim } },
                .width = .{ .fixed = 170 },
            };
            row_kids[row_kids.len - 2] = menu.pinButton(idx);
            row_kids[row_kids.len - 1] = .{ .kind = .{ .icon = .{ .id = .chevron_right, .color = t.dim } }, .width = .{ .fixed = 14 }, .height = .{ .fixed = 14 } };
        }

        row_widgets[idx] = .{
            .kind = .{ .row = .{
                .owner = menu,
                .id = idx,
                .on_click = onRowClick,
                .selected = is_sel,
                .underlay = true,
            } },
            .direction = .row,
            .@"align" = .center,
            .gap = 16,
            .padding = layout.Edges.xy(theme.global.start_menu_icon_left_pad, theme.global.start_menu_icon_bottom_pad),
            .width = .{ .percent = 1 },
            .height = .{ .fixed = 56 },
            .children = row_kids,
        };
    }

    const scroll_widget = a.create(Widget) catch return;
    scroll_widget.* = .{
        .name = "results",
        .kind = .{ .scroll_container = .{ .underlay = .{ .owner = menu, .paint = paintHighlights } } },
        .direction = .column,
        .gap = 4,
        .padding = layout.Edges.xy(16, 4),
        .width = .{ .percent = 1 },
        .height = .{ .flex = 1 },
        .children = row_widgets,
    };

    // 4. Optional Error Banner
    var error_widget: ?*Widget = null;
    if (menu.model.error_msg) |err_msg| {
        const err_text = a.create(Widget) catch return;
        err_text.* = .{
            .kind = .{ .text = .{
                .content = err_msg,
                .font_size = 12,
                .color = t.danger,
            } },
        };
        const err_children = a.alloc(Widget, 1) catch return;
        err_children[0] = err_text.*;

        const ew = a.create(Widget) catch return;
        ew.* = .{
            .kind = .{ .rect = .{
                .color = .{ t.danger[0], t.danger[1], t.danger[2], 0.15 },
                .radius = 6,
            } },
            .padding = layout.Edges.xy(12, 6),
            .margin = layout.Edges.xy(20, 4),
            .width = .{ .percent = 1 },
            .children = err_children,
        };
        error_widget = ew;
    }

    const recent = menu.buildCards(a) catch return;
    var kids: std.ArrayList(Widget) = .empty;
    kids.append(a, search_wrapper.*) catch return;
    if (recent) |cards| kids.appendSlice(a, &cards) catch return;
    kids.append(a, heading_wrapper.*) catch return;
    if (error_widget) |err| kids.append(a, err.*) catch return;
    kids.append(a, scroll_widget.*) catch return;
    if (row_count == 0) kids.append(a, .{
        .name = "no_results",
        .kind = .{ .text = .{ .content = i18n.tr("No applications found"), .font_size = t.app_text_size, .color = t.dim } },
        .margin = layout.Edges.xy(24, 16),
    }) catch return;
    const children = kids.toOwnedSlice(a) catch return;

    menu.root = .{
        .kind = .{ .rect = .{
            .color = t.start_menu_bg,
            .radius = t.start_menu_radius,
            .bevel = t.start_menu_bevel,
            .border_width = 1,
            .border_color = t.start_menu_border,
        } },
        .direction = .column,
        .width = .{ .fixed = menu.wantedSize().width },
        .height = .auto,
        .children = children,
        .padding = .{ .bottom = 16 },
    };
}
