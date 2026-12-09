//! Dialog footer actions: semantic order, geometry and keyboard targets.
//! A host declares its actions once, by its own id type and a role; `layout`
//! places them for the user's order and every consumer (painting, hit testing,
//! hover, focus, damage, projection) reads the resulting slots. Nothing here
//! reads configuration or runs an action: hosts pass the order (normally
//! `preferred`) and act on the ids they get back.
const std = @import("std");

pub const Rect = @import("../paint.zig").ClipRect;

/// Where the primary action sits: `trailing` puts it last (Cancel · OK),
/// `leading` first (OK · Cancel).
pub const Order = enum { trailing, leading };

/// This process's preference. Set by the compositor's config load and reload
/// and by `app_kit.settings.ThemeUpdate.apply` in app clients, like
/// `value_format.time_format`; read by hosts when they lay a footer out.
pub var preferred: Order = .trailing;

/// What an action means, independent of how it is painted. A footer without
/// a `primary` keeps its declared order in both modes.
pub const Role = enum { primary, secondary, cancel, dismiss };

pub const max_actions = 4;

pub const Arrangement = enum {
    /// Natural widths, right-aligned; falls back to `fill` when they overflow.
    compact,
    /// Equal widths across the whole row.
    fill,
    /// One action per row, top to bottom in display order.
    stacked,
};

pub const Options = struct {
    arrangement: Arrangement = .compact,
    gap: f32 = 8,
    height: f32 = 34,
    /// Floor for a compact action's width.
    min_width: f32 = 80,
};

