//! Tests for the Files App: layout, hit testing, hover, scrolling and sidebar.

const std = @import("std");
const App = @import("app.zig").App;
const scrollbar = @import("ui").widgets.scrollbar;
const anim = @import("ui").anim;
const c = @import("c_gfx");
const io_coordinator = @import("io_coordinator.zig");
const io_service = @import("io_service.zig");
const io_resource_ledger = @import("io_resource_ledger.zig");
const app_model = @import("app_model.zig");
const app_dialogs = @import("app_dialogs.zig");
const worker_mod = @import("worker.zig");
const history_mod = @import("history.zig");
const recent = @import("recent.zig");
const volumes_mod = @import("../storage/volumes.zig");
const icons = @import("../icon_cache.zig");
const deletion = @import("../delete_dialog.zig");
const header = @import("header.zig");
const ui_theme = @import("ui").theme;
const pins_mod = @import("pins.zig");
const column_labels = App.column_labels;
const places = App.places;
const places_start = App.places_start;
const pin_base = App.pin_base;
const MenuKind = @import("app_model.zig").MenuKind;
const FileAction = @import("app_model.zig").FileAction;
const Sort = @import("app_model.zig").Sort;
const ViewItem = @import("app_model.zig").ViewItem;
const nowMs = @import("app_draw.zig").nowMs;
const clipDamage = @import("app_draw.zig").clipDamage;
const measureText = @import("app_draw.zig").measureText;

test "conflict shortcuts require Alt and respect available actions" {
    const shortcut = app_dialogs.conflictShortcut;

    try std.testing.expectEqual(@as(?app_dialogs.ConflictAction, null), shortcut(c.XKB_KEY_s, false, true));
    try std.testing.expectEqual(@as(?app_dialogs.ConflictAction, null), shortcut(c.XKB_KEY_m, false, true));
    try std.testing.expectEqual(@as(?app_dialogs.ConflictAction, null), shortcut(c.XKB_KEY_r, false, true));
    try std.testing.expectEqual(@as(?app_dialogs.ConflictAction, null), shortcut(c.XKB_KEY_c, false, true));

    try std.testing.expectEqual(@as(?app_dialogs.ConflictAction, .skip), shortcut(c.XKB_KEY_s, true, true));
    try std.testing.expectEqual(@as(?app_dialogs.ConflictAction, .merge), shortcut(c.XKB_KEY_m, true, true));
    try std.testing.expectEqual(@as(?app_dialogs.ConflictAction, .rename), shortcut(c.XKB_KEY_r, true, true));
    try std.testing.expectEqual(@as(?app_dialogs.ConflictAction, .cancel), shortcut(c.XKB_KEY_c, true, true));
    try std.testing.expectEqual(@as(?app_dialogs.ConflictAction, null), shortcut(c.XKB_KEY_m, true, false));
}

test "grid hit testing respects gutters, scrolling and responsive columns" {
    var app = App{
        .allocator = std.testing.allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = std.testing.allocator, .current = "/" },
        .home_dir = "/",
        .items_arena = undefined,
    };
    app.w = 960;
    app.h = 640;
    app.list_view = false;
    app.scroll_y = 0;
    var items: [20]ViewItem = undefined;
    app.items = .fromOwnedSlice(&items);
    try std.testing.expectEqual(@as(i32, 3), app.columns());
    try std.testing.expectEqual(@as(i32, 42), app.contentTop());
    const top = @as(f64, @floatFromInt(app.viewTop() + app.itemInset()));
    try std.testing.expectEqual(@as(?usize, 0), app.itemAt(250, top + 26));
    try std.testing.expectEqual(@as(?usize, 1), app.itemAt(490, top + 26));
    // Cards are 72 px tall on an 80 px pitch.
    try std.testing.expectEqual(@as(?usize, 3), app.itemAt(250, top + 108));
    try std.testing.expectEqual(@as(?usize, null), app.itemAt(220, top + 26));
    try std.testing.expectEqual(@as(?usize, null), app.itemAt(450, top + 26));
    try std.testing.expectEqual(@as(?usize, null), app.itemAt(250, top + 76));
    app.scroll_y = 80;
    try std.testing.expectEqual(@as(?usize, 3), app.itemAt(250, top + 26));
    app.scroll_y = 0;
    // A shorter window leaves the last row out of view, so revealing it
    // scrolls (the single navigation row freed 40 px of viewport).
    app.resize(960, 400);
    app.revealIndex(19);
    try std.testing.expect(app.scroll_y > 0);
    app.resize(360, 240);
    try std.testing.expectEqual(@as(i32, 0), app.sidebarWidth());
    try std.testing.expectEqual(@as(i32, 1), app.columns());
    app.scroll_y = 0;
    try std.testing.expectEqual(@as(?usize, 1), app.itemAt(30, 180));
    try std.testing.expectEqual(@as(i32, 42), app.contentTop());
    app.list_view = true;
    try std.testing.expectEqual(app.contentTop() + 30, app.viewTop());
    try std.testing.expectEqual(@as(i32, 32), app.rowHeight());
}

