//! Shared production mixer widgets. Hosts own service requests and optional media presentation.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const Widget = ui.layout.Widget;
const Theme = ui.theme.Theme;
const widgets = ui.widgets;
const audio = @import("volume_snapshot.zig");

pub const width: f32 = 388;
// Fixed controls (257) + twelve 5-unit root gaps (60) + vertical padding (24).
// The application scroll viewport and optional media section are added below.
pub const base_height: f32 = 341;
pub const media_extra_height: f32 = 224;
pub const stream_row_height: f32 = 52;
pub const stream_gap: f32 = 3;
pub const visible_stream_limit = 3;

pub fn logicalHeight(stream_count: usize, expanded: bool, caret: bool) f32 {
    const count: f32 = @floatFromInt(@min(stream_count, visible_stream_limit));
    const apps_height = if (count == 0) 40 else count * stream_row_height + (count - 1) * stream_gap;
    return base_height + apps_height + (if (expanded) media_extra_height else 0) + (if (caret) caret_height else 0);
}
pub const caret_height: f32 = 12;
pub const output_id = 0;
pub const input_id = 1;

const Part = enum {
    header,
    top_rule,
    output_label,
    output_select,
    output_level,
    input_label,
    input_select,
    input_level,
    middle_rule,
    apps_label,
    apps,
    media,
    footer_rule,
    footer,
};