pub fn Footer(comptime Id: type) type {
    return struct {
        const Self = @This();

        pub const Action = struct {
            id: Id,
            role: Role,
            enabled: bool = true,
            /// Optional actions that are absent take no slot.
            visible: bool = true,
            /// Painted with the danger treatment; never changes the order.
            destructive: bool = false,
            /// Natural width in logical px (`button.naturalSize`); compact
            /// layouts floor it at `Options.min_width`.
            width: f32 = 0,
        };

        pub const Slot = struct {
            action: Action,
            /// Index in the declared actions: stable across orders, so
            /// per-button state (`button_interaction.Control`) follows it.
            declared: u8,
            rect: Rect,
        };

        /// The order actions are shown in, as indices into `actions`.
        pub const Sequence = struct {
            indices: [max_actions]u8 = undefined,
            len: u8 = 0,

            pub fn slice(self: *const Sequence) []const u8 {
                return self.indices[0..self.len];
            }
        };

        pub fn sequence(actions: []const Action, order: Order) Sequence {
            std.debug.assert(actions.len <= max_actions);
            var result: Sequence = .{};
            var primary: ?u8 = null;
            for (actions, 0..) |action, i| {
                if (action.visible and action.role == .primary and primary == null) primary = @intCast(i);
            }
            const push = struct {
                fn f(seq: *Sequence, index: u8) void {
                    seq.indices[seq.len] = index;
                    seq.len += 1;
                }
            }.f;
            if (primary == null) {
                for (actions, 0..) |action, i| if (action.visible) push(&result, @intCast(i));
                return result;
            }
            if (order == .leading) push(&result, primary.?);
            for (actions, 0..) |action, i| {
                if (action.visible and i != primary.? and (action.role == .primary or action.role == .secondary)) push(&result, @intCast(i));
            }
            for (actions, 0..) |action, i| {
                if (action.visible and (action.role == .cancel or action.role == .dismiss)) push(&result, @intCast(i));
            }
            if (order == .trailing) push(&result, primary.?);
            return result;
        }

        pub const Layout = struct {
            order: Order,
            slots: [max_actions]Slot = undefined,
            len: u8 = 0,

            pub fn displayed(self: *const Layout) []const Slot {
                return self.slots[0..self.len];
            }

            pub fn slot(self: *const Layout, id: Id) ?Slot {
                for (self.displayed()) |entry| if (entry.action.id == id) return entry;
                return null;
            }

            pub fn rect(self: *const Layout, id: Id) ?Rect {
                return if (self.slot(id)) |entry| entry.rect else null;
            }

            /// The rectangle of the action declared at `index`, if shown.
            pub fn declaredRect(self: *const Layout, index: usize) ?Rect {
                for (self.displayed()) |entry| if (entry.declared == index) return entry.rect;
                return null;
            }

            /// The enabled action under the pointer. Edges are inclusive on
            /// the leading side only, so neighbours never both claim a point.
            pub fn hit(self: *const Layout, x: f64, y: f64) ?Id {
                const entry = self.slotAt(x, y) orelse return null;
                return if (entry.action.enabled) entry.action.id else null;
            }

            /// The action under the pointer, enabled or not (cursor shape).
            pub fn slotAt(self: *const Layout, x: f64, y: f64) ?Slot {
                for (self.displayed()) |entry| {
                    const r = entry.rect;
                    if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return entry;
                }
                return null;
            }

            /// Tab traversal in displayed order, skipping disabled actions.
            /// From no focus, forward starts at the first and backward at the last.
            pub fn next(self: *const Layout, focus: ?Id, backward: bool) ?Id {
                const n = self.len;
                if (n == 0) return null;
                var start: usize = if (backward) 0 else n - 1;
                if (focus) |current| {
                    for (self.displayed(), 0..) |entry, i| if (entry.action.id == current) {
                        start = i;
                        break;
                    };
                }
                var step: usize = 1;
                while (step <= n) : (step += 1) {
                    const i = if (backward) (start + n - step % n) % n else (start + step) % n;
                    if (self.slots[i].action.enabled) return self.slots[i].action.id;
                }
                return null;
            }

            /// The smallest rectangle holding every slot, for damage.
            pub fn bounds(self: *const Layout) ?Rect {
                if (self.len == 0) return null;
                var x0: f32 = std.math.inf(f32);
                var y0: f32 = std.math.inf(f32);
                var x1: f32 = -std.math.inf(f32);
                var y1: f32 = -std.math.inf(f32);
                for (self.displayed()) |entry| {
                    x0 = @min(x0, entry.rect.x);
                    y0 = @min(y0, entry.rect.y);
                    x1 = @max(x1, entry.rect.x + entry.rect.w);
                    y1 = @max(y1, entry.rect.y + entry.rect.h);
                }
                return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
            }
        };

        /// Places the visible actions inside `area`. Rectangles never overlap
        /// and never leave `area`; an empty area yields no slots.
        pub fn layout(actions: []const Action, order: Order, area: Rect, opts: Options) Layout {
            var result: Layout = .{ .order = order };
            if (!(area.w > 0) or !(area.h > 0)) return result;
            const seq = sequence(actions, order);
            const n = seq.len;
            if (n == 0) return result;
            const count: f32 = @floatFromInt(n);
            const gap = @max(0, opts.gap);
            var arrangement = opts.arrangement;
            var widths: [max_actions]f32 = undefined;
            if (arrangement == .compact) {
                var total = gap * (count - 1);
                for (seq.slice(), 0..) |index, i| {
                    widths[i] = @max(opts.min_width, actions[index].width);
                    total += widths[i];
                }
                if (total > area.w) arrangement = .fill;
                if (arrangement == .compact) {
                    var x = area.x + area.w - total;
                    const h = @min(opts.height, area.h);
                    for (seq.slice(), 0..) |index, i| {
                        result.slots[i] = .{ .action = actions[index], .declared = index, .rect = .{ .x = x, .y = area.y, .w = widths[i], .h = h } };
                        x += widths[i] + gap;
                    }
                    result.len = n;
                    return result;
                }
            }
            switch (arrangement) {
                .compact => unreachable,
                .fill => {
                    const usable_gap = @min(gap, area.w / count);
                    const w = @max(0, (area.w - usable_gap * (count - 1)) / count);
                    const h = @min(opts.height, area.h);
                    for (seq.slice(), 0..) |index, i| {
                        const fi: f32 = @floatFromInt(i);
                        result.slots[i] = .{ .action = actions[index], .declared = index, .rect = .{ .x = area.x + fi * (w + usable_gap), .y = area.y, .w = w, .h = h } };
                    }
                },
                .stacked => {
                    const usable_gap = @min(gap, area.h / count);
                    const h = @min(opts.height, @max(0, (area.h - usable_gap * (count - 1)) / count));
                    for (seq.slice(), 0..) |index, i| {
                        const fi: f32 = @floatFromInt(i);
                        result.slots[i] = .{ .action = actions[index], .declared = index, .rect = .{ .x = area.x, .y = area.y + fi * (h + usable_gap), .w = area.w, .h = h } };
                    }
                },
            }
            result.len = n;
            return result;
        }

        /// Escape's action: the visible enabled `cancel`, else `dismiss`.
        pub fn escapeAction(actions: []const Action) ?Id {
            for ([_]Role{ .cancel, .dismiss }) |role| {
                for (actions) |action| if (action.visible and action.enabled and action.role == role) return action.id;
            }
            return null;
        }

        /// Enter's action when no focused control takes it: the declared
        /// default, only if it is shown and enabled. Never inferred from order.
        pub fn enterAction(actions: []const Action, default: ?Id) ?Id {
            const wanted = default orelse return null;
            for (actions) |action| if (action.id == wanted) return if (action.visible and action.enabled) wanted else null;
            return null;
        }

        /// A pointer press held across events. A release activates only the
        /// pressed action, under the pointer, in a layout of the same order;
        /// anything else (including a reload that reordered the footer)
        /// drops it.
        pub const Press = struct {
            id: ?Id = null,
            order: Order = .trailing,

            pub fn begin(self: *Press, current: *const Layout, x: f64, y: f64) ?Id {
                self.id = current.hit(x, y);
                self.order = current.order;
                return self.id;
            }

            pub fn release(self: *Press, current: *const Layout, x: f64, y: f64) ?Id {
                const pressed = self.id orelse return null;
                const order = self.order;
                self.* = .{};
                if (order != current.order) return null;
                const under = current.hit(x, y) orelse return null;
                return if (under == pressed) pressed else null;
            }

            /// Call when the layout's order changes while a dialog is open.
            pub fn cancel(self: *Press) void {
                self.* = .{};
            }

            pub fn active(self: *const Press) bool {
                return self.id != null;
            }
        };
    };
}

test {
    _ = @import("dialog_footer_tests.zig");
}