test "large recursive search projections preserve listing allocator ownership" {
    const allocator = std.heap.c_allocator;
    var source = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer source.deinit();
    const mem = source.allocator();

    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/" },
        .home_dir = "/",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .recursive_search_active = true,
    };
    defer app.items_arena.deinit();
    defer app.items.deinit(app.listingAllocator());
    defer app.search.text.deinit(allocator);
    defer app.recursive_results.deinit(allocator);

    for (0..5001) |i| {
        const name = try std.fmt.allocPrint(mem, "needle-{d}.txt", .{i});
        const path = try std.fmt.allocPrint(mem, "/root/{s}", .{name});
        try app.recursive_results.append(allocator, .{
            .name = name,
            .label = name,
            .path = path,
            .is_dir = false,
            .is_symlink = false,
            .is_broken = false,
            .bytes = 0,
            .mtime = 0,
            .icon_name = "",
        });
    }

    for ([_][]const u8{ "n", "ne", "needle", "needle-1", "needle" }) |query| {
        app.search.text.clearRetainingCapacity();
        try app.search.text.appendSlice(allocator, query);
        app.rebuildView();
        if (!std.mem.eql(u8, query, "needle-1")) {
            try std.testing.expectEqual(@as(usize, 5001), app.items.items.len);
            try std.testing.expect(app.items.capacity * @sizeOf(ViewItem) >= 256 * 1024);
        } else {
            try std.testing.expectEqual(@as(usize, 1111), app.items.items.len);
        }
    }

    app.recursive_results.clearRetainingCapacity();
    app.rebuildView();
    try std.testing.expectEqual(@as(usize, 0), app.items.items.len);
}

test "search and sorting preserve visible selection across snapshot rebuilds" {
    const allocator = std.testing.allocator;
    var source = [_]worker_mod.Item{
        .{ .name = "zeta.txt", .path = "/zeta.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 200, .mtime = 1, .icon_name = "" },
        .{ .name = "alpha.txt", .path = "/alpha.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 10, .mtime = 2, .icon_name = "" },
        .{ .name = "Documents", .path = "/Documents", .is_dir = true, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 3, .icon_name = "" },
    };
    var snap = worker_mod.Snapshot{ .arena = undefined, .request_id = 1, .dir = "/", .items = &source };
    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = std.testing.allocator, .current = "/" },
        .home_dir = "/",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .snapshot = &snap,
    };
    defer app.items_arena.deinit();
    defer app.items.deinit(allocator);
    defer app.search.text.deinit(allocator);
    app.rebuildView();
    try std.testing.expectEqualStrings("Documents", app.items.items[0].name);
    app.items.items[1].selected = true;
    app.focused_index = 1;
    app.selection_anchor = 1;
    app.last_click_index = 2;
    app.last_click_time = 1234;
    app.sort_mode = .size;
    app.rebuildView();
    try std.testing.expectEqualStrings("zeta.txt", app.items.items[1].name);
    try std.testing.expectEqual(@as(?usize, 2), app.focused_index);
    try std.testing.expect(app.items.items[2].selected);
    try std.testing.expectEqual(@as(?usize, 1), app.last_click_index);
    try std.testing.expectEqual(@as(i64, 1234), app.last_click_time);
    try app.search.text.appendSlice(allocator, "ALPHA");
    app.rebuildView();
    try std.testing.expectEqual(@as(usize, 1), app.items.items.len);
    try std.testing.expect(app.items.items[0].selected);
    try std.testing.expectEqual(@as(?usize, null), app.last_click_index);
    app.folders_only = true;
    app.rebuildView();
    try std.testing.expectEqual(@as(usize, 0), app.items.items.len);
    try std.testing.expectEqual(@as(?usize, null), app.focused_index);
    app.search.text.clearRetainingCapacity();
    app.rebuildView();
    try std.testing.expectEqualStrings("Documents", app.items.items[0].name);

    // A virtual transfer directory must not leak entries from the retained
    // filesystem snapshot into its manifest-backed listing.
    const browse_root = try allocator.dupe(u8, "/destination/root/sub");
    defer allocator.free(browse_root);
    app.transfer_browse_root = browse_root;
    app.rebuildView();
    try std.testing.expectEqual(@as(usize, 0), app.items.items.len);
}

test "Unicode folder filtering and sorting retain folder size and date rules" {
    const listing = @import("app_listing.zig");
    var app: App = .{ .allocator = std.testing.allocator, .io = undefined, .environ = undefined, .theme_cfg = undefined, .worker = undefined, .history = .{ .allocator = std.testing.allocator, .current = "/" }, .home_dir = "/", .items_arena = undefined };
    defer app.search.text.deinit(app.allocator);
    const source: worker_mod.Item = .{ .name = "CÁMARA — Терминал", .path = "/name", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 10, .mtime = 20, .icon_name = "" };
    for ([_][]const u8{ "camara", "Cámara", "терм", "ТЕРМ" }) |query| {
        app.search.text.clearRetainingCapacity();
        try app.search.text.appendSlice(app.allocator, query);
        try std.testing.expect(app.matches(source));
    }
    var a: ViewItem = .{ .name = "z", .path = "/z", .sort_key = "a", .is_dir = true, .is_symlink = false, .is_broken = false, .bytes = 10, .mtime = 40, .icon_name = "" };
    var b: ViewItem = .{ .name = "a", .path = "/a", .sort_key = "z", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 100, .mtime = 30, .icon_name = "" };
    try std.testing.expect(listing.lessThan(.name, a, b));
    try std.testing.expect(listing.lessThan(.size, a, b));
    try std.testing.expect(listing.lessThan(.modified, a, b));
    try std.testing.expect(!listing.lessThan(.modified, b, a));
    try std.testing.expect(listing.lessThan(.modified_asc, a, b));
    try std.testing.expect(!listing.lessThan(.modified_asc, b, a));
    a.is_dir = false;
    try std.testing.expect(listing.lessThan(.modified, a, b));
    try std.testing.expect(listing.lessThan(.modified_asc, b, a));
    try std.testing.expect(listing.lessThan(.name, a, b));
    try std.testing.expect(listing.lessThan(.name_desc, b, a));
    try std.testing.expect(listing.lessThan(.size, b, a));
    b.bytes = a.bytes;
    try std.testing.expect(listing.lessThan(.size, a, b));
}

