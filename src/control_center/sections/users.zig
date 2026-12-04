//! Account overview and automatic-login settings.
const i18n = @import("i18n");
const std = @import("std");
const panel = @import("../panel.zig");
const model = @import("../../accounts/model.zig");
const validation = @import("../../accounts/validation.zig");
const ui = @import("ui");
const W = ui.layout.Widget;
const gpa = @import("../../main.zig").gpa;
const secret_input = ui.widgets.secret_input;
extern fn rediwm_polkit_secret_new() ?*anyopaque;
extern fn rediwm_polkit_secret_free(*anyopaque) void;
const helper = @import("users_helper.zig");
const AuthRequest = helper.AuthRequest;
const startHelper = helper.startHelper;
pub const cancelAuthorization = helper.cancelAuthorization;

const Form = enum { none, add, details, password, delete_confirm };
const max_groups = 256;
const curated_groups = [_][]const u8{ "video", "audio", "input", "network", "uucp", "dialout", "lp", "docker", "libvirt", "plugdev" };

pub const Section = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    root: W = undefined,
    message: []const u8 = "",
    unlocked: bool = false,
    auth: ?*AuthRequest = null,
    form: Form = .none,
    target: [32]u8 = undefined,
    target_len: usize = 0,
    password_memory: ?*anyopaque = null,
    confirm_memory: ?*anyopaque = null,
    password: secret_input.Input = .{ .storage = @constCast(&[_]u8{}) },
    confirm_password: secret_input.Input = .{ .storage = @constCast(&[_]u8{}) },
    new_full_name: ?*W = null,
    new_username: ?*W = null,
    details_full_name: ?*W = null,
    details_name_draft: [256]u8 = undefined,
    details_name_len: usize = 0,
    details_name_dirty: bool = false,
    password_field: ?*W = null,
    new_admin: bool = false,
    username_manual: bool = false,
    show_all_groups: bool = false,
    group_count: usize = 0,
    group_names: [max_groups][65]u8 = undefined,
    group_name_lens: [max_groups]usize = undefined,
    group_checked: [max_groups]bool = undefined,
    groups_truncated: bool = false,
    group_gids: [max_groups]u32 = undefined,
    group_admin: [max_groups]bool = undefined,
    group_target: [32]u8 = undefined,
    group_target_len: usize = 0,
};

fn text(value: []const u8, size: f32, dim: bool) W {
    const palette = panel.palette();
    return .{ .kind = .{ .text = .{ .content = value, .font_size = size, .weight = if (dim) 400 else 600, .color = if (dim) palette.dim else palette.fg } } };
}

fn buildCard(a: std.mem.Allocator, children: []const W) !W {
    const palette = panel.palette();
    return .{ .kind = .{ .rect = .{ .color = palette.app_item, .radius = palette.settings_card_radius, .border_width = 1, .border_color = palette.app_item_border, .relief = palette.settings_card_relief } }, .direction = .column, .padding = ui.layout.Edges.all(14), .gap = 9, .width = .{ .percent = 1 }, .children = try a.dupe(W, children) };
}

pub fn build(section: *Section, cc: *panel.ControlCenter) void {
    freeTextFields(section);
    _ = section.arena.reset(.retain_capacity);
    section.new_full_name = null;
    section.new_username = null;
    section.details_full_name = null;
    section.password_field = null;
    section.root = tree(section, cc, section.arena.allocator()) catch blk: {
        // No field of a tree that was never shown may keep focus or text.
        freeTextFields(section);
        section.password_field = null;
        break :blk panel.outOfMemory();
    };
}

