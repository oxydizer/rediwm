//! Building the widget tree: the sidebar, page content, the General page and devices.

const i18n = @import("i18n");
const std = @import("std");
const gpa = @import("memory").gpa;
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const display_section = @import("sections/display.zig");
const sound_section = @import("sections/sound.zig");
const appearance_section = @import("sections/appearance.zig");
const shortcut_section = @import("sections/shortcuts.zig");
const default_apps_section = @import("sections/default_apps.zig");
const portal_section = @import("sections/portals.zig");
const desktop_section = @import("sections/desktop.zig");
const input_section = @import("sections/input.zig");
const services_section = @import("sections/services.zig");
const printers_section = @import("sections/printers.zig");
const users_section = @import("sections/users.zig");
const bluetooth_section = @import("sections/bluetooth.zig");
const region_section = @import("sections/region.zig");
const network_section = @import("sections/network.zig");
const welcome_section = @import("welcome.zig");
const settings_search = @import("search.zig");
const theme = @import("ui").theme;
const Page = @import("search_index.zig").Page;
const panel = @import("panel.zig");
const page_labels = panel.page_labels;
const sidebar = @import("sidebar.zig");
const metrics = panel.metrics;
const page_names = panel.page_names;
const page_descriptions = panel.page_descriptions;
const page_icons = panel.page_icons;
const max_devices = panel.max_devices;
const palette = panel.palette;
const label = panel.label;
const sectionTitle = panel.sectionTitle;
const card = panel.card;
const restyle = panel.restyle;
const bodyColor = panel.bodyColor;
const pageClicked = panel.pageClicked;
const deviceClicked = panel.deviceClicked;
const brightnessChanged = panel.brightnessChanged;
const filesSingleClickChanged = panel.filesSingleClickChanged;
const filesFoldersFirstChanged = panel.filesFoldersFirstChanged;
const filesAudioPlayerChanged = panel.filesAudioPlayerChanged;
const ControlCenter = @import("ControlCenter.zig");
const paintNavHighlights = ControlCenter.paintNavHighlights;

