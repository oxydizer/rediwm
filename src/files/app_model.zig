//! Files view model: the enums and records the App and its parts share.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const anim = @import("ui").anim;
const c = @import("c_gfx");
const git = @import("git.zig");
const deletion = @import("../delete_dialog.zig");
const header = @import("header.zig");
const IconId = @import("ui").layout.IconId;
const open_with = @import("open_with.zig");
const properties = @import("properties.zig");
const trash_properties = @import("trash_properties.zig");
const Editor = @import("editor.zig").Editor;
const archive_create_dialog = @import("archive_create_dialog.zig");

pub const DeviceOp = struct { id: []u8, unmount: bool, open: bool, navigation: u32 };

pub const MenuKind = enum { new, sort, filter, file, background, sidebar, device, chooser_filter, app, details, search_scope };
pub const PlaceAction = enum {
    open,
    open_window,
    empty_trash,
    clear_history,
    unpin,
    remove_pin,
    rename_bookmark,
    unlock_bookmarks,
    lock_bookmarks,
    restore_default_bookmarks,
    paste_folder,
    properties,
    mount,
    eject,

    pub fn label(self: PlaceAction) []const u8 {
        return switch (self) {
            .open => tr("Open"),
            .open_window => tr("Open in New Window"),
            .empty_trash => tr("Empty Trash…"),
            .clear_history => tr("Clear History"),
            .unpin => tr("Unpin"),
            .remove_pin => tr("Remove from Places"),
            .rename_bookmark => tr("Rename Bookmark…"),
            .unlock_bookmarks => tr("Unlock Bookmarks"),
            .lock_bookmarks => tr("Lock Bookmarks"),
            .restore_default_bookmarks => tr("Restore Default Bookmarks"),
            .paste_folder => tr("Paste into Folder"),
            .properties => tr("Properties"),
            .mount => tr("Mount"),
            .eject => tr("Eject"),
        };
    }
};
pub const FileAction = enum {
    open,
    run,
    open_with,
    add_application,
    extract,
    extract_to,
    cut,
    copy,
    paste,
    paste_into_folder,
    rename,
    new_folder_from_selection,
    create_archive,
    trash,
    /// In the Trash: put the entry back, or remove it for good.
    restore,
    delete_permanently,
    remove_from_history,
    size,
    properties,
    /// Git View: commit the selected files (`app_git.zig`).
    commit_selected,
    /// Git View: the folder holding a changed file listed from deeper down.
    open_containing_folder,
    /// Git View: the file beside its committed version, in the editor.
    view_changes,
    pub fn label(self: FileAction) []const u8 {
        return switch (self) {
            .open => tr("Open"),
            .run => tr("Run"),
            .open_with => tr("Open With…"),
            .add_application => tr("Add to applications"),
            .extract => tr("Extract"),
            .extract_to => tr("Extract to…"),
            .cut => tr("Cut"),
            .copy => tr("Copy"),
            .paste => tr("Paste"),
            .paste_into_folder => tr("Paste into Folder"),
            .rename => tr("Rename"),
            .new_folder_from_selection => tr("Group in New Folder…"),
            .create_archive => tr("Create Archive…"),
            .trash => tr("Move to Trash"),
            .restore => tr("Restore"),
            .delete_permanently => tr("Delete Permanently"),
            .remove_from_history => tr("Remove from History"),
            .size => tr("Calculate size"),
            .properties => tr("Properties"),
            .commit_selected => tr("Commit selected files…"),
            .open_containing_folder => tr("Open containing folder"),
            .view_changes => tr("View changes"),
        };
    }
    pub fn icon(self: FileAction) IconId {
        return switch (self) {
            .open => .chevron_right,
            .run => .play,
            .open_with => .grid,
            .add_application => .plus,
            .extract, .extract_to, .new_folder_from_selection, .create_archive => .folder,
            .cut => .cut,
            .copy => .copy,
            .paste, .paste_into_folder => .paste,
            .rename => .edit,
            .trash, .delete_permanently, .remove_from_history => .trash,
            .restore => .undo,
            .size, .properties => .view_list,
            .commit_selected => .git_branch,
            .open_containing_folder => .folder,
            .view_changes => .edit,
        };
    }
};
pub const Sort = enum { name, name_desc, size, modified, type, size_asc, modified_asc, type_desc };

/// The first-class sections in the Files sidebar, in display order.
/// (Transfers are the shell's Transfers panel.)
pub const SidebarSection = enum(u2) {
    places,
    disks,
    git,
};
pub const sidebar_sections = std.enums.values(SidebarSection).len;