fn tree(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    const snapshot = model.load(a, cc.server.io) catch {
        return buildCard(a, &.{ text(i18n.tr("Could not read login accounts."), 14, false), text(i18n.tr("Check NSS and /etc/login.defs."), 12, true) });
    };
    const rows = try a.alloc(W, snapshot.users.len + 32);
    var count: usize = 0;
    const header = try a.alloc(W, 2);
    header[0] = panel.sectionTitle(i18n.tr("Accounts"));
    header[0].width = .{ .flex = 1 };
    header[1] = .{ .kind = .{ .button = .{
        .label = if (section.unlocked) i18n.tr("Lock") else i18n.tr("Unlock"),
        .leading_icon = if (section.unlocked) .checkmark else .lock,
        .owner = cc,
        .on_click = lockClicked,
        .state = if (section.auth != null) .disabled else .idle,
    } }, .height = .{ .fixed = 34 } };
    rows[count] = .{ .kind = .container, .direction = .row, .gap = 10, .@"align" = .center, .width = .{ .percent = 1 }, .children = header };
    count += 1;
    rows[count] = text(if (section.message.len > 0) section.message else if (section.auth != null) i18n.tr("Waiting for authentication…") else if (section.unlocked) i18n.tr("Account settings are unlocked for this session.") else i18n.tr("Unlock to make account changes."), 12, true);
    count += 1;
    try problemRows(cc, a, rows, &count, snapshot, .passwd, i18n.tr("Accounts may be missing or shown as read only."));
    try problemRows(cc, a, rows, &count, snapshot, .group, i18n.tr("Administrator roles and group memberships may be wrong."));
    try problemRows(cc, a, rows, &count, snapshot, .login_defs, i18n.tr("Some accounts may be missing."));
    if (snapshot.users.len == 0) {
        rows[count] = text(i18n.tr("No login accounts were found."), 13, true);
        count += 1;
    } else {
        for (snapshot.users, 0..) |user, user_index| {
            const full_name = if (user.full_name.len == 0) user.name else user.full_name;
            const kind = if (user.admin) i18n.tr("Administrator") else i18n.tr("Standard");
            const row = try a.alloc(W, 4);
            row[0] = .{ .kind = .avatar, .width = .{ .fixed = 28 }, .height = .{ .fixed = 28 } };
            row[1] = .{ .kind = .container, .direction = .column, .gap = 2, .width = .{ .flex = 1 }, .children = try a.dupe(W, &.{ text(full_name, 14, false), text(user.name, 12, true) }) };
            row[2] = text(if (user.is_current) i18n.tr("You") else kind, 11, true);
            row[3] = actionButton(cc, if (user.local) i18n.tr("Details") else i18n.tr("Read only"), user_index, detailsClicked, !user.local or !section.unlocked or section.auth != null or section.form != .none);
            rows[count] = .{ .kind = .container, .direction = .row, .gap = 12, .@"align" = .center, .width = .{ .percent = 1 }, .height = .{ .fixed = 44 }, .children = row };
            count += 1;
        }
    }
    rows[count] = actionButton(cc, i18n.tr("Add user…"), 0, addUserClicked, !section.unlocked or section.auth != null or section.form != .none);
    count += 1;
    rows[count] = .{ .name = "users_keys", .kind = .{ .button = .{ .label = i18n.tr("Keys & Certificates"), .owner = cc, .id = @intFromEnum(panel.Page.keys), .on_click = panel.pageClicked } }, .height = .{ .fixed = 34 } };
    count += 1;
    switch (section.form) {
        .add => {
            rows[count] = try buildAddForm(section, cc, a);
            count += 1;
        },
        .details => {
            if (findUser(snapshot.users, section.target[0..section.target_len])) |user| {
                rows[count] = try buildDetailsForm(section, cc, a, user, snapshot.groups);
                count += 1;
            }
        },
        .password => {
            rows[count] = try buildPasswordForm(section, cc, a);
            count += 1;
        },
        .delete_confirm => {
            rows[count] = try buildDeleteForm(section, cc, a);
            count += 1;
        },
        .none => {},
    }
    rows[count] = panel.sectionTitle(i18n.tr("Automatic login"));
    count += 1;
    try problemRows(cc, a, rows, &count, snapshot, .dm_conf, i18n.tr("Automatic login may not show its real setting. Choosing a user rewrites the file."));
    const user_labels = try a.alloc([]const u8, snapshot.users.len + 1);
    user_labels[0] = i18n.tr("Off");
    var selected_user: usize = 0;
    for (snapshot.users, 0..) |user, i| {
        user_labels[i + 1] = user.name;
        if (snapshot.autologin_user) |name| {
            if (std.mem.eql(u8, name, user.name)) selected_user = i + 1;
        }
    }
    rows[count] = try selectRow(cc, a, i18n.tr("User"), "autologin_user", user_labels, selected_user, section.auth != null or section.form != .none or !section.unlocked or snapshot.sessions.len == 0, autologinUserChanged);
    count += 1;
    const session_labels = try a.alloc([]const u8, @max(snapshot.sessions.len, 1));
    var selected_session: usize = 0;
    if (snapshot.sessions.len == 0) {
        session_labels[0] = i18n.tr("No sessions available");
    } else {
        for (snapshot.sessions, 0..) |session, i| {
            session_labels[i] = session.name;
            if (snapshot.autologin_session) |id| {
                if (std.mem.eql(u8, id, session.id)) selected_session = i;
            }
        }
    }
    rows[count] = try selectRow(cc, a, i18n.tr("Session"), "autologin_session", session_labels, selected_session, section.auth != null or section.form != .none or !section.unlocked or snapshot.sessions.len == 0 or snapshot.autologin_user == null, autologinSessionChanged);
    count += 1;
    if (snapshot.autologin_user == null and snapshot.sessions.len > 0) {
        rows[count] = text(i18n.tr("Choose a user first to pick a session."), 12, true);
        count += 1;
    }
    rows[count] = text(i18n.tr("Takes effect at next boot. The keyring will not unlock automatically."), 12, true);
    count += 1;
    return buildCard(a, rows[0..count]);
}

