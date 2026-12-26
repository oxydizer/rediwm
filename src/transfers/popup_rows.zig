//! What the Transfers panel lists: the total speed graph under the header,
//! a row per running job (the selected one expanded with its own speed and
//! destination) and the finished jobs.
const i18n = @import("i18n");
const std = @import("std");
const paint = @import("ui").paint;
const theme = @import("ui").theme;
const button = @import("ui").widgets.button;
const interaction_surface = @import("ui").interaction_surface;
const row_widget = @import("ui").widgets.row;
const Rect = @import("ui").widgets.field.Rect;
const IconId = @import("ui").layout.IconId;
const model_mod = @import("model.zig");
const glyphs = @import("glyphs.zig");
const popup_mod = @import("panel_contract.zig");
const Job = model_mod.Job;
const width = popup_mod.width;

const row_height: f32 = 78;
const drawer_height: f32 = 104;
const done_heading: f32 = 34;
const done_height: f32 = 54;
const empty_height: f32 = 132;
const text_x: f32 = 58;
const right: f32 = width - 24;
const mono_size: f32 = 11.5;

pub fn contentHeight(popup: anytype, model: *const model_mod.Model) f32 {
    const live = model.liveJobs();
    const done = model.doneJobs();
    if (live.len == 0 and done.len == 0) return empty_height;
    var h: f32 = 6;
    for (live) |*job| h += row_height + (if (popup.selected == job.id) drawer_height else 0);
    if (done.len > 0) h += done_heading + @as(f32, @floatFromInt(done.len)) * done_height;
    return h + 6;
}

/// The last minute's total speed, between the header and the list.
pub fn paintTotal(renderer: *paint.Renderer, model: *const model_mod.Model) void {
    const palette = renderer.palette.?;
    const top = popup_mod.header;
    const summary = model.summary();
    var rate_buf: [40]u8 = undefined;
    var speed_buf: [32]u8 = undefined;
    const rate = std.fmt.bufPrint(&rate_buf, "↓ {s}", .{speed(&speed_buf, summary.rate)}) catch "";
    renderer.drawText(24, top + 10, 180, 26, .{ .content = rate, .font_size = 16, .weight = 700, .color = palette.accent, .family = .mono });
    // What torrents share, beside it, when they do.
    const sharing = model.upload.peak() > 0 or summary.upload_rate > 0;
    if (sharing) {
        var up_buf: [40]u8 = undefined;
        const up = std.fmt.bufPrint(&up_buf, "↑ {s}", .{speed(&speed_buf, summary.upload_rate)}) catch "";
        const down_w = textWidth(renderer, rate, 16, .mono);
        renderer.drawText(24 + down_w + 18, top + 13, 150, 22, .{ .content = up, .font_size = 13, .color = info(), .family = .mono });
    }
    rightText(renderer, right, top + 13, i18n.tr("Last minute"), 11, palette.window_dim, .sans);
    const area: Rect = .{ .x = 24, .y = top + 44, .w = width - 48, .h = 52 };
    renderer.fillRect(area.x - 6, area.y - 6, area.w + 12, area.h + 12, .{ .color = inset(palette), .radius = 7 });
    var grid = palette.window_dim;
    grid[3] *= 0.18;
    glyphs.dashes(renderer, area.x, area.y, area.w, grid);
    glyphs.dashes(renderer, area.x, area.y + area.h / 2, area.w, grid);
    const peak = @max(model.total.peak(), model.upload.peak());
    if (peak > 0) {
        var peak_buf: [48]u8 = undefined;
        var value_buf: [32]u8 = undefined;
        const label = i18n.fmt(&peak_buf, i18n.tr("Peak {speed}"), .{ .speed = speed(&value_buf, peak) }) catch "";
        rightText(renderer, area.x + area.w - 2, area.y - 2, label, 10, palette.window_dim, .mono);
    }
    glyphs.graph(renderer, .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h, .slots = model_mod.history_len, .top = niceTop(peak), .line = palette.accent }, model.total.values());
    if (sharing) glyphs.graph(renderer, .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h, .slots = model_mod.history_len, .top = niceTop(peak), .line = info(), .line_width = 1.3, .fill_alpha = 0.12 }, model.upload.values());
    renderer.fillRect(20, top + graph_bottom - 1, width - 40, 1, .{ .color = palette.border });
}