/// Shared geometry for one sidebar accordion card.
pub const SidebarCardGeometry = struct {
    y: i32,
    header_height: i32,
    body_height: i32,
    visible: bool,
    expanded: bool,

    pub fn height(self: SidebarCardGeometry) i32 {
        if (!self.visible) return 0;
        return self.header_height + (if (self.expanded) self.body_height else 0);
    }
};

/// Vertical layout contract shared by all sidebar cards.
pub const SidebarLayout = struct {
    pub const header_height: i32 = 32;
    pub const gap: i32 = 8;

    cards: [sidebar_sections]SidebarCardGeometry,

    /// Positions visible cards in section order. Every expanded card
    /// receives its body height independently.
    pub fn init(
        top: i32,
        body_heights: [sidebar_sections]i32,
        visible: [sidebar_sections]bool,
        expanded_sections: [sidebar_sections]bool,
    ) SidebarLayout {
        var result: SidebarLayout = .{ .cards = undefined };
        var y = top;

        for (0..sidebar_sections) |i| {
            const expanded = visible[i] and
                (i == @backingInt(SidebarSection.places) or expanded_sections[i]);
            const card: SidebarCardGeometry = .{
                .y = y,
                .header_height = header_height,
                .body_height = body_heights[i],
                .visible = visible[i],
                .expanded = expanded,
            };
            result.cards[i] = card;
            if (visible[i]) y += card.height() + gap;
        }

        return result;
    }
};

pub const SelectionFade = @import("ui").hover_glide.Fade;

// Titlebar timing, with a rectangle that also fits labelled toolbar buttons.
pub const ToolbarHover = struct {
    geometry: [4]anim.Anim = @splat(.{}),
    alpha: anim.Anim = .{ .property = .opacity },
    frame: [4]f32 = @splat(0),
    opacity: f32 = 0,

    pub fn step(self: *ToolbarHover, now: i64, target: ?header.Rect, pixel: f32) bool {
        if (target) |found| {
            const values = [4]f32{ @floatCast(found.x), @floatCast(found.y), @floatCast(found.w), @floatCast(found.h) };
            for (&self.geometry, values) |*animation, value| {
                if (self.alpha.value(now) <= 0.01) animation.cancel(value) else if (animation.to != value)
                    animation.retargetTo(now, value, anim.curveFor(.hover_glide));
            }
        }
        const opacity: f32 = if (target != null) 1 else 0;
        if (self.alpha.to != opacity) self.alpha.retargetTo(now, opacity, anim.curveFor(.titlebar_chip_fade));
        const old_frame = self.frame;
        const old_opacity = self.opacity;
        for (&self.geometry, &self.frame) |*animation, *value| {
            value.* = if (animation.settled(now)) animation.value(now) else @round(animation.value(now) / pixel) * pixel;
        }
        const quantum = anim.rasterAlphaQuantum();
        self.opacity = if (self.alpha.settled(now)) self.alpha.value(now) else @round(self.alpha.value(now) / quantum) * quantum;
        return (old_opacity > 0 or self.opacity > 0) and
            (old_opacity != self.opacity or !std.meta.eql(old_frame, self.frame));
    }

    pub fn active(self: ToolbarHover, now: i64) bool {
        if (!self.alpha.settled(now)) return true;
        for (self.geometry) |animation| if (!animation.settled(now)) return true;
        return false;
    }
};

pub const SearchIncarnation = struct {
    device: u64,
    inode: u64,
    birthtime_valid: bool,
    seconds: i64,
    nanoseconds: i64,

    pub fn fromResult(result: @import("worker.zig").Item) SearchIncarnation {
        return .{
            .device = result.device_id,
            .inode = result.inode_id,
            .birthtime_valid = result.birthtime_valid,
            .seconds = if (result.birthtime_valid) result.birthtime_sec else result.ctime_sec,
            .nanoseconds = if (result.birthtime_valid) result.birthtime_nsec else result.ctime_nsec,
        };
    }
};