/// A system file the page could not read: which, its expected mode, and
/// what on the page may be wrong because of it.
fn problemRows(cc: *panel.ControlCenter, a: std.mem.Allocator, rows: []W, count: *usize, snapshot: model.Snapshot, file: model.File, effect: []const u8) !void {
    const problem = snapshot.problems.get(file);
    if (problem == .none) return;
    var buffer: [512]u8 = undefined;
    const headline = (if (problem == .denied)
        i18n.fmt(&buffer, i18n.tr("Your account cannot read {path}. It should be readable by every user (mode 644)."), .{ .path = file.path() })
    else
        i18n.fmt(&buffer, i18n.tr("Could not read {path}."), .{ .path = file.path() })) catch file.path();
    const width = @max(180, @as(f32, @floatFromInt(cc.panel_box.width)) - panel.sidebarWidth(cc) - 140);
    const warning = try panel.paragraph(cc.toplevel.render_scale, a, try a.dupe(u8, headline), width, 12, false);
    for (warning.children) |*line| line.kind.text.color = panel.palette().danger;
    rows[count.*] = warning;
    rows[count.* + 1] = try panel.paragraph(cc.toplevel.render_scale, a, effect, width, 12, true);
    count.* += 2;
}

fn freeTextFields(section: *Section) void {
    inline for (.{ "new_full_name", "new_username", "details_full_name" }) |field| {
        if (@field(section.*, field)) |widget| {
            if (widget.kind == .text_input) gpa.free(widget.kind.text_input.value);
            @field(section.*, field) = null;
        }
    }
}

fn clearSecrets(section: *Section) void {
    if (section.password_memory) |memory| {
        section.password.clear();
        rediwm_polkit_secret_free(memory);
    }
    if (section.confirm_memory) |memory| {
        section.confirm_password.clear();
        rediwm_polkit_secret_free(memory);
    }
    section.password_memory = null;
    section.confirm_memory = null;
    section.password = .{ .storage = @constCast(&[_]u8{}) };
    section.confirm_password = .{ .storage = @constCast(&[_]u8{}) };
}

pub fn deinit(cc: *panel.ControlCenter) void {
    const section = &cc.users;
    cancelAuthorization(cc);
    freeTextFields(section);
    clearSecrets(section);
    section.arena.deinit();
}

fn selectRow(cc: *panel.ControlCenter, a: std.mem.Allocator, title: []const u8, name: []const u8, labels: []const []const u8, selected: usize, disabled: bool, callback: *const fn (?*anyopaque, usize, usize) void) !W {
    var row = W{ .name = name, .kind = .container, .direction = .row, .justify = .space_between, .@"align" = .center, .gap = 12, .children = try a.dupe(W, &.{
        text(title, 13, false),
        .{ .kind = .{ .select = .{ .labels = labels, .selected = selected, .disabled = disabled, .owner = cc, .on_change = callback } }, .width = .{ .fixed = 190 } },
    }) };
    row.width = .{ .percent = 1 };
    return row;
}

fn actionButton(cc: *panel.ControlCenter, label_text: []const u8, id: usize, callback: *const fn (?*anyopaque, usize) void, disabled: bool) W {
    return .{ .kind = .{ .button = .{
        .label = label_text,
        .owner = cc,
        .id = id,
        .on_click = callback,
        .state = if (disabled) .disabled else .idle,
    } }, .height = .{ .fixed = 34 } };
}