const graph_bottom = popup_mod.graph_height;

pub fn paintList(popup: anytype, renderer: *paint.Renderer, model: *const model_mod.Model) void {
    const palette = renderer.palette.?;
    const live = model.liveJobs();
    const done = model.doneJobs();
    var y = popup.list_top - popup.scroll;
    if (live.len == 0 and done.len == 0) {
        renderer.fillRect(width / 2 - 22, y + 20, 44, 44, .{ .color = palette.surface_hover, .radius = 22 });
        glyphs.strokes(renderer, width / 2 - 12, y + 30, 24, &glyphs.arrow_down, 2, palette.window_dim);
        renderer.drawTextCentered(24, y + 72, width - 48, 22, .{ .content = i18n.tr("No transfers"), .font_size = 14, .weight = 600, .color = palette.window_fg });
        renderer.drawTextCentered(24, y + 96, width - 48, 20, .{ .content = i18n.tr("Copies, moves and extractions in Files appear here."), .font_size = 11.5, .color = palette.window_dim });
        return;
    }
    y += 6;
    for (live) |*job| {
        const expanded = popup.selected == job.id;
        const h = row_height + (if (expanded) drawer_height else 0);
        paintRow(popup, renderer, job, y, h, expanded);
        y += h;
    }
    if (done.len == 0) return;
    renderer.drawText(28, y + 8, 200, 22, .{ .content = i18n.tr("Finished"), .font_size = 12, .weight = 700, .color = palette.window_dim });
    y += done_heading;
    for (done) |*job| {
        paintDone(popup, renderer, job, y);
        y += done_height;
    }
}

