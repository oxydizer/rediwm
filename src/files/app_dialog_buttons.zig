//! Interaction feedback and hit tracking for Files dialogs.
const App = @import("app.zig").App;
const ui = @import("ui");
const header = @import("header.zig");
const interaction = ui.button_interaction;
const Dialog = @import("app_model.zig").Dialog;
const dialog_footer = ui.widgets.dialog_footer;
const c = @import("c_gfx");

/// What a small dialog's footer button does, whatever its position.
pub const FooterAction = enum { confirm, cancel, keep, stop, skip, merge, rename };
const DialogFooter = dialog_footer.Footer(FooterAction);

pub const Controls = struct {
    /// Indexed by the footer's declared slot, so feedback follows a button
    /// when the order moves it.
    footer: [4]interaction.Control = @splat(.{}),
    /// The order the footer is painted and hit tested with; pinned at the
    /// frame (`step`), so a press lands on what was painted.
    order: ?dialog_footer.Order = null,
    /// A footer button with keyboard focus (Tab). Null leaves the keys with
    /// the dialog's field, or with the dialog's own shortcuts.
    focus: ?FooterAction = null,
    close: interaction.Control = .{},
    format: interaction.Control = .{},
    compression: interaction.Control = .{},

    pub fn hoverKey(self: *const Controls) usize {
        for (&self.footer, 0..) |*control, index| {
            if (control.state.pointer == .hover) return index + 1;
        }
        return if (self.close.state.pointer == .hover) 3 else 0;
    }
};

const PairFooter = dialog_footer.Footer(enum { cancel, primary });
pub const Pair = struct { cancel: header.Rect, primary: header.Rect };

/// Cancel and one primary action on a row ending at `right`, in `order`:
/// the form dialogs' footers (commit, create archive, archive password).
pub fn cancelAndPrimary(left: f64, right: f64, y: f64, h: f64, cancel_w: f64, primary_w: f64, gap: f64, order: dialog_footer.Order) Pair {
    const actions = [_]PairFooter.Action{
        .{ .id = .primary, .role = .primary, .width = @floatCast(primary_w) },
        .{ .id = .cancel, .role = .cancel, .width = @floatCast(cancel_w) },
    };
    const area: ui.cairo.Rect = .{ .x = @floatCast(left), .y = @floatCast(y), .w = @floatCast(@max(0, right - left)), .h = @floatCast(h) };
    const placed = PairFooter.layout(&actions, order, area, .{ .gap = @floatCast(gap), .height = @floatCast(h), .min_width = 0 });
    const zero: header.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return .{
        .cancel = if (placed.rect(.cancel)) |r| Footer.rectOf(r) else zero,
        .primary = if (placed.rect(.primary)) |r| Footer.rectOf(r) else zero,
    };
}

/// The order a dialog's footer is painted and hit tested with.
pub fn footerOrder(dlg: *const Dialog) dialog_footer.Order {
    return dlg.buttons.order orelse dialog_footer.preferred;
}

