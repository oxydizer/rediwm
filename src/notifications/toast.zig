//! A single interactive notification toast card.
//! Rendered using the ui/ widget engine into a PanelBuffer scene node.
const i18n = @import("i18n");
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("../node.zig");

const anim = @import("ui").anim;
const panel_buffer = @import("../panel_buffer.zig");
const panel_paint = @import("../panel_paint.zig");
const panel_present = @import("../panel_present.zig");
const scene_data = @import("../scene_data.zig");
const ui = @import("ui");
const theme = @import("ui").theme;
const glass = @import("../glass.zig");
const icon_service_mod = @import("../icon_service.zig");
const image_mod = @import("image.zig");

const PanelBuffer = panel_buffer.PanelBuffer;
const Anim = anim.Anim;
const Widget = ui.layout.Widget;

const typography = @import("typography.zig");
const action_layout = @import("card_actions.zig");
const body_size = typography.body_size;
const max_body_lines = typography.toast_body_lines;

pub const ActionPair = struct {
    key: []const u8,
    label: []const u8,
};

pub const Content = struct {
    app_name: []const u8,
    app_icon: []const u8,
    summary: []const u8,
    body: []const u8,
    actions: []const ActionPair,
    image: ?image_mod.DecodedImage = null,

    fn copy(self: Content, allocator: std.mem.Allocator) !Content {
        const actions = try allocator.alloc(ActionPair, self.actions.len);
        for (self.actions, actions) |act, *owned| {
            owned.* = .{
                .key = try allocator.dupe(u8, act.key),
                .label = try allocator.dupe(u8, act.label),
            };
        }
        return .{
            .app_name = try allocator.dupe(u8, self.app_name),
            .app_icon = try allocator.dupe(u8, self.app_icon),
            .summary = try allocator.dupe(u8, self.summary),
            .body = try allocator.dupe(u8, self.body),
            .actions = actions,
            .image = self.image,
        };
    }
};

const countdown_mod = @import("countdown.zig");

const Tree = struct {
    arena: std.heap.ArenaAllocator,
    root: Widget,
    age: *Widget,
    icon: *Widget,
    close: *Widget,
    default: ?*Widget = null,
};