fn textInputRow(cc: *panel.ControlCenter, a: std.mem.Allocator, title: []const u8, value: []const u8, placeholder: []const u8, callback: *const fn (?*anyopaque, usize, []const u8) void, slot: *?*W) !W {
    const children = try a.alloc(W, 2);
    children[0] = text(title, 13, false);
    children[1] = .{ .kind = .{ .text_input = .{
        .field = .{},
        .placeholder = placeholder,
        .value = try gpa.dupe(u8, value),
        .cursor_pos = value.len,
        .owner = cc,
        .on_change = callback,
    } }, .width = .{ .flex = 1 }, .height = .{ .fixed = 44 } };
    slot.* = &children[1];
    return .{ .kind = .container, .direction = .row, .justify = .space_between, .@"align" = .center, .gap = 12, .width = .{ .percent = 1 }, .children = children };
}

fn secretInputRow(a: std.mem.Allocator, title: []const u8, input: *secret_input.Input, placeholder: []const u8) !W {
    const children = try a.alloc(W, 2);
    children[0] = text(title, 13, false);
    children[1] = .{ .kind = .{ .secret_input = .{ .field = .{}, .placeholder = placeholder, .input = input } }, .width = .{ .flex = 1 }, .height = .{ .fixed = 44 } };
    return .{ .kind = .container, .direction = .row, .justify = .space_between, .@"align" = .center, .gap = 12, .width = .{ .percent = 1 }, .children = children };
}

fn secretInputRowFocus(a: std.mem.Allocator, title: []const u8, input: *secret_input.Input, placeholder: []const u8, slot: *?*W) !W {
    const row = try secretInputRow(a, title, input, placeholder);
    slot.* = &row.children[1];
    return row;
}

fn formButtons(a: std.mem.Allocator, cc: *panel.ControlCenter, left_label: []const u8, left_id: usize, left_callback: *const fn (?*anyopaque, usize) void, right_label: []const u8, right_id: usize, right_callback: *const fn (?*anyopaque, usize) void) !W {
    const buttons = try a.alloc(W, 2);
    buttons[0] = actionButton(cc, left_label, left_id, left_callback, cc.users.auth != null);
    buttons[1] = actionButton(cc, right_label, right_id, right_callback, cc.users.auth != null);
    return .{ .kind = .container, .direction = .row, .justify = .end, .@"align" = .center, .gap = 10, .width = .{ .percent = 1 }, .children = buttons };
}

fn buildAddForm(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    if (section.password_memory == null or section.confirm_memory == null) {
        return buildCard(a, &.{text(i18n.tr("Could not allocate locked password storage."), 13, true)});
    }
    const items = try a.alloc(W, 7);
    items[0] = panel.sectionTitle(i18n.tr("Add user"));
    items[1] = try textInputRow(cc, a, i18n.tr("Full name"), "", i18n.tr("Full name"), addFullNameChanged, &section.new_full_name);
    items[2] = try textInputRow(cc, a, i18n.tr("Username"), "", i18n.tr("lowercase username"), addUsernameChanged, &section.new_username);
    items[3] = try secretInputRowFocus(a, i18n.tr("Password"), &section.password, i18n.tr("Enter password"), &section.password_field);
    items[4] = try secretInputRow(a, i18n.tr("Confirm"), &section.confirm_password, i18n.tr("Confirm password"));
    items[5] = .{ .kind = .{ .checkbox = .{ .label = i18n.tr("Administrator"), .checked = section.new_admin, .owner = cc, .on_change = addAdminChanged } } };
    items[6] = try formButtons(a, cc, i18n.tr("Cancel"), 0, cancelFormClicked, i18n.tr("Create user"), 0, createUserClicked);
    return buildCard(a, items);
}