pub fn buildTree(cc: *ControlCenter) void {
    cc.cancelPaste();
    if (cc.is_welcome) {
        ui.input.reset();
        cc.content_children[0] = welcome_section.build(cc);
        cc.body_children = .{ .{ .kind = .container }, .{ .kind = .{ .scroll_container = .{} }, .direction = .column, .@"align" = .stretch, .width = .{ .percent = 1 }, .height = .{ .flex = 1 }, .padding = layout.Edges.all(28), .children = cc.content_children[0..1] } };
        cc.body_children[1].padding = layout.Edges.all(if (welcome_section.compact(cc)) 20 else 28);
        cc.body_children[1].padding.bottom = 8;
        cc.root_children = .{ .{ .kind = .container, .direction = .column, .width = .{ .percent = 1 }, .height = .{ .flex = 1 }, .children = cc.body_children[1..2] }, cc.welcome.footer };
        cc.root = .{ .kind = .{ .rect = .{ .color = bodyColor() } }, .direction = .column, .width = .{ .fixed = @floatFromInt(cc.panel_box.width) }, .height = .{ .fixed = @floatFromInt(cc.panel_box.height) }, .children = &cc.root_children };
        cc.root.linkParents();
        cc.built_page = cc.page;
        cc.refresh_pending = false;
        releaseRetired(cc);
        return;
    }
    cc.search.capture();
    const shortcut_search_focus = cc.shortcuts.search_focus or ui.input.current.focused == &cc.shortcuts.search_field;
    const shortcut_inline_focus = if (cc.shortcuts.focusedInlineId(ui.input.current.focused)) |id|
        gpa.dupe(u8, id) catch null
    else
        null;
    defer if (shortcut_inline_focus) |id| gpa.free(id);
    cc.shortcuts.search_focus = false;
    if (cc.search.empty() != cc.search.built_empty) {
        if (cc.search.empty()) {
            if (cc.body_children[1].kind == .scroll_container) cc.search.saved_scroll = cc.body_children[1].kind.scroll_container;
            cc.shortcuts.cancel();
            if (cc.page == .services) if (cc.systemd_client) |client| client.hide();
            if (cc.page == .printers) cc.printers.hide();
            if (cc.page == .keys) cc.key_settings.hide();
            if (cc.page == .network) cc.firewall.hide();
            if (cc.page == .bluetooth) if (cc.server.bluetooth) |manager| manager.closed();
        } else {
            cc.search.restore_scroll = true;
            if (cc.page == .bluetooth) if (cc.server.bluetooth) |manager| manager.opened();
        }
    }
    cc.services.capture();
    if (cc.page == .bluetooth and cc.built_page == .bluetooth) cc.bluetooth.capture();
    if (cc.page == .network and cc.built_page == .network) cc.network.captureFocus();
    if (cc.page == .printers and cc.built_page == .printers) cc.printers.capture();
    if (cc.page == .keys and cc.built_page == .keys) cc.key_settings.capture();
    if (cc.page == .region and cc.built_page == .region) cc.input_sources.capture();
    if (cc.page == .appearance) appearance_section.captureItemFocus(&cc.appearance);
    ui.input.reset();
    const has_services = true;
    if (cc.page == .services and !has_services) cc.page = .general;
    if (!cc.search.empty()) {
        if (cc.page == .displays) {
            display_section.build(&cc.display, cc, cc.selectedDisplayOutput());
        }
        if (cc.page == .general or cc.page == .audio) {
            cc.sound.link = &cc.server.link;
            cc.sound.bass = cc.server.state.bass;
            sound_section.build(&cc.sound, cc.server.audio);
            restyle(&cc.sound.root);
        }
        if (cc.page == .appearance) appearance_section.build(&cc.appearance, cc);
        if (cc.page == .input) input_section.build(&cc.input, cc.server);
        if (cc.page == .users) {
            users_section.build(&cc.users, cc);
            restyle(&cc.users.root);
        }
    }
    const narrow = sidebar.compact(cc);
    if (!cc.search.empty()) {
        cc.content_count = 0;
        if (cc.page != .bluetooth and !(cc.page == .desktop and cc.desktop.header_zone != null)) {
            cc.page_intro = .{
                panel.pageTitle(if (cc.page == .power and !cc.server.state.power.battery) i18n.tr("Power") else panel.pageLabel(@backingInt(cc.page))),
                panel.description(page_descriptions[@backingInt(cc.page)].get()),
            };
            cc.append(.{ .kind = .container, .direction = .column, .@"align" = .stretch, .gap = metrics.label_gap, .grid_span = true, .children = cc.page_intro[0..if (cc.page_intro[1].kind.text.content.len == 0) @as(usize, 1) else 2] });
        }
        if (cc.search.unavailable) {
            var hint = panel.description(i18n.tr("This setting is unavailable on this device or in the current mode."));
            hint.grid_span = true;
            cc.append(hint);
        }
        buildPage(cc);
    } else {
        cc.content_count = 0;
        var empty = cc.search.noResults();
        empty.grid_span = true;
        cc.append(empty);
    }
    cc.search.buildToolbar(cc);
    cc.body_children[0] = sidebar.build(cc, has_services);
    buildViewport(cc, narrow);
    finishTree(cc, shortcut_search_focus, shortcut_inline_focus);
}

fn buildPage(cc: *ControlCenter) void {
    switch (cc.page) {
        .keys => {
            @import("sections/keys.zig").build(&cc.key_settings, cc);
            cc.append(cc.key_settings.root);
        },
        .power => {
            @import("sections/power.zig").build(&cc.power_settings, cc);
            cc.append(cc.power_settings.root);
        },
        .desktop => {
            desktop_section.build(&cc.desktop, cc);
            cc.append(cc.desktop.root);
        },
        .region => {
            region_section.build(&cc.region, cc);
            cc.append(cc.region.root);
        },
        .users => cc.append(cc.users.root),
        .services => {
            services_section.build(&cc.services, cc);
            cc.append(cc.services.root);
        },
        .printers => {
            printers_section.build(&cc.printers, cc);
            cc.append(cc.printers.root);
        },
        .shortcuts => {
            shortcut_section.build(&cc.shortcuts, cc);
            for (cc.shortcuts.groups[0..cc.shortcuts.group_count]) |widget| cc.append(widget);
        },
        .general => cc.buildGeneral(),
        .bluetooth => {
            bluetooth_section.build(&cc.bluetooth, cc);
            cc.append(cc.bluetooth.root);
        },
        .network => {
            network_section.build(&cc.network, cc);
            cc.append(cc.network.root);
        },
        .input => for (cc.input.cards[0..cc.input.card_count]) |input_card| cc.append(input_card),
        .displays => display_section.appendPage(&cc.display, cc),
        .audio => {
            var audio_card = card(cc.sound.top_children[1].children);
            audio_card.name = "sound";
            cc.append(audio_card);
            cc.buildDevices();
            if (cc.device_count > 0) {
                cc.device_title = .{ sectionTitle(i18n.tr("Audio output")), .{ .kind = .container, .direction = .column, .gap = 4, .children = cc.device_rows[0..cc.device_count] } };
                var dev_card = card(&cc.device_title);
                dev_card.name = "sound";
                cc.append(dev_card);
            }
        },
        .appearance => for (&cc.appearance.group_cards) |*row| {
            var framed = card(row.children);
            framed.name = "appearance";
            framed.grid_span = row.grid_span;
            framed.direction = row.direction;
            framed.justify = row.justify;
            framed.@"align" = if (row.direction == .column) .stretch else row.@"align";
            cc.append(framed);
        },
    }
}

