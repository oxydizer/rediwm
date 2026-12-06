//! Interaction feedback and hit tracking for Files dialogs.
const App = @import("app.zig").App;
const ui = @import("ui");
const header = @import("header.zig");
const interaction = ui.button_interaction;
const Dialog = @import("app_model.zig").Dialog;

pub const Controls = struct {
    footer: [4]interaction.Control = @splat(.{}),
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

/// The small dialog's shared paint, hit and pointer-effect layout.
pub const Footer = struct {
    panel: header.Rect,
    count: usize,

    pub fn init(self: *const App) Footer {
        const width: f64 = @min(440, @as(f64, @floatFromInt(self.w)) - 24);
        const height = self.smallDialogHeight();
        return .{
            .panel = .{ .x = (@as(f64, @floatFromInt(self.w)) - width) / 2, .y = (@as(f64, @floatFromInt(self.h)) - height) / 2, .w = width, .h = height },
            .count = switch (self.dialog.?.kind) {
                .conflict => if (self.managerConflictCanMerge()) 4 else 3,
                .quit_jobs => 3,
                else => 2,
            },
        };
    }

    pub fn box(self: Footer, index: usize) header.Rect {
        const width = if (self.count == 2) 80 else (self.panel.w - 32 - @as(f64, @floatFromInt(8 * (self.count - 1)))) / @as(f64, @floatFromInt(self.count));
        const left = if (self.count == 2) self.panel.w - 184 else 16;
        return .{ .x = self.panel.x + left + @as(f64, @floatFromInt(index)) * (width + 8), .y = self.panel.y + 84, .w = width, .h = 28 };
    }

    pub fn hit(self: Footer, x: f64, y: f64) ?usize {
        for (0..self.count) |index| {
            const rect = self.box(index);
            if (x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h) return index;
        }
        return null;
    }
};

fn stepForm(self: *App, dlg: *Dialog, now: i64) interaction.Frame {
    const viewport: ui.cairo.Rect = .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) };
    var frame = interaction.Frame.init(now, viewport, self.mouse_x, self.mouse_y);
    const buttons = &dlg.buttons;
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
            const geo = @import("archive_password_dialog.zig").geometry(self.w, self.h, dlg.archive_password.?.placement);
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
                frame.update(control, if (index < footer.count) footer.box(index).ui() else null, .secondary, .{});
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