pub const Toast = struct {
    arena: std.heap.ArenaAllocator,
    tree_arena: std.heap.ArenaAllocator,
    id: u32,
    content: Content,
    urgency: u8, // 0 = low, 1 = normal, 2 = critical
    resident: bool,
    transient: bool,
    expire_timeout_ms: i32,
    created_at_ms: i64,
    expire_at_ms: ?i64,
    paused: bool = false,
    hovered: bool = false,
    hover_pause_ms: ?i64 = null,

    icon_entry: ?icon_service_mod.Entry = null,
    icon_pending: bool = false,

    buffer_node: *sn.Buffer,
    glass_effect: ?*glass.Effect = null,
    node_data: scene_data.SceneData = undefined,
    panel_box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },

    slide: Anim = .{},
    flip: Anim = .{},
    target_x: f32 = 0,
    target_y: f32 = 0,
    width: f32 = 480,
    age_buffer: [96]u8 = undefined,
    age_minute: i64 = -1,
    age_widget: ?*Widget = null,
    icon_widget: *Widget = undefined,
    close_widget: ?*Widget = null,
    default_widget: ?*Widget = null,
    countdown_painted: bool = false,
    countdown_painted_ms: i64 = 0,
    height: f32 = 0,

    closing: bool = false,
    close_signal_sent: bool = false,
    close_reason: u32 = 1, // 1 = expired, 2 = dismissed by user, 3 = closed by call
    dirty: bool = true,
    button_clicked: bool = false,
    activation_press_revision: ?u64 = null,

    background: panel_paint.Background = .{},
    root: Widget = undefined,
    manager_ptr: ?*anyopaque = null,

    const slide_distance: f32 = 30;

    pub fn create(
        allocator: std.mem.Allocator,
        parent_tree: *sn.Tree,
        manager_ptr: *anyopaque,
        id: u32,
        content: Content,
        urgency: u8,
        resident: bool,
        transient: bool,
        expire_timeout_ms: i32,
        now_ms: i64,
    ) !*Toast {
        const toast = try allocator.create(Toast);
        errdefer allocator.destroy(toast);

        const node = try parent_tree.createSceneBuffer(null);
        errdefer node.node.destroy();
        node.setFilterMode(.bilinear);

        toast.* = .{
            .arena = .init(allocator),
            .tree_arena = .init(allocator),
            .id = id,
            .content = undefined,
            .urgency = urgency,
            .resident = resident,
            .transient = transient,
            .expire_timeout_ms = expire_timeout_ms,
            .created_at_ms = now_ms,
            .expire_at_ms = @import("policy.zig").actionExpiry(urgency, expire_timeout_ms, transient, content.actions, now_ms),
            .buffer_node = node,
            .manager_ptr = manager_ptr,
        };

        errdefer toast.arena.deinit();
        toast.content = try content.copy(toast.arena.allocator());

        toast.node_data = .{ .role = .{ .toast = toast } };
        scene_data.SceneData.attach(&toast.node_data, &node.node);

        toast.slide = .initCurve(0, 1, now_ms, anim.curveFor(.toast_slide));

        try toast.buildTree(toast.width);
        return toast;
    }

    pub fn deinit(toast: *Toast, allocator: std.mem.Allocator) void {
        if (ui.input.current.tree == &toast.root) ui.input.reset();
        toast.background.deinit(allocator);
        toast.buffer_node.node.destroy();
        toast.tree_arena.deinit();
        if (toast.content.image) |*img| img.deinit(allocator);
        toast.arena.deinit();
        allocator.destroy(toast);
    }

    pub fn updateContent(
        toast: *Toast,
        content: Content,
        urgency: u8,
        resident: bool,
        transient: bool,
        expire_timeout_ms: i32,
        now_ms: i64,
    ) !void {
        var arena: std.heap.ArenaAllocator = .init(toast.arena.child_allocator);
        errdefer arena.deinit();
        const owned = try content.copy(arena.allocator());
        const tree = try toast.prepareTree(owned, null, urgency, toast.width);

        toast.installTree(tree, toast.width);
        if (toast.content.image) |*previous| previous.deinit(toast.arena.child_allocator);
        toast.arena.deinit();
        toast.arena = arena;
        toast.content = owned;
        toast.icon_entry = null;
        toast.icon_pending = false;
        toast.urgency = urgency;
        toast.resident = resident;
        toast.transient = transient;
        toast.expire_timeout_ms = expire_timeout_ms;
        toast.created_at_ms = now_ms;
        toast.expire_at_ms = @import("policy.zig").actionExpiry(urgency, expire_timeout_ms, transient, content.actions, now_ms);
        toast.hover_pause_ms = if (toast.paused) now_ms else null;
    }

    pub const expiry = @import("policy.zig").expiry;

    pub fn setIcon(toast: *Toast, icon: ?icon_service_mod.Entry) void {
        toast.icon_entry = icon;
        const image = &toast.icon_widget.kind.image;
        image.pixels = if (icon) |entry| entry.pixels else null;
        image.width = if (icon) |entry| entry.size else 0;
        image.height = image.width;
        toast.icon_widget.markPaintDirty();
        toast.dirty = true;
    }

    pub fn buildTree(toast: *Toast, width: f32) !void {
        const tree = try toast.prepareTree(toast.content, toast.icon_entry, toast.urgency, width);
        toast.installTree(tree, width);
    }

    fn installTree(toast: *Toast, next: Tree, width: f32) void {
        if (ui.input.current.tree == &toast.root) ui.input.reset();
        toast.tree_arena.deinit();
        toast.tree_arena = next.arena;
        toast.root = next.root;
        toast.root.linkParents();
        toast.width = width;
        toast.age_widget = next.age;
        toast.age_minute = -1;
        toast.icon_widget = next.icon;
        toast.close_widget = next.close;
        toast.default_widget = next.default;
        toast.dirty = true;
    }

    fn prepareTree(toast: *Toast, data: Content, icon: ?icon_service_mod.Entry, urgency: u8, width: f32) !Tree {
        var arena: std.heap.ArenaAllocator = .init(toast.arena.child_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const tokens = theme.global;

        // A generous icon tile beside the text, like the other charcoal shell panels.
        const tile_children = try a.alloc(Widget, 1);
        tile_children[0] = .{
            .kind = .{ .image = .{
                .pixels = if (data.image) |img| img.pixels else if (icon) |entry| entry.pixels else null,
                .width = if (data.image) |img| img.width else if (icon) |entry| entry.size else 0,
                .height = if (data.image) |img| img.height else if (icon) |entry| entry.size else 0,
                .radius = 6,
                .fallback_icon = .notification,
            } },
            .width = .{ .fixed = 40 },
            .height = .{ .fixed = 40 },
        };
        const plan = action_layout.Plan.init(data.actions, data.actions.len);
        // Preserve readable content at the pre-existing tiny-output fallback.
        const rail = plan.default_index != null and width >= 220;
        const header = try a.alloc(Widget, if (rail) 2 else 3);
        header[0] = .{
            .kind = .{ .text = .{
                .content = if (data.summary.len > 0) data.summary else if (data.app_name.len > 0) data.app_name else i18n.tr("Notification"),
                .font_size = typography.title_size,
                .weight = 600,
                .color = tokens.notification_fg orelse tokens.window_fg,
            } },
            .width = .{ .flex = 1 },
        };
        header[1] = .{
            .kind = .{ .text = .{ .content = i18n.tr("now"), .font_size = typography.metadata_size, .color = tokens.notification_dim orelse tokens.window_dim } },
            .width = .{ .fixed = ageWidth() },
        };
        const close: Widget = .{
            .kind = .{ .button = .{
                .variant = if (rail) .ghost else .chrome,
                .icon = .close,
                .icon_scale = if (rail) action_layout.glyph_scale else 0.5,
                .owner = toast,
                .id = 999999,
                .on_click = handleCloseClick,
            } },
            .automation_id = "close",
            .width = .{ .fixed = if (rail) action_layout.visual_side else 24 },
            .height = .{ .fixed = if (rail) action_layout.visual_side else 24 },
        };
        if (!rail) header[2] = close;
        const lines = try bodyLines(a, data.body, @max(1, width - 104 - (if (rail) action_layout.visual_side + 16 else 0)));
        const action_count = plan.named_count;
        const content = try a.alloc(Widget, 1 + lines.len + @as(usize, if (action_count > 0) 1 else 0));
        content[0] = .{
            .kind = .container,
            .direction = .row,
            .gap = 6,
            .@"align" = .center,
            .width = .{ .percent = 1 },
            .children = header,
        };
        for (lines, 0..) |line, i| {
            content[i + 1] = .{
                .kind = .{ .text = .{ .content = line, .font_size = body_size, .color = tokens.notification_dim orelse tokens.window_dim } },
                .width = .{ .percent = 1 },
            };
        }
        if (action_count > 0) {
            const buttons = try a.alloc(Widget, action_count);
            var j: usize = 0;
            for (data.actions, 0..) |act, i| {
                if (std.mem.eql(u8, act.key, "default")) continue;
                buttons[j] = .{
                    .kind = .{ .button = .{ .label = act.label, .owner = toast, .id = i, .on_click = handleActionClick } },
                    .width = .{ .flex = 1 },
                };
                j += 1;
            }
            content[content.len - 1] = .{
                .kind = .container,
                .direction = .row,
                .gap = 8,
                .width = .{ .percent = 1 },
                .children = buttons,
            };
        }
        const root_children = try a.alloc(Widget, if (rail) 3 else 2);
        root_children[0] = .{
            .kind = .{ .rect = .{ .color = tokens.notification_icon_bg orelse tokens.surface, .radius = 10 } },
            .padding = ui.layout.Edges.all(8),
            .width = .{ .fixed = 56 },
            .height = .{ .fixed = 56 },
            .children = tile_children,
        };
        root_children[1] = .{
            .kind = .container,
            .direction = .column,
            .gap = 5,
            .width = .{ .flex = 1 },
            .children = content,
        };

        var close_widget: ?*Widget = if (rail) null else &header[2];
        var default_widget: ?*Widget = null;
        if (rail) {
            const widgets = try a.alloc(Widget, 2);
            widgets[0] = close;
            const index = plan.default_index.?;
            widgets[1] = .{
                .kind = .{ .button = .{
                    .variant = .ghost,
                    .size = .sm,
                    .label = @import("center_view.zig").defaultActionLabel(data.actions[index].label),
                    .icon = .open,
                    .icon_color = tokens.accent,
                    .icon_scale = action_layout.glyph_scale,
                    .owner = toast,
                    .id = index,
                    .on_click = handleActionClick,
                } },
                .automation_id = "default-action",
                .width = .{ .fixed = action_layout.visual_side },
                .height = .{ .fixed = action_layout.visual_side },
            };
            root_children[2] = .{
                .kind = .container,
                .direction = .column,
                .gap = action_layout.inset,
                .width = .{ .fixed = action_layout.visual_side },
                .children = widgets,
            };
            close_widget = &widgets[0];
            default_widget = &widgets[1];
        }

        const border_col = if (urgency == 2)
            [4]f32{ 0.95, 0.25, 0.25, 0.95 } // Urgent red
        else
            tokens.notification_border orelse tokens.border;

        const root: Widget = .{
            .kind = .{ .rect = .{
                .color = tokens.notification_bg orelse tokens.window_bg,
                .radius = tokens.notification_radius,
                .border_width = if (urgency == 2) 2 else 1,
                .border_color = border_col,
            } },
            .direction = .row,
            .padding = ui.layout.Edges.all(16),
            .@"align" = if (rail) .start else .center,
            .gap = 16,
            .width = .{ .fixed = width },
            .children = root_children,
        };
        return .{ .arena = arena, .root = root, .age = &header[1], .icon = &tile_children[0], .close = close_widget.?, .default = default_widget };
    }

    /// Room for the longest age, so a passing minute does not move the header.
    fn ageWidth() f32 {
        var width: f32 = 52;
        for ([_][]const u8{ i18n.tr("now"), i18n.tr("{count}m ago"), i18n.tr("{count}h ago") }) |format| {
            var buffer: [64]u8 = undefined;
            const text = i18n.fmt(&buffer, format, .{ .count = @as(i64, 59) }) catch continue;
            width = @max(width, @ceil(ui.measure.textNatural(text, .sans, 400, typography.metadata_size).w));
        }
        return width;
    }

    pub fn updateAge(toast: *Toast, now_ms: i64) void {
        const minute = @max(0, @divTrunc(now_ms - toast.created_at_ms, 60000));
        if (minute == toast.age_minute) return;
        const widget = toast.age_widget orelse return;
        widget.kind.text.content = if (minute == 0) i18n.tr("now") else i18n.fmt(&toast.age_buffer, if (minute < 60) i18n.tr("{count}m ago") else i18n.tr("{count}h ago"), .{
            .count = if (minute < 60) minute else @divTrunc(minute, 60),
        }) catch i18n.tr("earlier");
        toast.age_minute = minute;
        widget.markPaintDirty();
        toast.dirty = true;
    }

    pub fn relayout(toast: *Toast, width: f32) void {
        toast.width = width;
        toast.root.width = .{ .fixed = width };
        ui.measure.measure(&toast.root, width, 2000);
        ui.arrange.arrange(&toast.root, 0, 0, width, toast.root.computed_height);
        toast.height = toast.root.computed_height;
    }

    pub fn renderX(toast: Toast, now_ms: i64) f32 {
        const progress = toast.slide.value(now_ms);
        return toast.target_x + (1 - progress) * slide_distance;
    }

    pub fn renderY(toast: Toast, now_ms: i64) f32 {
        return toast.target_y + toast.flip.value(now_ms);
    }

    pub fn opacity(toast: Toast, now_ms: i64) f32 {
        return std.math.clamp(toast.slide.value(now_ms), 0, 1);
    }

    pub fn countdown(toast: *const Toast, now_ms: i64) ?countdown_mod.Sample {
        if (toast.closing) return null;
        return countdown_mod.sample(toast.expire_at_ms, @import("policy.zig").expiryDuration(toast.expire_timeout_ms), now_ms, if (toast.paused) (toast.hover_pause_ms orelse now_ms) else null);
    }

    pub fn updateCountdown(toast: *Toast, now_ms: i64) bool {
        const current = toast.countdown(now_ms);
        const eligible = countdown_mod.enabled() and current != null;
        const running = eligible and current.?.running;
        if (eligible != toast.countdown_painted or (running and countdown_mod.due(now_ms, toast.countdown_painted_ms))) toast.dirty = true;
        return running;
    }

    pub fn paintContent(toast: *Toast, scale: f32, allocator: std.mem.Allocator, now_ms: i64) void {
        const pw: i32 = @intFromFloat(@round(toast.width));
        const ph: i32 = @intFromFloat(@round(toast.height));
        if (pw <= 0 or ph <= 0) return;

        const buf = PanelBuffer.createUninitialized(pw, ph, scale) catch return;
        var renderer = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
        var palette = theme.global;
        palette.fg = palette.notification_fg orelse palette.fg;
        palette.dim = palette.notification_dim orelse palette.dim;
        palette.window_fg = palette.notification_fg orelse palette.window_fg;
        palette.window_dim = palette.notification_dim orelse palette.window_dim;
        renderer.palette = palette;
        toast.background.paint(allocator, &toast.root, &renderer);
        toast.countdown_painted = false;
        toast.countdown_painted_ms = now_ms;
        if (toast.close_widget) |box| if (toast.countdown(now_ms)) |current| {
            toast.countdown_painted = countdown_mod.paint(&renderer, .{ .x = box.computed_x, .y = box.computed_y, .w = box.computed_width, .h = box.computed_height }, current);
        };

        if (toast.default_widget) |widget| {
            const focused = ui.input.current.focused == widget;
            if (focused or widget.kind.button.state == .hover) {
                @import("center_view.zig").paintActionHint(&renderer, .{ .x = 0, .y = 0, .w = toast.width, .h = toast.height }, .{
                    .box = .{ .x = widget.computed_x, .y = widget.computed_y, .w = widget.computed_width, .h = widget.computed_height },
                    .label = widget.kind.button.label,
                });
            }
        }

        toast.buffer_node.setBuffer(&buf.base);
        toast.buffer_node.setDestSize(pw, ph);
        buf.base.drop();
        toast.dirty = false;
    }

    pub fn configureGlass(toast: *Toast, engine: ?*glass.Engine, alpha: f32) void {
        if (!theme.global.notification_blur) {
            glass.Effect.detach(toast.glass_effect);
            toast.glass_effect = null;
            return;
        }
        if (toast.glass_effect == null) toast.glass_effect = glass.Engine.attach(engine, toast.buffer_node, &toast.buffer_node.node, .panel);
        glass.Effect.configure(toast.glass_effect, theme.global.notification_radius, alpha);
    }

    pub fn beginClose(toast: *Toast, now_ms: i64, reason: u32) void {
        if (toast.closing) return;
        toast.closing = true;
        toast.close_reason = reason;
        toast.slide.retargetTo(now_ms, 0, anim.curveFor(.toast_slide));
    }

    pub fn finishedClosing(toast: Toast, now_ms: i64) bool {
        return toast.closing and toast.slide.settled(now_ms);
    }

    pub fn setHovered(toast: *Toast, hovered: bool, now_ms: i64) void {
        if (toast.hovered == hovered) return;
        toast.hovered = hovered;
        if (toast.manager_ptr) |owner| {
            const mgr: *@import("manager.zig").Manager = @ptrCast(@alignCast(owner));
            mgr.previewHoverChanged(toast.id, hovered, now_ms);
        }
        if (toast.expire_at_ms != null) toast.dirty = true;
        if (hovered) {
            toast.paused = true;
            toast.hover_pause_ms = now_ms;
        } else {
            toast.paused = false;
            toast.hover_pause_ms = null;
            // Reset expire timeout when unhovering
            if (toast.expire_timeout_ms > 0 and toast.urgency != 2) {
                toast.expire_at_ms = now_ms + toast.expire_timeout_ms;
            }
        }
    }

    pub fn pointerMotion(toast: *Toast, sx: f64, sy: f64) void {
        ui.input.pointerMotion(&toast.root, @floatCast(sx), @floatCast(sy));
        toast.dirty = true;
    }

    /// The pointer left the toast: clear its hover and glow samples. The
    /// retained buffer otherwise keeps the last painted glow until the
    /// next age update repaints it.
    pub fn pointerLeave(toast: *Toast) void {
        toast.activation_press_revision = null;
        const revision = ui.layout.paint_revision;
        ui.input.pointerLeave(&toast.root);
        if (revision != ui.layout.paint_revision) toast.dirty = true;
    }

    pub fn pointerButtonDown(toast: *Toast, sx: f64, sy: f64, trusted: bool) void {
        const mgr: ?*@import("manager.zig").Manager = @ptrCast(@alignCast(toast.manager_ptr));
        toast.activation_press_revision = if (trusted and mgr != null) mgr.?.history_revision else null;
        toast.button_clicked = false;
        ui.input.pointerButtonDown(&toast.root, @floatCast(sx), @floatCast(sy));
        toast.dirty = true;
    }

    pub fn pointerButtonUp(toast: *Toast, sx: f64, sy: f64, trusted: bool) void {
        const mgr: ?*@import("manager.zig").Manager = @ptrCast(@alignCast(toast.manager_ptr));
        if (mgr) |m| m.activation_click = trusted and toast.activation_press_revision != null and toast.activation_press_revision.? == m.history_revision;
        toast.activation_press_revision = null;
        defer if (mgr) |m| {
            m.activation_click = false;
        };
        toast.button_clicked = false;
        ui.input.pointerButtonUp(&toast.root, @floatCast(sx), @floatCast(sy));
        toast.dirty = true;

        if (!toast.button_clicked) {
            // Click was on notification body outside action buttons
            if (toast.findAction("default")) |def_key| {
                toast.dispatchAction(def_key);
            } else {
                // Clicking body dismisses notification
                toast.dispatchClose(2);
            }
        }
    }

    fn findAction(toast: Toast, key: []const u8) ?[]const u8 {
        for (toast.content.actions) |act| {
            if (std.mem.eql(u8, act.key, key)) return act.key;
        }
        return null;
    }

    fn dispatchAction(toast: *Toast, key: []const u8) void {
        const mgr_opaque = toast.manager_ptr orelse return;
        const Manager = @import("manager.zig").Manager;
        const mgr: *Manager = @ptrCast(@alignCast(mgr_opaque));
        mgr.invokeAction(toast.id, key);
    }

    fn dispatchClose(toast: *Toast, reason: u32) void {
        const mgr_opaque = toast.manager_ptr orelse return;
        const Manager = @import("manager.zig").Manager;
        const mgr: *Manager = @ptrCast(@alignCast(mgr_opaque));
        mgr.closeNotification(toast.id, reason);
    }
};