pub fn resizeViewport(cc: *ControlCenter) void {
    const width: f32 = @floatFromInt(cc.panel_box.width);
    const sidebar_width = sidebar.width(cc);
    const content_width = panel.viewportWidth(cc);
    cc.body_children[0].width = .{ .fixed = sidebar_width };
    cc.body_children[1].width = .{ .fixed = content_width };
    cc.root.width = .{ .fixed = width };
    cc.root.height = .{ .fixed = @floatFromInt(cc.panel_box.height) };
}

fn buildViewport(cc: *ControlCenter, narrow: bool) void {
    const services = cc.showingPage(.services);
    const children = cc.content_children[0..cc.content_count];
    cc.page_grid = panel.pageGrid(children);
    cc.body_children[1] = .{
        .name = "settings_content",
        .kind = if (services) .container else .{ .scroll_container = .{} },
        .direction = .column,
        .@"align" = .stretch,
        .height = .{ .percent = 1 },
        .padding = layout.Edges.all(metrics.content_padding),
        .gap = metrics.card_gap,
        .children = if (services) children else (&cc.page_grid)[0..1],
    };
    if (!services) cc.body_children[1].padding.right += ui.widgets.scrollbar.gutter(theme.global.scrollbar_width);
    cc.root_children[0] = .{ .kind = .container, .direction = .column, .padding = .{ .left = metrics.content_padding, .right = metrics.content_padding, .top = metrics.sidebar_padding }, .width = .{ .percent = 1 }, .height = .{ .fixed = metrics.control_height + metrics.sidebar_padding }, .children = (&cc.search.toolbar)[0..1] };
    cc.root_children[1] = .{ .kind = .container, .direction = .row, .padding = panel.frame_padding, .width = .{ .percent = 1 }, .height = .{ .flex = 1 }, .children = &cc.body_children };
    cc.root = .{
        .kind = .{ .rect = .{ .color = bodyColor() } },
        .direction = .column,
        .children = cc.root_children[if (narrow and cc.search.expanded) @as(usize, 0) else 1..2],
    };
    resizeViewport(cc);
}

fn finishTree(cc: *ControlCenter, shortcut_search_focus: bool, shortcut_inline_focus: ?[]const u8) void {
    cc.root.linkParents();
    if (!cc.search.empty() and cc.page == .shortcuts and shortcut_search_focus)
        ui.input.current.focus(&cc.root, &cc.shortcuts.search_field);
    if (cc.showingPage(.shortcuts)) {
        if (shortcut_inline_focus) |id| {
            if (cc.shortcuts.visibleInlineField(id)) |field|
                ui.input.current.focus(&cc.root, field);
        }
    }
    if (!cc.search.empty() and cc.page == .services and cc.services.search_focus) {
        if (cc.services.search) |field| ui.input.current.focus(&cc.root, field);
    }
    if (cc.page == .region and cc.input_sources.search_focus) {
        if (cc.input_sources.search) |field| ui.input.current.focus(&cc.root, field);
    }
    if (!cc.search.empty() and cc.page == .users) {
        if (users_section.initialFormFocus(&cc.users)) |field| ui.input.current.focus(&cc.root, field);
    }
    if (cc.page == .region and cc.input_sources.picker_open and cc.input_sources.search_focus) {
        // The Region & Language picker owns focus while it is open.
    } else if (cc.search.focused or cc.search.request_focus) {
        if (cc.search.initialized) ui.input.current.focus(&cc.root, &cc.search.field);
        cc.search.request_focus = false;
    }
    cc.search.reset_scroll = false;
    cc.search.built_empty = cc.search.empty();
    cc.built_page = cc.page;
    cc.refresh_pending = false;
    releaseRetired(cc);
}