test "context menu stays inside the client and keyboard activation closes it" {
    var app = App{
        .allocator = std.testing.allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = std.testing.allocator, .current = "/" },
        .home_dir = "/",
        .items_arena = undefined,
    };
    app.w = 360;
    for ([_]i32{ 240, 600 }) |height| {
        app.h = height;
        for ([_]MenuKind{ .file, .background }) |kind| {
            app.openMenu(kind, 359, @floatFromInt(height - 1));
            try std.testing.expect(app.menu_x >= 0 and app.menu_x + app.menuWidth() <= 360);
            try std.testing.expect(app.menu_y >= 0 and app.menu_y + app.menuHeight() <= @as(f64, @floatFromInt(height)));
            try std.testing.expectEqual(@as(?usize, null), app.menuHit(app.menu_x - 1, app.menu_y + 10));
            for (0..app.menuLabels().len) |i| {
                const row = app.menuRowRect(i);
                try std.testing.expectEqual(@as(?usize, i), app.menuHit(row.x + 20, row.y + row.h / 2));
                if (app.menuSeparatorBefore(i)) {
                    try std.testing.expectEqual(@as(?usize, null), app.menuHit(row.x + 20, row.y - 5));
                }
            }
        }
    }
    app.dialog = null;
    app.handleKey(c.XKB_KEY_Down, "");
    try std.testing.expectEqual(@as(usize, 1), app.menu_selected);
    app.handleKey(c.XKB_KEY_Escape, "");
    try std.testing.expectEqual(@as(?MenuKind, null), app.menu);
}

pub fn testApp() !App {
    return .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .environ = undefined,
        .theme_cfg = .{ .theme_name = "", .base_dirs = &.{} },
        .worker = undefined,
        .history = try history_mod.History.init(std.testing.allocator, "/tmp"),
        .home_dir = "/tmp",
        .items_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
    };
}

pub fn testItems(app: *App, count: usize) !void {
    for (0..count) |i| {
        const name = try std.fmt.allocPrint(app.items_arena.allocator(), "file-{d}.txt", .{i});
        try app.items.append(app.allocator, .{ .name = name, .path = name, .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = @intCast(i), .mtime = @intCast(i), .icon_name = "" });
    }
}

test "Delete shortcuts set permanent deletion mode only for Shift+Delete" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 1);

    app.focused_index = 0;
    app.handleKey(c.XKB_KEY_Delete, "");
    try std.testing.expect(app.dialog != null);
    try std.testing.expect(!app.dialog.?.deletion.permanent);

    app.closeDialog();
    app.shift = true;
    app.handleKey(c.XKB_KEY_Delete, "");
    try std.testing.expect(app.dialog != null);
    try std.testing.expect(app.dialog.?.deletion.permanent);
}

test "transfer ghosts have no file actions or folder-size affordance" {
    var app = try testApp();
    defer app.deinit();

    const mem = app.items_arena.allocator();
    try app.items.append(app.allocator, .{
        .name = try mem.dupe(u8, "pending-folder"),
        .path = try mem.dupe(u8, "/tmp/pending-folder"),
        .is_dir = true,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 0,
        .mtime = 0,
        .icon_name = "folder",
        .selected = true,
        .transfer_ghost = true,
        .transfer_state = .pending,
        .missing = true,
    });
    app.focused_index = 0;

    try std.testing.expectEqual(@as(usize, 0), app.fileActions().len);
    app.openMenu(.file, 20, 20);
    try std.testing.expect(app.menu == null);
    try std.testing.expect(app.sizeButtonRect(0) == null);

    app.toggleFolderSize(0);
    try std.testing.expect(!app.folderSizeClickable(app.items.items[0]));
    try std.testing.expect(app.folderSizeInfo(app.items.items[0]).status == .unknown);
    try std.testing.expect(app.dirsize_pool == null);

    // A completed manifest entry is no longer a ghost and remains actionable.
    try app.items.append(app.allocator, .{
        .name = try mem.dupe(u8, "completed.txt"),
        .path = try mem.dupe(u8, "/tmp/completed.txt"),
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 12,
        .mtime = 0,
        .icon_name = "text-x-generic",
        .selected = true,
        .transfer_state = .completed,
    });
    try std.testing.expect(app.fileActions().len > 0);
    app.openMenu(.file, 20, 20);
    try std.testing.expectEqual(@as(?MenuKind, .file), app.menu);
}

test "archive member context menu offers export for files and directory subtrees" {
    var app = try testApp();
    defer app.deinit();
    try app.history.navigateLocation("/tmp/package.zip/nested", "/tmp/package.zip".len);

    const mem = app.items_arena.allocator();
    try app.items.append(app.allocator, .{
        .name = try mem.dupe(u8, "payload.txt"),
        .path = try mem.dupe(u8, "/tmp/package.zip/nested/payload.txt"),
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 7,
        .mtime = 0,
        .icon_name = "text-x-generic",
        .selected = true,
    });

    try std.testing.expect(app.hasSelectedArchiveMembers());
    try std.testing.expectEqualSlices(FileAction, &.{ .open, .open_with, .copy, .extract_to }, app.fileActions());

    app.items.items[0].is_symlink = true;
    try std.testing.expect(!app.hasSelectedArchiveMembers());
    try std.testing.expectEqualSlices(FileAction, &.{.open}, app.fileActions());

    app.items.items[0].is_symlink = false;
    app.items.items[0].is_dir = true;
    try std.testing.expect(app.hasSelectedArchiveMembers());
    try std.testing.expectEqualSlices(
        FileAction,
        &.{ .open, .copy, .extract_to },
        app.fileActions(),
    );

    const mem2 = app.items_arena.allocator();
    try app.items.append(app.allocator, .{
        .name = try mem2.dupe(u8, "other.txt"),
        .path = try mem2.dupe(u8, "/tmp/package.zip/other.txt"),
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 5,
        .mtime = 0,
        .icon_name = "text-x-generic",
        .selected = true,
    });
    try std.testing.expect(app.hasSelectedArchiveMembers());
    try std.testing.expectEqualSlices(
        FileAction,
        &.{ .open, .copy, .extract_to },
        app.fileActions(),
    );
}

