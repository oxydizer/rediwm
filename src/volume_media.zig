//! Shared production MPRIS presentation, input authorization and painting.
//! Both popup hosts own their tree and lifecycle; this module consumes copies
//! of registry rows and never retains a transport or borrowed registry pointer.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const media = @import("media");
const media_presentation = media.presentation;
const Widget = ui.layout.Widget;

pub const MediaChoice = struct {
    token: u64,
    bytes: [512]u8 = undefined,
    len: usize = 0,
};

// Clear interaction state before replacing a widget's tagged union.
pub fn resetRoleInput(dispatcher: *ui.input.Dispatcher, root: *Widget, widget: *Widget) void {
    const focused = dispatcher.focused;
    dispatcher.setHovered(null);
    if (focused == widget) dispatcher.setFocused(null);
    dispatcher.reset();
    dispatcher.bindTree(root);
    if (focused != widget) dispatcher.setFocused(focused);
}

// Align the time fields to opposite edges. Each numeric field uses
// the widest digit advance, with a shared font-metric baseline.
// Return a UTF-8 boundary at or before the requested byte offset.
fn titleBoundary(title: []const u8, offset: usize) usize {
    var end = @min(offset, title.len);
    while (end > 0 and end < title.len and title[end] & 0xc0 == 0x80) end -= 1;
    return end;
}

test "media title split preserves UTF-8 boundaries" {
    try std.testing.expectEqual(@as(usize, 1), titleBoundary("aé中", 2));
    try std.testing.expectEqual(@as(usize, 3), titleBoundary("aé中", 5));
    try std.testing.expectEqual(@as(usize, 6), titleBoundary("aé中", 6));
}

