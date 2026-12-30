//! A single interactive notification toast card.
//! Rendered using the ui/ widget engine into a PanelBuffer scene node.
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

const PanelBuffer = panel_buffer.PanelBuffer;
const Anim = anim.Anim;
const Widget = ui.layout.Widget;

const content_model = @import("content.zig");
const toast_view = @import("toast_view.zig");
const action_layout = @import("card_actions.zig");
pub const ActionPair = content_model.ActionPair;
pub const Content = content_model.Content;
const Tree = toast_view.Tree;
const countdown_mod = @import("countdown.zig");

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
        return toast_view.build(toast.arena.child_allocator, data, icon, urgency, width, toast, .{ .close = handleCloseClick, .action = handleActionClick });
    }

    pub fn updateAge(toast: *Toast, now_ms: i64) void {
        const minute = toast_view.ageMinute(now_ms, toast.created_at_ms);
        if (minute == toast.age_minute) return;
        const widget = toast.age_widget orelse return;
        widget.kind.text.content = toast_view.ageLabel(&toast.age_buffer, minute);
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
        renderer.palette = toast_view.palette();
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
        return toast.content.findAction(key);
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

test "classic countdown freezes on hover and uses the actual unhover deadline policy" {
    var toast: Toast = undefined;
    toast.manager_ptr = null;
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