test "terminal drawer shares viewport geometry and preserves its preferred height" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 60);
    app.terminal.visible = true;
    app.terminal.requested_height = 220;
    app.terminal.pixels = 220;
    const bottom = app.contentBottom();
    try std.testing.expectEqual(app.h - app.footerHeight() - 220, bottom);
    try std.testing.expectEqual(@as(?usize, null), app.itemAt(260, @floatFromInt(bottom + 1)));
    try std.testing.expect(app.overTerminalDivider(300, @floatFromInt(bottom)));
    try std.testing.expectEqualStrings("row-resize", std.mem.span(app.pointerCursor(300, @floatFromInt(bottom))));
    app.list_view = true;
    app.column_widths = .{ 1000, 120, 120, 160, 180 };
    try std.testing.expectEqual(bottom - app.scrollbarGutter(), app.contentBottom());
    try std.testing.expectEqual(@as(f32, @floatFromInt(app.contentBottom())), app.horizontalScrollbar().?.track.y);
    app.resize(360, 240);
    try std.testing.expectEqual(@as(i32, 220), app.terminal.requested_height);
    try std.testing.expect(app.terminalHeight() <= app.terminalMaximum());
    try std.testing.expectEqual(@as(i32, 0), app.terminalHeight());
    try std.testing.expectEqual(app.h - app.footerHeight() - app.scrollbarGutter(), app.contentBottom());
    app.resize(960, 540);
    try std.testing.expectEqual(@as(i32, 220), app.terminalHeight());
}

test "terminal dropped paths quote shell metacharacters and reject lossy paste bytes" {
    const quotePaths = @import("app_terminal.zig").quotePaths;
    const allocator = std.testing.allocator;
    const quoted = try quotePaths(allocator, &.{ "/tmp/a space's 雪", "/tmp/\"$()`;\\" });
    defer allocator.free(quoted);
    try std.testing.expectEqualStrings("'/tmp/a space'\\''s 雪' '/tmp/\"$()`;\\' ", quoted);
    for ([_][]const u8{ "/tmp/new\nline", "/tmp/carriage\rreturn", "/tmp/tab\t", "/tmp/escape\x1b", "/tmp/delete\x7f" }) |path| {
        try std.testing.expectError(error.ControlCharacter, quotePaths(allocator, &.{ "/tmp/valid", path }));
    }
    try std.testing.expectError(error.InvalidPath, quotePaths(allocator, &.{"relative"}));
    const huge = try allocator.alloc(u8, @import("transfer.zig").limit);
    defer allocator.free(huge);
    @memset(huge, '\'');
    huge[0] = '/';
    try std.testing.expectError(error.TooLong, quotePaths(allocator, &.{huge}));
}

test "terminal keys, modal priority and chooser isolation" {
    const tc = @import("terminal/model.zig").c;
    var app = try testApp();
    defer app.deinit();
    app.terminal.session = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    app.terminal.visible = true;
    app.focus = .terminal;
    app.ctrl = true;
    app.handleKey(c.XKB_KEY_c, "\x03");
    var bytes: [128]u8 = undefined;
    try std.testing.expectEqualStrings("\x03", bytes[0..tc.ft_take_output(app.terminal.session.?, &bytes, bytes.len)]);
    app.handleKey(c.XKB_KEY_l, "\x0c");
    try std.testing.expect(app.focus == .terminal);
    const sample = "copy";
    tc.ft_feed(app.terminal.session.?, sample, sample.len);
    app.terminal.selection = .{ .anchor = .{ .line = 0, .col = 0 }, .end = .{ .line = 0, .col = 4 } };
    app.handleKey(c.XKB_KEY_Control_L, "");
    app.shift = true;
    app.handleKey(c.XKB_KEY_Shift_L, "");
    app.handleKey(c.XKB_KEY_C, "\x03");
    try std.testing.expectEqualStrings("copy", app.clipboard_text.items);
    app.ctrl = false;
    app.shift = false;
    try std.testing.expect(!app.keyRepeats(c.XKB_KEY_F4, ""));
    app.dialog = .{ .kind = .terminal_close, .title = "Close terminal?" };
    app.handleKey(c.XKB_KEY_F4, "");
    try std.testing.expect(app.terminal.visible);
    app.handleKey(c.XKB_KEY_Escape, "");
    try std.testing.expect(app.focus == .terminal);
    app.handleKey(c.XKB_KEY_F4, "");
    try std.testing.expect(!app.terminal.visible);
    try std.testing.expect(app.focus == .file_view);
    app.chooser = .{ .mode = .open };
    app.handleKey(c.XKB_KEY_F4, "");
    try std.testing.expect(!app.terminal.visible);
    try std.testing.expectEqual(@as(?usize, null), app.terminalHit(940, 525));
}

