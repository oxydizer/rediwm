//! Confirm a specific removable volume and hand copying, conflicts and progress
//! to Files. Never queue a backup just because a path appeared.
const std = @import("std");
const kit = @import("app_kit");
const platform = @import("platform");
const form = @import("../utility.zig");
const box = form.box;
const eq = form.eq;
const c = kit.c;
const ipc = @import("../app_ipc.zig");
const volumes = @import("../storage/volumes.zig");
const Connection = @import("../files/storage_ipc_client.zig").Connection;
const wire = @import("../files/io_endpoint_wire.zig");
const a = std.heap.c_allocator;
const tr = kit.i18n.tr;

pub fn matches(record: *const volumes.Record, match: []const u8) bool {
    return match.len != 0 and volumes.eligibleRemovable(record) and eq(volumes.text(&record.bus), "usb") and
        (volumes.eligibleUnmounted(record) or (record.mount_state == 2 and std.fs.path.isAbsolute(volumes.text(&record.mount)))) and
        (eq(volumes.text(&record.uuid), match) or eq(volumes.text(&record.label), match));
}

const footer = kit.ui.widgets.dialog_footer;
const Action = enum { cancel, mount, backup };
const Footer = footer.Footer(Action);

pub const Offer = struct {
    pub const title = "RediFlow";
    pub const options: kit.window.Options = .{ .app_id = "rediwm-flow", .default_width = 600, .default_height = 270, .min_width = 480, .min_height = 245 };
    env: std.process.Environ,
    source: []const u8,
    drive: []const u8,
    object: []const u8,
    mount: form.Text = .{},
    mounting: ?Connection = null,
    incarnation: ?u64 = null,
    generation: ?u64 = null,
    monitor: volumes.Monitor,
    available: bool = false,
    sent: bool = false,
    closed: bool = false,
    connection: form.Worker = .{},
    target: form.Text = .{},
    mount_id: ?u64 = null,
    confirmed_mount: ?u64 = null,
    files_fd: c_int = -1,
    failure: ?anyerror = null,

    pub fn run(init: std.process.Init, drive: []const u8, object: []const u8) !void {
        const env = init.minimal.environ;
        const docs = try @import("files.zig").userDir(init.io, env, "XDG_DOCUMENTS_DIR", "Documents");
        defer a.free(docs);
        if (!std.fs.path.isAbsolute(docs) or eq(docs, env.getPosix("HOME") orelse "") or eq(docs, "/"))
            return error.InvalidBackupDirectory;
        const monitor = volumes.Monitor.start() orelse return error.NoVolumeMonitor;
        defer monitor.stop();
        var self = Offer{ .env = env, .source = docs, .drive = drive, .object = object, .monitor = monitor };
        defer self.stopMount();
        defer {
            self.connection.finish();
            if (self.files_fd >= 0) _ = c.close(self.files_fd);
        }
        try form.run(init, &self);
    }

    pub fn pollFds(self: *Offer, fds: []c.struct_pollfd) usize {
        fds[0] = .{ .fd = self.monitor.wakeFd(), .events = c.POLLIN };
        fds[1] = .{ .fd = self.connection.fd, .events = c.POLLIN };
        const request = self.mounting orelse return 2;
        fds[2] = .{ .fd = request.fd, .events = if (request.wantsWrite()) c.POLLOUT else c.POLLIN };
        return 3;
    }

    fn stopMount(self: *Offer) void {
        if (self.mounting) |*request| request.deinit(a);
        self.mounting = null;
    }

    pub fn timeoutMs(self: *Offer, now: i64) ?i64 {
        const request = self.mounting orelse return null;
        return @max(0, request.started + 305000 - now);
    }

    fn advanceMount(self: *Offer, panel: *form.Panel, events: c_short) !void {
        const request = if (self.mounting) |*pending| pending else return;
        if (self.timeoutMs(platform.clock.monotonicMs()).? == 0) return error.Timeout;
        if (events & (c.POLLERR | c.POLLNVAL | c.POLLHUP) != 0) return error.Disconnected;
        if (events & c.POLLOUT != 0) try request.flush();
        if (events & c.POLLIN == 0) return;
        const event = try request.receive(a, self.object, false);
        switch (event) {
            .waiting => {},
            .unsupported => return error.Unsupported,
            .completed => |completion| {
                defer a.free(completion.path);
                defer a.free(completion.code);
                if (!completion.ok) return error.MountFailed;
                self.stopMount();
                panel.message(tr("Mounted. Check the destination before copying."), .{});
            },
        }
    }

    pub fn pollReady(self: *Offer, panel: *form.Panel, fds: []const c.struct_pollfd) bool {
        var changed = false;
        if (fds[0].revents != 0) {
            self.monitor.clearWake();
            changed = self.refresh();
        }
        if (fds[1].revents != 0) {
            self.connection.finish();
            self.submit(panel) catch |err| panel.message(tr("Could not schedule the backup · {reason}"), .{ .reason = @errorName(err) });
            changed = true;
        }
        if (fds.len > 2 and self.mounting != null) {
            self.advanceMount(panel, fds[2].revents) catch |err| {
                self.stopMount();
                panel.message(tr("Could not mount the drive · {reason}"), .{ .reason = @errorName(err) });
            };
            changed = changed or self.mounting == null;
        }
        return changed;
    }

    fn refresh(self: *Offer) bool {
        const records = self.monitor.takeRecords() orelse return false;
        defer volumes.freeRecords(records);
        self.mount.len = 0;
        self.mount_id = null;
        self.available = for (records) |*record| {
            if (!matches(record, self.drive) or !eq(volumes.text(&record.object), self.object)) continue;
            if (self.incarnation != null and (self.incarnation.? != record.object_incarnation or
                self.generation.? != record.provider_generation)) continue;
            self.incarnation = record.object_incarnation;
            self.generation = record.provider_generation;
            const mount = volumes.text(&record.mount);
            if (mount.len > 0 and (volumes.contains(self.source, mount) or volumes.contains(mount, self.source))) continue;
            if (mount.len > 0) {
                var table = platform.mounts.Table.load(a);
                defer if (table) |*owned| owned.deinit();
                self.mount_id = volumes.mountId(if (table) |*owned| owned else null, record, mount) orelse continue;
            }
            self.mount.set(mount) catch continue;
            break true;
        } else false;
        return true;
    }

    pub fn layout(self: *Offer, panel: *form.Panel) void {
        const width = panel.w - 36;
        panel.label(box(18, 15, width, 30), tr("Back up Documents to this USB drive?"), .heading);
        panel.label(box(18, 51, width, 30), panel.translated(tr("From  {source}"), .{ .source = self.source }), .body);
        panel.label(box(18, 84, width, 30), panel.translated(tr("To  {drive}  ·  {path}"), .{ .drive = self.drive, .path = self.mount.get() }), .body);
        panel.label(box(18, 118, width, 25), if (!self.available) tr("Waiting for the same drive") else if (self.mount.len == 0) tr("Mount this drive before copying files.") else tr("Files will keep existing copies."), .detail);
        const actions = self.buttons();
        const placed = Footer.layout(&actions, footer.preferred, .{ .x = 18, .y = panel.h - 84, .w = width, .h = 36 }, .{ .height = 36, .gap = 10 });
        for (placed.displayed()) |slot| {
            const rect = slot.rect;
            const button = slot.action;
            const label = switch (button.id) {
                .cancel => if (self.sent) tr("Close") else tr("Cancel"),
                .mount => tr("Mount"),
                .backup => tr("Back up"),
            };
            panel.button(box(rect.x, rect.y, rect.w, rect.h), @tagName(button.id), label, .{ .primary = button.role == .primary, .enabled = button.enabled });
        }
    }

    fn buttons(self: *const Offer) [2]Footer.Action {
        const enabled = self.available and self.mounting == null and self.connection.thread == null and !self.sent;
        return .{
            .{ .id = .cancel, .role = .cancel, .width = 102 },
            .{ .id = if (self.mount.len == 0) .mount else .backup, .role = .primary, .width = 128, .enabled = enabled },
        };
    }

    pub fn keyAction(self: *const Offer, sym: u32, unfocused: bool) ?[]const u8 {
        const actions = self.buttons();
        const key = switch (sym) {
            c.XKB_KEY_Escape => Footer.escapeAction(&actions),
            // Mounting and copying each require an explicit choice.
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => if (unfocused) Footer.enterAction(&actions, .cancel) else null,
            else => null,
        };
        return @tagName(key orelse return null);
    }

    pub fn action(self: *Offer, panel: *form.Panel, id: []const u8) !void {
        if (eq(id, "cancel")) {
            self.closed = true;
            return;
        }
        if (self.sent or self.mounting != null or self.connection.thread != null or !self.available) return;
        if (eq(id, "mount") and self.mount.len == 0) {
            const socket = self.env.getPosix("REDIWM_SOCKET") orelse return error.NoIpcSocket;
            self.mounting = try Connection.connect(a, socket, self.object, false);
            self.mounting.?.started = platform.clock.monotonicMs();
            panel.message(tr("Mounting…"), .{});
            return;
        }
        if (!eq(id, "backup") or self.mount.len == 0) return;
        self.target = self.mount;
        self.confirmed_mount = self.mount_id orelse return error.DriveDisconnected;
        self.failure = null;
        try self.connection.start(openFiles, .{self});
        panel.message(tr("Connecting to Files…"), .{});
    }

    fn openFiles(self: *Offer) void {
        self.files_fd = self.connectConfirmed() catch |err| {
            self.failure = err;
            return;
        };
    }

    fn connectConfirmed(self: *Offer) !c_int {
        const path = try a.dupeSentinel(u8, self.target.get(), 0);
        defer a.free(path);
        const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_DIRECTORY | c.O_NOFOLLOW);
        if (fd < 0) return error.DriveDisconnected;
        defer _ = c.close(fd);
        if (platform.mounts.idOfFd(fd) != self.confirmed_mount) return error.DriveDisconnected;
        return connectFiles(self.env);
    }

    fn submit(self: *Offer, panel: *form.Panel) !void {
        if (self.failure) |failure| return failure;
        const fd = self.files_fd;
        self.files_fd = -1;
        defer _ = c.close(fd);
        _ = self.refresh();
        if (self.closed or !self.available or self.confirmed_mount != self.mount_id or !eq(self.target.get(), self.mount.get())) return error.DriveDisconnected;
        // A distinct command makes older Files versions fail closed instead
        // of ignoring an unfamiliar constraint on a path-only SubmitJob.
        try ipc.call(self.env, "version", struct {}{});
        try ipc.request(fd, "SubmitMountedCopy", .{ .operation = "copy", .mount_id = self.confirmed_mount.?, .sources = [_][]const u8{self.source}, .destination = self.mount.get(), .conflicts = "rename" });
        var buffer: [wire.max_line]u8 = undefined;
        const result = try ipc.reply(fd, &buffer);
        const message = try std.json.parseFromSlice(struct { result: struct { job_id: u64 } }, a, result, .{ .ignore_unknown_fields = true });
        defer message.deinit();
        self.sent = true;
        panel.message(tr("Backup queued in Files (job {id})"), .{ .id = message.value.result.job_id });
    }
};

fn connectFiles(env: std.process.Environ) !c_int {
    var paths = try @import("../files/io_endpoint.zig").Paths.fromEnviron(a, env);
    defer paths.deinit(a);
    if (ipc.connect(paths.socket)) |fd| return fd else |_| {}
    var watch = try platform.watch.Watcher.init();
    defer watch.deinit();
    _ = watch.add(std.fs.path.dirname(paths.socket).?, .{ .created = true }) orelse return error.NoWatch;
    var buffer: [platform.exe.max_path]u8 = undefined;
    try ipc.launch(env, &.{ platform.exe.siblingOrName(&buffer, "rediwm-files"), "--service" });
    const deadline = platform.clock.monotonicMs() + 3000;
    while (true) {
        if (ipc.connect(paths.socket)) |fd| return fd else |_| {}
        const left = deadline - platform.clock.monotonicMs();
        if (left <= 0) return error.FilesUnavailable;
        var descriptor = c.struct_pollfd{ .fd = watch.fd, .events = c.POLLIN };
        _ = c.poll(&descriptor, 1, @intCast(@min(left, 100)));
        _ = watch.flush();
    }
}
