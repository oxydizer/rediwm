//! The PTY, title, selection, and shutdown state owned by each RediTerm tab.
const std = @import("std");
const c = @import("c_gfx");
const platform = @import("platform");
const ui = @import("ui");
const model = @import("../files/terminal/model.zig");
const proc = @import("../system_monitor/proc.zig");
const paint = @import("../files/terminal/paint.zig");
const directory = @import("directory.zig");
const command_notice = @import("command_notice.zig");
const App = @import("app.zig").App;
const CloseTarget = @import("close_prompt.zig").Target;
const busy = @import("busy.zig");
const tc = model.c;
const gpa = @import("memory").gpa;
const nowMs = ui.key_repeat.nowMs;

pub const max_tabs = 128;
const fds_per_tab = 3;
pub const poll_slots = 1 + max_tabs * fds_per_tab;
/// Time allowed for a shell to save its history, and again after a forced exit.
const hangup_ms = 750;

pub const Tab = struct {
    id: u32,
    session: ?*tc.FT = null,
    failure: ?[]const u8 = null,
    hold: bool = false,
    exit_title: [320:0]u8 = @splat(0),
    launch_directory: ?[:0]u8 = null,
    fixed_title: ?[:0]const u8 = null,
    title: [256:0]u8 = @splat(0),
    selection: ?model.Selection = null,
    progress: ui.widgets.progress_ring.Progress = .{},
    /// A long-running command completed while this tab was not selected.
    completion_attention: bool = false,
    completion_result: ui.widgets.title_tabs.Attention = .none,
    command_notice: command_notice.Tracker = .{},
    hangup_at: ?i64 = null,
    forced: bool = false,
    poll_index: ?usize = null,

    pub fn deinit(self: Tab) void {
        if (self.session) |session| tc.ft_free(session);
        if (self.launch_directory) |path| gpa.free(path);
    }

    pub fn name(self: *const Tab) [:0]const u8 {
        if (self.exit_title[0] != 0) return std.mem.sliceTo(&self.exit_title, 0);
        if (self.fixed_title) |title| return title;
        const title = std.mem.sliceTo(&self.title, 0);
        return if (title.len > 0) title else "RediTerm";
    }

    /// Prefix the original title so the status remains visible even in narrow
    /// tabs, without covering the final output or changing the grid.
    fn showExit(self: *Tab, session: *tc.FT) bool {
        if (!self.hold or !tc.ft_exited(session) or self.exit_title[0] != 0) return false;
        const title = self.name();
        const prefix = std.fmt.bufPrint(&self.exit_title, "{s} ({d}) · ", .{
            @import("i18n").tr("Exited"), tc.ft_exit_status(session),
        }) catch return false;
        var len = @min(self.exit_title.len - prefix.len, title.len);
        while (len > 0 and !std.unicode.utf8ValidateSlice(title[0..len])) len -= 1;
        @memcpy(self.exit_title[prefix.len..][0..len], title[0..len]);
        return true;
    }

    /// The shell's OSC 0/2 title, cut to whole UTF-8 characters.
    fn refreshTitle(self: *Tab, session: *tc.FT) bool {
        if (self.fixed_title != null) return false;
        const raw = std.mem.span(tc.ft_title(session));
        var len = @min(raw.len, self.title.len);
        while (len > 0 and !std.unicode.utf8ValidateSlice(raw[0..len])) len -= 1;
        const title = std.mem.trim(u8, raw[0..len], " ");
        if (std.mem.eql(u8, title, std.mem.sliceTo(&self.title, 0))) return false;
        @memset(&self.title, 0);
        @memcpy(self.title[0..title.len], title);
        return true;
    }

    fn start(self: *Tab, app: *App, command: App.Command) void {
        const session = tc.ft_new(app.rows, app.cols) orelse {
            self.failure = "Could not allocate the terminal";
            return;
        };
        self.session = session;
        tc.ft_sync_enable(session);
        tc.ft_keyboard_protocol_enable(session);
        bindCallbacks(session, app);
        app.metrics.reportCellPixels(session, app.density);
        paint.applyScheme(session, app.colors_preference.scheme);
        var helper_buf: [4096]u8 = undefined;
        const helper = platform.exe.sibling(&helper_buf, "rediwm-files-terminal") orelse {
            self.failure = "The terminal helper is unavailable";
            return;
        };
        var integration_buf: [4096]u8 = undefined;
        const integration = shellIntegration(&integration_buf);
        _ = tc.ft_start_rediterm(session, helper, self.launch_directory orelse app.directory, if (integration) |dir| dir.ptr else null, if (command) |argv| @ptrCast(argv) else null);
    }

    fn workingDirectory(self: *const Tab, app: *const App, buf: *directory.Buffer) [:0]const u8 {
        if (self.session) |session| if (directory.current(app.io, session, buf)) |path| return path;
        if (self.launch_directory) |path| if (directory.usable(app.io, path)) return path;
        return app.directory;
    }

    fn needsConfirmation(self: Tab) bool {
        if (self.hangup_at != null) return false;
        const session = self.session orelse return false;
        if (!tc.ft_running(session)) return false;
        if (tc.ft_active(session)) return true;
        // A direct command or an exec replacement can be the only member
        // of the session. Only the original shell can count as idle.
        const leader = proc.Process.open(tc.ft_leader_pid(session)) catch return true;
        defer leader.close();
        var buffer: [4097]u8 = undefined;
        const executable = leader.exePath(buffer[0 .. buffer.len - 1]) catch return true;
        buffer[executable.len] = 0;
        return !tc.ft_matches_shell(session, buffer[0..executable.len :0]);
    }

    fn requestClose(self: *Tab, now: i64) void {
        if (self.hangup_at != null) return;
        if (self.session) |session| {
            if (tc.ft_running(session)) {
                tc.ft_close(session, false);
                self.hangup_at = now + hangup_ms;
                return;
            }
        }
        self.hangup_at = now;
    }

    fn finished(self: *Tab, now: i64) bool {
        const session = self.session orelse return self.hangup_at != null;
        if (tc.ft_exited(session)) return !self.hold or self.hangup_at != null;
        const at = self.hangup_at orelse return false;
        if (!tc.ft_running(session)) return true;
        if (now < at) return false;
        if (self.forced) return true;
        tc.ft_close(session, true);
        self.forced = true;
        self.hangup_at = now + hangup_ms;
        return false;
    }

    pub fn resize(self: *Tab, rows: i32, cols: i32) void {
        const session = self.session orelse return;
        if (cols != tc.ft_cols(session)) self.selection = null;
        tc.ft_resize(session, rows, cols);
    }
};

