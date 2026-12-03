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
    bytes: std.ArrayList(u8) = .empty,
    pub fn deinit(self: *Received) void {
        self.bytes.deinit(a);
    }
};
const Receive = struct {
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
            uri: bool = false,
            copy: bool = false,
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
            for (self.sends.items) |*s| endSend(s);
            self.sends.deinit(a);
            if (self.source) |s| destroySource(s);
            self.source = null;
            if (self.selection) |o| destroyOffer(o);
            for (self.offers.items) |o| destroyOffer(o);
            self.offers.deinit(a);
            if (self.device) |d| {
                if (primary) d.destroy() else if (d.getVersion() >= 2) d.release() else d.destroy();
            }
            if (self.manager) |m| m.destroy();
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

        /// Starts reading the selection. Our own selection is returned at once
        /// (valid until the next publish); another client's arrives through
        /// `dispatch`. Null when there is nothing to paste or it is pending.
        pub fn paste(self: *Self) !?[]const u8 {
            self.cancelPaste();
            if (self.source) |s| return s.bytes;
            const offer = self.selection orelse return null;
            const mime: [:0]const u8 = if (offer.utf8) "text/plain;charset=utf-8" else if (offer.text) "text/plain" else if (primary and offer.utf8_string) "UTF8_STRING" else return null;
            self.receive = try Receive.start(offer.proxy, mime);
            return null;
        }

        pub fn pollFds(self: *const Self, fds: *[if (primary) slots else clipboard_slots]c.struct_pollfd) void {
            fds[0] = .{ .fd = if (self.receive) |r| r.fd else -1, .events = c.POLLIN, .revents = 0 };
            for (fds[1..][0..max_sends], 0..) |*fd, i| fd.* = .{ .fd = if (i < self.sends.items.len) self.sends.items[i].fd else -1, .events = c.POLLOUT, .revents = 0 };
            if (!primary) fds[slots] = .{ .fd = if (self.drop) |drop| drop.receive.fd else -1, .events = c.POLLIN, .revents = 0 };
        }

        /// Milliseconds until the oldest transfer's deadline, if any is running.
        pub fn timeoutMs(self: *const Self, at: i64) ?i64 {
            var started: ?i64 = if (self.receive) |r| r.started else null;
            if (self.drop) |drop| started = @min(started orelse drop.receive.started, drop.receive.started);
            for (self.sends.items) |s| started = if (started) |old| @min(old, s.started) else s.started;
            return if (started) |first| @max(0, first + timeout_ms - at) else null;
        }

        /// Moves transfers along; returns a paste that completed. Failed, oversized
        /// and late transfers are dropped.
        pub fn dispatch(self: *Self) ?Received {
            var result: ?Received = null;
            if (self.receive) |*r| {
                const done = now() - r.started >= timeout_ms or (readChunk(r) catch blk: {
                    r.bytes.clearRetainingCapacity();
                    break :blk true;
                });
                if (done) {
                    // A late or failed paste ends empty and is not delivered.
                    if (r.bytes.items.len > 0 and now() - r.started < timeout_ms) {
                        result = .{ .bytes = r.bytes };
                        r.bytes = .empty;
                    }
                    self.cancelPaste();
                }
            }
            var i: usize = 0;
            while (i < self.sends.items.len) {
                const s = &self.sends.items[i];
                const done = now() - s.started >= timeout_ms or (writeChunk(s) catch true);
                if (done) {
                    var ended = self.sends.swapRemove(i);
                    endSend(&ended);
                } else i += 1;
            }
            return result;
        }

        pub fn cancelPaste(self: *Self) void {
            if (self.receive) |*r| r.deinit();
            self.receive = null;
        }

        pub fn dispatchDrop(self: *Self) void {
            const drop = if (self.drop) |*d| d else return;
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
            const drag = if (self.drag) |*d| d else return;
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
        fn readChunk(r: *Receive) !bool {
            var buf: [65536]u8 = undefined;
            // One chunk per loop iteration keeps a large offer fair to input.
            while (true) {
                const n = c.read(r.fd, &buf, buf.len);
                if (n == 0) return true;
                if (n < 0) switch (std.posix.errno(n)) {
                    .INTR => continue,
                    .AGAIN => return false,
                    else => return error.ReadFailed,
                };
                if (r.bytes.items.len + @as(usize, @intCast(n)) > limit) return error.TooLarge;
                try r.bytes.appendSlice(a, buf[0..@intCast(n)]);
                return false;
            }
        }
        fn writeChunk(s: *Send) !bool {
            while (s.offset < s.bytes.len) {
                const n = c.write(s.fd, s.bytes.ptr + s.offset, @min(65536, s.bytes.len - s.offset));
                if (n < 0) switch (std.posix.errno(n)) {
                    .INTR => continue,
                    .AGAIN => return false,
                    else => return error.WriteFailed,
                };
                if (n == 0) return error.WriteFailed;
                s.offset += @intCast(n);
                return s.offset == s.bytes.len;
            }
            return true;
        }
        fn endSend(s: *Send) void {
            _ = c.close(s.fd);
            a.free(s.bytes);
        }
        fn destroySource(s: *Source) void {
            s.proxy.destroy();
            a.free(s.bytes);
            a.destroy(s);
        }
        fn destroyOffer(o: *Offer) void {
            o.proxy.destroy();
            a.destroy(o);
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
                .enter => |e| {
                    self.leaveDrag();
                    const offer = self.takeOffer(e.id) orelse return;
                    const handler = if (self.drop_router) |router| router.handlerFor(router.owner, e.surface orelse return destroyOffer(offer)) else null;
                    if (!offer.uri or handler == null) {
                        offer.proxy.accept(e.serial, null);
                        return destroyOffer(offer);
                    }
                    self.drag = .{ .handler = handler.?, .offer = offer, .serial = e.serial, .x = e.x.toDouble(), .y = e.y.toDouble() };
                    self.updateDrag(e.x.toDouble(), e.y.toDouble(), true);
                },
                .motion => |m| self.updateDrag(m.x.toDouble(), m.y.toDouble(), false),
                .leave => self.leaveDrag(),
                .drop => self.startDrop(),
                else => {},
            };
        }
        fn sourceEvent(_: *SourceProxy, event: SourceProxy.Event, source: *Source) void {
            const self = source.owner;
            if (event == .send) {
                const e = event.send;
                const mime = std.mem.span(e.mime_type);
                const text = std.mem.eql(u8, mime, "text/plain") or std.mem.eql(u8, mime, "text/plain;charset=utf-8") or
                    (primary and std.mem.eql(u8, mime, "UTF8_STRING"));
                if (!text or self.sends.items.len >= max_sends) {
                    _ = c.close(e.fd);
                    return;
                }
                const flags = c.fcntl(e.fd, c.F_GETFL, @as(c_int, 0));
                const bytes = a.dupe(u8, source.bytes) catch null;
                if (flags < 0 or c.fcntl(e.fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0 or bytes == null) {
                    if (bytes) |b| a.free(b);
                    _ = c.close(e.fd);
                    return;
                }
                self.sends.append(a, .{ .fd = e.fd, .bytes = bytes.?, .started = now() }) catch {
                    a.free(bytes.?);
                    _ = c.close(e.fd);
                };
            } else if (event == .cancelled) {
                if (self.source == source) self.source = null;
                destroySource(source);
            }
        }
    };
}