/// The small dialog's shared paint, hit and pointer-effect layout.
pub const Footer = struct {
    panel: header.Rect,
    layout: DialogFooter.Layout,

    pub fn init(self: *const App) Footer {
        const width: f64 = @min(440, @as(f64, @floatFromInt(self.w)) - 24);
        const height = self.smallDialogHeight();
        const panel: header.Rect = .{ .x = (@as(f64, @floatFromInt(self.w)) - width) / 2, .y = (@as(f64, @floatFromInt(self.h)) - height) / 2, .w = width, .h = height };
        const dlg = &self.dialog.?;
        const actions = declare(dlg.kind, self.managerConflictCanMerge());
        // Two buttons sit at the right at 80 px each; three or four share
        // the row (conflicts keep their Skip · [Merge] · Rename · Cancel).
        const two = actions.len == 2;
        const area: ui.cairo.Rect = .{
            .x = @floatCast(panel.x + 16),
            .y = @floatCast(panel.y + 84),
            .w = @floatCast(panel.w - 32),
            .h = 28,
        };
        return .{
            .panel = panel,
            .layout = DialogFooter.layout(actions, footerOrder(dlg), area, .{
                .arrangement = if (two) .compact else .fill,
                .gap = 8,
                .height = 28,
                .min_width = 80,
            }),
        };
    }

    /// The actions in declared order; that order indexes `Controls.footer`.
    fn declare(kind: @import("app_model.zig").DialogKind, can_merge: bool) []const DialogFooter.Action {
        return switch (kind) {
            .conflict => if (can_merge) &.{
                .{ .id = .skip, .role = .secondary },
                .{ .id = .merge, .role = .secondary },
                .{ .id = .rename, .role = .secondary },
                .{ .id = .cancel, .role = .cancel },
            } else &.{
                .{ .id = .skip, .role = .secondary },
                .{ .id = .rename, .role = .secondary },
                .{ .id = .cancel, .role = .cancel },
            },
            .quit_jobs => &.{
                .{ .id = .keep, .role = .primary },
                .{ .id = .stop, .role = .secondary, .destructive = true },
                .{ .id = .cancel, .role = .cancel },
            },
            .terminal_close => &.{
                .{ .id = .confirm, .role = .primary, .destructive = true, .width = 80 },
                .{ .id = .cancel, .role = .cancel, .width = 80 },
            },
            else => &.{
                .{ .id = .confirm, .role = .primary, .width = 80 },
                .{ .id = .cancel, .role = .cancel, .width = 80 },
            },
        };
    }

    pub fn box(self: Footer, action: FooterAction) ?header.Rect {
        return if (self.layout.rect(action)) |r| rectOf(r) else null;
    }

    /// The button declared at `index`, for its interaction control.
    pub fn declaredBox(self: Footer, index: usize) ?header.Rect {
        return if (self.layout.declaredRect(index)) |r| rectOf(r) else null;
    }

    pub fn hit(self: Footer, x: f64, y: f64) ?FooterAction {
        return self.layout.hit(x, y);
    }

    pub fn declaredAction(self: Footer, index: usize) ?FooterAction {
        for (self.layout.displayed()) |slot| if (slot.declared == index) return slot.action.id;
        return null;
    }

    pub fn rectOf(r: ui.cairo.Rect) header.Rect {
        return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    }
};

/// Runs a small dialog's footer action, from a click or the keyboard.
pub fn activate(self: *App, action: FooterAction) void {
    const kind = (self.dialog orelse return).kind;
    switch (kind) {
        .quit_jobs => @import("app_quit.zig").choose(self, switch (action) {
            .keep => .keep,
            .stop => .stop,
            else => .cancel,
        }),
        .conflict => self.resolveConflictDialog(switch (action) {
            .skip => .skip,
            .merge => .merge,
            .rename => .rename,
            else => .cancel,
        }),
        else => if (action == .confirm) self.confirmDialog() else self.closeDialog(),
    }
}

/// Footer keys for the small dialogs: Tab walks the buttons as shown (a text
/// field is a stop between the last and the first), Enter or Space runs a
/// focused button. True when the key was used. Closing a terminal has no
/// Enter default: it ends the shell's jobs.
pub fn footerKey(self: *App, sym: u32) bool {
    const dlg = if (self.dialog) |*open| open else return false;
    // The rename card keeps its own ✓ / ✕ beside the field.
    if (dlg.kind == .rename) return false;
    const has_field = switch (dlg.kind) {
        .conflict, .quit_jobs, .terminal_close, .git_switch => false,
        else => true,
    };
    const enter = sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter;
    if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
        const backward = sym == c.XKB_KEY_ISO_Left_Tab or self.shift;
        const footer = Footer.init(self);
        const shown = footer.layout.displayed();
        if (shown.len == 0) return true;
        const edge = if (backward) shown[0].action.id else shown[shown.len - 1].action.id;
        dlg.buttons.focus = if (has_field and dlg.buttons.focus != null and dlg.buttons.focus.? == edge) null else footer.layout.next(dlg.buttons.focus, backward);
        self.invalidate();
        return true;
    }
    if (dlg.buttons.focus) |action| {
        if (enter or sym == c.XKB_KEY_space) {
            activate(self, action);
            return true;
        }
        // Typing goes back to the field.
        if (has_field) {
            dlg.buttons.focus = null;
            self.invalidate();
        }
    }
    if (enter and dlg.kind == .terminal_close) return true;
    return false;
}

