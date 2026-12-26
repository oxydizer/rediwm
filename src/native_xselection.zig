// UTF-8 clipboard and PRIMARY for the private rootless X server. Ownership
// changes carry no payload. Convert only on a focused recipient's request.
const std = @import("std");
const c = @import("native_scene");
const alloc = std.heap.c_allocator;
const Clip = c.struct_clipboard;
const Source = c.struct_data_source;
const Server = c.struct_server;
const Connection = ?*c.xcb_connection_t;
const Atom = c.xcb_atom_t;
const Window = c.xcb_window_t;
const Request = c.xcb_selection_request_event_t;
const Event = [*c]c.xcb_generic_event_t;

const transfer_timeout_ms = 5000;
const atom_bytes = 4;

// Handed to the clipboard as a borrowed array of C strings.
var types = [_][*:0]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain" };

fn textType(source: ?*Source) ?[*:0]const u8 {
    const offered = source orelse return null;
    for (types) |mime| if (c.source_advertised(offered, mime)) return mime;
    return null;
}

const Stage = enum { idle, targets, from_x, incremental, writing, to_x };

// One selection. At most one transfer runs at a time.
const Channel = struct {
    bridge: *Bridge,
    clipboard: *Clip,
    selection: Atom,
    // Stands for the X owner in the Wayland clipboard.
    foreign: Source,
    owner: Window = 0,
    timestamp: c.xcb_timestamp_t = 0,
    // Set while this bridge clears its own source.
    reflecting: bool = false,

    stage: Stage = .idle,
    request: Request = undefined,
    requestor: Window = 0,
    watch: ?*c.struct_wl_event_source = null,
    timeout: ?*c.struct_wl_event_source = null,
    fd: c_int = -1,
    bytes: std.ArrayList(u8) = .empty,
    offset: usize = 0,

    fn of(clipboard: [*c]Clip) *Channel {
        return @ptrCast(@alignCast(clipboard.*.bridge.?));
    }

    fn connect(self: *Channel, bridge: *Bridge, clipboard: *Clip, selection: Atom) void {
        self.* = .{
            .bridge = bridge,
            .clipboard = clipboard,
            .selection = selection,
            .foreign = .{
                .clipboard = clipboard,
                .receive = receive,
                .types = .{ .size = @sizeOf(@TypeOf(types)), .data = &types },
            },
        };
        clipboard.bridge = @ptrCast(self);
        clipboard.changed = changed;
        clipboard.focus_changed = focusChanged;
        _ = c.xcb_xfixes_select_selection_input(bridge.connection, bridge.window, selection, c.XCB_XFIXES_SELECTION_EVENT_MASK_SET_SELECTION_OWNER |
            c.XCB_XFIXES_SELECTION_EVENT_MASK_SELECTION_WINDOW_DESTROY |
            c.XCB_XFIXES_SELECTION_EVENT_MASK_SELECTION_CLIENT_CLOSE);
        if (clipboard.source != null) changed(clipboard);
    }

    fn disconnect(self: *Channel) void {
        self.finish(false);
        const clipboard = self.clipboard;
        clipboard.changed = null;
        clipboard.focus_changed = null;
        clipboard.bridge = null;
        if (clipboard.source == &self.foreign) c.clipboard_replace(clipboard, null);
    }

    fn focused(self: *const Channel) bool {
        const server = self.bridge.server;
        return server.locker == null and server.xwayland != null and self.clipboard.focus == server.xwayland;
    }

    fn begin(self: *Channel, fd: c_int) bool {
        self.fd = fd;
        self.timeout = c.wl_event_loop_add_timer(self.bridge.loop(), expired, self);
        if (self.timeout == null or c.wl_event_source_timer_update(self.timeout, transfer_timeout_ms) < 0) return false;
        if (fd < 0) return true;
        const flags = c.fcntl(fd, c.F_GETFL);
        return flags >= 0 and c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) == 0;
    }

    fn finish(self: *Channel, success: bool) void {
        const connection = self.bridge.connection;
        if (self.stage == .to_x) self.bridge.reply(&self.request, success);
        self.stage = .idle;
        if (self.requestor != 0) {
            _ = c.xcb_destroy_window(connection, self.requestor);
            _ = c.xcb_flush(connection);
            self.requestor = 0;
        }
        if (self.watch) |source| _ = c.wl_event_source_remove(source);
        if (self.timeout) |source| _ = c.wl_event_source_remove(source);
        self.watch = null;
        self.timeout = null;
        if (self.fd >= 0) _ = std.c.close(self.fd);
        self.fd = -1;
        self.bytes.clearAndFree(alloc);
        self.offset = 0;
    }

    fn append(self: *Channel, data: []const u8) bool {
        if (data.len > self.bridge.limit - self.bytes.items.len) return false;
        self.bytes.appendSlice(alloc, data) catch return false;
        return true;
    }

    // Use a new requestor for each conversion. A delayed response from a
    // previous X owner cannot be mistaken for a response to a newer paste.
    // Without a descriptor this only asks which types the owner has.
    fn convert(self: *Channel, fd: c_int) void {
        const bridge = self.bridge;
        const connection = bridge.connection;
        if (!self.begin(fd)) return self.finish(false);
        self.stage = if (fd < 0) .targets else .from_x;
        self.requestor = c.xcb_generate_id(connection);
        const events: u32 = c.XCB_EVENT_MASK_PROPERTY_CHANGE;
        _ = c.xcb_create_window(connection, c.XCB_COPY_FROM_PARENT, self.requestor, bridge.root, 0, 0, 1, 1, 0, c.XCB_WINDOW_CLASS_INPUT_ONLY, c.XCB_COPY_FROM_PARENT, c.XCB_CW_EVENT_MASK, &events);
        const target = if (fd < 0) bridge.atoms.targets else bridge.atoms.utf8;
        _ = c.xcb_convert_selection(connection, self.requestor, self.selection, target, self.selection, c.XCB_CURRENT_TIME);
        _ = c.xcb_flush(connection);
    }

    // Only read X properties while dispatching the X socket. The XCB loop
    // drains any other events that a property reply queued internally.
    fn property(self: *Channel) void {
        const bridge = self.bridge;
        const cookie = c.xcb_get_property(bridge.connection, 1, self.requestor, self.selection, c.XCB_GET_PROPERTY_TYPE_ANY, 0, @intCast(bridge.limit / atom_bytes));
        const reply: ?*c.xcb_get_property_reply_t = c.xcb_get_property_reply(bridge.connection, cookie, null);
        defer c.free(reply);
        const value = reply orelse return self.finish(false);
        if (value.bytes_after != 0 or bridge.server.locker != null) return self.finish(false);
        const length: usize = @intCast(c.xcb_get_property_value_length(value));
        const bytes: []const u8 = if (length == 0) &.{} else @as([*]const u8, @ptrCast(c.xcb_get_property_value(value).?))[0..length];
        if (self.stage == .targets) return self.offerTargets(value, bytes);
        if (value.type == bridge.atoms.incremental and self.stage == .from_x) {
            self.stage = .incremental;
            return;
        }
        if (value.type != bridge.atoms.utf8 or value.format != 8 or !self.append(bytes)) return self.finish(false);
        // An empty piece ends an incremental transfer.
        if (self.stage == .incremental and length != 0) return;
        self.stage = .writing;
        self.watch = c.wl_event_loop_add_fd(bridge.loop(), self.fd, c.WL_EVENT_WRITABLE, writePipe, self);
        if (self.watch == null) self.finish(false);
    }

    fn offerTargets(self: *Channel, value: *const c.xcb_get_property_reply_t, bytes: []const u8) void {
        if (value.type != c.XCB_ATOM_ATOM or value.format != 32) return self.finish(false);
        var supported = false;
        for (std.mem.bytesAsSlice(Atom, bytes[0 .. bytes.len / atom_bytes * atom_bytes])) |atom| {
            if (atom == self.bridge.atoms.utf8) supported = true;
        }
        self.finish(true);
        if (supported) c.clipboard_replace(self.clipboard, &self.foreign);
    }

    fn own(self: *Channel, active: bool) void {
        const bridge = self.bridge;
        _ = c.xcb_set_selection_owner(bridge.connection, if (active) bridge.window else c.XCB_NONE, self.selection, c.XCB_CURRENT_TIME);
        _ = c.xcb_flush(bridge.connection);
    }
};