fn paintRow(popup: anytype, renderer: *paint.Renderer, job: *const Job, y: f32, h: f32, expanded: bool) void {
    const palette = renderer.palette.?;
    const row_box: Rect = .{ .x = 12, .y = y, .w = width - 24, .h = h };
    const row_state = popup.addHit(.{ .x = row_box.x, .y = y, .w = row_box.w, .h = row_height }, .row, job.id);
    row_widget.paint(renderer, .{ .x = row_box.x, .y = y + 2, .w = row_box.w, .h = h - 4 }, .{ .selected = expanded, .hover = row_state.pointer == .hover, .focused = row_state.focused }, row_height - 4);
    // The row's edge light: above its background, below the icon, the
    // buttons and the text drawn next.
    const row_surface: Rect = .{ .x = row_box.x, .y = y + 2, .w = row_box.w, .h = row_height - 4 };
    const row_sample = popup.addGlow(row_surface, true, palette.radius, popup.listClip());
    interaction_surface.paintGlow(renderer, row_surface, palette.radius, row_sample);
    renderer.drawIcon(28, y + 12, 18, 18, .{ .id = kindIcon(job.kind), .color = palette.window_dim });
    // Buttons first, so the label knows how much room is left.
    var buttons_left = right;
    const cancel_armed = popup.armed_cancel == job.id;
    const seeding = job.state == .seeding;
    // A failed download stays with the helper until it is removed.
    const removable = job.kind == .download and job.state == .failed;
    if (seeding) {
        buttons_left -= 30;
        const stop_box: Rect = .{ .x = buttons_left, .y = y + 6, .w = 30, .h = 30 };
        button.paint(renderer, stop_box, .{ .variant = .ghost, .size = .sm, .icon = .stop, .label = i18n.tr("Stop seeding"), .icon_scale = 0.45 }, popup.hitGlow(stop_box, .stop_seeding, job.id, popup.listClip()));
    } else if ((!job.state.isTerminal() or removable) and !job.cancel_requested) {
        const cancel_w: f32 = if (cancel_armed) 74 else 30;
        buttons_left -= cancel_w;
        const cancel_box: Rect = .{ .x = buttons_left, .y = y + 6, .w = cancel_w, .h = 30 };
        const state = popup.hitGlow(cancel_box, .cancel, job.id, popup.listClip());
        if (cancel_armed) {
            button.paint(renderer, cancel_box, .{ .size = .sm, .label = i18n.tr("Cancel"), .destructive = true }, state);
        } else button.paint(renderer, cancel_box, .{ .variant = .ghost, .size = .sm, .icon = .close, .label = i18n.tr("Cancel"), .icon_scale = 0.5 }, state);
        buttons_left -= 4;
        if (job.conflict) {
            buttons_left -= 84;
            const resolve_box: Rect = .{ .x = buttons_left, .y = y + 6, .w = 84, .h = 30 };
            button.paint(renderer, resolve_box, .{ .variant = .primary, .size = .sm, .label = i18n.tr("Resolve…") }, popup.hitGlow(resolve_box, .resolve, job.id, popup.listClip()));
        } else if (job.choose_files) {
            buttons_left -= 112;
            const choose_box: Rect = .{ .x = buttons_left, .y = y + 6, .w = 112, .h = 30 };
            button.paint(renderer, choose_box, .{ .variant = .primary, .size = .sm, .label = i18n.tr("Choose files…") }, popup.hitGlow(choose_box, .choose, job.id, popup.listClip()));
        } else if (job.canRetry()) {
            buttons_left -= 96;
            const resume_box: Rect = .{ .x = buttons_left, .y = y + 6, .w = 96, .h = 30 };
            button.paint(renderer, resume_box, .{ .variant = .primary, .size = .sm, .leading_icon = .play, .label = i18n.tr("Resume") }, popup.hitGlow(resume_box, .@"resume", job.id, popup.listClip()));
        } else if (job.kind != .extract and job.state != .planning and job.state != .finalizing and !job.state.isTerminal()) {
            buttons_left -= 30;
            const pause_box: Rect = .{ .x = buttons_left, .y = y + 6, .w = 30, .h = 30 };
            const paused = job.state == .paused;
            button.paint(renderer, pause_box, .{ .variant = .ghost, .size = .sm, .icon = if (paused) .play else .pause, .label = if (paused) i18n.tr("Resume") else i18n.tr("Pause"), .icon_scale = 0.5 }, popup.hitGlow(pause_box, .pause, job.id, popup.listClip()));
        }
    }
    var label_buf: [192]u8 = undefined;
    renderer.drawText(text_x, y + 9, buttons_left - text_x - 8, 24, .{ .content = jobLabel(&label_buf, job), .font_size = 13.5, .weight = 600, .color = palette.window_fg });
    // The stats line: never cut, so the speed sits apart on the right.
    var stats_buf: [160]u8 = undefined;
    const stats = statusLine(&stats_buf, job);
    const attention = job.needsAttention() or job.waiting_for.len > 0;
    var speed_buf: [40]u8 = undefined;
    var rate_buf: [32]u8 = undefined;
    const speed_text: []const u8 = if (seeding)
        std.fmt.bufPrint(&speed_buf, "↑ {s}", .{speed(&rate_buf, job.upload_rate)}) catch ""
    else if (job.state == .running and !model_mod.countsItems(job.kind) and job.rate > 0) speed(&speed_buf, job.rate) else "";
    const speed_w = if (speed_text.len > 0) textWidth(renderer, speed_text, mono_size, .mono) + 12 else 0;
    renderer.drawText(text_x, y + 34, right - text_x - speed_w, 20, .{ .content = stats, .font_size = mono_size, .color = if (attention) palette.accent else palette.window_dim, .family = .mono });
    if (speed_text.len > 0) rightText(renderer, right, y + 34, speed_text, mono_size, if (seeding) info() else palette.window_fg, .mono);
    if (seeding) return paintShare(popup, renderer, job, y, expanded);
    // Progress: a thin bar and its percentage.
    const bar_w = right - text_x - 44;
    renderer.fillRect(text_x, y + 60, bar_w, 4, .{ .color = inset(palette), .radius = 2 });
    if (job.fraction()) |done| {
        const fill = switch (job.state) {
            .paused => palette.faint,
            .failed => palette.danger,
            .completed, .completed_with_errors => success(),
            else => palette.accent,
        };
        if (done > 0) renderer.fillRect(text_x, y + 60, @max(4, bar_w * done), 4, .{ .color = fill, .radius = 2 });
        var pct_buf: [8]u8 = undefined;
        rightText(renderer, right, y + 53, std.fmt.bufPrint(&pct_buf, "{d}%", .{@as(u32, @intFromFloat(@floor(done * 100)))}) catch "", 11, palette.window_dim, .mono);
    }
    if (expanded) paintDrawer(popup, renderer, job, y + row_height);
}