/// Takes over a replaced config that the open page may still point into, and
/// asks for the rebuild that drops those pointers. Rebuilding here would run
/// inside whatever widget callback reloaded the config.
pub fn retireConfig(cc: *ControlCenter, old: *@import("config").loader.Config) void {
    cc.retired_configs.append(gpa, old.*) catch {
        old.deinit();
        return;
    };
    cc.refresh();
}

pub fn releaseRetired(cc: *ControlCenter) void {
    for (cc.retired_configs.items) |*old| old.deinit();
    cc.retired_configs.clearRetainingCapacity();
    for (cc.retired_states.items) |*old| old.deinit();
    cc.retired_states.clearRetainingCapacity();
}

pub fn append(cc: *ControlCenter, widget: Widget) void {
    const idx = cc.content_count;
    layout.appendRow(&cc.content_children, &cc.content_count, widget);
    if (idx < cc.content_count) {
        restyle(&cc.content_children[idx]);
    }
}

pub fn buildGeneral(cc: *ControlCenter) void {
    portal_section.build(&cc.portals, cc);
    cc.append(cc.portals.root);
    cc.general_volume = .{ sectionTitle(i18n.tr("Master volume")), if (cc.sound.available) cc.sound.body_children[1] else label(i18n.tr("Audio unavailable"), 13, true) };
    var vol_card = card(&cc.general_volume);
    vol_card.name = "sound";
    cc.append(vol_card);
    cc.brightness_children = .{ sectionTitle(i18n.tr("Brightness")), label(if (cc.server.state.brightness_failed) i18n.tr("No supported backlight") else i18n.tr("Checking backlight…"), 13, true) };
    if (cc.server.state.brightness) |level| {
        cc.brightness_row = .{
            .{ .kind = .{ .icon = .{ .id = .brightness, .color = palette().fg } }, .width = .{ .fixed = 24 }, .height = .{ .fixed = 24 } },
            .{ .name = "brightness", .kind = .{ .slider = .{ .style = .settings, .value = level, .min = 0.01, .max = 1, .step = 0.01, .owner = cc, .on_change = brightnessChanged } }, .width = .{ .flex = 1 } },
            ui.widgets.slider.valuePill(std.fmt.bufPrint(&cc.brightness_percent, "{d}%", .{@as(i32, @intFromFloat(@round(level * 100)))}) catch "", 13, palette().dim),
        };
        cc.brightness_row[2].width = .{ .fixed = 52 };
        cc.brightness_children[1] = .{ .kind = .container, .direction = .row, .gap = 12, .@"align" = .center, .children = &cc.brightness_row };
    }
    cc.append(card(&cc.brightness_children));
    cc.general_output_text = .{
        sectionTitle(i18n.tr("Audio output")),
        label(if (cc.sound.output_desc_len > 0) cc.sound.output_desc_buf[0..cc.sound.output_desc_len] else i18n.tr("No audio device available"), 13, true),
    };
    cc.general_output = .{
        .{ .kind = .container, .direction = .column, .@"align" = .stretch, .width = .{ .flex = 1 }, .gap = 5, .children = &cc.general_output_text },
        .{ .kind = .{ .button = .{ .label = i18n.tr("Audio settings"), .owner = cc, .id = @backingInt(Page.audio), .on_click = pageClicked } }, .height = .{ .fixed = 32 } },
    };
    cc.general_rows[0] = panel.settingRow(&cc.general_output);
    cc.append(card(cc.general_rows[0..1]));
    cc.general_display_text = .{ sectionTitle(i18n.tr("Display")), label(cc.homeOutput().name, 13, true) };
    cc.general_display = .{
        .{ .kind = .container, .direction = .column, .@"align" = .stretch, .width = .{ .flex = 1 }, .gap = 5, .children = &cc.general_display_text },
        .{ .kind = .{ .button = .{ .label = i18n.tr("Display settings"), .owner = cc, .id = @backingInt(Page.displays), .on_click = pageClicked } }, .height = .{ .fixed = 32 } },
    };
    cc.general_rows[1] = panel.settingRow(&cc.general_display);
    cc.append(card(cc.general_rows[1..2]));
    default_apps_section.build(&cc.default_apps, cc);
    cc.append(cc.default_apps.root);
    cc.general_files = .{
        panel.rowText(&cc.general_files_text, i18n.tr("Single-click file and folder icons"), i18n.tr("In Files, click an icon to open it in list or icons view. Click the name to select.")),
        .{ .name = "files_single_click_open", .kind = .{ .toggle = .{ .on = cc.server.config.compositor.files_single_click_open, .owner = cc, .on_change = filesSingleClickChanged } } },
    };
    cc.general_file_section[1] = panel.settingRow(&cc.general_files);
    cc.general_folders = .{
        panel.rowText(&cc.general_folders_text, i18n.tr("Folders first"), i18n.tr("In Files, list folders before files. A folder where you changed this in Files keeps its own choice.")),
        .{ .name = "files_folders_first", .kind = .{ .toggle = .{ .on = cc.server.config.compositor.files_folders_first, .owner = cc, .on_change = filesFoldersFirstChanged } } },
    };
    cc.general_file_section[2] = panel.settingRow(&cc.general_folders);
    cc.general_folder_sizes = .{
        panel.rowText(&cc.general_folder_sizes_text, i18n.tr("Automatic folder sizes"), i18n.tr("Calculate sizes for visible folders on local drives. You can always calculate a folder's size manually.")),
        .{ .name = "files_auto_folder_sizes", .kind = .{ .toggle = .{ .on = cc.server.config.compositor.files_auto_folder_sizes, .owner = cc, .on_change = panel.filesAutoFolderSizesChanged } } },
    };
    cc.general_file_section[3] = panel.settingRow(&cc.general_folder_sizes);
    cc.general_audio = .{
        panel.rowText(&cc.general_audio_text, i18n.tr("Built-in audio player"), i18n.tr("In Files, show a play button on audio files and play them in the background player. A default application chosen in Open With still takes over.")),
        .{ .name = "files_audio_player", .kind = .{ .toggle = .{ .on = cc.server.config.compositor.files_audio_player, .owner = cc, .on_change = filesAudioPlayerChanged } } },
    };
    cc.general_file_section[4] = panel.settingRow(&cc.general_audio);
    cc.general_file_section[0] = sectionTitle(i18n.tr("Files"));
    cc.append(card(&cc.general_file_section));
}