fn channelOf(data: ?*anyopaque) *Channel {
    return @ptrCast(@alignCast(data.?));
}

fn expired(data: ?*anyopaque) callconv(.c) c_int {
    channelOf(data).finish(false);
    return 0;
}

// A Wayland sender writes into a pipe. Drain it without blocking the WM
// and send SelectionNotify only after the complete property is available.
fn readPipe(fd: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const channel = channelOf(data);
    var bytes: [16384]u8 = undefined;
    while (channel.focused()) {
        const count = std.c.read(fd, &bytes, bytes.len);
        if (count < 0) switch (std.c.errno(count)) {
            .INTR => continue,
            .AGAIN => return 0,
            else => break,
        };
        if (!channel.append(bytes[0..@intCast(count)])) break;
        if (count != 0) continue;
        const request = &channel.request;
        const result = channel.bytes.items;
        _ = c.xcb_change_property(channel.bridge.connection, c.XCB_PROP_MODE_REPLACE, request.requestor, request.property, request.target, 8, @intCast(result.len), result.ptr);
        channel.finish(true);
        return 0;
    }
    channel.finish(false);
    return 0;
}

fn writePipe(fd: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const channel = channelOf(data);
    while (channel.offset < channel.bytes.items.len) {
        const rest = channel.bytes.items[channel.offset..];
        const written = std.c.write(fd, rest.ptr, rest.len);
        if (written < 0) switch (std.c.errno(written)) {
            .INTR => continue,
            .AGAIN => return 0,
            else => break,
        };
        if (written == 0) break;
        channel.offset += @intCast(written);
    }
    channel.finish(channel.offset == channel.bytes.items.len);
    return 0;
}

