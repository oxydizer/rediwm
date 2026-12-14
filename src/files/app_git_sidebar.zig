//! Files Git sidebar: the repository and its branches as sidebar rows, the
//! Git column of Git View, and their geometry.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const App = @import("app.zig").App;
const c = @import("c_gfx");
const git = @import("git.zig");
const header = @import("header.zig");
const shell_ui = @import("ui").cairo;
const ui_theme = @import("ui").theme;
const GitBranchRow = App.GitBranchRow;
const ViewItem = @import("app_model.zig").ViewItem;
const setSource = @import("app_draw.zig").setSource;
const withAlpha = @import("app_draw.zig").withAlpha;
const roundedRect = @import("app_draw.zig").roundedRect;
const drawEllipsis = @import("app_draw.zig").drawEllipsis;
const drawText = @import("app_draw.zig").drawText;
const measureText = @import("app_draw.zig").measureText;
const fontMetrics = @import("app_draw.zig").fontMetrics;

pub fn gitSidebarHeight(self: *App) i32 {
    return if (gitCardShown(self)) @as(i32, @intFromFloat(self.gitCardHeight())) else 0;
}

/// A repository Files will not query: why, and its root. Its card shows the
/// repository and the reason, and nothing else works there.
pub fn gitUnavailable(self: *App) ?struct { why: git.Unavailable, root: []const u8 } {
    if (self.gitState() != .unavailable) return null;
    const git_result = self.git_result orelse return null;
    return .{ .why = git_result.unavailable orelse .failed, .root = git_result.root };
}

/// The Git card is there for a repository, queried or not.
pub fn gitCardShown(self: *App) bool {
    return self.foundRepository() != null or gitUnavailable(self) != null;
}

// HEAD is listed first when it is not a branch (detached or unborn). A
// provisional repository, still being scanned, has no HEAD yet.
pub fn gitHeadExtra(repo: git.Repository) usize {
    if (repo.branch.len == 0) return 0;
    for (repo.branches) |name| {
        if (std.mem.eql(u8, name, repo.branch)) return 0;
    }
    return 1;
}

pub fn gitBranchRowCount(repo: git.Repository) usize {
    return repo.branches.len + gitHeadExtra(repo);
}

pub fn gitBranchRow(repo: git.Repository, i: usize) GitBranchRow {
    const extra = gitHeadExtra(repo);
    if (i < extra) return .{ .name = repo.branch, .current = true };
    const name = repo.branches[i - extra];
    return .{ .name = name, .current = std.mem.eql(u8, name, repo.branch) };
}

/// What a row of the Git card is: the repository (it opens the root), one of
/// its branches, or why Git is not shown for it.
pub const GitRow = union(enum) { repository, branch: usize, reason };

/// Rows of the card: the repository, then its branches, or the reason Files
/// does not query it. Creating a branch is in the New menu; the card is about
/// where the repository stands.
pub fn gitRowCount(self: *App) usize {
    if (gitUnavailable(self) != null) return 2;
    const repo = self.foundRepository() orelse return 0;
    return 1 + gitBranchRowCount(repo);
}

pub fn gitRowKind(self: *App, i: usize) GitRow {
    if (i == 0) return .repository;
    return if (gitUnavailable(self) != null) .reason else .{ .branch = i - 1 };
}

/// Rows share the Places pitch, so the sections read as one list.
fn gitRowPitch(self: *App) f64 {
    return @floatFromInt(self.placeStep());
}

pub fn gitCardHeight(self: *App) f64 {
    if (!gitCardShown(self)) return 0;
    return @as(f64, @floatFromInt(self.gitRowCount())) * gitRowPitch(self) + 2 * git_card_pad;
}

const git_card_pad: f64 = 4;

pub fn gitCard(self: *App) header.Rect {
    const layout = self.sidebarLayout();
    const card = layout.cards[@backingInt(@import("app_model.zig").SidebarSection.git)];
    return .{
        .x = 10,
        .y = @floatFromInt(card.y + card.header_height),
        .w = @floatFromInt(self.sidebarWidth() - 20 - self.scrollbarGutter()),
        .h = self.gitCardHeight(),
    };
}