fn buildDetailsForm(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator, user: model.User, groups: []const model.Group) !W {
    populateGroupChoices(section, user, groups);
    const visible_count = visibleGroupCount(section);
    const items = try a.alloc(W, 9);
    items[0] = panel.sectionTitle(try i18n.allocPrint(a, i18n.tr("Account details · {name}"), .{ .name = user.name }));
    const displayed_full_name = if (section.details_name_dirty) section.details_name_draft[0..section.details_name_len] else user.full_name;
    items[1] = try textInputRow(cc, a, i18n.tr("Full name"), displayed_full_name, i18n.tr("Full name"), detailsNameChanged, &section.details_full_name);
    const type_labels = comptime [_]i18n.Message{ i18n.msg("Standard"), i18n.msg("Administrator") };
    items[2] = try selectRow(cc, a, i18n.tr("Account type"), "account_type", panel.translatedLabels(&type_labels), @intFromBool(user.admin), section.auth != null, accountTypeChanged);
    const actions = try a.alloc(W, 3);
    actions[0] = actionButton(cc, i18n.tr("Save name"), 0, saveFullNameClicked, section.auth != null);
    actions[1] = actionButton(cc, i18n.tr("Change password…"), 0, changePasswordClicked, section.auth != null);
    actions[2] = actionButton(cc, i18n.tr("Delete user…"), 0, beginDeleteClicked, section.auth != null);
    items[3] = .{ .kind = .container, .direction = .row, .justify = .space_between, .gap = 8, .children = actions };
    const group_header = try a.alloc(W, 2);
    group_header[0] = panel.sectionTitle(i18n.tr("Groups"));
    group_header[1] = actionButton(cc, if (section.show_all_groups) i18n.tr("Show curated") else i18n.tr("Show all groups"), 0, groupVisibilityClicked, section.auth != null);
    items[4] = .{ .kind = .container, .direction = .row, .justify = .space_between, .@"align" = .center, .children = group_header };
    const group_widgets = try a.alloc(W, visible_count);
    var row_count: usize = 0;
    for (0..section.group_count) |i| {
        const name = section.group_names[i][0..section.group_name_lens[i]];
        if (!section.show_all_groups and !isCuratedGroup(name, section.group_admin[i])) continue;
        group_widgets[row_count] = .{ .name = name, .kind = .{ .checkbox = .{
            .label = if (user.primary_gid == section.group_gids[i]) i18n.allocPrint(a, i18n.tr("{name} · primary"), .{ .name = name }) catch name else name,
            .checked = section.group_checked[i],
            .disabled = section.auth != null or user.primary_gid == section.group_gids[i],
            .on_change = groupChecked,
            .owner = cc,
            .id = i,
        } }, .width = .{ .percent = 1 }, .height = .{ .fixed = 34 } };
        row_count += 1;
    }
    items[5] = .{ .name = "user_groups", .kind = .container, .direction = .column, .gap = 4, .children = group_widgets[0..row_count] };
    items[6] = text(if (section.groups_truncated) i18n.tr("Some groups cannot be safely shown; group changes are disabled.") else "", 12, true);
    items[7] = try formButtons(a, cc, i18n.tr("Save groups"), 0, saveGroupsClicked, i18n.tr("Done"), 0, cancelFormClicked);
    items[7].children[0].kind.button.state = if (section.auth != null or section.groups_truncated) .disabled else .idle;
    items[8] = text(user.home, 12, true);
    return buildCard(a, items);
}

fn buildPasswordForm(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    if (section.password_memory == null or section.confirm_memory == null) return buildCard(a, &.{text(i18n.tr("Could not allocate locked password storage."), 13, true)});
    const items = try a.alloc(W, 4);
    items[0] = panel.sectionTitle(try i18n.allocPrint(a, i18n.tr("Change password · {name}"), .{ .name = section.target[0..section.target_len] }));
    items[1] = try secretInputRowFocus(a, i18n.tr("New password"), &section.password, i18n.tr("Enter new password"), &section.password_field);
    items[2] = try secretInputRow(a, i18n.tr("Confirm"), &section.confirm_password, i18n.tr("Confirm new password"));
    items[3] = try formButtons(a, cc, i18n.tr("Cancel"), 0, cancelFormClicked, i18n.tr("Save password"), 0, changePasswordSubmit);
    return buildCard(a, items);
}

fn buildDeleteForm(section: *Section, cc: *panel.ControlCenter, a: std.mem.Allocator) !W {
    const items = try a.alloc(W, 3);
    items[0] = panel.sectionTitle(try i18n.allocPrint(a, i18n.tr("Delete {name}?"), .{ .name = section.target[0..section.target_len] }));
    items[1] = text(i18n.tr("Choose whether to keep the home folder or remove its files."), 12, true);
    items[2] = try formButtons(a, cc, i18n.tr("Keep home"), 0, deleteKeepHomeClicked, i18n.tr("Delete files"), 0, deleteFilesClicked);
    return buildCard(a, items);
}

