//! A window that shows only the conflict dialog (`App.conflict_host`).
//! Opened by the process (`main.zig`) when an endpoint client's job asks
//! about a conflict and no Files window is open (`Service.conflictHostWanted`):
//! docs/plans/files-io-api.md §4. It is an ordinary window to the Service,
//! so it adopts the orphaned conflict through `checkConflicts` and answers it
//! with the same dialog, keys and buttons as a browser window. It paints
//! nothing else, and goes once no conflict is left for it.
const std = @import("std");
const App = @import("app.zig").App;
const io_service = @import("io_service.zig");
const i18n = @import("i18n");

/// The window's size: the conflict dialog's card with a margin.
pub const width = 460;
pub const height = 240;

/// After the dialog closes, how long the window waits for the job's next
/// conflict before it goes (the record of the next may still be on its way).
const linger_ms = 1500;

pub fn title(self: *App) void {
    _ = i18n.fmtZ(&self.title_z, i18n.tr("File conflict — RediWM Files"), .{}) catch unreachable;
    self.title_changed = true;
}

/// Each step: closes the window once nothing has waited for it for a while.
pub fn step(self: *App, now_ms: i64) void {
    if (!self.conflict_host or self.closed) return;
    if (self.dialog != null or conflictWaiting(self)) {
        self.host_idle_since_ms = 0;
        return;
    }
    if (self.host_idle_since_ms == 0) {
        self.host_idle_since_ms = now_ms;
        return;
    }
    if (now_ms - self.host_idle_since_ms >= linger_ms) self.closed = true;
}

/// The user closed the window: an open conflict is cancelled, as its
/// dialog's Cancel does. Leaving it unanswered would only bring the window
/// back, since nothing else may answer it.
pub fn close(self: *App) void {
    if (self.dialog) |dialog| if (dialog.service_conflict) if (dialog.manager_conflict_id) |id| {
        @import("app_transfers.zig").sendResolution(self, id, .cancel, null);
    };
    self.closed = true;
}

/// Whether a conflict this window may answer is published.
fn conflictWaiting(self: *App) bool {
    const model = &self.service.jobs;
    for (model.records[0..model.len]) |record| {
        if (record.pending_conflict != 0 and record.conflict_orphaned) return true;
    }
    return false;
}