fn bindCallbacks(session: *tc.FT, app: *App) void {
    tc.ft_set_osc52(session, if (app.osc52_copy) @import("osc52.zig").receive else null, app);
    tc.ft_set_osc133(session, command_notice.receive, app);
}

/// `<prefix>/share/rediwm/shell-integration` for the prefix this executable
/// runs from: the Bash and zsh scripts the PTY helper starts those shells with.
fn shellIntegration(buf: []u8) ?[:0]const u8 {
    var exe: [platform.exe.max_path]u8 = undefined;
    const bin = std.fs.path.dirname(platform.exe.path(&exe) orelse return null) orelse return null;
    const prefix = std.fs.path.dirname(bin) orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/share/rediwm/shell-integration", .{prefix}, 0) catch null;
}

pub fn current(self: *App) ?*Tab {
    if (self.tabs.items.len == 0) return null;
    return &self.tabs.items[self.selected];
}

pub fn inputTab(self: *App) ?*Tab {
    if (self.close_dialog.target != null) return null;
    const tab = self.current() orelse return null;
    return if (tab.hangup_at == null) tab else null;
}

fn find(self: *const App, id: u32) ?usize {
    for (self.tabs.items, 0..) |tab, i| if (tab.id == id) return i;
    return null;
}

pub fn add(self: *App, command: App.Command, hold: bool, title: ?[:0]const u8) void {
    if (self.closing or self.close_dialog.target != null or self.tabs.items.len == max_tabs) return;
    self.tabs.ensureUnusedCapacity(gpa, 1) catch {
        if (self.tabs.items.len == 0) self.failure = "Could not allocate the terminal";
        return;
    };
    var dir_buf: directory.Buffer = undefined;
    const launch_directory = self.initial_directory orelse copyCurrentDirectory(self, &dir_buf) catch null;
    self.initial_directory = null;
    self.leaveTab();
    const id = nextTabId(self);
    const tab = self.tabs.addOneAssumeCapacity();
    tab.* = .{ .id = id, .hold = hold, .fixed_title = title, .launch_directory = launch_directory };
    tab.start(self, command);
    self.failure = null;
    self.selected = self.tabs.items.len - 1;
    self.viewChanged();
}

fn copyCurrentDirectory(self: *App, buf: *directory.Buffer) !?[:0]u8 {
    const active = self.inputTab() orelse return null;
    const path = active.workingDirectory(self, buf);
    if (std.mem.eql(u8, path, self.directory)) return null;
    return try gpa.dupeSentinel(u8, path, 0);
}

pub fn takeNewWindow(self: *App) !?App {
    if (!self.new_window_requested) return null;
    self.new_window_requested = false;
    if (self.closed or self.closing or self.close_dialog.target != null) return null;

    var dir_buf: directory.Buffer = undefined;
    var app = self.initDetached();
    app.started = false;
    app.initial_directory = try copyCurrentDirectory(self, &dir_buf);
    return app;
}