pub fn For(comptime Popup: type, comptime Hooks: type) type {
    return struct {
        fn fromOwner(owner: ?*anyopaque) *Popup {
            return @ptrCast(@alignCast(owner.?));
        }

        fn inputActive(self: *Popup) bool {
            return self.pointer_down or ui.input.openSelect(&Hooks.tree(self).root) != null;
        }

        pub fn transportFocus(self: *Popup) ?usize {
            const tree = Hooks.tree(self);
            return if (self.dispatcher.focused) |focused| blk: {
                if (self.media_view.player == null) break :blk null;
                for (&tree.media_buttons, 0..) |*button_widget, index| {
                    if (focused == button_widget) break :blk @as(?usize, index);
                }
                break :blk if (focused == &tree.media_rows[5]) @as(?usize, 3) else null;
            } else null;
        }

        pub fn restoreTransportFocus(self: *Popup, media_focus: ?usize) void {
            const tree = Hooks.tree(self);
            if (media_focus) |index| {
                if (self.media_view.player != null) {
                    const focused = if (index == 3) &tree.media_rows[5] else &tree.media_buttons[index];
                    if (ui.input.isTabFocusable(focused)) {
                        self.dispatcher.bindTree(&tree.root);
                        self.dispatcher.setFocused(focused);
                    }
                }
            }
        }

        /// Consume at most one owned player snapshot per backend generation.
        /// No borrowed registry data survives this event-loop iteration.
        pub fn syncRegistry(self: *Popup, revision: u64, registry: ?*const media.Registry) void {
            // Freeze the displayed authorization and option mapping during input.
            if (inputActive(self)) return;
            if (self.media_revision == revision) return;
            const tree = Hooks.tree(self);
            const previous = if (self.media_view.player) |*player| player.token else null;
            self.media_revision = revision;
            self.media_progress_refresh = true;
            const previous_choice_count = self.media_choice_count;
            var choices_changed = false;
            self.media_choice_count = 0;
            if (registry) |live| {
                for (live.entries[0..live.count]) |*entry| {
                    if (!entry.state.can_control or entry.state.playback == .unknown) continue;
                    const choice = &self.media_choices[self.media_choice_count];
                    if (self.media_choice_count >= previous_choice_count or choice.token != entry.state.token)
                        choices_changed = true;
                    choice.* = .{ .token = entry.state.token };
                    const name = if (entry.identity.len != 0) entry.identity.slice() else entry.busName();
                    @memcpy(choice.bytes[0..name.len], name);
                    choice.len = name.len;
                    self.media_choice_count += 1;
                }
            }
            self.media_view.refreshBest(registry);
            const current = if (self.media_view.player) |*player| player.token else null;
            if (tree.root.children.len != 0) {
                // Identical labels do not establish identical player identities.
                // Invalidate selector focus before capture can restore it against
                // a different ordered token mapping.
                if (choices_changed or previous_choice_count != self.media_choice_count or previous != current) {
                    if (self.dispatcher.focused == &tree.media_rows[1]) {
                        self.dispatcher.setFocused(null);
                        self.dispatcher.type_select = .{};
                    }
                }
                if (previous != current) {
                    // Focus on a transport control belongs to the old player.
                    if (self.dispatcher.focused) |focused| {
                        for (&tree.media_buttons) |*control| {
                            if (focused == control) self.dispatcher.setFocused(null);
                        }
                        if (focused == &tree.media_rows[5]) self.dispatcher.setFocused(null);
                    }
                    Hooks.rebuild(self);
                } else {
                    tree.syncMedia(self);
                }
            }
            Hooks.dirty(self);
        }

        pub fn updateMediaProgress(self: *Popup) bool {
            if (inputActive(self)) return false;
            const tree = Hooks.tree(self);
            const player = if (self.media_view.player) |*value| value else return false;
            const now = media.nowMs();
            const position = player.estimatedPosition(now);
            const duration = player.duration_us;
            const fraction = player.progress(now) orelse 0;
            const seek = &tree.media_rows[5];
            const previous = tree.media_progress;
            const refresh = self.media_progress_refresh;
            self.media_progress_refresh = false;
            if (refresh or @abs(previous - fraction) >= 0.002 or (previous != fraction and (fraction == 0 or fraction == 1))) {
                tree.media_progress = fraction;
                Hooks.dirty(self);
            }
            if (seek.kind == .slider and seek.kind.slider.value != tree.media_progress) {
                seek.kind.slider.value = tree.media_progress;
                Hooks.dirty(self);
            }
            var elapsed_buffer: [32]u8 = undefined;
            var duration_buffer: [32]u8 = undefined;
            var combined: [72]u8 = undefined;
            const elapsed = media_presentation.formatTime(&elapsed_buffer, position) catch unreachable;
            const total = media_presentation.formatTime(&duration_buffer, if (duration != null and duration.? > 0) duration else null) catch unreachable;
            const display = if (duration != null and duration.? > 0)
                std.fmt.bufPrint(&combined, "{s} / {s}", .{ elapsed, total }) catch unreachable
            else
                std.fmt.bufPrint(&combined, "{s} / — ({s})", .{ elapsed, i18n.tr("Unknown") }) catch std.fmt.bufPrint(&combined, "{s} / —", .{elapsed}) catch unreachable;
            if (!std.mem.eql(u8, tree.media_time[0..tree.media_time_len], display)) {
                @memcpy(tree.media_time[0..display.len], display);
                tree.media_time_len = display.len;
                Hooks.dirty(self);
            }
            return player.advancing(now);
        }

        pub fn paintMediaTitle(owner: ?*anyopaque, widget: *const Widget, renderer: *ui.paint.Renderer) void {
            const popup = fromOwner(owner);
            const player = if (popup.media_view.player) |*value| value else return;
            const title = if (player.title.len != 0) player.title.slice() else if (player.identity.len != 0) player.identity.slice() else player.bus_name.slice();
            const palette = renderer.palette.?;
            var style: ui.layout.TextStyle = .{ .content = title, .font_size = palette.font_size + 1, .color = palette.window_fg, .weight = 600 };
            const line_height = widget.computed_height / 2;
            if (renderer.textWidth(style) <= widget.computed_width) {
                renderer.drawText(widget.computed_x, widget.computed_y, widget.computed_width, line_height, style);
                return;
            }
            // Binary search the bounded metadata buffer, measuring shaped prefixes.
            var low: usize = 0;
            var high: usize = title.len;
            while (low < high) {
                const mid = low + (high - low + 1) / 2;
                style.content = title[0..titleBoundary(title, mid)];
                if (renderer.textWidth(style) <= widget.computed_width) low = mid else high = mid - 1;
            }
            var split = titleBoundary(title, low);
            if (split == 0) {
                style.content = title;
                renderer.drawText(widget.computed_x, widget.computed_y, widget.computed_width, line_height, style);
                return;
            }
            if (std.mem.lastIndexOfScalar(u8, title[0..split], ' ')) |space| {
                if (space > split / 2) split = space;
            }
            style.content = title[0..split];
            renderer.drawText(widget.computed_x, widget.computed_y, widget.computed_width, line_height, style);
            style.content = std.mem.trimStart(u8, title[split..], " ");
            renderer.drawText(widget.computed_x, widget.computed_y + line_height, widget.computed_width, line_height, style);
        }

        pub fn paintMediaTime(owner: ?*anyopaque, widget: *const Widget, renderer: *ui.paint.Renderer) void {
            const popup = fromOwner(owner);
            const display = Hooks.tree(popup).media_time[0..Hooks.tree(popup).media_time_len];
            const split = std.mem.indexOf(u8, display, " / ") orelse return;
            const palette = renderer.palette.?;
            var style: ui.layout.TextStyle = .{ .content = "", .font_size = palette.font_size, .color = palette.window_fg, .weight = 400 };
            var digit_width: f32 = 0;
            for ("0123456789", 0..) |_, index| {
                style.content = "0123456789"[index..][0..1];
                digit_width = @max(digit_width, renderer.textWidth(style));
            }
            style.content = ":";
            const colon_width = renderer.textWidth(style);
            const left = display[0..split];
            const right = display[split + 3 ..];
            const start = widget.computed_x;
            const edge = start + widget.computed_width;
            if (std.mem.eql(u8, left, "—")) {
                style.content = left;
                renderer.drawText(start, widget.computed_y, renderer.textWidth(style) + 2, widget.computed_height, style);
            } else {
                paintTimeDigits(renderer, widget, style, left, start, digit_width, colon_width);
            }
            if (right.len > 0 and right[0] >= '0' and right[0] <= '9') {
                var right_width: f32 = 0;
                for (right) |ch| right_width += if (ch == ':') colon_width else digit_width;
                paintTimeDigits(renderer, widget, style, right, edge - right_width, digit_width, colon_width);
            } else {
                style.content = right;
                const text_width = @min(widget.computed_width / 2, renderer.textWidth(style) + 2);
                renderer.drawText(edge - text_width, widget.computed_y, text_width, widget.computed_height, style);
            }
        }

        fn paintTimeDigits(renderer: *ui.paint.Renderer, widget: *const Widget, base: ui.layout.TextStyle, digits: []const u8, start: f32, digit_width: f32, colon_width: f32) void {
            var x = start;
            var style = base;
            for (digits, 0..) |ch, index| {
                style.content = digits[index..][0..1];
                const cell = if (ch == ':') colon_width else digit_width;
                const inset = @max(0, (cell - renderer.textWidth(style)) / 2);
                renderer.drawText(x + inset, widget.computed_y, cell - inset + 2, widget.computed_height, style);
                x += cell;
            }
        }

        pub fn paintMediaProgress(owner: ?*anyopaque, widget: *const Widget, renderer: *ui.paint.Renderer) void {
            const popup = fromOwner(owner);
            const player = if (popup.media_view.player) |*value| value else return;
            if (player.duration_us == null or player.duration_us.? <= 0 or player.position_us == null) return;
            const palette = renderer.palette.?;
            const h: f32 = 4;
            const y = widget.computed_y + (widget.computed_height - h) / 2;
            renderer.fillRect(widget.computed_x, y, widget.computed_width, h, .{ .color = palette.slider_track, .radius = 2 });
            const filled = widget.computed_width * Hooks.tree(popup).media_progress;
            if (filled > 0) renderer.fillRect(widget.computed_x, y, filled, h, .{ .color = palette.accent, .radius = 2 });
        }

        pub fn mediaPlayerChanged(owner: ?*anyopaque, _: usize, index: usize) void {
            const popup = fromOwner(owner);
            if (index >= popup.media_choice_count) return;
            const client = Hooks.client(popup) orelse return;
            client.selectPlayer(popup.media_choices[index].token) catch |err| {
                std.log.scoped(.volume_popup).debug("media selection rejected: {}", .{err});
            };
            popup.media_revision = null;
            Hooks.requestPaint(popup);
        }

        pub fn submitSeek(popup: *Popup, target: *const media_presentation.SeekTarget, fraction: f32) void {
            // A gesture changes the widget locally, not the authoritative position.
            // Reconcile even when submission fails or the backend revision is unchanged.
            popup.media_progress_refresh = true;
            const player = if (popup.media_view.player) |*value| value else return;
            _ = target.position(player, fraction) orelse return;
            const client = Hooks.client(popup) orelse return;
            const live = client.playerRegistry();
            const index = live.index(player.bus_name.slice()) orelse return;
            const current = media_presentation.Player.fromEntry(&live.entries[index]);
            const position = target.position(&current, fraction) orelse return;
            client.command(target.token, .{ .set_position = .{ .track = target.track.slice(), .position = position } }, null, mediaCompleted) catch |err| {
                std.log.scoped(.volume_popup).debug("media seek not submitted: {}", .{err});
            };
        }

        pub fn mediaSeekChanged(owner: ?*anyopaque, _: usize, fraction: f32) void {
            const popup = fromOwner(owner);
            if (popup.pointer_down) {
                if (popup.seek_target != null) popup.seek_fraction = fraction;
                return;
            }
            popup.media_progress_refresh = true;
            const player = if (popup.media_view.player) |*value| value else return;
            const target = media_presentation.SeekTarget.capture(player) orelse return;
            submitSeek(popup, &target, fraction);
            Hooks.tree(popup).syncMedia(popup);
        }

        fn mediaTransport(owner: ?*anyopaque, action: @import("media").Action) void {
            const popup = fromOwner(owner);
            const player = if (popup.media_view.player) |*presented| presented else return;
            if (!player.eligible(action)) return;
            const client = Hooks.client(popup) orelse return;
            // Explicit owner token: never redirect a stale popup action to a new
            // player. Completion intentionally owns no popup pointer.
            client.command(player.token, .{ .playback = action }, null, mediaCompleted) catch |err| {
                std.log.scoped(.volume_popup).debug("media command not submitted: {}", .{err});
            };
        }

        fn mediaCompleted(_: ?*anyopaque, result: @import("media").Client.CommandResult) void {
            // A successful D-Bus reply is not playback state; await registry changes.
            if (result != .accepted) std.log.scoped(.volume_popup).debug("media command completion: {}", .{result});
        }

        pub fn mediaPrevious(owner: ?*anyopaque, _: usize) void {
            mediaTransport(owner, .previous);
        }

        pub fn mediaPlayPause(owner: ?*anyopaque, _: usize) void {
            const popup = fromOwner(owner);
            const player = if (popup.media_view.player) |*presented| presented else return;
            mediaTransport(owner, if (player.playback == .playing) .pause else .play);
        }

        pub fn mediaNext(owner: ?*anyopaque, _: usize) void {
            mediaTransport(owner, .next);
        }
    };
}
