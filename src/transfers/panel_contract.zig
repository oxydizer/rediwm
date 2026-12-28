//! Transfer/notification panel geometry and semantic hits shared by hosts.
const std = @import("std");
const Rect = @import("ui").widgets.field.Rect;
pub const width: f32 = 400;
pub const header: f32 = 64;
pub const graph_height: f32 = 108;
pub const footer: f32 = 60;
pub const tail: f32 = 12;

/// The bottom pointer occupies buffer space, not usable panel space.
pub fn footerHeight(blur: bool, top: bool) f32 {
    return footer + (if (!blur and !top) tail else 0);
}

pub const Focus = enum { pause_all, row, pause, @"resume", cancel, resolve, choose, stop_seeding, destination, done_row, dismiss_done, show, open_files, clear_done, deck_toggle, notification_read, notification_action, notification_dismiss, notifications_mark_all, notifications_clear, notifications_dnd, notifications_grouping };
pub const Hit = struct { box: Rect, focus: Focus, id: u64 = 0 };

/// `$HOME`, where Files opens without a better place.
pub fn home() []const u8 {
    return if (std.c.getenv("HOME")) |value| std.mem.span(value) else "/";
}