fn nextTabId(self: *App) u32 {
    while (self.next_id == 0 or find(self, self.next_id) != null) self.next_id +%= 1;
    const id = self.next_id;
    self.next_id +%= 1;
    return id;
}

pub fn newTab(self: *App) void {
    add(self, null, false, null);
}

pub fn selectTab(self: *App, id: u32) void {
    if (self.closing or self.close_dialog.target != null) return;
    const i = find(self, id) orelse return;
    if (i == self.selected or self.tabs.items[i].hangup_at != null) return;
    self.leaveTab();
    self.selected = i;
    self.tabs.items[i].completion_attention = false;
    self.tabs.items[i].completion_result = .none;
    self.viewChanged();
}

pub fn cycleTab(self: *App, backward: bool) void {
    const tabs = self.tabs.items;
    if (tabs.len < 2) return;
    var index = self.selected;
    for (1..tabs.len) |_| {
        index = if (backward) (index + tabs.len - 1) % tabs.len else (index + 1) % tabs.len;
        if (tabs[index].hangup_at != null) continue;
        return self.selectTab(tabs[index].id);
    }
}

pub fn moveSelectedTab(self: *App, backward: bool) void {
    const tab = self.inputTab() orelse return;
    const index = if (backward) self.selected -| 1 else self.selected + 1;
    moveTab(self, tab.id, @intCast(index));
}

pub fn moveTab(self: *App, id: u32, index: u32) void {
    if (self.closing or self.close_dialog.target != null) return;
    const from = find(self, id) orelse return;
    const to = @min(index, self.tabs.items.len - 1);
    if (from == to) return;
    const active = self.tabs.items[self.selected].id;
    const tab = self.tabs.orderedRemove(from);
    self.tabs.insertAssumeCapacity(to, tab);
    self.selected = find(self, active).?;
    self.damageStrip();
}

pub fn closeTab(self: *App, id: u32) void {
    if (self.closing or self.close_dialog.target != null) return;
    const i = find(self, id) orelse return;
    const target: CloseTarget = .{ .tab = id };
    if (self.tabs.items[i].needsConfirmation()) return self.close_dialog.show(self, target);
    confirmClose(self, target);
}

pub fn requestClose(self: *App) void {
    if (self.closing or self.closed or self.close_dialog.target != null) return;
    for (self.tabs.items) |tab| {
        if (tab.needsConfirmation()) return self.close_dialog.show(self, .window);
    }
    confirmClose(self, .window);
}

pub fn confirmClose(self: *App, target: CloseTarget) void {
    const now = nowMs();
    switch (target) {
        .tab => |id| {
            const i = find(self, id) orelse return;
            if (i == self.selected) self.leaveTab();
            self.tabs.items[i].requestClose(now);
            self.damageStrip();
        },
        .window => {
            self.closing = true;
            self.leaveTab();
            for (self.tabs.items) |*tab| tab.requestClose(now);
            if (self.tabs.items.len == 0) self.closed = true;
        },
    }
}

pub fn canTransferTab(self: *const App, id: u32) bool {
    return self.tabs.items.len > 1 and transferableIndex(self, id) != null;
}

fn transferableIndex(self: *const App, id: u32) ?usize {
    if (self.closing or self.closed or self.close_dialog.target != null) return null;
    const i = find(self, id) orelse return null;
    return if (self.tabs.items[i].hangup_at == null) i else null;
}

pub fn transferTab(self: *App, target: *App, id: u32, index: u32) !bool {
    const from = transferableIndex(self, id) orelse return false;
    if (target.closing or target.closed or target.close_dialog.target != null or target.tabs.items.len >= max_tabs) return false;
    try target.tabs.ensureUnusedCapacity(gpa, 1);

    var tab = take(self, from);
    target.leaveTab();
    tab.id = nextTabId(target);
    tab.poll_index = null;
    if (tab.session) |session| {
        bindCallbacks(session, target);
        if (target.rows > 0 and target.cols > 0) tab.resize(target.rows, target.cols);
    }
    const to = @min(index, target.tabs.items.len);
    target.tabs.insertAssumeCapacity(to, tab);
    target.selected = to;
    target.failure = null;
    target.viewChanged();
    return true;
}

fn remove(self: *App, i: usize) void {
    if (self.close_dialog.target) |target| {
        if (target == .tab and target.tab == self.tabs.items[i].id) self.close_dialog.dismiss(self);
    }
    take(self, i).deinit();
}