test "address search and dialog share selection editing without file shortcuts" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 2);
    app.items.items[0].selected = true;
    try app.location.set(app.allocator, "/tmp/été");
    app.focus = .location_bar;
    try std.testing.expect(app.activeEditor() == &app.location);

    const normal_width = app.w;
    for ([_]i32{ normal_width, 360 }) |width| {
        app.w = width;
        const field = app.editorRect();
        const text_area = app.editorTextArea();
        const search_control = header.rect(width, false, .search);
        try std.testing.expectEqual(header.field(width, false), field);
        try std.testing.expect(text_area.w > 0 and text_area.h > 0);
        try std.testing.expect(text_area.x >= search_control.x + search_control.w);
        try std.testing.expect(text_area.x + text_area.w <= field.x + field.w);
        try std.testing.expect(text_area.y >= field.y and text_area.y + text_area.h <= field.y + field.h);
    }
    app.w = normal_width;
    const text_area = app.editorTextArea();
    app.mouse_x = text_area.x;
    app.mouse_y = text_area.y + text_area.h / 2;
    app.handleButton(0x110, true);
    app.handleButton(0x110, false);
    try std.testing.expectEqual([2]usize{ 0, 0 }, app.location.selection());

    app.ctrl = true;
    app.handleKey(c.XKB_KEY_a, "a");
    try std.testing.expectEqual([2]usize{ 0, "/tmp/été".len }, app.location.selection());
    app.handleKey(c.XKB_KEY_c, "c");
    try std.testing.expectEqualStrings("/tmp/été", app.clipboard_text.items);
    try std.testing.expect(app.clipboard_is_text);
    app.handleKey(c.XKB_KEY_x, "x");
    try std.testing.expectEqualStrings("", app.location.text.items);
    try std.testing.expect(app.items.items[0].selected and !app.items.items[1].selected);
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_paths.items.len);
    try std.testing.expect(!app.clipboard_cut);
    app.pasteText("/tmp/雪");
    app.ctrl = false;
    app.shift = true;
    app.handleKey(c.XKB_KEY_Left, "");
    try std.testing.expectEqual([2]usize{ "/tmp/".len, "/tmp/雪".len }, app.location.selection());
    app.ctrl = true;
    app.handleKey(c.XKB_KEY_x, "x");
    try std.testing.expectEqualStrings("雪", app.clipboard_text.items);
    try std.testing.expectEqualStrings("/tmp/", app.location.text.items);
    app.handleKey(c.XKB_KEY_v, "v");
    try std.testing.expect(app.text_paste_requested and !app.paste_requested);
    app.ctrl = false;
    app.shift = false;
    app.handleKey(c.XKB_KEY_Escape, "");
    try std.testing.expectEqualStrings("/tmp", app.location.text.items);

    app.ctrl = true;
    app.handleKey(c.XKB_KEY_f, "f");
    try std.testing.expect(app.activeEditor() == &app.search);
    app.pasteText("query");
    app.handleKey(c.XKB_KEY_a, "a");
    app.handleKey(c.XKB_KEY_c, "c");
    try std.testing.expectEqualStrings("query", app.clipboard_text.items);
    app.openNewFileDialog();
    try std.testing.expect(app.dialog != null);
    try std.testing.expect(app.activeEditor() == &app.dialog.?.edit);
    app.handleKey(c.XKB_KEY_a, "a");
    app.pasteText("filename.txt");
    app.handleKey(c.XKB_KEY_c, "c"); // No selection: preserve the search clipboard text.
    try std.testing.expectEqualStrings("query", app.clipboard_text.items);
    try std.testing.expectEqualStrings("filename.txt", app.dialog.?.edit.text.items);
}

test "pointer caret selection and long-path scrolling at both raster scales" {
    var app = try testApp();
    defer app.deinit();
    app.w = 360;
    app.h = 240;
    try app.location.set(app.allocator, "/tmp/abcdefghijklmnopqrstuvwxyz/abcdefghijklmnopqrstuvwxyz/abcdefghijklmnopqrstuvwxyz/雪");
    app.focus = .location_bar;
    for ([_]i32{ 1, 2 }) |scale| {
        app.scale = scale;
        const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 720, 480).?;
        defer c.cairo_surface_destroy(surf);
        const cr = c.cairo_create(surf).?;
        defer c.cairo_destroy(cr);
        c.cairo_scale(cr, @floatFromInt(scale), @floatFromInt(scale));
        app.renderEditor(cr, &app.location, header.field(app.w, false), true, false);
        try std.testing.expect(app.location.scroll > 0);
        app.location.scroll = 0;
        app.placeCaret(app.editorTextArea().x, false);
        try std.testing.expectEqual(@as(usize, 0), app.location.cursor);
        const pen = measureText(cr, "/tmp/", app.fieldFontSize(&app.location), false);
        app.placeCaret(app.editorTextArea().x + pen, true);
        const sel = app.location.selection();
        try std.testing.expectEqualStrings("/tmp/", app.location.text.items[sel[0]..sel[1]]);
        app.location.move(app.location.text.items.len, false);
    }
}

test "keyboard ranges and focus-only movement in grid and list" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 60);
    for ([_]bool{ false, true }) |list| {
        app.list_view = list;
        app.ctrl = false;
        app.shift = false;
        app.handleKey(c.XKB_KEY_Home, "");
        app.shift = true;
        app.handleKey(c.XKB_KEY_Right, "");
        app.handleKey(c.XKB_KEY_Right, "");
        try std.testing.expect(app.items.items[0].selected and app.items.items[1].selected and app.items.items[2].selected);
        app.handleKey(c.XKB_KEY_Left, "");
        try std.testing.expect(!app.items.items[2].selected);
        app.shift = false;
        app.ctrl = true;
        app.handleKey(c.XKB_KEY_End, "");
        try std.testing.expectEqual(@as(?usize, 59), app.focused_index);
        try std.testing.expect(app.items.items[0].selected and !app.items.items[59].selected);
        app.ctrl = false;
        app.shift = true;
        app.handleKey(c.XKB_KEY_Page_Up, "");
        try std.testing.expectEqual(@as(?usize, 0), app.selection_anchor);
        try std.testing.expect(app.items.items[0].selected);
    }
}