pub fn buildDevices(cc: *ControlCenter) void {
    cc.device_count = 0;
    const mgr = cc.server.audio orelse return;
    mgr.lock();
    defer mgr.unlock();
    for (mgr.sinks.items) |sink| {
        if (std.mem.startsWith(u8, sink.name, "rediwm.bass.")) continue;
        if (cc.device_count == max_devices) break;
        const i = cc.device_count;
        // Never offer a truncated identifier to the audio backend.
        if (sink.name.len >= cc.device_names[i].len) continue;
        @memcpy(cc.device_names[i][0..sink.name.len], sink.name);
        cc.device_name_lens[i] = sink.name.len;
        const len = @min(sink.description.len, cc.device_labels[i].len);
        @memcpy(cc.device_labels[i][0..len], sink.description[0..len]);
        cc.device_children[i] = .{
            .{ .kind = .{ .icon = .{ .id = if (sink.is_default) .checkmark else .volume, .color = palette().fg } }, .width = .{ .fixed = 20 }, .height = .{ .fixed = 20 } },
            label(cc.device_labels[i][0..len], 13, false),
        };
        cc.device_children[i][1].width = .{ .flex = 1 };
        cc.device_rows[i] = .{ .kind = .{ .row = .{ .selected = sink.is_default, .owner = cc, .id = i, .on_click = deviceClicked } }, .width = .{ .percent = 1 }, .height = .{ .fixed = 44 }, .padding = layout.Edges.xy(12, 0), .gap = 12, .@"align" = .center, .children = &cc.device_children[i] };
        cc.device_count += 1;
    }
}