// A Wayland client pastes from the X owner.
fn receive(source: [*c]Source, fd: c_int) callconv(.c) void {
    const channel: *Channel = @fieldParentPtr("foreign", @as(*Source, source));
    if (channel.owner == 0 or channel.stage != .idle or channel.bridge.server.locker != null) {
        _ = std.c.close(fd);
        return;
    }
    channel.convert(fd);
}

fn changed(clipboard: [*c]Clip) callconv(.c) void {
    const channel = Channel.of(clipboard);
    channel.finish(false);
    if (channel.reflecting or clipboard.*.source == &channel.foreign) return;
    channel.owner = 0;
    channel.own(textType(clipboard.*.source) != null);
}

fn focusChanged(clipboard: [*c]Clip) callconv(.c) void {
    const channel = Channel.of(clipboard);
    if (channel.stage != .targets or channel.bridge.server.locker != null) channel.finish(false);
}

const Atoms = struct { targets: Atom, utf8: Atom, text: Atom, timestamp: Atom, incremental: Atom, clipboard: Atom };

const Bridge = struct {
    server: *Server,
    connection: Connection,
    root: Window,
    window: Window,
    atoms: Atoms,
    // The XFixes event for a new owner.
    notify: u8,
    // The most bytes that one transfer may hold.
    limit: usize,
    regular: Channel = undefined,
    primary: Channel = undefined,

    fn loop(self: *const Bridge) ?*c.struct_wl_event_loop {
        return c.wl_display_get_event_loop(self.server.display);
    }

    fn lookup(self: *Bridge, selection: Atom) ?*Channel {
        if (selection == self.regular.selection) return &self.regular;
        if (selection == self.primary.selection) return &self.primary;
        return null;
    }

    fn reply(self: *Bridge, request: *const Request, success: bool) void {
        const event: c.xcb_selection_notify_event_t = .{
            .response_type = c.XCB_SELECTION_NOTIFY,
            .time = request.time,
            .requestor = request.requestor,
            .selection = request.selection,
            .target = request.target,
            .property = if (success) request.property else c.XCB_NONE,
        };
        // SendEvent consumes a full wire event, including protocol padding.
        var wire: [32]u8 = @splat(0);
        const bytes = std.mem.asBytes(&event);
        @memcpy(wire[0..bytes.len], bytes);
        _ = c.xcb_send_event(self.connection, 0, request.requestor, 0, &wire);
        _ = c.xcb_flush(self.connection);
    }

    fn answer(self: *Bridge, request: *const Request, kind: Atom, words: []const u32) void {
        _ = c.xcb_change_property(self.connection, c.XCB_PROP_MODE_REPLACE, request.requestor, request.property, kind, 32, @intCast(words.len), words.ptr);
        self.reply(request, true);
    }

    fn requestFromX(self: *Bridge, event: *const Request) void {
        const channel = self.lookup(event.selection) orelse return;
        if (event.owner != self.window) return;
        var request = event.*;
        if (request.property == 0) request.property = request.target;
        const source: ?*Source = channel.clipboard.source;
        const mime = textType(source);
        if (mime == null or source == &channel.foreign or self.server.locker != null) return self.reply(&request, false);
        const atoms = &self.atoms;
        if (request.target == atoms.targets)
            return self.answer(&request, c.XCB_ATOM_ATOM, &.{ atoms.targets, atoms.timestamp, atoms.utf8, atoms.text });
        if (request.target == atoms.timestamp) return self.answer(&request, c.XCB_ATOM_INTEGER, &.{channel.timestamp});
        if (!channel.focused() or channel.stage != .idle or
            (request.target != atoms.utf8 and request.target != atoms.text)) return self.reply(&request, false);
        var pipes: [2]c_int = undefined;
        if (std.c.pipe2(&pipes, .{ .CLOEXEC = true }) < 0) return self.reply(&request, false);
        channel.request = request;
        channel.stage = .to_x;
        if (channel.begin(pipes[0])) channel.watch = c.wl_event_loop_add_fd(self.loop(), pipes[0], c.WL_EVENT_READABLE, readPipe, channel);
        if (channel.watch == null) {
            _ = std.c.close(pipes[1]);
            return channel.finish(false);
        }
        c.source_send(source, mime, pipes[1]);
    }

    fn ownership(self: *Bridge, event: *const c.xcb_xfixes_selection_notify_event_t) void {
        const channel = self.lookup(event.selection) orelse return;
        if (event.window != self.window) return;
        if (event.owner == self.window) {
            channel.timestamp = event.selection_timestamp;
            return;
        }
        channel.finish(false);
        if (channel.clipboard.source == &channel.foreign) {
            channel.reflecting = true;
            c.clipboard_replace(channel.clipboard, null);
            channel.reflecting = false;
        }
        if (event.owner == 0) return;
        if (!channel.focused()) {
            if (textType(channel.clipboard.source) != null) channel.own(true);
            return;
        }
        channel.owner = event.owner;
        channel.timestamp = event.selection_timestamp;
        channel.convert(-1);
    }

    // The owner has answered a conversion.
    fn converted(self: *Bridge, event: *const c.xcb_selection_notify_event_t) void {
        const channel = self.lookup(event.selection) orelse return;
        if (channel.requestor != event.requestor or (channel.stage != .targets and channel.stage != .from_x)) return;
        if (event.property != channel.selection) return channel.finish(false);
        channel.property();
    }

    fn incremented(self: *Bridge, event: *const c.xcb_property_notify_event_t) void {
        const channel = self.lookup(event.atom) orelse return;
        if (channel.stage == .incremental and channel.requestor == event.window and event.state == c.XCB_PROPERTY_NEW_VALUE) channel.property();
    }
};