fn handleCloseClick(owner: ?*anyopaque, _: usize) void {
    const toast: *Toast = @ptrCast(@alignCast(owner orelse return));
    toast.button_clicked = true;
    toast.dispatchClose(2); // 2 = dismissed by user
}

fn handleActionClick(owner: ?*anyopaque, action_idx: usize) void {
    const toast: *Toast = @ptrCast(@alignCast(owner orelse return));
    toast.button_clicked = true;
    if (action_idx < toast.content.actions.len) {
        toast.dispatchAction(toast.content.actions[action_idx].key);
    }
}

/// The body's lines, at most `max_body_lines`; the last ends in an ellipsis
/// when there is more text. Slices of `text` except for that one.
fn bodyLines(allocator: std.mem.Allocator, text: []const u8, width: f32) ![][]const u8 {
    var wrapped = ui.measure.TextLines.init(.{ .content = text, .font_size = body_size, .color = theme.global.window_dim }, width, 1);
    var list: std.ArrayList([]const u8) = .empty;
    while (list.items.len < max_body_lines) {
        const line = wrapped.next() orelse break;
        const cut = list.items.len + 1 == max_body_lines and std.mem.trim(u8, wrapped.remaining, " \n").len > 0;
        try list.append(allocator, if (cut) try std.mem.concat(allocator, u8, &.{ line, typography.ellipsis }) else line);
    }
    return list.toOwnedSlice(allocator);
}