/// A seeding row's bar: the share ratio toward its limit, in the color of
/// what is shared.
fn paintShare(popup: anytype, renderer: *paint.Renderer, job: *const Job, y: f32, expanded: bool) void {
    const palette = renderer.palette.?;
    const bar_w = right - text_x - 44;
    renderer.fillRect(text_x, y + 60, bar_w, 4, .{ .color = inset(palette), .radius = 2 });
    const shared = job.ratio() orelse 0;
    const goal: f32 = if (job.ratio_limit > 0) @floatFromInt(job.ratio_limit) else 1;
    const done = @min(1, shared / goal);
    if (done > 0) renderer.fillRect(text_x, y + 60, @max(4, bar_w * done), 4, .{ .color = info(), .radius = 2 });
    var ratio_buf: [16]u8 = undefined;
    rightText(renderer, right, y + 53, std.fmt.bufPrint(&ratio_buf, "{d:.2}", .{shared}) catch "", 11, palette.window_dim, .mono);
    if (expanded) paintDrawer(popup, renderer, job, y + row_height);
}

/// The expanded row's speed over the last minute and where it writes.
fn paintDrawer(popup: anytype, renderer: *paint.Renderer, job: *const Job, y: f32) void {
    const palette = renderer.palette.?;
    const card: Rect = .{ .x = text_x - 6, .y = y, .w = right - text_x + 6, .h = 66 };
    renderer.fillRect(card.x, card.y, card.w, card.h, .{ .color = inset(palette), .radius = 6, .border_width = 1, .border_color = palette.border_soft });
    const seeding = job.state == .seeding;
    renderer.drawText(card.x + 10, card.y + 6, 120, 16, .{ .content = if (seeding) i18n.tr("Sharing") else i18n.tr("Speed"), .font_size = 10.5, .color = palette.window_dim, .family = .mono });
    const history = &job.history;
    if (history.count > 0) {
        var avg_buf: [32]u8 = undefined;
        var peak_buf: [32]u8 = undefined;
        var line_buf: [96]u8 = undefined;
        const line = i18n.fmt(&line_buf, i18n.tr("Avg {average} · Peak {peak}"), .{ .average = speed(&avg_buf, history.average()), .peak = speed(&peak_buf, history.peak()) }) catch "";
        rightText(renderer, card.x + card.w - 10, card.y + 6, line, 10.5, palette.window_dim, .mono);
    }
    const area: Rect = .{ .x = card.x + 10, .y = card.y + 26, .w = card.w - 20, .h = 32 };
    var grid = palette.window_dim;
    grid[3] *= 0.15;
    glyphs.dashes(renderer, area.x, area.y + area.h / 2, area.w, grid);
    const color = if (job.state == .paused) palette.faint else if (seeding) info() else palette.accent;
    glyphs.graph(renderer, .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h, .slots = model_mod.history_len, .top = niceTop(history.peak()), .line = color, .line_width = 1.3 }, history.values());
    if (job.destination.len == 0) return;
    var path_buf: [300]u8 = undefined;
    const path = model_mod.shortPath(&path_buf, job.destination.slice(), popup_mod.home());
    const box: Rect = .{ .x = card.x, .y = y + 72, .w = card.w, .h = 28 };
    const state = popup.hitGlow(box, .destination, job.id, popup.listClip());
    button.paint(renderer, box, .{ .variant = .ghost, .size = .sm, .leading_icon = .folder, .label = path, .alignment = .left }, state);
}

