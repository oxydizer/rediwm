//! Regular Wayland clipboard with bounded, nonblocking pipes and deadlines.
const std = @import("std");
const wl = @import("wayland").client.wl;
const c = @import("../files/c.zig").api;
const transfer = @import("../files/transfer.zig");
const App = @import("app.zig").App;
const now = @import("ui").key_repeat.nowMs;
const a = std.heap.c_allocator;
const Offer = struct { proxy: *wl.DataOffer, utf8: bool = false, text: bool = false };
const Source = struct { owner: *Clipboard, proxy: *wl.DataSource, bytes: []u8 };
pub const Clipboard = struct {
    app: *App,
    manager: ?*wl.DataDeviceManager = null,
    device: ?*wl.DataDevice = null,
    offers: std.ArrayList(*Offer) = .empty,
    selection: ?*Offer = null,
    source: ?*Source = null,
    sends: std.ArrayList(transfer.Send) = .empty,
    receive: ?transfer.Receive = null,
    revision: usize = 0,
    tab_id: usize = 0,
    cursor: usize = 0,
    anchor: usize = 0,
    find: bool = false,
    search_activity: usize = 0,
    pub fn deinit(self: *Clipboard) void {
        if (self.receive) |*receive| receive.deinit();
        for (self.sends.items) |*send| send.deinit();
        self.sends.deinit(a);
        if (self.source) |source| {
            source.proxy.destroy();
            a.free(source.bytes);
            a.destroy(source);
        }
        for (self.offers.items) |offer| {
            offer.proxy.destroy();
            a.destroy(offer);
        }
        self.offers.deinit(a);
        if (self.device) |device| device.release();
        if (self.manager) |manager| manager.destroy();
    }
    pub fn setup(self: *Clipboard, seat: *wl.Seat) !void {
        if (self.manager) |manager| {
            self.device = try manager.getDataDevice(seat);
            self.device.?.setListener(*Clipboard, deviceEvent, self);
        }
    }
    fn offerEvent(_: *wl.DataOffer, event: wl.DataOffer.Event, offer: *Offer) void {
        switch (event) {
            .offer => |args| {
                const mime = std.mem.span(args.mime_type);
                if (std.mem.eql(u8, mime, "text/plain;charset=utf-8")) offer.utf8 = true;
                if (std.mem.eql(u8, mime, "text/plain")) offer.text = true;
            },
            else => {},
        }
    }
    fn deviceEvent(_: *wl.DataDevice, event: wl.DataDevice.Event, self: *Clipboard) void {
        switch (event) {
            .data_offer => |args| {
                const offer = a.create(Offer) catch {
                    args.id.destroy();
                    return;
                };
                offer.* = .{ .proxy = args.id };
                self.offers.append(a, offer) catch {
                    args.id.destroy();
                    a.destroy(offer);
                    return;
                };
                args.id.setListener(*Offer, offerEvent, offer);
            },
            .selection => |args| {
                self.selection = null;
                var i: usize = 0;
                while (i < self.offers.items.len) {
                    const offer = self.offers.items[i];
                    if (offer.proxy == args.id) {
                        self.selection = offer;
                        i += 1;
                    } else {
                        _ = self.offers.swapRemove(i);
                        offer.proxy.destroy();
                        a.destroy(offer);
                    }
                }
            },
            .enter => |enter| {
                if (enter.id) |offer| offer.accept(enter.serial, null);
            },
            else => {},
        }
    }
    fn sourceEvent(_: *wl.DataSource, event: wl.DataSource.Event, source: *Source) void {
        const self = source.owner;
        switch (event) {
            .send => |args| {
                const mime = std.mem.span(args.mime_type);
                if ((!std.mem.eql(u8, mime, "text/plain") and !std.mem.eql(u8, mime, "text/plain;charset=utf-8")) or self.sends.items.len >= 8) {
                    _ = c.close(args.fd);
                    return;
                }
                var send = transfer.Send.init(args.fd, source.bytes, now()) catch return;
                self.sends.append(a, send) catch {
                    send.deinit();
                };
            },
            .cancelled => {
                if (self.source == source) self.source = null;
                source.proxy.destroy();
                a.free(source.bytes);
                a.destroy(source);
            },
            else => {},
        }
    }
    pub fn sync(self: *Clipboard, serial: u32) void {
        if (self.revision != self.app.clipboard_revision) {
            self.revision = self.app.clipboard_revision;
            self.publish(serial) catch {
                self.app.message("Could not copy text (clipboard limit is 1 MiB).");
            };
        }
        if (self.app.paste_requested) {
            self.app.paste_requested = false;
            self.paste() catch {
                self.app.message("Could not paste text.");
            };
        }
    }
    fn publish(self: *Clipboard, serial: u32) !void {
        const manager = self.manager orelse return;
        const device = self.device orelse return;
        if (self.app.clipboard.items.len > transfer.limit) return error.TooLarge;
        const source = try a.create(Source);
        errdefer a.destroy(source);
        const bytes = try a.dupe(u8, self.app.clipboard.items);
        errdefer a.free(bytes);
        const proxy = try manager.createDataSource();
        source.* = .{ .owner = self, .proxy = proxy, .bytes = bytes };
        proxy.setListener(*Source, sourceEvent, source);
        proxy.offer("text/plain;charset=utf-8");
        proxy.offer("text/plain");
        device.setSelection(proxy, serial);
        if (self.source) |old| {
            old.proxy.destroy();
            a.free(old.bytes);
            a.destroy(old);
        }
        self.source = source;
    }
    fn paste(self: *Clipboard) !void {
        if (self.receive) |*receive| receive.deinit();
        self.receive = null;
        if (self.source) |source| {
            self.app.pasteText(source.bytes);
            return;
        }
        const offer = self.selection orelse return;
        const mime: [:0]const u8 = if (offer.utf8) "text/plain;charset=utf-8" else if (offer.text) "text/plain" else return;
        var fds: [2]c_int = undefined;
        if (c.pipe2(&fds, c.O_CLOEXEC) != 0) return error.PipeFailed;
        defer _ = c.close(fds[1]);
        errdefer _ = c.close(fds[0]);
        if (c.fcntl(fds[0], c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) return error.PipeFailed;
        self.receive = .{ .fd = fds[0], .text = true, .revision = self.app.editRevision(), .directory = try a.dupe(u8, ""), .started = now() };
        self.tab_id = self.app.tabId();
        self.cursor = self.app.document().cursor;
        self.anchor = self.app.document().anchor;
        self.find = self.app.find_open;
        self.search_activity = self.app.caret_activity;
        offer.proxy.receive(mime, fds[1]);
    }
    pub fn addPoll(self: *Clipboard, fds: []c.struct_pollfd) usize {
        var count: usize = 0;
        if (self.receive) |receive| {
            fds[count] = .{ .fd = receive.fd, .events = c.POLLIN, .revents = 0 };
            count += 1;
        }
        for (self.sends.items) |send| {
            fds[count] = .{ .fd = send.fd, .events = c.POLLOUT, .revents = 0 };
            count += 1;
        }
        return count;
    }
    pub fn timeout(self: *Clipboard, initial: c_int) c_int {
        var ms = initial;
        if (self.receive) |receive| ms = deadline(ms, receive.started);
        for (self.sends.items) |send| ms = deadline(ms, send.started);
        return ms;
    }
    fn deadline(current: c_int, started: i64) c_int {
        const remaining: c_int = @intCast(@max(0, transfer.timeout_ms - (now() - started)));
        return if (current < 0) remaining else @min(current, remaining);
    }
    pub fn dispatch(self: *Clipboard) void {
        if (self.receive) |*receive| {
            const expired = now() - receive.started >= transfer.timeout_ms;
            var failed = false;
            const done = if (expired) true else receive.read() catch blk: {
                failed = true;
                self.app.message("Clipboard transfer failed or exceeded 1 MiB.");
                break :blk true;
            };
            if (done) {
                if (!expired and !failed and self.app.tabId() == self.tab_id and self.app.editRevision() == receive.revision and self.app.document().cursor == self.cursor and self.app.document().anchor == self.anchor and self.app.find_open == self.find and (!self.find or self.app.caret_activity == self.search_activity)) self.app.pasteText(receive.bytes.items);
                receive.deinit();
                self.receive = null;
            }
        }
        var i: usize = 0;
        while (i < self.sends.items.len) {
            const sends = &self.sends.items[i];
            if (now() - sends.started >= transfer.timeout_ms or (sends.write() catch true)) {
                var ended = self.sends.swapRemove(i);
                ended.deinit();
            } else i += 1;
        }
    }
};