test "a toast body wraps with and without spaces and marks what it cuts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const english = try bodyLines(arena.allocator(), "This is a notification with a fairly long body text that wraps.", 200);
    try std.testing.expect(english.len >= 2);
    for (english) |line| try std.testing.expect(!std.mem.endsWith(u8, line, "…"));

    const chinese = "系统更新已下载完成，将在下次重新启动计算机时安装。请在安装之前保存所有打开的文件。";
    const lines = try bodyLines(arena.allocator(), chinese ++ chinese ++ chinese ++ chinese ++ chinese ++ chinese, 200);
    try std.testing.expectEqual(max_body_lines, lines.len);
    try std.testing.expect(std.mem.endsWith(u8, lines[max_body_lines - 1], "…"));
    try std.testing.expectEqualStrings(chinese, (try bodyLines(arena.allocator(), chinese, 10_000))[0]);
}

test "Classic notification age width measures the same readable metadata size as paint" {
    for ([_][]const u8{ i18n.tr("now"), i18n.tr("{count}m ago"), i18n.tr("{count}h ago") }) |format| {
        var buffer: [64]u8 = undefined;
        const label = try i18n.fmt(&buffer, format, .{ .count = @as(i64, 59) });
        try std.testing.expect(Toast.ageWidth() >= @ceil(ui.measure.textNatural(label, .sans, 400, typography.metadata_size).w));
    }
}