/// One row's box, the same for painting, the proximity light and hits.
/// Rows fill their pitch, so neighbours share a boundary like Places rows.
pub fn gitRowRect(self: *App, i: usize) header.Rect {
    const card = self.gitCard();
    const pitch = gitRowPitch(self);
    return .{
        .x = 10,
        .y = card.y + git_card_pad + @as(f64, @floatFromInt(i)) * pitch,
        .w = @floatFromInt(self.sidebarWidth() - 20 - (if (self.sidebarScrollbar() != null) self.scrollbarGutter() else @as(i32, 0))),
        .h = pitch,
    };
}

/// The visible body of the expanded Git card, which clips rows and their light.
fn gitBodyClip(self: *App) ?header.Rect {
    const layout = self.sidebarLayout();
    const card = layout.cards[@backingInt(@import("app_model.zig").SidebarSection.git)];
    if (!card.visible or !card.expanded or card.body_height <= 0) return null;
    // The gutter belongs to the clip only while the sidebar's scrollbar
    // exists — the rows are painted without it otherwise, and their edges
    // must stay hit-testable.
    const gutter: i32 = if (self.sidebarScrollbar() != null) self.scrollbarGutter() else 0;
    return .{
        .x = 8,
        .y = @floatFromInt(card.y + card.header_height),
        .w = @floatFromInt(@max(0, self.sidebarWidth() - gutter - 8)),
        .h = @floatFromInt(card.body_height),
    };
}

/// The Git row under the pointer, from the rects the rows are painted in.
pub fn gitRowAt(self: *App, x: f64, y: f64) ?usize {
    if (!gitCardShown(self)) return null;
    const clip = gitBodyClip(self) orelse return null;
    if (!clip.contains(x, y)) return null;
    if (self.sidebarScrollbar()) |bar| {
        if (bar.overTrack(@floatCast(x), @floatCast(y))) return null;
    }
    for (0..self.gitRowCount()) |i| {
        if (self.gitRowRect(i).contains(x, y)) return i;
    }
    return null;
}

/// The proximity light's box inside row `i`, as Places draws it.
pub fn gitRowLight(self: *App, i: usize) header.Rect {
    const row = self.gitRowRect(i);
    const inset: f64 = 10;
    const content_width = self.sidebarContentWidth();
    return .{ .x = inset, .y = row.y + 2, .w = @max(0, content_width - inset * 2), .h = @max(0, row.h - 4) };
}

/// The light's clip, for damage: the card body.
pub fn gitLightClip(self: *App) ?header.Rect {
    return gitBodyClip(self);
}

pub fn openGitRow(self: *App, i: usize) void {
    if (gitUnavailable(self)) |off| {
        switch (gitRowKind(self, i)) {
            .repository => if (off.root.len > 0) self.navigate(off.root),
            else => self.setStatusNotice(off.why.explanation(), true),
        }
        return;
    }
    const repo = self.foundRepository() orelse return;
    switch (gitRowKind(self, i)) {
        .repository => self.navigate(repo.root),
        .branch => |index| {
            if (index >= gitBranchRowCount(repo)) return;
            const branch = gitBranchRow(repo, index);
            if (!branch.current) @import("app_git.zig").switchBranch(self, branch.name, false);
        },
        .reason => {},
    }
}