fn targetName(section: *const Section) []const u8 {
    return section.target[0..section.target_len];
}

fn setTarget(section: *Section, name: []const u8) bool {
    if (name.len == 0 or name.len > section.target.len) return false;
    @memcpy(section.target[0..name.len], name);
    section.target_len = name.len;
    return true;
}

fn findUser(users: []const model.User, name: []const u8) ?model.User {
    for (users) |user| if (std.mem.eql(u8, user.name, name)) return user;
    return null;
}

fn isCuratedGroup(name: []const u8, admin: bool) bool {
    if (admin) return true;
    for (curated_groups) |curated| if (std.mem.eql(u8, curated, name)) return true;
    return false;
}

fn populateGroupChoices(section: *Section, user: model.User, groups: []const model.Group) void {
    const same_user = section.group_target_len == section.target_len and std.mem.eql(u8, section.group_target[0..section.group_target_len], targetName(section));
    const old_names = section.group_names;
    const old_lens = section.group_name_lens;
    const old_checked = section.group_checked;
    const old_count = section.group_count;
    section.group_count = 0;
    section.groups_truncated = false;
    for (groups) |group| {
        if (!group.local) continue;
        if (!validation.validGroupName(group.name) or section.group_count == max_groups) {
            section.groups_truncated = true;
            continue;
        }
        const index = section.group_count;
        @memcpy(section.group_names[index][0..group.name.len], group.name);
        section.group_name_lens[index] = group.name.len;
        section.group_gids[index] = group.gid;
        section.group_admin[index] = group.admin;
        section.group_checked[index] = containsName(user.groups, group.name);
        if (same_user) {
            for (0..old_count) |old| {
                if (old_lens[old] == group.name.len and std.mem.eql(u8, old_names[old][0..old_lens[old]], group.name)) {
                    section.group_checked[index] = old_checked[old];
                    break;
                }
            }
        }
        section.group_count += 1;
    }
    @memcpy(section.group_target[0..section.target_len], targetName(section));
    section.group_target_len = section.target_len;
}

fn visibleGroupCount(section: *const Section) usize {
    var count: usize = 0;
    for (0..section.group_count) |i| {
        if (section.show_all_groups or isCuratedGroup(section.group_names[i][0..section.group_name_lens[i]], section.group_admin[i])) count += 1;
    }
    return count;
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

fn groupChecked(owner: ?*anyopaque, id: usize, checked: bool) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (id >= cc.users.group_count) return;
    cc.users.group_checked[id] = checked;
}

fn groupVisibilityClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    cc.users.show_all_groups = !cc.users.show_all_groups;
    cc.refresh();
}

fn saveGroupsClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    var groups: std.ArrayList([]const u8) = .empty;
    defer groups.deinit(gpa);
    for (0..cc.users.group_count) |i| {
        if (!cc.users.group_checked[i]) continue;
        groups.append(gpa, cc.users.group_names[i][0..cc.users.group_name_lens[i]]) catch {
            cc.users.message = i18n.tr("Could not prepare the group update.");
            cc.refresh();
            return;
        };
    }
    startHelper(cc, .{ .op = "set-groups", .username = targetName(&cc.users), .groups = groups.items }, false) catch {
        cc.users.message = i18n.tr("Could not start the request.");
        cc.refresh();
    };
}

fn openSecrets(section: *Section) !void {
    if (section.password_memory != null and section.confirm_memory != null) {
        clearSecrets(section);
    }
    const password_memory = rediwm_polkit_secret_new() orelse return error.SecretMemory;
    errdefer rediwm_polkit_secret_free(password_memory);
    const confirm_memory = rediwm_polkit_secret_new() orelse return error.SecretMemory;
    errdefer rediwm_polkit_secret_free(confirm_memory);
    section.password_memory = password_memory;
    section.confirm_memory = confirm_memory;
    section.password = .{ .storage = @as([*]u8, @ptrCast(password_memory))[0..510] };
    section.confirm_password = .{ .storage = @as([*]u8, @ptrCast(confirm_memory))[0..510] };
}

fn addUserClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (!cc.users.unlocked) return;
    openSecrets(&cc.users) catch {
        cc.users.message = i18n.tr("Could not allocate locked password storage.");
        cc.refresh();
        return;
    };
    cc.users.form = .add;
    cc.users.new_admin = false;
    cc.users.username_manual = false;
    cc.users.message = "";
    cc.refresh();
}