pub fn Tree(comptime Popup: type, comptime Hooks: type) type {
    return struct {
        const Self = @This();
        const StreamIcon = struct { popup: *Popup, app_id: []const u8 };
        fn paintStreamIcon(owner: ?*anyopaque, widget: *const Widget, renderer: *ui.paint.Renderer) void {
            const icon: *const StreamIcon = @ptrCast(@alignCast(owner.?));
            Hooks.paintStreamIcon(icon.popup, icon.app_id, widget, renderer);
        }

        root: Widget = .{ .kind = .container },
        parts: [@typeInfo(Part).@"enum".field_names.len]Widget = undefined,
        header: [2]Widget = undefined,
        footer: [2]Widget = undefined,
        media_rows: [7]Widget = undefined,
        media_time: [72]u8 = undefined,
        media_time_len: usize = 0,
        media_progress: f32 = 0,
        media_buttons: [3]Widget = undefined,
        media_labels: [128][]const u8 = undefined,
        level_rows: [2][3]Widget = undefined,
        options: [2][audio.device_limit][]const u8 = undefined,
        stream_rows: [audio.stream_limit]Widget = undefined,
        stream_children: [audio.stream_limit][2]Widget = undefined,
        stream_controls: [audio.stream_limit][2]Widget = undefined,
        stream_levels: [audio.stream_limit][3]Widget = undefined,
        stream_widget_ids: [audio.stream_limit][2][32]u8 = undefined,
        stream_icons: [audio.stream_limit]StreamIcon = undefined,
        numbers: [2 + audio.stream_limit][5]u8 = undefined,
        status: [64]u8 = undefined,
        empty: [1]Widget = undefined,

        pub fn part(self: *Self, index: Part) *Widget {
            return &self.parts[@backingInt(index)];
        }

        pub fn rebuild(self: *Self, popup: *Popup) void {
            const palette = ui.theme.shellPalette();
            const font = palette.font_size;
            const snapshot = &popup.snapshot;
            const offset = if (self.root.children.len != 0)
                self.part(.apps).kind.scroll_container.scroll_offset
            else
                0;
            self.header = .{
                label(i18n.tr("Volume"), font + 6, palette.window_fg, 700, .{ .flex = 1 }, 28),
                label("", font - 1, palette.window_dim, 400, .auto, 28),
            };
            self.part(.header).* = row(&self.header, 28);
            self.part(.top_rule).* = divider(palette);
            self.part(.middle_rule).* = divider(palette);
            self.part(.footer_rule).* = divider(palette);
            self.part(.output_label).* = label(i18n.tr("Output"), font, palette.window_fg, 700, .{ .percent = 1 }, 19);
            self.part(.input_label).* = label(i18n.tr("Input"), font, palette.window_fg, 700, .{ .percent = 1 }, 19);
            self.part(.apps_label).* = label(i18n.tr("Applications"), font, palette.window_fg, 700, .{ .percent = 1 }, 22);
            self.buildDevice(popup, .output_select, .output_level, output_id, snapshot.outputs(), palette);
            self.buildDevice(popup, .input_select, .input_level, input_id, snapshot.inputs(), palette);
            const streams = snapshot.applications();
            for (streams, 0..) |*stream, index| self.buildStream(popup, stream, index, palette);
            self.empty[0] = label(if (snapshot.connected) i18n.tr("No active playback streams") else i18n.tr("Audio server unavailable"), font, palette.window_dim, 400, .{ .percent = 1 }, 40);
            self.part(.apps).* = .{
                .kind = .{ .scroll_container = .{ .scroll_offset = offset } },
                .direction = .column,
                .width = .{ .percent = 1 },
                .height = .{ .flex = 1 },
                .gap = stream_gap,
                .children = if (streams.len == 0) &self.empty else self.stream_rows[0..streams.len],
            };
            self.footer = .{
                if (Hooks.settings) button(popup, "audio_settings", i18n.tr("Audio Settings"), .settings, .{ .flex = 1 }, 0, Hooks.openSettings) else .{ .kind = .container, .width = .{ .fixed = 0 } },
                button(popup, "master_mute", "", null, .{ .flex = 1 }, output_id, Hooks.muteDevice),
            };
            self.part(.footer).* = row(if (Hooks.settings) &self.footer else self.footer[1..], 34);
            const has_media = if (Hooks.media) popup.media_view.player != null else false;
            if (Hooks.media and has_media) self.buildMedia(popup, palette) else {
                // Compact the optional slot out of the contiguous root children.
                self.part(.media).* = self.part(.footer_rule).*;
                self.part(.footer_rule).* = self.part(.footer).*;
            }
            self.root = .{
                .kind = .container,
                .direction = .column,
                .gap = 5,
                .padding = ui.layout.Edges.xy(16, 12),
                .width = .{ .percent = 1 },
                .height = .{ .percent = 1 },
                .children = if (has_media) self.parts[0..] else self.parts[0 .. self.parts.len - 1],
            };
            self.root.linkParents();
        }

        fn buildMedia(self: *Self, popup: *Popup, palette: Theme) void {
            const font = palette.font_size;
            self.media_buttons = .{
                button(popup, "media_previous", i18n.tr("Previous"), .skip_previous, .{ .flex = 1 }, 0, Hooks.mediaPrevious),
                button(popup, "media_play_pause", i18n.tr("Play"), .play, .{ .flex = 1 }, 0, Hooks.mediaPlayPause),
                button(popup, "media_next", i18n.tr("Next"), .skip_next, .{ .flex = 1 }, 0, Hooks.mediaNext),
            };
            for (&self.media_buttons) |*control| control.kind.button.disabled_foreground = palette.window_dim;
            self.media_rows = .{
                divider(palette),
                .{
                    .name = "media_player",
                    .kind = .{ .select = .{
                        .owner = popup,
                        .id = 0,
                        .labels = self.media_labels[0..0],
                        .selected = null,
                        .placeholder = i18n.tr("Now Playing"),
                        .on_change = Hooks.mediaPlayerChanged,
                    } },
                    .width = .{ .percent = 1 },
                    .height = .{ .fixed = 34 },
                },
                .{ .kind = .container, .width = .{ .percent = 1 }, .height = .{ .fixed = 48 }, .underlay = .{ .owner = popup, .paint = Hooks.paintMediaTitle } },
                label("", font - 1, palette.window_fg, 400, .{ .percent = 1 }, 20),
                row(&self.media_buttons, 34),
                slider(popup, "media_seek", 0, Hooks.mediaSeekChanged),
                label("", font - 1, palette.window_dim, 400, .{ .percent = 1 }, 20),
            };
            self.media_rows[6].kind = .container;
            self.media_rows[6].underlay = .{ .owner = popup, .paint = Hooks.paintMediaTime };
            self.media_rows[5].width = .{ .percent = 1 };
            self.part(.media).* = .{
                .kind = .container,
                .direction = .column,
                .gap = 5,
                .width = .{ .percent = 1 },
                .height = .{ .fixed = media_extra_height - 5 },
                .children = &self.media_rows,
            };
            self.syncMedia(popup);
        }

        pub fn syncMedia(self: *Self, popup: *Popup) void {
            const player = if (popup.media_view.player) |*value| value else return;
            const player_row = &self.media_rows[1];
            const palette = ui.theme.shellPalette();
            if (popup.media_choice_count < 2) {
                if (player_row.kind != .text) {
                    self.resetWidgetInput(popup, player_row);
                    player_row.* = label("", palette.font_size, palette.window_fg, 600, .{ .percent = 1 }, 34);
                    player_row.name = "media_player";
                    player_row.parent = self.part(.media);
                }
                player_row.kind.text.content = if (player.identity.len != 0) player.identity.slice() else player.bus_name.slice();
            } else {
                if (player_row.kind != .select) {
                    self.resetWidgetInput(popup, player_row);
                    player_row.* = .{
                        .name = "media_player",
                        .kind = .{ .select = .{
                            .owner = popup,
                            .id = 0,
                            .labels = self.media_labels[0..0],
                            .selected = null,
                            .placeholder = i18n.tr("Now Playing"),
                            .on_change = Hooks.mediaPlayerChanged,
                        } },
                        .width = .{ .percent = 1 },
                        .height = .{ .fixed = 34 },
                        .parent = self.part(.media),
                    };
                }
                const picker = &player_row.kind.select;
                picker.selected = null;
                for (popup.media_choices[0..popup.media_choice_count], 0..) |*choice, index| {
                    self.media_labels[index] = choice.bytes[0..choice.len];
                    if (choice.token == player.token) picker.selected = index;
                }
                picker.labels = self.media_labels[0..popup.media_choice_count];
                picker.disabled = false;
            }
            self.media_rows[3].kind.text.content = if (player.artist.len != 0)
                player.artist.slice()
            else
                player.album.slice();
            self.media_buttons[0].kind.button.state = if (player.eligible(.previous)) .idle else .disabled;
            const action: Hooks.MediaAction = if (player.playback == .playing) .pause else .play;
            self.media_buttons[1].kind.button.label = if (player.playback == .playing) i18n.tr("Pause") else i18n.tr("Play");
            self.media_buttons[1].kind.button.leading_icon = if (player.playback == .playing) .pause else .play;
            self.media_buttons[1].kind.button.state = if (player.eligible(action)) .idle else .disabled;
            self.media_buttons[2].kind.button.state = if (player.eligible(.next)) .idle else .disabled;
            const seek = &self.media_rows[5];
            if (popup.seek_target == null) {
                const enabled = Hooks.MediaPresentation.SeekTarget.capture(player) != null;
                if (enabled and seek.kind != .slider) {
                    // A widget changes role in place, but cached dispatcher state
                    // may still treat it as noninteractive. Drop that state first.
                    self.resetWidgetInput(popup, seek);
                    seek.* = slider(popup, "media_seek", 0, Hooks.mediaSeekChanged);
                    seek.width = .{ .percent = 1 };
                    seek.parent = self.part(.media);
                } else if (!enabled and seek.kind == .slider) {
                    // Never keep keyboard focus or hover/drag state on a widget
                    // that is about to become read-only.
                    self.resetWidgetInput(popup, seek);
                    seek.* = .{
                        .name = "media_progress",
                        .kind = .container,
                        .width = .{ .percent = 1 },
                        .height = .{ .fixed = 24 },
                        .underlay = .{ .owner = popup, .paint = Hooks.paintMediaProgress },
                    };
                    seek.parent = self.part(.media);
                }
                _ = Hooks.updateMediaProgress(popup);
            }
            popup.layout_dirty = true;
        }

        fn resetWidgetInput(self: *Self, popup: *Popup, widget: *Widget) void {
            Hooks.resetRoleInput(&popup.dispatcher, &self.root, widget);
        }

        fn buildDevice(self: *Self, popup: *Popup, select_part: Part, level_part: Part, id: usize, devices: []const audio.Device, palette: Theme) void {
            for (devices, 0..) |*device, index| self.options[id][index] = device.label();
            const input = id == input_id;
            self.part(select_part).* = .{
                .name = if (input) "input_device" else "output_device",
                .kind = .{ .select = .{
                    .owner = popup,
                    .id = id,
                    .labels = self.options[id][0..devices.len],
                    .selected = audio.defaultDevice(devices),
                    .placeholder = if (devices.len != 0) i18n.tr("Select a device") else if (input) i18n.tr("No input device") else i18n.tr("No output device"),
                    .disabled = devices.len == 0,
                    .on_change = Hooks.deviceChanged,
                } },
                .width = .{ .percent = 1 },
                .height = .{ .fixed = 34 },
            };
            const control = &self.level_rows[id];
            control.* = .{
                button(popup, if (input) "input_mute" else "output_mute", "", null, .{ .fixed = 34 }, id, Hooks.muteDevice),
                if (audio.defaultDevice(devices) != null)
                    slider(popup, if (input) "input_volume" else "output_volume", id, Hooks.volumeChanged)
                else
                    .{ .kind = .container, .width = .{ .flex = 1 } },
                widgets.slider.valuePill("", palette.font_size - 1, palette.window_dim),
            };
            self.part(level_part).* = row(control, 32);
        }

        fn buildStream(self: *Self, popup: *Popup, stream: *const audio.Stream, index: usize, palette: Theme) void {
            const font = palette.font_size;
            self.stream_icons[index] = .{ .popup = popup, .app_id = stream.appId() };
            self.stream_levels[index] = .{
                button(popup, "stream_mute", "", null, .{ .fixed = 34 }, stream.index, Hooks.muteStream),
                slider(popup, "stream_volume", stream.index, Hooks.streamVolumeChanged),
                widgets.slider.valuePill("", font - 1, palette.window_dim),
            };
            // Pulse stream indexes identify live playback instances, not
            // positions in the list. Keep the hit-test names for input diagnostics.
            self.stream_levels[index][0].automation_id = std.fmt.bufPrint(&self.stream_widget_ids[index][0], "stream_mute_{d}", .{stream.index}) catch unreachable;
            self.stream_levels[index][1].automation_id = std.fmt.bufPrint(&self.stream_widget_ids[index][1], "stream_volume_{d}", .{stream.index}) catch unreachable;
            self.stream_controls[index] = .{
                label(if (stream.label().len != 0) stream.label() else i18n.tr("Playback stream"), font, palette.window_fg, 600, .{ .percent = 1 }, 20),
                row(&self.stream_levels[index], 28),
            };
            self.stream_children[index] = .{
                .{
                    .kind = .container,
                    .width = .{ .fixed = 24 },
                    .height = .{ .fixed = 24 },
                    .underlay = .{ .owner = &self.stream_icons[index], .paint = paintStreamIcon },
                },
                .{
                    .kind = .container,
                    .direction = .column,
                    .width = .{ .flex = 1 },
                    .height = .{ .fixed = 48 },
                    .children = &self.stream_controls[index],
                },
            };
            self.stream_rows[index] = row(&self.stream_children[index], stream_row_height);
        }

        pub fn sync(self: *Self, popup: *Popup) void {
            const snapshot = &popup.snapshot;
            self.header[1].kind.text.content = if (snapshot.connected)
                i18n.fmt(&self.status, i18n.tr("{count} playing"), .{ .count = snapshot.stream_count }) catch ""
            else
                i18n.tr("Audio unavailable");
            self.syncDevice(popup, output_id, snapshot.outputs());
            self.syncDevice(popup, input_id, snapshot.inputs());
            for (snapshot.applications(), 0..) |stream, index| {
                const controls = &self.stream_levels[index];
                controls[0].kind.button.icon = ui.layout.volumeIcon(stream.volume, stream.muted);
                controls[0].kind.button.selected = stream.muted;
                if (popup.dispatcher.slider_drag != &controls[1]) controls[1].kind.slider.value = clampLevel(stream.volume);
                self.updatePercent(controls, index + 2);
            }
            // A changing stream count can change the intrinsic width of the status.
            popup.layout_dirty = true;
        }

        fn syncDevice(self: *Self, popup: *Popup, id: usize, devices: []const audio.Device) void {
            const selected = audio.defaultDevice(devices);
            const control = &self.level_rows[id];
            const mute = &control[0].kind.button;
            const active = selected != null;
            const muted = if (selected) |index| devices[index].muted else false;
            if (active and mute.state == .disabled) mute.state = .idle;
            if (!active) mute.state = .disabled;
            mute.selected = muted;
            mute.icon = if (id == input_id)
                (if (muted) .mic_muted else .mic)
            else
                ui.layout.volumeIcon(if (selected) |index| devices[index].volume else 0, muted);
            if (selected) |index| {
                if (popup.dispatcher.slider_drag != &control[1]) control[1].kind.slider.value = clampLevel(devices[index].volume);
                self.updatePercent(control, id);
            } else control[2].kind.text.content = "—";
            if (id == output_id) {
                const footer = &self.footer[1].kind.button;
                footer.label = if (muted) i18n.tr("Unmute output") else i18n.tr("Mute output");
                if (active and footer.state == .disabled) footer.state = .idle;
                if (!active) footer.state = .disabled;
            }
        }

        pub fn updatePercent(self: *Self, controls: *[3]Widget, index: usize) void {
            const percent: u8 = @intFromFloat(@round(controls[1].kind.slider.value * 100));
            controls[2].kind.text.content = std.fmt.bufPrint(&self.numbers[index], "{d}%", .{percent}) catch unreachable;
        }
    };
}