fn paintDone(popup: anytype, renderer: *paint.Renderer, job: *const Job, y: f32) void {
    const palette = renderer.palette.?;
    const has_place = job.destination.len > 0;
    const row_box: Rect = .{ .x = 12, .y = y, .w = width - 24, .h = done_height };
    const close_padding: f32 = 8;
    const side = done_height - 4 - 2 * close_padding;
    const close_box: Rect = .{ .x = row_box.x + row_box.w - close_padding - side, .y = y + 2 + close_padding, .w = side, .h = side };
    const state = if (has_place) popup.addHit(row_box, .done_row, job.id) else button.State{};
    const close_state = popup.hitGlow(close_box, .dismiss_done, job.id, popup.listClip());
    row_widget.paint(renderer, .{ .x = row_box.x, .y = y + 2, .w = row_box.w, .h = done_height - 4 }, .{ .hover = state.pointer == .hover or close_state.pointer == .hover, .focused = state.focused }, done_height - 4);
    // The finished row's edge light: above its background, below its icon,
    // label and dismiss button. A row without a destination is not an
    // interactive surface itself, so only the dismiss button lights.
    if (has_place) {
        const row_surface: Rect = .{ .x = row_box.x, .y = y + 2, .w = row_box.w, .h = done_height - 4 };
        const row_sample = popup.addGlow(row_surface, true, palette.radius, popup.listClip());
        interaction_surface.paintGlow(renderer, row_surface, palette.radius, row_sample);
    }
    const failed = job.state == .failed;
    const partial = job.state == .completed_with_errors;
    renderer.drawIcon(28, y + 10, 18, 18, .{ .id = if (failed) .close else .checkmark, .color = if (failed) palette.danger else if (partial) palette.accent else success() });
    var label_buf: [192]u8 = undefined;
    renderer.drawText(text_x, y + 7, close_box.x - text_x - 8, 22, .{ .content = jobLabel(&label_buf, job), .font_size = 13, .color = palette.window_fg });
    var line_buf: [400]u8 = undefined;
    var size_buf: [32]u8 = undefined;
    var path_buf: [300]u8 = undefined;
    const outcome = if (failed) i18n.tr("Failed") else if (partial) i18n.tr("Finished with errors") else i18n.tr("Done");
    const amount: []const u8 = if (model_mod.countsItems(job.kind) or job.total_bytes == 0) "" else model_mod.formatBytes(&size_buf, job.total_bytes);
    const place: []const u8 = if (has_place) model_mod.shortPath(&path_buf, job.destination.slice(), popup_mod.home()) else "";
    const line = if (amount.len > 0 and place.len > 0)
        std.fmt.bufPrint(&line_buf, "{s} · {s} · {s}", .{ outcome, amount, place }) catch outcome
    else if (amount.len > 0 or place.len > 0)
        std.fmt.bufPrint(&line_buf, "{s} · {s}", .{ outcome, if (amount.len > 0) amount else place }) catch outcome
    else
        outcome;
    renderer.drawText(text_x, y + 29, close_box.x - text_x - 8, 18, .{ .content = line, .font_size = 11, .color = if (failed) palette.danger else palette.window_dim, .family = .mono });
    button.paint(renderer, close_box, .{ .variant = .chrome, .size = .sm, .icon = .close, .icon_scale = 0.39 }, close_state);
}

/// "photo.jpg", or "photo.jpg and 3 more".
fn jobLabel(buf: []u8, job: *const Job) []const u8 {
    const name = job.label.slice();
    if (job.source_count <= 1) return name;
    return i18n.fmt(buf, i18n.tr("{name} and {count} more"), .{ .name = name, .count = job.source_count - 1 }) catch name;
}