fn detailsClicked(owner: ?*anyopaque, id: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (!cc.users.unlocked) return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const snapshot = model.load(arena.allocator(), cc.server.io) catch return;
    if (id >= snapshot.users.len or !snapshot.users[id].local) return;
    if (!setTarget(&cc.users, snapshot.users[id].name)) return;
    cc.users.details_name_len = @min(snapshot.users[id].full_name.len, cc.users.details_name_draft.len);
    @memcpy(cc.users.details_name_draft[0..cc.users.details_name_len], snapshot.users[id].full_name[0..cc.users.details_name_len]);
    cc.users.details_name_dirty = false;
    cc.users.form = .details;
    cc.users.message = "";
    cc.refresh();
}

fn cancelFormClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    closeForm(&cc.users);
    cc.refresh();
}

fn closeForm(section: *Section) void {
    clearSecrets(section);
    section.form = .none;
    section.target_len = 0;
    section.group_target_len = 0;
    section.new_admin = false;
    section.username_manual = false;
    section.details_name_dirty = false;
    section.details_name_len = 0;
    section.message = "";
}

pub fn escapeForm(cc: *panel.ControlCenter) bool {
    if (cc.users.form == .none) return false;
    closeForm(&cc.users);
    cc.refresh();
    return true;
}

pub fn initialFormFocus(section: *const Section) ?*W {
    return switch (section.form) {
        .add => section.new_full_name,
        .details => section.details_full_name,
        .password => section.password_field,
        .delete_confirm, .none => null,
    };
}

fn addFullNameChanged(owner: ?*anyopaque, _: usize, value: []const u8) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const section = &cc.users;
    if (section.username_manual) return;
    const field = section.new_username orelse return;
    var derived: [32]u8 = undefined;
    var len: usize = 0;
    for (value) |byte| {
        if (len == derived.len) break;
        const lower = std.ascii.toLower(byte);
        if ((lower >= 'a' and lower <= 'z') or (lower >= '0' and lower <= '9') or lower == '_') {
            derived[len] = lower;
            len += 1;
        } else if ((lower == ' ' or lower == '-' or lower == '.') and len > 0 and derived[len - 1] != '_') {
            derived[len] = '_';
            len += 1;
        }
    }
    while (len > 0 and derived[len - 1] == '_') len -= 1;
    if (len > 0 and derived[0] >= '0' and derived[0] <= '9') {
        if (len < derived.len) {
            std.mem.copyBackwards(u8, derived[1 .. len + 1], derived[0..len]);
            derived[0] = '_';
            len += 1;
        }
    }
    replaceTextValue(field, derived[0..len]);
}

fn addUsernameChanged(owner: ?*anyopaque, _: usize, _: []const u8) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    cc.users.username_manual = true;
}

fn ignoreTextChanged(_: ?*anyopaque, _: usize, _: []const u8) void {}

fn detailsNameChanged(owner: ?*anyopaque, _: usize, value: []const u8) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const section = &cc.users;
    if (value.len > section.details_name_draft.len) return;
    @memcpy(section.details_name_draft[0..value.len], value);
    section.details_name_len = value.len;
    section.details_name_dirty = true;
}

fn replaceTextValue(widget: *W, value: []const u8) void {
    if (widget.kind != .text_input) return;
    const owned = gpa.dupe(u8, value) catch return;
    gpa.free(widget.kind.text_input.value);
    widget.kind.text_input.value = owned;
    widget.kind.text_input.cursor_pos = owned.len;
    widget.kind.text_input.selection_anchor = null;
    widget.markDirty();
}

fn addAdminChanged(owner: ?*anyopaque, _: usize, enabled: bool) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    cc.users.new_admin = enabled;
}

fn createUserClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const section = &cc.users;
    const full_widget = section.new_full_name orelse return;
    const username_widget = section.new_username orelse return;
    const full = full_widget.kind.text_input.value;
    const username = username_widget.kind.text_input.value;
    const password = section.password.value();
    const confirmation = section.confirm_password.value();
    if (!validation.validUsername(username) or !validation.validFullName(full)) {
        section.message = i18n.tr("Enter a valid username and full name.");
        cc.refresh();
        return;
    }
    if (!validation.validPassword(password) or !std.mem.eql(u8, password, confirmation)) {
        section.message = i18n.tr("Enter matching passwords.");
        cc.refresh();
        return;
    }
    startHelper(cc, .{ .op = "create", .username = username, .fullname = full, .password = password, .administrator = section.new_admin }, false) catch {
        section.message = i18n.tr("Could not start the request.");
        cc.refresh();
        return;
    };
    closeForm(section);
    cc.refresh();
}