fn label(content: []const u8, size: f32, color: [4]f32, weight: u32, constraint: ui.layout.SizeConstraint, line_height: f32) Widget {
    return .{
        .kind = .{ .text = .{ .content = content, .font_size = size, .color = color, .weight = weight } },
        .width = constraint,
        .height = .{ .fixed = line_height },
    };
}

fn divider(palette: Theme) Widget {
    return .{ .kind = .{ .rect = .{ .color = palette.border } }, .width = .{ .percent = 1 }, .height = .{ .fixed = 1 } };
}

fn row(children: []Widget, row_height: f32) Widget {
    return .{
        .kind = .container,
        .direction = .row,
        .@"align" = .center,
        .gap = 8,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = row_height },
        .children = children,
    };
}

fn button(popup: anytype, name: []const u8, text: []const u8, icon: ?ui.layout.IconId, constraint: ui.layout.SizeConstraint, id: usize, on_click: *const fn (?*anyopaque, usize) void) Widget {
    return .{
        .name = name,
        .kind = .{ .button = .{ .label = text, .leading_icon = icon, .owner = popup, .id = id, .on_click = on_click } },
        .width = constraint,
        .height = .{ .percent = 1 },
    };
}

fn slider(popup: anytype, name: []const u8, id: usize, on_change: *const fn (?*anyopaque, usize, f32) void) Widget {
    return .{
        .name = name,
        .kind = .{ .slider = .{ .owner = popup, .id = id, .min = 0, .max = 1, .step = 0.01, .value = 0, .style = .settings, .on_change = on_change } },
        .width = .{ .flex = 1 },
        .height = .{ .fixed = 24 },
        .underlay = .{ .owner = popup, .paint = SliderPaint(@TypeOf(popup)).paint },
    };
}