fn take(self: *App, i: usize) Tab {
    const active = i == self.selected;
    if (active) self.leaveTab();
    const tab = self.tabs.orderedRemove(i);
    if (self.tabs.items.len == 0) {
        self.closed = true;
        return tab;
    }
    if (i < self.selected) self.selected -= 1;
    self.selected = @min(self.selected, self.tabs.items.len - 1);
    if (active) {
        self.viewChanged();
    } else {
        self.damageStrip();
    }
    return tab;
}

pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
    fds[0] = .{ .fd = self.children.fd, .events = c.POLLIN };
    var count: usize = 1;
    for (self.tabs.items) |*tab| {
        tab.poll_index = null;
        const session = tab.session orelse continue;
        tab.poll_index = count;
        fds[count] = .{ .fd = tc.ft_pty(session), .events = c.POLLIN };
        if (tc.ft_wants_write(session)) fds[count].events |= c.POLLOUT;
        fds[count + 1] = .{ .fd = tc.ft_channel(session), .events = c.POLLIN };
        if (tc.ft_wants_request(session)) fds[count + 1].events |= c.POLLOUT;
        fds[count + 2] = .{ .fd = tc.ft_exit_fd(session), .events = c.POLLIN };
        count += fds_per_tab;
    }
    return count;
}

pub fn pollReady(self: *App, fds: []const c.struct_pollfd) void {
    if (fds[0].revents != 0) while (self.children.next() != null) {};
    const now = nowMs();
    self.reportTerminalFocus();
    @import("find.zig").stepTrace(self, now);
    // Wayland may add or move tabs after pollFds. Each session keeps its
    // descriptor offset, and all removals wait until after readiness is read.
    for (self.tabs.items, 0..) |*tab, i| {
        const session = tab.session orelse continue;
        tc.ft_sync_expire(session, now);
        if (tab.poll_index) |index| {
            const pty = fds[index].revents;
            tc.ft_io(session, pty & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0, pty & c.POLLOUT != 0, fds[index + 1].revents != 0, fds[index + 2].revents != 0);
        }
        if (tc.ft_take_bell(session)) self.bell_pending = true;
        if (i == self.selected) if (tab.poll_index) |index| if (fds[index].revents & c.POLLIN != 0) busy.output(self, now);
        const report = tc.ft_progress(session);
        const progress: ui.widgets.progress_ring.Progress = if (tc.ft_exited(session))
            .{}
        else
            ui.widgets.progress_ring.Progress.fromReport(@intCast(report.state), report.percent) orelse unreachable;
        if (@as(u16, @bitCast(tab.progress)) != @as(u16, @bitCast(progress))) {
            tab.progress = progress;
            self.damageStrip();
        }
        if (!tc.ft_changed(session)) {
            // A completed batch with no damage needs no presentation.
            if (i == self.selected and !self.dirty) tc.ft_sync_presented(session);
            continue;
        }
        if (i == self.selected) {
            self.dirty = true;
            if (self.find_open) self.find_stale = true;
        }
        const changed = tab.refreshTitle(session);
        if (tab.showExit(session) or changed) self.damageStrip();
    }
    const phase = ui.widgets.progress_ring.frame(now);
    if (self.spinner_phase != phase) {
        self.spinner_phase = phase;
        if (@import("controls.zig").hasSpinner(self)) self.damageStrip();
    }
    @import("input.zig").stepSelection(self, now);
    self.stepScrollbar(now);
    busy.step(self, now);
    var i = self.tabs.items.len;
    while (i > 0) {
        i -= 1;
        if (self.tabs.items[i].finished(now)) remove(self, i);
    }
}

pub fn timeoutMs(self: *App, now: i64) ?i64 {
    var next = self.selection_drag.deadline;
    if (self.current()) |tab| if (tab.session) |session| {
        const deadline = tc.ft_sync_deadline(session);
        if (deadline != 0) next = @min(next orelse deadline, deadline);
    };
    if (self.busy.deadline) |at| next = @min(next orelse at, at);
    if (self.scrollbar_appearance.deadline) |at| next = @min(next orelse at, at);
    if (self.scrollbar_appearance.active) next = @min(next orelse now + 16, now + 16);
    for (self.tabs.items) |tab| if (tab.hangup_at) |at| {
        next = @min(next orelse at, at);
    };
    if (@import("find.zig").traceDeadline(self, now)) |at| next = @min(next orelse at, at);
    if (!self.suspended and ui.anim.enabled() and !ui.anim.reducedMotion() and @import("controls.zig").hasSpinner(self)) {
        const frame_ms = ui.widgets.progress_ring.frame_ms;
        const at = now + frame_ms - @mod(now, frame_ms);
        next = @min(next orelse at, at);
    }
    return if (next) |at| @max(0, at - now) else null;
}
