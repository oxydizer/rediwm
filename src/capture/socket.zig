//! Connections that may enumerate physical panels. Their Wayland clients
//! share the compositor display with ordinary clients, with a capture-only
//! registry view and an output layout for xdg-output.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const Server = @import("../Server.zig");
const Head = @import("../Head.zig");
const ipc = @import("../ipc/server.zig");
const auto_place = @import("../output/auto_place.zig");
const gpa = @import("../main.zig").gpa;
const log = std.log.scoped(.capture);

const allowed_globals = std.StaticStringMap(void).initComptime(.{
    .{ "wl_output", {} },
    .{ "wl_shm", {} },
    .{ "zwp_linux_dmabuf_v1", {} },
    .{ "zwlr_screencopy_manager_v1", {} },
    .{ "ext_image_copy_capture_manager_v1", {} },
    .{ "ext_output_image_capture_source_manager_v1", {} },
    .{ "ext_foreign_toplevel_image_capture_source_manager_v1", {} },
    .{ "ext_foreign_toplevel_list_v1", {} },
});

pub const Socket = struct {
    server: *Server,
    name: [:0]u8,
    path: []u8,
    fd: std.posix.fd_t,
    source: *wl.EventSource,
    layout: *wlr.OutputLayout,
    xdg: *wlr.XdgOutputManagerV1,
    clients: wl.list.Head(Client, .link) = undefined,

    pub fn create(server: *Server, display_name: []const u8) !*Socket {
        const directory = server.environ.getPosix("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
        const self = try gpa.create(Socket);
        errdefer gpa.destroy(self);
        const name = try std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ @import("../child_env.zig").capture_prefix, display_name }, 0);
        errdefer gpa.free(name);
        const path = try std.fs.path.join(gpa, &.{ directory, name });
        errdefer gpa.free(path);
        const fd = try ipc.listenPrivate(path);
        errdefer {
            _ = std.c.close(fd);
            ipc.unlinkFile(path);
        }
        const source = try server.wl_server.getEventLoop().addFd(*Socket, fd, .{ .readable = true }, accept, self);
        errdefer source.remove();
        const layout = try wlr.OutputLayout.create(server.wl_server);
        errdefer layout.destroy();
        const xdg = try wlr.XdgOutputManagerV1.create(server.wl_server, layout);
        self.* = .{ .server = server, .name = name, .path = path, .fd = fd, .source = source, .layout = layout, .xdg = xdg };
        self.clients.init();
        log.info("capture socket available as REDIWM_CAPTURE_DISPLAY={s}", .{name});
        return self;
    }

    // The compositor destroys clients before tearing down either layout.
    pub fn deinit(self: *Socket) void {
        self.source.remove();
        _ = std.c.close(self.fd);
        ipc.unlinkFile(self.path);
        std.debug.assert(self.clients.empty());
        var heads = self.server.heads.iterator(.forward);
        while (heads.next()) |head| self.withdrawHead(head, false);
        self.layout.destroy();
        gpa.free(self.path);
        gpa.free(self.name);
        gpa.destroy(self);
    }

    pub fn ownsClient(self: *const Socket, client: *const wl.Client) bool {
        var clients = @constCast(&self.clients).iterator(.forward);
        while (clients.next()) |entry| if (entry.wl_client == client) return true;
        return false;
    }

    pub fn allowsGlobal(self: *const Socket, global: *const wl.Global, name: []const u8) bool {
        return self.xdg.global == global or allowed_globals.has(name);
    }

    fn accept(fd: c_int, _: wl.EventMask, self: *Socket) c_int {
        const client_fd = std.c.accept4(fd, null, null, std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK);
        if (client_fd < 0) return 0;
        self.acceptClient(client_fd) catch |err| {
            _ = std.c.close(client_fd);
            log.debug("capture connection refused: {}", .{err});
        };
        return 0;
    }

    fn acceptClient(self: *Socket, fd: c_int) !void {
        if (!ipc.capturePeerAllowed(fd, gpa)) return error.UntrustedPeer;
        const entry = try gpa.create(Client);
        errdefer gpa.destroy(entry);
        const client = wl.Client.create(self.server.wl_server, fd) orelse return error.OutOfMemory;
        entry.* = .{ .wl_client = client };
        client.addDestroyListener(&entry.on_destroy);
        self.clients.append(entry);
    }

    pub fn syncLayout(self: *Socket) void {
        var views = self.server.outputs.iterator(.forward);
        while (views.next()) |output| {
            const box = output.cached_box;
            if (!output.isProxy() and output.head.rebuilding_split) continue;
            self.place(output.wlr_output, box.x, box.y);
        }

        var heads = self.server.heads.iterator(.forward);
        while (heads.next()) |head| {
            if (!head.isSplit() or head.rebuilding_split) continue;
            const first = head.outputs.first() orelse continue;
            const offset = auto_place.offsetOf(first);
            if (!head.capture_only) {
                // The global filter is called during wl_global_create, before
                // wlroots assigns wlr_output.global. Mark its scope first.
                head.capture_only = true;
                labelPanel(head);
            }
            self.place(head.wlr_output, first.cached_box.x - offset[0], first.cached_box.y - offset[1]);
        }
    }

    fn place(self: *Socket, output: *wlr.Output, x: i32, y: i32) void {
        var entries = self.layout.outputs.iterator(.forward);
        const entry = while (entries.next()) |entry| {
            if (entry.output == output) break entry;
        } else null;
        if (entry == null or entry.?.x != x or entry.?.y != y) {
            _ = self.layout.add(output, x, y) catch {
                log.warn("could not publish {s} to the capture layout", .{output.name});
                return;
            };
        }
        // The primary layout can withdraw the global while this layout
        // retains its entry (when a physical display becomes split).
        if (output.enabled and output.global == null) output.createGlobal(self.server.wl_server);
    }

    pub fn withdrawHead(self: *Socket, head: *Head, restore_label: bool) void {
        _ = self;
        if (!head.capture_only) return;
        head.wlr_output.destroyGlobal();
        if (head.capture_description) |description| {
            if (restore_label) head.wlr_output.setDescription(description.ptr);
            gpa.free(description);
            head.capture_description = null;
        }
        head.capture_only = false;
    }

    fn labelPanel(head: *Head) void {
        const output = head.wlr_output;
        const original = output.description orelse return;
        const description = gpa.dupeSentinel(u8, std.mem.span(original), 0) catch return;
        const label = std.fmt.allocPrintSentinel(gpa, "{s} — {s}", .{ @import("i18n").tr("Whole display"), description }, 0) catch {
            gpa.free(description);
            return;
        };
        defer gpa.free(label);
        head.capture_description = description;
        output.setDescription(label.ptr);
    }
};

const Client = struct {
    wl_client: *wl.Client,
    link: wl.list.Link = undefined,
    on_destroy: wl.Listener(*wl.Client) = .init(destroy),

    fn destroy(listener: *wl.Listener(*wl.Client), _: *wl.Client) void {
        const self: *Client = @fieldParentPtr("on_destroy", listener);
        listener.link.remove();
        self.link.remove();
        gpa.destroy(self);
    }
};