fn stepForm(self: *App, dlg: *Dialog, now: i64) interaction.Frame {
    const viewport: ui.cairo.Rect = .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) };
    var frame = interaction.Frame.init(now, viewport, self.mouse_x, self.mouse_y);
    const buttons = &dlg.buttons;
    // Pin the order this frame paints with; moved buttons damage their old
    // and new bounds through `frame`.
    buttons.order = dialog_footer.preferred;
    switch (dlg.kind) {
        .git_commit => {
            const commit = &dlg.git_commit.?;
            const geo = @import("git_commit_dialog.zig").geometry(self.w, self.h, commit.files.len, commit.placement);
            frame.update(&buttons.footer[0], geo.commit.ui(), .secondary, .{ .pointer = if (commit.canCommit()) .idle else .disabled });
            frame.update(&buttons.footer[1], geo.cancel.ui(), .secondary, .{ .pointer = if (commit.busy) .disabled else .idle });
            frame.update(&buttons.close, geo.close.ui(), .chrome, .{ .pointer = if (commit.busy) .disabled else .idle });
        },
        .create_archive => {
            const archive = &dlg.archive_create.?;
            const geo = @import("archive_create_dialog.zig").geometry(self.w, self.h, archive.placement);
            // The dropdown owns the pointer until it closes.
            if (archive.open_dropdown != null) frame.pointer = null;
            frame.update(&buttons.footer[0], geo.create.ui(), .secondary, .{});
            frame.update(&buttons.footer[1], geo.cancel.ui(), .secondary, .{});
            frame.update(&buttons.close, geo.close.ui(), .chrome, .{});
            frame.update(&buttons.format, geo.format.ui(), .primary, .{});
            frame.update(&buttons.compression, geo.compression.ui(), .secondary, .{});
        },
        .archive_password => {
            const geo = @import("archive_password_dialog.zig").geometry(self.w, self.h, dlg.archive_password.?.placement, footerOrder(dlg));
            frame.update(&buttons.footer[0], geo.submit.ui(), .primary, .{});
            frame.update(&buttons.footer[1], geo.cancel.ui(), .secondary, .{});
            frame.update(&buttons.close, geo.close.ui(), .chrome, .{});
        },
        .rename => {
            if (self.renameCard()) |card| {
                frame.update(&buttons.footer[0], card.confirm.ui(), .secondary, .{});
                frame.update(&buttons.footer[1], card.cancel.ui(), .secondary, .{});
            }
        },
        else => {
            const footer = Footer.init(self);
            for (&buttons.footer, 0..) |*control, index| {
                const action = footer.declaredAction(index);
                frame.update(control, if (footer.declaredBox(index)) |rect| rect.ui() else null, .secondary, .{ .focused = action != null and action == buttons.focus });
            }
        },
    }
    return frame;
}

pub fn step(self: *App, now: i64) bool {
    const dlg = if (self.dialog) |*open| open else return false;
    const frame = switch (dlg.kind) {
        .open_with => dlg.applications.?.stepButtons(now, self.w, self.h, self.mouse_x, self.mouse_y),
        .properties => dlg.properties.?.stepButtons(now, self.w, self.h, self.mouse_x, self.mouse_y),
        .trash_properties => dlg.trash_properties.?.stepButtons(now, self.w, self.h, self.mouse_x, self.mouse_y),
        .trash_confirm => dlg.deletion.stepButtons(now, self.w, self.h, self.mouse_x, self.mouse_y),
        else => stepForm(self, dlg, now),
    };
    for (frame.damage.slice()) |rect| self.addDamage(.{
        .x = @floatFromInt(rect.x),
        .y = @floatFromInt(rect.y),
        .w = @floatFromInt(rect.w),
        .h = @floatFromInt(rect.h),
    });
    return frame.active;
}