fn bridgeOf(selections: ?*c.struct_xselections) ?*Bridge {
    return @ptrCast(@alignCast(selections));
}

export fn xselections_event(selections: ?*c.struct_xselections, raw: Event) void {
    const self = bridgeOf(selections) orelse return;
    if (raw.*.response_type == self.notify) return self.ownership(@ptrCast(raw));
    switch (raw.*.response_type & 0x7f) {
        c.XCB_SELECTION_REQUEST => self.requestFromX(@ptrCast(raw)),
        c.XCB_SELECTION_NOTIFY => self.converted(@ptrCast(raw)),
        c.XCB_PROPERTY_NOTIFY => self.incremented(@ptrCast(raw)),
        else => {},
    }
}

export fn xselections_finish(selections: ?*c.struct_xselections) void {
    const self = bridgeOf(selections) orelse return;
    self.regular.disconnect();
    self.primary.disconnect();
    alloc.destroy(self);
}

fn internAtoms(connection: Connection) ?Atoms {
    const atoms: Atoms = .{
        .targets = c.xwm_atom(connection, "TARGETS"),
        .utf8 = c.xwm_atom(connection, "UTF8_STRING"),
        .text = c.xwm_atom(connection, "text/plain;charset=utf-8"),
        .timestamp = c.xwm_atom(connection, "TIMESTAMP"),
        .incremental = c.xwm_atom(connection, "INCR"),
        .clipboard = c.xwm_atom(connection, "CLIPBOARD"),
    };
    inline for (@typeInfo(Atoms).@"struct".field_names) |name| if (@field(atoms, name) == 0) return null;
    return atoms;
}

// Requests can carry a property only up to the server's request limit.
fn transferLimit(server: *const Server, connection: Connection) ?usize {
    const maximum = @as(usize, c.xcb_get_maximum_request_length(connection)) * atom_bytes;
    const overhead = @sizeOf(c.xcb_change_property_request_t) + atom_bytes;
    if (maximum <= overhead) return null;
    return @min(server.desktop_input.*.clipboard_limit, maximum - overhead);
}

export fn xselections_start(server: *Server, connection: Connection, root: Window, window: Window) ?*c.struct_xselections {
    const extension: ?*const c.xcb_query_extension_reply_t = c.xcb_get_extension_data(connection, &c.xcb_xfixes_id);
    if (extension == null or extension.?.present == 0) return null;
    const version = c.xcb_xfixes_query_version_reply(connection, c.xcb_xfixes_query_version(connection, 2, 0), null);
    if (version == null) return null;
    c.free(version);
    const limit = transferLimit(server, connection) orelse return null;
    const atoms = internAtoms(connection) orelse return null;
    const bridge = alloc.create(Bridge) catch return null;
    bridge.* = .{
        .server = server,
        .connection = connection,
        .root = root,
        .window = window,
        .atoms = atoms,
        .notify = extension.?.first_event + @as(u8, c.XCB_XFIXES_SELECTION_NOTIFY),
        .limit = limit,
    };
    bridge.regular.connect(bridge, &server.seat.*.clipboard, atoms.clipboard);
    bridge.primary.connect(bridge, &server.seat.*.primary, c.XCB_ATOM_PRIMARY);
    return @ptrCast(bridge);
}
