//! Clipboard, primary selection and optional file drops for Wayland windows. Pollable
//! transfers have a size bound and a deadline.
const std = @import("std");
const wayland = @import("wayland").client;
const wl = wayland.wl;
const zwp = wayland.zwp;
const c = @import("c_gfx");
const now = @import("ui").key_repeat.nowMs;
const a = std.heap.c_allocator;

pub const limit = 1024 * 1024;
const image_limit = 32 * 1024 * 1024;
const image_types = [_][:0]const u8{ "image/png", "image/jpeg", "image/webp" };
pub const timeout_ms = 10_000;
/// Poll slots: one receive and this many concurrent sends.
pub const max_sends = 8;
pub const slots = 1 + max_sends;
pub const clipboard_slots = slots + 1;
const uri_list = "text/uri-list";

pub const DropHandler = struct {
    owner: *anyopaque,
    target: *const fn (*anyopaque, f64, f64) ?u64,
    receive: *const fn (*anyopaque, u64, []const u8) bool,
};

pub const DropRouter = struct {
    owner: *anyopaque,
    handlerFor: *const fn (*anyopaque, *wl.Surface) ?DropHandler,
};

const Send = struct { fd: c_int, bytes: []u8, offset: usize = 0, started: i64 };

/// A finished paste; the caller frees it with `deinit`.
pub const Received = struct {
    mime: ?[:0]const u8 = null,
    bytes: std.ArrayList(u8) = .empty,
    pub fn deinit(self: *Received) void {
        self.bytes.deinit(a);
    }
};
const Receive = struct {
    mime: ?[:0]const u8 = null,
    fd: c_int,
    started: i64,
    bytes: std.ArrayList(u8) = .empty,

    fn start(proxy: anytype, mime: [:0]const u8) !Receive {
        var fds: [2]c_int = undefined;
        if (c.pipe2(&fds, c.O_CLOEXEC) != 0) return error.PipeFailed;
        defer _ = c.close(fds[1]);
        errdefer _ = c.close(fds[0]);
        if (c.fcntl(fds[0], c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) return error.NonblockingFailed;
        proxy.receive(mime, fds[1]);
        return .{ .fd = fds[0], .started = now() };
    }

    fn deinit(self: *Receive) void {
        _ = c.close(self.fd);
        self.bytes.deinit(a);
    }
};

pub const Clipboard = Channel(false);
pub const PrimarySelection = Channel(true);

fn Channel(comptime primary: bool) type {
    const Manager = if (primary) zwp.PrimarySelectionDeviceManagerV1 else wl.DataDeviceManager;
    const Device = if (primary) zwp.PrimarySelectionDeviceV1 else wl.DataDevice;
    const SourceProxy = if (primary) zwp.PrimarySelectionSourceV1 else wl.DataSource;
    const OfferProxy = if (primary) zwp.PrimarySelectionOfferV1 else wl.DataOffer;

    return struct {
        const Self = @This();
        const Offer = struct {
            proxy: *OfferProxy,
            utf8: bool = false,
            text: bool = false,
            utf8_string: bool = false,
            image: bool = false,
            image_mime: ?[:0]const u8 = null,
            uri: bool = false,
            copy: bool = false,

            fn textMime(offer: *const Offer) ?[:0]const u8 {
                if (offer.utf8) return "text/plain;charset=utf-8";
                if (offer.text) return "text/plain";
                if (primary and offer.utf8_string) return "UTF8_STRING";
                return null;
            }
        };
        const Source = struct { owner: *Self, proxy: *SourceProxy, bytes: []u8 };
        const Drag = struct { handler: DropHandler, offer: *Offer, serial: u32, x: f64, y: f64, accepting: bool = false };
        const Drop = struct { handler: DropHandler, offer: *Offer, token: u64, receive: Receive };

        manager: ?*Manager = null,
        device: ?*Device = null,
        offers: std.ArrayList(*Offer) = .empty,
        selection: ?*Offer = null,
        source: ?*Source = null,
        sends: std.ArrayList(Send) = .empty,
        receive: ?Receive = null,
        drop_router: ?DropRouter = null,
        drag: ?Drag = null,
        drop: ?Drop = null,

        pub fn bind(self: *Self, registry: *wl.Registry, name: u32, version: u32) void {
            if (self.manager == null) self.manager = registry.bind(name, Manager, @min(version, if (primary) 1 else 3)) catch null;
        }
        pub fn setup(self: *Self, seat: *wl.Seat) void {
            const manager = self.manager orelse return;
            if (self.device != null) return;
            self.device = (if (primary) manager.getDevice(seat) else manager.getDataDevice(seat)) catch return;
            self.device.?.setListener(*Self, deviceEvent, self);
        }
        pub fn deinit(self: *Self) void {
            self.cancelPaste();
            self.finishDrop(false);
            self.leaveDrag();
            for (self.sends.items) |*send| endSend(send);
            self.sends.deinit(a);
            if (self.source) |source| destroySource(source);
            self.source = null;
            if (self.selection) |selection| destroyOffer(selection);
            for (self.offers.items) |offer| destroyOffer(offer);
            self.offers.deinit(a);
            if (self.device) |device| {
                if (primary) device.destroy() else if (device.getVersion() >= 2) device.release() else device.destroy();
            }
            if (self.manager) |manager| manager.destroy();
            self.* = .{};
        }

        /// Owns the selection with `bytes` from the input event `serial`.
        pub fn publish(self: *Self, bytes: []const u8, serial: u32) !void {
            const manager = self.manager orelse return error.NoClipboard;
            const device = self.device orelse return error.NoClipboard;
            if (bytes.len > limit) return error.TooLarge;
            const source = try a.create(Source);
            errdefer a.destroy(source);
            const copy = try a.dupe(u8, bytes);
            errdefer a.free(copy);
            const proxy = try (if (primary) manager.createSource() else manager.createDataSource());
            source.* = .{ .owner = self, .proxy = proxy, .bytes = copy };
            proxy.setListener(*Source, sourceEvent, source);
            proxy.offer("text/plain;charset=utf-8");
            proxy.offer("text/plain");
            if (primary) proxy.offer("UTF8_STRING");
            device.setSelection(proxy, serial);
            if (self.source) |old| destroySource(old);
            self.source = source;
        }

        pub fn imageWithoutText(self: *const Self) bool {
            if (self.source != null) return false;
            const offer = self.selection orelse return false;
            return offer.image and offer.textMime() == null;
        }

        /// Starts reading the selection. Our own selection is returned at once
        /// (valid until the next publish); another client's arrives through
        /// `dispatch`. Null when there is nothing to paste or it is pending.
        pub fn paste(self: *Self) !?[]const u8 {
            return self.pasteWithImages(false);
        }

        fn pasteMime(self: *const Self, images: bool) ?[:0]const u8 {
            const offer = self.selection orelse return null;
            return (if (images) offer.image_mime else null) orelse offer.textMime();
        }

        /// Image data is only requested for an explicit media paste.
        /// Text fields and primary selections retain the text-only path.
        pub fn pasteWithImages(self: *Self, images: bool) !?[]const u8 {
            self.cancelPaste();
            if (self.source) |source| return source.bytes;
            const mime = self.pasteMime(images) orelse return null;
            self.receive = try Receive.start(self.selection.?.proxy, mime);
            if (images) self.receive.?.mime = mime;
            return null;
        }

        pub fn pollFds(self: *const Self, fds: *[if (primary) slots else clipboard_slots]c.struct_pollfd) void {
            fds[0] = .{ .fd = if (self.receive) |receive| receive.fd else -1, .events = c.POLLIN, .revents = 0 };
            for (fds[1..][0..max_sends], 0..) |*fd, i| fd.* = .{ .fd = if (i < self.sends.items.len) self.sends.items[i].fd else -1, .events = c.POLLOUT, .revents = 0 };
            if (!primary) fds[slots] = .{ .fd = if (self.drop) |drop| drop.receive.fd else -1, .events = c.POLLIN, .revents = 0 };
        }

        /// Milliseconds until the oldest transfer's deadline, if any is running.
        pub fn timeoutMs(self: *const Self, at: i64) ?i64 {
            var started: ?i64 = if (self.receive) |receive| receive.started else null;
            if (self.drop) |drop| started = @min(started orelse drop.receive.started, drop.receive.started);
            for (self.sends.items) |send| started = if (started) |old| @min(old, send.started) else send.started;
            return if (started) |first| @max(0, first + timeout_ms - at) else null;
        }

        /// Ignore text transfer errors for callers without a failure callback.
        pub fn dispatch(self: *Self) ?Received {
            return self.dispatchChecked() catch null;
        }

        fn dispatchChecked(self: *Self) !?Received {
            var result: ?Received = null;
            var failed = false;
            if (self.receive) |*receive| {
                const done = now() - receive.started >= timeout_ms or (readChunk(receive) catch blk: {
                    failed = true;
                    break :blk true;
                });
                if (done) {
                    failed = failed or now() - receive.started >= timeout_ms;
                    if (!failed and receive.bytes.items.len > 0) {
                        result = .{ .bytes = receive.bytes, .mime = receive.mime };
                        receive.bytes = .empty;
                    } else if (receive.mime) |mime| {
                        // Media consumers retire the request even on failure.
                        result = .{ .mime = mime };
                        failed = false;
                    }
                    self.cancelPaste();
                }
            }
            var i: usize = 0;
            while (i < self.sends.items.len) {
                const sends = &self.sends.items[i];
                const done = now() - sends.started >= timeout_ms or (writeChunk(sends) catch true);
                if (done) {
                    var ended = self.sends.swapRemove(i);
                    endSend(&ended);
                } else i += 1;
            }
            if (failed) return error.PasteFailed;
            return result;
        }

        pub fn dispatchPaste(self: *Self, comptime Client: type, pending: *?*Client) void {
            const completion = self.dispatchChecked() catch {
                const target = pending.* orelse return;
                pending.* = null;
                if (!replacementRequested(target.app)) notifyFailure(target.app, primary);
                return;
            };
            var received = completion orelse return;
            defer received.deinit();
            const target = pending.* orelse return;
            pending.* = null;
            if (replacementRequested(target.app)) return;
            if (primary) {
                target.app.pastePrimary(received.bytes.items);
            } else if (Client.has_images and received.mime != null) {
                target.app.pasteImage(received.mime.?, received.bytes.items);
            } else target.app.pasteText(received.bytes.items);
        }

        fn replacementRequested(app: anytype) bool {
            return if (primary) app.primary_paste_requested else app.paste_requested;
        }

        pub fn cancelPaste(self: *Self) void {
            if (self.receive) |*receive| receive.deinit();
            self.receive = null;
        }

        pub fn dispatchDrop(self: *Self) void {
            const drop = if (self.drop) |*drop_value| drop_value else return;
            if (now() - drop.receive.started >= timeout_ms) return self.finishDrop(false);
            if (!(readChunk(&drop.receive) catch return self.finishDrop(false))) return;
            const handler = drop.handler;
            const accepted = handler.receive(handler.owner, drop.token, drop.receive.bytes.items);
            self.finishDrop(accepted);
        }

        fn finishDrop(self: *Self, accepted: bool) void {
            if (!primary) if (self.drop) |*drop| {
                const proxy = drop.offer.proxy;
                if (accepted and proxy.getVersion() >= 3) proxy.finish();
                destroyOffer(drop.offer);
                drop.receive.deinit();
                self.drop = null;
            };
        }

        pub fn cancelDropFor(self: *Self, owner: *anyopaque) void {
            if (self.drag) |drag| if (drag.handler.owner == owner) self.leaveDrag();
            if (self.drop) |drop| if (drop.handler.owner == owner) self.finishDrop(false);
        }

        fn leaveDrag(self: *Self) void {
            if (self.drag) |drag| destroyOffer(drag.offer);
            self.drag = null;
        }

        fn updateDrag(self: *Self, x: f64, y: f64, entered: bool) void {
            const drag = if (self.drag) |*drag_value| drag_value else return;
            drag.x = x;
            drag.y = y;
            const handler = drag.handler;
            const accept = self.drop == null and handler.target(handler.owner, x, y) != null;
            if (!entered and accept == drag.accepting) return;
            drag.accepting = accept;
            const proxy = drag.offer.proxy;
            proxy.accept(drag.serial, if (accept) uri_list else null);
            if (proxy.getVersion() >= 3) proxy.setActions(.{ .copy = accept }, .{ .copy = accept });
        }

        fn startDrop(self: *Self) void {
            const drag = self.drag orelse return;
            self.drag = null;
            const proxy = drag.offer.proxy;
            if (!drag.accepting or self.drop != null or (proxy.getVersion() >= 3 and !drag.offer.copy)) return destroyOffer(drag.offer);
            const handler = drag.handler;
            const token = handler.target(handler.owner, drag.x, drag.y) orelse return destroyOffer(drag.offer);
            const receive = Receive.start(proxy, uri_list) catch return destroyOffer(drag.offer);
            self.drop = .{ .handler = handler, .offer = drag.offer, .token = token, .receive = receive };
        }
        fn readChunk(receive: *Receive) !bool {
            var buf: [65536]u8 = undefined;
            // One chunk per loop iteration keeps a large offer fair to input.
            while (true) {
                const got = c.read(receive.fd, &buf, buf.len);
                if (got == 0) return true;
                if (got < 0) switch (std.posix.errno(got)) {
                    .INTR => continue,
                    .AGAIN => return false,
                    else => return error.ReadFailed,
                };
                const cap: usize = if (receive.mime != null and std.mem.startsWith(u8, receive.mime.?, "image/")) image_limit else limit;
                if (receive.bytes.items.len + @as(usize, @intCast(got)) > cap) return error.TooLarge;
                try receive.bytes.appendSlice(a, buf[0..@intCast(got)]);
                return false;
            }
        }
        fn writeChunk(send: *Send) !bool {
            while (send.offset < send.bytes.len) {
                const wrote = c.write(send.fd, send.bytes.ptr + send.offset, @min(65536, send.bytes.len - send.offset));
                if (wrote < 0) switch (std.posix.errno(wrote)) {
                    .INTR => continue,
                    .AGAIN => return false,
                    else => return error.WriteFailed,
                };
                if (wrote == 0) return error.WriteFailed;
                send.offset += @intCast(wrote);
                return send.offset == send.bytes.len;
            }
            return true;
        }
        fn endSend(send: *Send) void {
            _ = c.close(send.fd);
            a.free(send.bytes);
        }
        fn destroySource(source: *Source) void {
            source.proxy.destroy();
            a.free(source.bytes);
            a.destroy(source);
        }
        fn destroyOffer(offer: *Offer) void {
            offer.proxy.destroy();
            a.destroy(offer);
        }

        fn takeOffer(self: *Self, proxy: ?*OfferProxy) ?*Offer {
            const id = proxy orelse return null;
            for (self.offers.items, 0..) |offer, i| {
                if (offer.proxy == id) return self.offers.swapRemove(i);
            }
            return null;
        }

        pub fn clear(self: *Self, serial: u32) void {
            const source = self.source orelse return;
            self.device.?.setSelection(null, serial);
            self.source = null;
            destroySource(source);
        }

        fn offerEvent(_: *OfferProxy, event: OfferProxy.Event, offer: *Offer) void {
            if (event == .offer) {
                const mime = std.mem.span(event.offer.mime_type);
                if (std.mem.eql(u8, mime, "text/plain;charset=utf-8")) offer.utf8 = true;
                if (std.mem.eql(u8, mime, "text/plain")) offer.text = true;
                if (primary and std.mem.eql(u8, mime, "UTF8_STRING")) offer.utf8_string = true;
                if (!primary and std.mem.startsWith(u8, mime, "image/")) {
                    offer.image = true;
                    for (image_types) |supported| {
                        if (std.mem.eql(u8, mime, supported) and (offer.image_mime == null or std.mem.eql(u8, supported, "image/png")))
                            offer.image_mime = supported;
                    }
                }
                if (!primary and std.mem.eql(u8, mime, uri_list)) offer.uri = true;
            }
            if (!primary and event == .action) offer.copy = event.action.dnd_action.copy;
        }
        fn deviceEvent(_: *Device, event: Device.Event, self: *Self) void {
            if (event == .data_offer) {
                const data = event.data_offer;
                const proxy = if (primary) data.offer else data.id;
                const offer = a.create(Offer) catch return proxy.destroy();
                offer.* = .{ .proxy = proxy };
                self.offers.append(a, offer) catch {
                    proxy.destroy();
                    a.destroy(offer);
                    return;
                };
                proxy.setListener(*Offer, offerEvent, offer);
            } else if (event == .selection) {
                if (self.selection) |old| {
                    if (old.proxy == event.selection.id) return;
                    destroyOffer(old);
                }
                self.selection = self.takeOffer(event.selection.id);
            } else if (!primary) switch (event) {
                .enter => |enter| {
                    self.leaveDrag();
                    const offer = self.takeOffer(enter.id) orelse return;
                    const handler = if (self.drop_router) |router| router.handlerFor(router.owner, enter.surface orelse return destroyOffer(offer)) else null;
                    if (!offer.uri or handler == null) {
                        offer.proxy.accept(enter.serial, null);
                        return destroyOffer(offer);
                    }
                    self.drag = .{ .handler = handler.?, .offer = offer, .serial = enter.serial, .x = enter.x.toDouble(), .y = enter.y.toDouble() };
                    self.updateDrag(enter.x.toDouble(), enter.y.toDouble(), true);
                },
                .motion => |motion| self.updateDrag(motion.x.toDouble(), motion.y.toDouble(), false),
                .leave => self.leaveDrag(),
                .drop => self.startDrop(),
                else => {},
            };
        }
        fn sourceEvent(_: *SourceProxy, event: SourceProxy.Event, source: *Source) void {
            const self = source.owner;
            if (event == .send) {
                const args = event.send;
                const mime = std.mem.span(args.mime_type);
                const text = std.mem.eql(u8, mime, "text/plain") or std.mem.eql(u8, mime, "text/plain;charset=utf-8") or
                    (primary and std.mem.eql(u8, mime, "UTF8_STRING"));
                if (!text or self.sends.items.len >= max_sends) {
                    _ = c.close(args.fd);
                    return;
                }
                const flags = c.fcntl(args.fd, c.F_GETFL, @as(c_int, 0));
                const bytes = a.dupe(u8, source.bytes) catch null;
                if (flags < 0 or c.fcntl(args.fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0 or bytes == null) {
                    if (bytes) |owned| a.free(owned);
                    _ = c.close(args.fd);
                    return;
                }
                self.sends.append(a, .{ .fd = args.fd, .bytes = bytes.?, .started = now() }) catch {
                    a.free(bytes.?);
                    _ = c.close(args.fd);
                };
            } else if (event == .cancelled) {
                if (self.source == source) self.source = null;
                destroySource(source);
            }
        }
    };
}

fn notifyFailure(app: anytype, primary: bool) void {
    if (@hasDecl(@TypeOf(app.*), "pasteFailed")) app.pasteFailed(primary);
}

/// Clipboard, primary selection and drop callbacks for window.Host.
pub fn Host(comptime Client: type) type {
    return struct {
        pub fn fileDropTarget(owner: *anyopaque, x: f64, y: f64) ?u64 {
            const self: *Client = @ptrCast(@alignCast(owner));
            return self.app.fileDropTarget(x, y - @as(f64, @floatFromInt(self.titlebarHeight())));
        }

        pub fn receiveFileDrop(owner: *anyopaque, token: u64, bytes: []const u8) bool {
            const self: *Client = @ptrCast(@alignCast(owner));
            return self.app.receiveFileDrop(token, bytes);
        }

        /// Publishes a bumped clipboard revision and starts a requested paste.
        pub fn syncClipboard(self: *Client) void {
            if (!Client.has_clipboard) return;
            if (self.app.clipboard_revision != self.clipboard_revision) {
                self.clipboard_revision = self.app.clipboard_revision;
                self.selections.clipboard.publish(self.app.clipboardText(), self.input_serial) catch {};
            }
            if (self.app.paste_requested) {
                self.app.paste_requested = false;
                self.selections.paste_target = null;
                const images = Client.has_images and self.app.wantsImage();
                const channel = &self.selections.clipboard;
                if (channel.pasteWithImages(images) catch {
                    if (!images) return notifyFailure(self.app, false);
                    return self.app.pasteImage(channel.pasteMime(images) orelse "", "");
                }) |own| {
                    self.app.pasteText(own);
                } else if (channel.receive != null) {
                    self.selections.paste_target = self;
                } else if (images) {
                    self.app.pasteImage("", "");
                }
            }
        }

        pub fn syncPrimary(self: *Client) void {
            if (self.app.primary_copy_requested) {
                self.app.primary_copy_requested = false;
                if (self.app.primarySelectionText(a)) |bytes| {
                    defer a.free(bytes);
                    if (bytes.len != 0) {
                        self.selections.primary.publish(bytes, self.input_serial) catch {};
                    } else self.selections.primary.clear(self.input_serial);
                } else |_| {}
            }
            if (self.app.primary_paste_requested) {
                self.app.primary_paste_requested = false;
                self.selections.primary_target = null;
                if (self.selections.primary.paste() catch return notifyFailure(self.app, true)) |own| {
                    self.app.pastePrimary(own);
                } else if (self.selections.primary.receive != null) {
                    self.selections.primary_target = self;
                }
            }
        }

        pub fn cancelPrimaryPaste(self: *Client) void {
            if (Client.has_primary and self.selections.primary_target == self) {
                self.selections.primary.cancelPaste();
                self.selections.primary_target = null;
            }
        }
    };
}