fn SliderPaint(comptime Pointer: type) type {
    return struct {
        fn paint(owner: ?*anyopaque, widget: *const Widget, renderer: *ui.paint.Renderer) void {
            const popup: Pointer = @ptrCast(@alignCast(owner.?));
            if (popup.dispatcher.focused != widget) return;
            const palette = renderer.palette.?;
            var clear = palette.accent;
            clear[3] = 0;
            renderer.fillRect(widget.computed_x - 3, widget.computed_y, widget.computed_width + 6, widget.computed_height, .{
                .color = clear,
                .radius = palette.radius,
                .border_width = 1,
                .border_color = palette.accent,
            });
        }
    };
}

fn clampLevel(value: f32) f32 {
    return std.math.clamp(value, 0, 1);
}

// A host without media/settings uses precisely the production mixer rows,
// without rendering controls for services it cannot yet implement.
const TestHost = struct {
    const Host = @This();
    snapshot: audio.Snapshot = .{},
    dispatcher: ui.input.Dispatcher = .{},
    layout_dirty: bool = false,
    calls: usize = 0,
    chosen: usize = 0,
    tree: Tree(Host, TestHooks) = .{},
    fn choose(owner: ?*anyopaque, _: usize, choice: usize) void {
        const host: *Host = @ptrCast(@alignCast(owner.?));
        host.chosen = choice;
        host.calls += 1;
    }
    fn level(owner: ?*anyopaque, _: usize, _: f32) void {
        const host: *Host = @ptrCast(@alignCast(owner.?));
        host.calls += 1;
    }
    fn click(owner: ?*anyopaque, _: usize) void {
        const host: *Host = @ptrCast(@alignCast(owner.?));
        host.calls += 1;
    }
    fn paintIcon(_: *Host, _: []const u8, _: *const Widget, _: *ui.paint.Renderer) void {}
    const TestHooks = struct {
        pub const media = false;
        pub const settings = false;
        pub const deviceChanged = Host.choose;
        pub const volumeChanged = Host.level;
        pub const streamVolumeChanged = Host.level;
        pub const muteDevice = Host.click;
        pub const muteStream = Host.click;
        pub const paintStreamIcon = Host.paintIcon;
    };
};