test "type select extends prefixes and matches displayed labels case insensitively" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 4);
    app.focus = .file_view;
    app.items.items[0].name = "Daisy";
    app.items.items[1].name = "different";
    app.items.items[1].label = "Documents";
    app.items.items[2].name = "Other";
    app.items.items[3].name = "unrelated";

    try std.testing.expect(app.typeSelectAt("d", 100));
    try std.testing.expectEqual(@as(?usize, 0), app.focused_index);
    try std.testing.expect(app.typeSelectAt("O", 200));
    try std.testing.expectEqual(@as(?usize, 1), app.focused_index);
}

test "type select cycles repeated letters and resets after timeout" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 4);
    app.focus = .file_view;
    app.items.items[0].name = "cat";
    app.items.items[1].name = "car";
    app.items.items[2].name = "Cow";
    app.items.items[3].name = "Other";

    try std.testing.expect(app.typeSelectAt("c", 100));
    try std.testing.expectEqual(@as(?usize, 0), app.focused_index);
    try std.testing.expect(app.typeSelectAt("C", 200));
    try std.testing.expectEqual(@as(?usize, 1), app.focused_index);
    try std.testing.expect(app.typeSelectAt("c", 300));
    try std.testing.expectEqual(@as(?usize, 2), app.focused_index);
    try std.testing.expect(app.typeSelectAt("c", 400));
    try std.testing.expectEqual(@as(?usize, 0), app.focused_index);

    try std.testing.expect(app.typeSelectAt("o", 1500));
    try std.testing.expectEqual(@as(?usize, 3), app.focused_index);
}

test "Open and Save chooser location fields select the path with repeated clicks" {
    const path = "/tmp/chooser/path";
    inline for (.{ .open, .save }) |mode| {
        var app = try testApp();
        defer app.deinit();
        app.chooser = .{ .mode = mode };
        app.focus = if (mode == .save) .filename else .file_view;
        try app.location.set(app.allocator, path);
        app.ctrl = true;
        app.handleKey(c.XKB_KEY_l, "");
        app.ctrl = false;
        try std.testing.expectEqual(.location_bar, app.focus);

        const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 1, 1) orelse return error.Cairo;
        defer c.cairo_surface_destroy(surface);
        const cr = c.cairo_create(surface) orelse return error.Cairo;
        defer c.cairo_destroy(cr);
        const scale: f64 = @floatFromInt(app.scale);
        c.cairo_scale(cr, scale, scale);
        const size = app.fieldFontSize(&app.location);
        const before = measureText(cr, "/tmp/cho", size, false);
        const after = measureText(cr, "/tmp/choo", size, false);
        const area = app.editorTextArea();
        app.mouse_x = area.x + (before + after) / 2;
        app.mouse_y = area.y + area.h / 2;
        app.handleButton(0x110, true);
        app.handleButton(0x110, false);
        const single = app.location.selection();
        try std.testing.expectEqual(single[0], single[1]);
        for ([_][2]usize{ .{ 5, 12 }, .{ 0, path.len } }) |want| {
            app.handleButton(0x110, true);
            app.handleButton(0x110, false);
            try std.testing.expectEqual(want, app.location.selection());
        }
    }
}

test "type select works in open chooser and updates filename" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 3);

    app.items.items[0].name = "alpha.txt";
    app.items.items[1].name = "Documents";
    app.items.items[1].is_dir = true;
    app.items.items[2].name = "zeta.txt";
    app.chooser = .{ .mode = .open };
    app.focus = .file_view;

    try std.testing.expect(app.typeSelectAt("z", 100));
    try std.testing.expectEqual(@as(?usize, 2), app.focused_index);
    try std.testing.expect(app.items.items[2].selected);
    try std.testing.expectEqualStrings("zeta.txt", app.filename.text.items);
}

test "type select stays disabled while save chooser filename is focused" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 2);

    app.chooser = .{ .mode = .save };
    app.focus = .filename;

    try std.testing.expect(!app.typeSelectAt("f", 100));
    try std.testing.expectEqual(@as(?usize, null), app.focused_index);
}

test "type select works in save chooser when file list is focused" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 2);

    app.items.items[0].name = "alpha.txt";
    app.items.items[1].name = "Documents";
    app.items.items[1].is_dir = true;
    app.chooser = .{ .mode = .save };
    app.focus = .file_view;

    try std.testing.expect(app.typeSelectAt("d", 100));
    try std.testing.expectEqual(@as(?usize, 1), app.focused_index);
    try std.testing.expect(app.items.items[1].selected);
}

test "type select matches Croatian letters case insensitively" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 3);
    app.focus = .file_view;
    app.items.items[0].name = "žirafa";
    app.items.items[1].name = "čarobnjak";
    app.items.items[2].name = "ostalo";

    try std.testing.expect(app.typeSelectAt("Č", 100));
    try std.testing.expectEqual(@as(?usize, 1), app.focused_index);
}

test "history restores names and scroll while tolerating removed items" {
    var app = try testApp();
    defer app.deinit();
    try testItems(&app, 80);
    app.loading = false;
    app.scroll_y = 200;
    app.items.items[12].selected = true;
    app.items.items[13].selected = true;
    app.focused_index = 13;
    app.selection_anchor = 12;
    app.rememberView();
    try app.history.navigate("/elsewhere");
    _ = try app.history.back();
    _ = app.items.orderedRemove(13);
    for (app.items.items) |*item| item.selected = false;
    app.focused_index = null;
    app.selection_anchor = null;
    app.scroll_y = 0;
    app.restoreView();
    try std.testing.expectEqual(@as(i32, 200), app.scroll_y);
    try std.testing.expect(app.items.items[12].selected);
    try std.testing.expectEqual(@as(?usize, null), app.focused_index);
    try std.testing.expectEqual(@as(?usize, 12), app.selection_anchor);
}