test "classic countdown freezes on hover and uses the actual unhover deadline policy" {
    var toast: Toast = undefined;
    toast.closing = false;
    toast.hovered = false;
    toast.paused = false;
    toast.hover_pause_ms = null;
    toast.dirty = false;
    toast.urgency = 1;
    toast.expire_timeout_ms = 4000;
    toast.expire_at_ms = 5000;
    try std.testing.expectEqual(@as(f64, 0.5), toast.countdown(3000).?.fraction);
    toast.setHovered(true, 3000);
    const frozen = toast.countdown(9000).?;
    try std.testing.expectEqual(@as(f64, 0.5), frozen.fraction);
    try std.testing.expect(!frozen.running);
    toast.setHovered(false, 9000);
    try std.testing.expectEqual(@as(?i64, 13000), toast.expire_at_ms);
    try std.testing.expectEqual(@as(f64, 1), toast.countdown(9000).?.fraction);
    // A default finite timeout is not reset on unhover, matching the
    // pre-existing lifetime policy rather than inventing a new deadline.
    toast.expire_timeout_ms = -1;
    toast.expire_at_ms = 14000;
    toast.setHovered(true, 11000);
    try std.testing.expectApproxEqAbs(@as(f64, 0.6), toast.countdown(15000).?.fraction, 0.0001);
    toast.setHovered(false, 15000);
    try std.testing.expectEqual(@as(?i64, 14000), toast.expire_at_ms);
    try std.testing.expect(toast.countdown(15000) == null);
    toast.expire_at_ms = null;
    try std.testing.expect(toast.countdown(15000) == null);
}