fn saveFullNameClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const field = cc.users.details_full_name orelse return;
    if (field.kind != .text_input or !validation.validFullName(field.kind.text_input.value)) {
        cc.users.message = i18n.tr("Enter a valid full name.");
        cc.refresh();
        return;
    }
    startHelper(cc, .{ .op = "set-fullname", .username = targetName(&cc.users), .fullname = field.kind.text_input.value }, false) catch {
        cc.users.message = i18n.tr("Could not start the request.");
        cc.refresh();
    };
}

fn accountTypeChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (index > 1) return;
    startHelper(cc, .{ .op = "set-type", .username = targetName(&cc.users), .administrator = index == 1 }, false) catch {
        cc.users.message = i18n.tr("Could not start the request.");
        cc.refresh();
    };
}

fn changePasswordClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    openSecrets(&cc.users) catch {
        cc.users.message = i18n.tr("Could not allocate locked password storage.");
        cc.refresh();
        return;
    };
    cc.users.form = .password;
    cc.refresh();
}

fn changePasswordSubmit(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const section = &cc.users;
    const password = section.password.value();
    if (!validation.validPassword(password) or !std.mem.eql(u8, password, section.confirm_password.value())) {
        section.message = i18n.tr("Enter matching passwords.");
        cc.refresh();
        return;
    }
    startHelper(cc, .{ .op = "set-password", .username = targetName(section), .password = password }, false) catch {
        section.message = i18n.tr("Could not start the request.");
        cc.refresh();
        return;
    };
    closeForm(section);
    cc.refresh();
}

fn beginDeleteClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    cc.users.form = .delete_confirm;
    cc.refresh();
}

fn deleteKeepHomeClicked(owner: ?*anyopaque, _: usize) void {
    deleteUser(owner, false);
}

fn deleteFilesClicked(owner: ?*anyopaque, _: usize) void {
    deleteUser(owner, true);
}

fn deleteUser(owner: ?*anyopaque, delete_home: bool) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const section = &cc.users;
    startHelper(cc, .{ .op = "delete", .username = targetName(section), .delete_home = delete_home }, false) catch {
        section.message = i18n.tr("Could not start the request.");
        cc.refresh();
        return;
    };
    closeForm(section);
    cc.refresh();
}

fn lockClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (cc.users.unlocked) {
        cc.users.unlocked = false;
        closeForm(&cc.users);
        cc.refresh();
        return;
    }
    startHelper(cc, .{ .op = "authorize" }, true) catch {
        cc.users.message = i18n.tr("Could not start the authentication request.");
        cc.refresh();
    };
}

fn autologinUserChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (!cc.users.unlocked) return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const snapshot = model.load(arena.allocator(), cc.server.io) catch return;
    if (index == 0) {
        startHelper(cc, .{ .op = "set-autologin", .username = "", .session = "" }, false) catch {
            cc.users.message = i18n.tr("Could not start the request.");
            cc.refresh();
        };
        return;
    }
    if (index > snapshot.users.len) return;
    const user = snapshot.users[index - 1];
    const session = blk: {
        if (snapshot.autologin_session) |selected| {
            for (snapshot.sessions) |candidate| {
                if (std.mem.eql(u8, candidate.id, selected)) break :blk candidate.id;
            }
        }
        if (snapshot.sessions.len == 0) return;
        break :blk snapshot.sessions[0].id;
    };
    startHelper(cc, .{ .op = "set-autologin", .username = user.name, .session = session }, false) catch {
        cc.users.message = i18n.tr("Could not start the request.");
        cc.refresh();
    };
}

fn autologinSessionChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (!cc.users.unlocked) return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const snapshot = model.load(arena.allocator(), cc.server.io) catch return;
    const username = snapshot.autologin_user orelse return;
    if (index >= snapshot.sessions.len) return;
    startHelper(cc, .{ .op = "set-autologin", .username = username, .session = snapshot.sessions[index].id }, false) catch {
        cc.users.message = i18n.tr("Could not start the request.");
        cc.refresh();
    };
}