test {
    _ = @import("app_hover_tests.zig");
}

/// A point inside item `idx`'s card, wherever the layout put it.
pub fn pointOnItem(app: *App, idx: usize) [2]f64 {
    const per_row: usize = @intCast(app.columns());
    const box = app.itemHighlight(.{ .col = @floatFromInt(idx % per_row), .row = @floatFromInt(idx / per_row), .alpha = 1 });
    return .{ box.x + 10, box.y + 10 };
}

test {
    _ = @import("app_pointer_tests.zig");
    _ = @import("app_menu_tests.zig");
    _ = @import("app_selection_tests.zig");
    _ = @import("app_chooser_confirmation_tests.zig");
    _ = @import("app_chooser_completion_tests.zig");
}

test {
    _ = @import("app_sidebar_tests.zig");
    _ = @import("app_audio_bar_tests.zig");
    _ = @import("app_audio_playlist_tests.zig");
}

test {
    _ = @import("app_views_tests.zig");
    _ = @import("app_git_tests.zig");
}

test {
    _ = @import("app_trash_tests.zig");
}

test {
    _ = @import("app_transfers_tests.zig");
}

test {
    _ = @import("app_archives_tests.zig");
    _ = @import("app_breadcrumb_tests.zig");
    _ = @import("app_torrent_browse_tests.zig");
    _ = @import("app_snapshot_tests.zig");
}

test "Enter on a text file opens the bundled editor, like audio and the player" {
    var app = try testApp();
    defer app.deinit();
    const associations = @import("associations.zig");
    // A default the user chose for text wins; there is nothing to check then.
    if (associations.hasExplicitDefault("/tmp/notes.txt", "rediwm-editor.desktop")) return error.SkipZigTest;
    try std.testing.expect(app.openFile("/tmp/notes.txt"));
    try std.testing.expectEqualStrings("/tmp/notes.txt", app.editor_path.?);
    // One at a time: the window launches it when it has an activation token.
    try std.testing.expect(!app.openFile("/tmp/other.md"));
}

test "View changes hands the editor the file and its committed version" {
    var app = try testApp();
    defer app.deinit();
    const opening = @import("app_opening.zig");
    try std.testing.expect(opening.openInEditorComparing(&app, "/repo/a.txt", "/run/user/1/rediwm-files-compare-x", "main (abc1234)"));
    try std.testing.expectEqualStrings("/repo/a.txt", app.editor_path.?);
    try std.testing.expectEqualStrings("/run/user/1/rediwm-files-compare-x", app.editor_compare.?.file);
    try std.testing.expectEqualStrings("main (abc1234)", app.editor_compare.?.label);
    // One launch at a time: the caller keeps (and removes) the second file.
    try std.testing.expect(!opening.openInEditorComparing(&app, "/repo/b.txt", "/run/user/1/rediwm-files-compare-y", "main"));
}

// Keep the request allocation alive while checking aliasing. This detects the
// lifetime violation deterministically without reading freed memory.
test "startup reveal owns the endpoint selection before request retirement" {
    const allocator = std.testing.allocator;
    var request = @import("io_endpoint.zig").OpenRequest{
        .dir = try allocator.dupe(u8, "/downloads"),
    };
    defer request.deinit(allocator);
    request.select = try allocator.dupe(u8, "/downloads/sample.txt");
    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/downloads" },
        .home_dir = "/",
        .items_arena = undefined,
    };
    app.selectOnLoad(request.select.?);
    defer @import("app_listing.zig").cancelInitialSelection(&app);
    const pending = app.initial_selection orelse return error.MissingPendingSelection;
    try std.testing.expect(pending.ptr != request.select.?.ptr);
    @memset(request.select.?, 'x');
    try std.testing.expectEqualStrings("/downloads/sample.txt", pending);
}

test "startup reveal replacement and cancellation release owned paths" {
    const allocator = std.testing.allocator;
    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/downloads" },
        .home_dir = "/",
        .items_arena = undefined,
        .show_hidden = true,
    };
    const listing = @import("app_listing.zig");
    defer listing.cancelInitialSelection(&app);
    app.selectOnLoad("/downloads/first.txt");
    app.selectOnLoad("/downloads/.second.txt");
    try std.testing.expectEqualStrings("/downloads/.second.txt", app.initial_selection.?);
    try std.testing.expect(app.show_hidden);
    listing.cancelInitialSelection(&app);
    listing.cancelInitialSelection(&app);
    try std.testing.expect(app.initial_selection == null);
}

test "startup reveal allocation failure preserves existing request" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const allocator = failing.allocator();
    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/downloads" },
        .home_dir = "/",
        .items_arena = undefined,
    };
    defer @import("app_listing.zig").cancelInitialSelection(&app);
    app.selectOnLoad("/downloads/first.txt");
    try std.testing.expect(app.initial_selection != null);
    app.selectOnLoad("/downloads/second.txt");
    try std.testing.expectEqualStrings("/downloads/first.txt", app.initial_selection.?);
}