test "native volume view shares the connected and unavailable mixer rows" {
    const host = try std.testing.allocator.create(TestHost);
    defer std.testing.allocator.destroy(host);
    host.* = .{};
    host.tree.rebuild(host);
    host.tree.sync(host);
    try std.testing.expect(host.tree.level_rows[output_id][0].kind.button.state == .disabled);
    try std.testing.expect(host.tree.level_rows[output_id][1].kind == .container);
    try std.testing.expect(host.tree.part(.footer_rule).children.len == 1);
    host.snapshot.connected = true;
    host.snapshot.sink_count = 2;
    host.snapshot.sinks[0] = .{ .index = 1, .key = .{}, .description = .{}, .volume = 0.45, .muted = false, .is_default = true };
    host.snapshot.sinks[1] = .{ .index = 2, .key = .{}, .description = .{}, .volume = 0.7, .muted = true, .is_default = false };
    host.snapshot.stream_count = 1;
    host.snapshot.streams[0] = .{ .index = 99, .title = .{}, .app_id = .{}, .volume = 0.2, .muted = false };
    host.tree.rebuild(host);
    host.tree.sync(host);
    const picker = &host.tree.part(.output_select).kind.select;
    try std.testing.expectEqual(@as(?usize, 0), picker.selected);
    try std.testing.expectEqual(@as(usize, 2), picker.labels.len);
    picker.on_change.?(picker.owner, picker.id, 1);
    try std.testing.expectEqual(@as(usize, 1), host.chosen);
    const slider_control = &host.tree.level_rows[output_id][1].kind.slider;
    try std.testing.expectApproxEqAbs(@as(f32, 0.45), slider_control.value, 0.001);
    try std.testing.expectEqualStrings("stream_volume_99", host.tree.stream_levels[0][1].automation_id.?);
    const stream = &host.tree.stream_levels[0][1].kind.slider;
    stream.on_change(stream.owner, stream.id, 0.8);
    try std.testing.expectEqual(@as(usize, 2), host.calls);
}