pub fn renderGitSidebar(self: *App, cr: *c.cairo_t, content_width: f64) void {
    const off = gitUnavailable(self);
    const repo: git.Repository = self.foundRepository() orelse if (off) |root| git.Repository{ .root = root.root } else return;
    const clip = gitBodyClip(self) orelse return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, clip.x, clip.y, clip.w, clip.h);
    c.cairo_clip(cr);
    const right = content_width - 18;
    const foreground = ui_theme.global.sidebarForeground();
    const metrics = fontMetrics(cr, shell_ui.textSize());
    const light_radius = ui_theme.global.app_sidebar_item_radius;
    for (0..self.gitRowCount()) |i| {
        const row = self.gitRowRect(i);
        const baseline = row.y + (row.h - metrics.ascent - metrics.descent) / 2 + metrics.ascent;
        // The repository row is a place: it is active while its root is shown.
        if (i == 0 and std.mem.eql(u8, self.history.current, repo.root)) {
            shell_ui.drawSidebarSelected(cr, .{ .x = @floatCast(row.x), .y = @floatCast(row.y), .w = @floatCast(row.w), .h = @floatCast(row.h) });
        }
        const light = self.gitRowLight(i);
        shell_ui.drawProximityGlow(
            cr,
            .{ .x = @floatCast(light.x), .y = @floatCast(light.y), .w = @floatCast(light.w), .h = @floatCast(light.h) },
            light_radius,
            .{ .x = self.mouse_x, .y = self.mouse_y },
            .{ .x = @floatCast(clip.x), .y = @floatCast(clip.y), .w = @floatCast(clip.w), .h = @floatCast(clip.h) },
        );
        setSource(cr, foreground);
        switch (gitRowKind(self, i)) {
            .reason => {
                setSource(cr, withAlpha(foreground, 0.7));
                drawEllipsis(cr, off.?.why.short(), 50, baseline, @max(0, right - 50), shell_ui.statusSize(), false);
            },
            .repository => {
                if (shell_ui.Layer.begin(cr, .{ .x = 23, .y = @floatCast(row.y + (row.h - 20) / 2), .w = 20, .h = 20 })) |icon_layer| {
                    var layer = icon_layer;
                    layer.renderer.drawIcon(0, 0, 20, 20, .{ .id = .git_branch, .color = foreground });
                    layer.finish();
                }
                drawEllipsis(cr, std.fs.path.basename(repo.root), 50, baseline, @max(0, right - 50), shell_ui.textSize(), false);
            },
            .branch => |index| {
                const branch = gitBranchRow(repo, index);
                var counts_width: f64 = 0;
                if (branch.current) {
                    if (shell_ui.Layer.begin(cr, .{ .x = 26, .y = @floatCast(row.y + (row.h - 14) / 2), .w = 14, .h = 14 })) |icon_layer| {
                        var layer = icon_layer;
                        layer.renderer.drawIcon(0, 0, 14, 14, .{ .id = .checkmark, .color = foreground });
                        layer.finish();
                    }
                    if (repo.upstream) {
                        var counts_buf: [80]u8 = undefined;
                        const counts = std.fmt.bufPrint(&counts_buf, "↑{d}  ↓{d}", .{ repo.ahead, repo.behind }) catch "";
                        counts_width = measureText(cr, counts, shell_ui.statusSize(), false);
                        setSource(cr, withAlpha(foreground, 0.7));
                        drawText(cr, counts, right - counts_width, baseline, shell_ui.statusSize(), false);
                        setSource(cr, foreground);
                    }
                }
                var detached_buf: [40]u8 = undefined;
                const label = if (branch.current and std.mem.eql(u8, branch.name, "(detached)")) i18n.fmt(&detached_buf, tr("Detached {count}"), .{ .count = repo.oid[0..@min(7, repo.oid.len)] }) catch "Detached" else branch.name;
                drawEllipsis(cr, label, 50, baseline, @max(0, right - counts_width - 56), shell_ui.textSize(), branch.current);
            },
        }
    }
}

pub fn renderGitStatus(self: *App, cr: *c.cairo_t, item: ViewItem, y: f64) void {
    const column = self.listColumn(1);
    const x = column.x + 4;
    const status = item.git_status;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, column.x, y, column.w, @floatFromInt(self.cardHeight()));
    c.cairo_clip(cr);
    if (status != .clean) {
        roundedRect(cr, x, y + 5, 26, @as(f64, @floatFromInt(self.cardHeight())) - 10, 5);
        const tint = if (status == .deleted or status == .conflict) ui_theme.global.danger else ui_theme.global.accent;
        setSource(cr, withAlpha(tint, 0.25));
        c.cairo_fill(cr);
    }
    setSource(cr, ui_theme.global.window_fg);
    drawText(cr, status.label(), x + (26 - measureText(cr, status.label(), shell_ui.textSize(), true)) / 2, y + self.listBaseline(), shell_ui.textSize(), true);
    if (item.git_lines) |lines| {
        if (lines.added == 0 and lines.removed == 0) return;
        var buf: [32]u8 = undefined;
        var pen = x + 36;
        if (lines.added > 0) {
            const label = std.fmt.bufPrint(&buf, "+{d}", .{lines.added}) catch "";
            setSource(cr, ui_theme.global.app_git_added);
            drawText(cr, label, pen, y + self.listBaseline(), shell_ui.textSize(), false);
            pen += measureText(cr, label, shell_ui.textSize(), false) + 8;
        }
        if (lines.removed > 0) {
            const label = std.fmt.bufPrint(&buf, "−{d}", .{lines.removed}) catch "";
            setSource(cr, ui_theme.global.danger);
            drawText(cr, label, pen, y + self.listBaseline(), shell_ui.textSize(), false);
        }
    }
}