test "startup reveal ignores stale and unrelated listings until current parent arrives" {
    var app = App{
        .allocator = std.testing.allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = std.testing.allocator, .current = "/downloads" },
        .home_dir = "/",
        .items_arena = undefined,
        .active_request_id = 7,
        .w = 960,
        .h = 640,
    };
    const listing = @import("app_listing.zig");
    defer listing.cancelInitialSelection(&app);
    var rows = [_]ViewItem{
        .{ .name = "other.txt", .path = "/downloads/other.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "" },
        .{ .name = "sample.txt", .path = "/downloads/sample.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "" },
    };
    app.items = .fromOwnedSlice(&rows);
    app.selectOnLoad("/downloads/sample.txt");
    listing.applyInitialSelection(&app, "/downloads", 6);
    try std.testing.expect(app.initial_selection != null);
    listing.applyInitialSelection(&app, "/elsewhere", 7);
    try std.testing.expect(app.initial_selection != null);
    listing.applyInitialSelection(&app, "/downloads", 7);
    try std.testing.expect(app.initial_selection == null);
    try std.testing.expect(rows[1].selected);
    try std.testing.expect(!rows[0].selected);
    try std.testing.expectEqual(@as(?usize, 1), app.focused_index);
    try std.testing.expectEqual(@as(?usize, 1), app.selection_anchor);
}

test "startup reveal never selects a missing placeholder" {
    var app = App{
        .allocator = std.testing.allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = std.testing.allocator, .current = "/downloads" },
        .home_dir = "/",
        .items_arena = undefined,
        .active_request_id = 1,
    };
    const listing = @import("app_listing.zig");
    defer listing.cancelInitialSelection(&app);
    var rows = [_]ViewItem{
        .{ .name = "missing.txt", .path = "/downloads/missing.txt", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "", .missing = true },
    };
    app.items = .fromOwnedSlice(&rows);
    app.selectOnLoad("/downloads/missing.txt");
    listing.applyInitialSelection(&app, "/downloads", 1);
    try std.testing.expect(!rows[0].selected);
    try std.testing.expect(app.initial_selection == null);
}

test "startup reveal scrolls an offscreen target in grid and list layouts" {
    const listing = @import("app_listing.zig");
    inline for (.{ false, true }) |details| {
        var app = App{
            .allocator = std.testing.allocator,
            .io = undefined,
            .environ = undefined,
            .theme_cfg = undefined,
            .worker = undefined,
            .history = .{ .allocator = std.testing.allocator, .current = "/downloads" },
            .home_dir = "/",
            .items_arena = undefined,
            .w = 360,
            .h = 240,
            .list_view = details,
        };
        defer listing.cancelInitialSelection(&app);
        var rows: [40]ViewItem = undefined;
        for (&rows, 0..) |*row, idx| {
            row.* = .{
                .name = "sample.txt",
                .path = if (idx == 39) "/downloads/target.txt" else "/downloads/sample.txt",
                .is_dir = false,
                .is_symlink = false,
                .is_broken = false,
                .bytes = 0,
                .mtime = 0,
                .icon_name = "",
            };
        }
        app.items = .fromOwnedSlice(&rows);
        app.selectOnLoad("/downloads/target.txt");
        listing.applyInitialSelection(&app, "/downloads", 1);
        try std.testing.expect(rows[39].selected);
        try std.testing.expectEqual(@as(?usize, 39), app.focused_index);
        try std.testing.expect(app.scroll_y > 0);
        try std.testing.expect(app.initial_selection == null);
    }
}

test "grouped startup reveal owns and selects all requested items" {
    const allocator = std.testing.allocator;
    const listing = @import("app_listing.zig");
    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/downloads" },
        .home_dir = "/",
        .items_arena = undefined,
        .w = 960,
        .h = 640,
        .show_hidden = true,
    };
    defer listing.cancelInitialSelection(&app);
    var rows = [_]ViewItem{
        .{ .name = "other", .path = "/downloads/other", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "", .selected = true },
        .{ .name = "first", .path = "/downloads/first", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "" },
        .{ .name = ".second", .path = "/downloads/.second", .is_dir = false, .is_symlink = false, .is_broken = false, .bytes = 0, .mtime = 0, .icon_name = "" },
    };
    app.items = .fromOwnedSlice(&rows);
    const supplied = try allocator.dupe(u8, "/downloads/first");
    defer allocator.free(supplied);
    try app.selectManyOnLoad(&.{ supplied, "/downloads/.second" });
    try std.testing.expect(app.show_hidden);
    try std.testing.expect(app.initial_selection == null);
    try std.testing.expect(app.initial_selections.items[0].ptr != supplied.ptr);
    @memset(supplied, 'x');
    try std.testing.expectEqualStrings("/downloads/first", app.initial_selections.items[0]);
    listing.applyInitialSelection(&app, "/downloads", 1);
    try std.testing.expect(!rows[0].selected);
    try std.testing.expect(rows[1].selected);
    try std.testing.expect(rows[2].selected);
    try std.testing.expectEqual(@as(?usize, 1), app.focused_index);
    try std.testing.expectEqual(@as(usize, 0), app.initial_selections.items.len);
}

test "grouped startup reveal rejects unrelated folders without losing existing selection" {
    const allocator = std.testing.allocator;
    const listing = @import("app_listing.zig");
    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/downloads" },
        .home_dir = "/",
        .items_arena = undefined,
    };
    defer listing.cancelInitialSelection(&app);
    app.selectOnLoad("/downloads/original");
    try std.testing.expectError(error.InvalidSelectionParent, app.selectManyOnLoad(&.{ "/downloads/a", "/other/b" }));
    try std.testing.expectEqualStrings("/downloads/original", app.initial_selection.?);
    const too_many: [17][]const u8 = @splat("/downloads/file");
    try std.testing.expectError(error.InvalidSelectionCount, app.selectManyOnLoad(&too_many));
    try std.testing.expectEqualStrings("/downloads/original", app.initial_selection.?);
}