/// What a running row says under its name.
fn statusLine(buf: []u8, job: *const Job) []const u8 {
    if (job.conflict) return i18n.tr("A file already exists");
    if (job.choose_files) return i18n.tr("Choose the files to download");
    if (job.kind == .download) switch (job.state) {
        .planning => return i18n.tr("Fetching file list…"),
        .failed => if (job.download_error.len > 0) return std.fmt.bufPrint(buf, "{s} · {s}", .{ i18n.tr("Failed"), job.download_error.slice() }) catch i18n.tr("Failed"),
        .seeding => {
            var ratio_buf: [16]u8 = undefined;
            const shared = std.fmt.bufPrint(&ratio_buf, "{d:.2}", .{job.ratio() orelse 0}) catch "";
            if (job.ratio_limit == 0) return i18n.fmt(buf, i18n.tr("Seeding · ratio {ratio}"), .{ .ratio = shared }) catch "";
            return i18n.fmt(buf, i18n.tr("Seeding · ratio {ratio} of {limit}"), .{ .ratio = shared, .limit = job.ratio_limit }) catch "";
        },
        else => {},
    };
    if (job.cancel_requested) return i18n.tr("Canceling…");
    if (job.waiting_for.len > 0) return i18n.fmt(buf, i18n.tr("Waiting for {place}…"), .{ .place = job.waiting_for.slice() }) catch "";
    switch (job.state) {
        .planning => return i18n.tr("Counting…"),
        .queued => return i18n.tr("Queued"),
        .finalizing => return i18n.tr("Finishing…"),
        .completed => return i18n.tr("Done"),
        .completed_with_errors => return i18n.tr("Finished with errors"),
        .failed => return i18n.tr("Failed"),
        .canceled => return i18n.tr("Canceled"),
        else => {},
    }
    var amount_buf: [80]u8 = undefined;
    const amount = if (model_mod.countsItems(job.kind) or job.total_bytes == 0)
        i18n.fmt(&amount_buf, i18n.tr("{done} of {total} items"), .{ .done = job.completed_items, .total = job.total_items }) catch ""
    else blk: {
        var done_buf: [24]u8 = undefined;
        var total_buf: [24]u8 = undefined;
        break :blk std.fmt.bufPrint(&amount_buf, "{s} / {s}", .{ model_mod.formatBytes(&done_buf, job.completed_bytes), model_mod.formatBytes(&total_buf, job.total_bytes) }) catch "";
    };
    if (job.state == .paused) return std.fmt.bufPrint(buf, "{s} · {s}", .{ amount, i18n.tr("Paused") }) catch amount;
    var eta_buf: [24]u8 = undefined;
    const eta: []const u8 = if (job.etaSeconds()) |seconds| model_mod.formatDuration(&eta_buf, seconds) else "";
    if (job.kind == .download and job.state == .running) {
        var peers_buf: [32]u8 = undefined;
        const peers = i18n.fmt(&peers_buf, i18n.tr("{count} peers"), .{ .count = job.peers }) catch "";
        if (eta.len > 0) return std.fmt.bufPrint(buf, "{s} · {s} · {s}", .{ amount, eta, peers }) catch amount;
        return std.fmt.bufPrint(buf, "{s} · {s}", .{ amount, peers }) catch amount;
    }
    if (eta.len > 0) return std.fmt.bufPrint(buf, "{s} · {s}", .{ amount, eta }) catch amount;
    @memcpy(buf[0..amount.len], amount);
    return buf[0..amount.len];
}

fn kindIcon(kind: model_mod.Kind) IconId {
    return switch (kind) {
        .copy => .copy,
        .move => .cut,
        .extract => .open,
        .delete => .trash,
        .trash, .empty_trash => .trash_can,
        .other => .generic,
        .download => .globe,
    };
}

fn speed(buf: []u8, rate: u64) []const u8 {
    var bytes_buf: [24]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/s", .{model_mod.formatBytes(&bytes_buf, rate)}) catch "";
}

/// A graph's ceiling a little above its peak, so the line never touches it.
fn niceTop(peak: u64) u64 {
    return if (peak == 0) 1 else peak + peak / 5;
}

fn info() [4]f32 {
    return theme.global.info orelse .{ 96.0 / 255.0, 165.0 / 255.0, 250.0 / 255.0, 1 };
}