test "Classic toast builds a compact default control under X without consuming a named row" {
    const t = std.testing;
    var toast: Toast = undefined;
    toast.arena = .init(t.allocator);
    defer toast.arena.deinit();
    const actions = [_]ActionPair{
        .{ .key = "archive", .label = "Archive" },
        .{ .key = "default", .label = "Activate" },
        .{ .key = "reply", .label = "Reply" },
    };
    const data: Content = .{
        .app_name = "Browser",
        .app_icon = "",
        .summary = "Synthetic notification",
        .body = "A notification body that occupies its own text column.",
        .actions = &actions,
    };
    var tree = try toast.prepareTree(data, null, 1, 480);
    defer tree.arena.deinit();
    tree.root.linkParents();
    ui.measure.measure(&tree.root, 480, 2000);
    ui.arrange.arrange(&tree.root, 0, 0, 480, tree.root.computed_height);
    const open = tree.default orelse return error.MissingDefaultAction;
    try t.expectEqual(@as(?ui.layout.IconId, .open), open.kind.button.icon);
    try t.expectEqualStrings("Activate", open.kind.button.label);
    try t.expectEqual(@as(usize, 1), open.kind.button.id);
    try t.expectEqual(tree.close.computed_x, open.computed_x);
    try t.expectEqual(tree.close.computed_y + tree.close.computed_height + action_layout.inset, open.computed_y);
    try t.expectEqual(action_layout.visual_side, open.computed_width);
    try t.expectEqual(action_layout.visual_side, open.computed_height);
    try t.expect(ui.input.hitTest(&tree.root, open.computed_x + open.computed_width / 2, open.computed_y + open.computed_height / 2) == open);
    try t.expect(ui.input.hitTest(&tree.root, tree.close.computed_x + tree.close.computed_width / 2, tree.close.computed_y + tree.close.computed_height / 2) == tree.close);
    const text_column = &tree.root.children[1];
    const named = text_column.children[text_column.children.len - 1].children;
    try t.expectEqual(@as(usize, 2), named.len);
    try t.expectEqual(@as(usize, 0), named[0].kind.button.id);
    try t.expectEqual(@as(usize, 2), named[1].kind.button.id);
    try t.expectEqual(named[0].computed_y, named[1].computed_y);
    try t.expect(text_column.computed_x + text_column.computed_width < open.computed_x);
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        const w = ui.text.devicePixels(480, scale);
        const h = ui.text.devicePixels(@intFromFloat(@ceil(tree.root.computed_height)), scale);
        const pixels = try t.allocator.alloc(u32, @intCast(w * h));
        defer t.allocator.free(pixels);
        @memset(pixels, 0);
        var renderer = ui.paint.Renderer.init(pixels, w, h, scale);
        renderer.palette = theme.global;
        ui.paint.paintTree(&tree.root, &renderer);
        const x: usize = @intCast(ui.text.devicePixels(@intFromFloat(open.computed_x + open.computed_width / 2), scale));
        const y: usize = @intCast(ui.text.devicePixels(@intFromFloat(open.computed_y + open.computed_height / 2), scale));
        try t.expect(pixels[y * @as(usize, @intCast(w)) + x] != 0);
    }
}