pub const ViewItem = struct {
    search_incarnation: ?SearchIncarnation = null,
    search_session: u64 = 0,
    search_generation: u64 = 0,
    entry_key: ?@import("sizetree.zig").Key = null,
    directory_key: ?@import("sizetree.zig").Key = null,
    git_status: git.Status = .clean,
    git_lines: ?git.LineCounts = null,
    transfer_stub: bool = false,
    transfer_ghost: bool = false,
    transfer_entry_id: ?@import("io_tree.zig").EntryId = null,
    /// The service job a ghost row comes from (`app_ghosts.zig`); 0 for none.
    transfer_job_id: u64 = 0,
    transfer_state: ?@import("ops.zig").TransferEntryState = null,
    transfer_bytes: ?u64 = null,
    transfer_total_bytes: ?u64 = null,
    transfer_progress: ?f64 = null,
    missing: bool = false,
    name: []const u8,
    /// Path from the listed folder, shown instead of `name` in the Git view's
    /// flat list. `name` stays the file's own name: renaming and opening use it.
    label: []const u8 = "",
    sort_key: ?[]const u8 = null,
    path: []const u8,
    is_dir: bool,
    is_symlink: bool,
    is_broken: bool,
    bytes: i64,
    mtime: i64,
    opened: i64 = 0,
    mode: c.mode_t = 0,
    owner_uid: c.uid_t = 0,
    permissions_text: []const u8 = "",
    icon_name: []const u8,
    icon_candidates: []const []const u8 = &.{},
    selected: bool = false,
    selection_fill: SelectionFade = .{},
    selection_border: SelectionFade = .{},
    selected_before_band: bool = false,

    /// What the Name column shows and sorts by.
    pub fn text(self: ViewItem) []const u8 {
        return if (self.label.len > 0) self.label else self.name;
    }
};

/// The part of the view the last thumbnail request described.
pub const ThumbRequest = struct {
    revision: u64 = std.math.maxInt(u64),
    row0: i32 = 0,
    row1: i32 = 0,
    cols: i32 = 0,
    size: @import("thumbs.zig").RasterSize = .compact,
};

pub const Focus = enum {
    terminal,
    file_view,
    location_bar,
    search,
    filename,
    chooser_accept,
    chooser_cancel,
    chooser_filter,
    chooser_choice,
};

pub const DialogKind = enum {
    torrent_source,
    torrent_destination,
    terminal_close,
    /// Closing the last window while service jobs run (`app_quit.zig`).
    quit_jobs,
    new_folder,
    new_folder_from_selection,
    new_file,
    new_branch,
    rename,
    trash_confirm,
    bookmark_label,
    conflict,
    open_with,
    properties,
    trash_properties,
    /// Switching branches would carry changed files along: ask first.
    git_switch,
    /// "Commit changes" (`git_commit_dialog.zig`).
    git_commit,
    create_archive,
    archive_password,
};

pub const ArchivePasswordState = struct {
    allocator: std.mem.Allocator,
    archive_tag: u64,
    password: @import("ui").widgets.secret_input.Input,
    revealed: bool = false,
    retrying_wrong_password: bool = false,
    placement: @import("ui").widgets.dialog.Placement = .{},

    pub fn deinit(self: *ArchivePasswordState) void {
        self.password.clear();
        self.allocator.free(self.password.storage);
        self.password.len = 0;
        self.password.cursor = 0;
    }
};

/// Incarnations in the same order as the dialog's owned paths.
pub const SearchDialogTargets = struct {
    session: u64,
    generation: u64,
    incarnations: []SearchIncarnation,
};

pub const Dialog = struct {
    buttons: @import("app_dialog_buttons.zig").Controls = .{},
    kind: DialogKind,
    edit: Editor = .{},
    title: []const u8,
    target_path: ?[]u8 = null,
    search_targets: ?SearchDialogTargets = null,
    folder_selection: ?@import("app_folder_selection.zig").Selection = null,
    conflict_name: ?[]u8 = null,
    manager_conflict_id: ?u64 = null,
    /// The conflict belongs to a service job (`app_transfers.zig`).
    service_conflict: bool = false,
    conflict_can_merge: bool = false,
    /// Owned: where the conflicting item would go.
    conflict_destination: ?[]u8 = null,
    /// The service job the conflict belongs to.
    conflict_job_id: u64 = 0,
    /// "Apply to all": the answer also settles the job's later conflicts.
    conflict_apply_all: bool = false,
    deletion: deletion.State = .{},
    applications: ?open_with.State = null,
    properties: ?properties.State = null,
    trash_properties: ?trash_properties.State = null,
    git_commit: ?@import("git_commit_dialog.zig").State = null,
    archive_create: ?archive_create_dialog.State = null,
    archive_password: ?ArchivePasswordState = null,
    /// `git_switch`: the files that would come along.
    git_changed: usize = 0,
};

pub const RenameCard = struct { panel: header.Rect, field: header.Rect, confirm: header.Rect, cancel: header.Rect };