fn success() [4]f32 {
    return theme.global.success orelse .{ 52.0 / 255.0, 168.0 / 255.0, 83.0 / 255.0, 1 };
}

/// Tracks and graph wells: a shade under the panel, lighter on light themes.
fn inset(tokens: theme.Theme) [4]f32 {
    const foreground = tokens.window_fg;
    const light_text = foreground[0] * 0.2126 + foreground[1] * 0.7152 + foreground[2] * 0.0722 > 0.5;
    return .{ 0, 0, 0, if (light_text) 0.22 else 0.06 };
}

fn textWidth(renderer: *const paint.Renderer, value: []const u8, size: f32, family: @import("ui").layout.TextFamily) f32 {
    return renderer.textWidth(.{ .content = value, .font_size = size, .color = .{ 0, 0, 0, 1 }, .family = family });
}

fn rightText(renderer: *paint.Renderer, x_right: f32, y: f32, value: []const u8, size: f32, color: [4]f32, family: @import("ui").layout.TextFamily) void {
    const w = textWidth(renderer, value, size, family);
    renderer.drawText(x_right - w - 1, y, w + 2, size + 8, .{ .content = value, .font_size = size, .color = color, .family = family });
}

pub fn paintHeader(self: anytype, renderer: *paint.Renderer, summary: model_mod.Summary) void {
    const palette = renderer.palette.?;
    const title = i18n.tr("Transfers");
    renderer.drawText(24, 14, 200, 38, .{ .content = title, .font_size = 21, .color = palette.window_fg, .weight = 700 });
    const title_w = renderer.textWidth(.{ .content = title, .font_size = 21, .weight = 700, .color = palette.window_fg });
    var count_buf: [64]u8 = undefined;
    const count = if (summary.active == 0 and summary.seeding == 0)
        i18n.tr("Idle")
    else if (summary.active == 0)
        i18n.fmt(&count_buf, i18n.tr("{count} seeding"), .{ .count = summary.seeding }) catch ""
    else
        i18n.fmt(&count_buf, i18n.tr("{count} active"), .{ .count = summary.active }) catch "";
    renderer.drawText(24 + title_w + 10, 17, 140, 34, .{ .content = count, .font_size = 12, .color = palette.window_dim, .family = .mono });
    if (summary.pausable > 0) {
        const resume_all = summary.all_paused;
        const box: Rect = .{ .x = width - 24 - 120, .y = 16, .w = 120, .h = 32 };
        button.paint(renderer, box, .{ .variant = .ghost, .size = .sm, .label = if (resume_all) i18n.tr("Resume all") else i18n.tr("Pause all"), .leading_icon = if (resume_all) .play else .pause }, self.hitGlow(box, .pause_all, 0, null));
    }
    renderer.fillRect(20, popup_mod.header - 1, width - 40, 1, .{ .color = palette.border });
}

pub fn paintFooter(self: anytype, renderer: *paint.Renderer, model: *const model_mod.Model) void {
    const palette = renderer.palette.?;
    const top = self.height - self.footer_height;
    renderer.fillRect(20, top + 2, width - 40, 1, .{ .color = palette.border });
    const files_box: Rect = .{ .x = 22, .y = top + 10, .w = 150, .h = 40 };
    button.paint(renderer, files_box, .{ .variant = .ghost, .leading_icon = .folder, .label = i18n.tr("Open Files"), .alignment = .left }, self.hitGlow(files_box, .open_files, 0, null));
    const done = model.doneJobs().len;
    if (done == 0) return;
    var label_buf: [64]u8 = undefined;
    const label = i18n.fmt(&label_buf, i18n.tr("Clear finished ({count})"), .{ .count = done }) catch "";
    const clear_box: Rect = .{ .x = width - 22 - 176, .y = top + 10, .w = 176, .h = 40 };
    button.paint(renderer, clear_box, .{ .variant = .ghost, .leading_icon = .trash, .label = label }, self.hitGlow(clear_box, .clear_done, 0, null));
}
