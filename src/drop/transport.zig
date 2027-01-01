const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const platform = @import("platform");
pub const net = @import("c_drop");
const a = std.heap.c_allocator;
const eq = @import("../utility.zig").eq;

export fn rd_now() i64 {
    return platform.clock.bootMs();
}
export fn rd_signal(fd: c_int) void {
    platform.wake.signal(fd);
}
export fn rd_write(fd: c_int, data: [*]const u8, len: usize) bool {
    platform.fs.writeAll(fd, data[0..len]) catch return false;
    return true;
}
export fn rd_utf8(data: [*]const u8, len: usize) bool {
    return std.unicode.utf8ValidateSlice(data[0..len]);
}

pub const Pin = [net.RD_PIN_LEN:0]u8;
pub const Address = [16]u8;
pub const Item = net.rd_item;
pub const page = @embedFile("phone.html");
pub const max_peers = 32;
const interval_ms = 15_000;
const expire_ms = 3 * interval_ms;

pub fn pinFrom(text: []const u8) !Pin {
    if (text.len != net.RD_PIN_LEN or std.mem.indexOfNone(u8, text, "0123456789abcdef") != null) return error.InvalidFingerprint;
    var pin: Pin = @splat(0);
    @memcpy(&pin, text);
    return pin;
}

pub fn check(result: net.rd_result) !void {
    switch (result) {
        net.RD_OK => {},
        net.RD_BAD_NAME => return error.InvalidFilename,
        net.RD_NO_FILE => return error.ExpectedRegularFile,
        net.RD_TOO_LARGE => return error.FileExceeds4GiB,
        net.RD_FULL => return error.QueueFull,
        net.RD_IO => return error.StorageUnavailable,
        net.RD_OFFLINE => return error.CannotConnect,
        net.RD_UNTRUSTED => return error.VerifyFingerprintFirst,
        net.RD_WRONG_PEER => return error.CertificateMismatch,
        net.RD_REFUSED => return error.PairOnOtherDevice,
        net.RD_CHANGED => return error.FileChanged,
        net.RD_CANCELED => return error.TransferCanceled,
        else => return error.TransferFailed,
    }
}

pub const Peer = struct {
    pin: Pin,
    address: Address,
    port: u16,
    name: [64]u8 = @splat(0),
    seen: i64 = 0,

    // Trust belongs to the certificate. Selection belongs to a particular
    // listener, including when Files starts another window for that identity.
    pub fn id(self: *const Peer) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(self.port, &self.address), &self.pin);
    }

    pub fn key(self: *const Peer, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}-{s}:{d}", .{ &self.pin, std.mem.sliceTo(&self.address, 0), self.port }) catch unreachable;
    }

    pub fn parse(text: []const u8, address: Address, now: i64) !Peer {
        var fields = std.mem.splitScalar(u8, text, ' ');
        if (!eq(fields.next() orelse "", "REDIDROP/1")) return error.UnknownBeacon;
        const pin = try pinFrom(fields.next() orelse "");
        const port = try std.fmt.parseInt(u16, fields.next() orelse "", 10);
        const name = fields.rest();
        if (port == 0 or !validName(name)) return error.InvalidBeacon;
        var peer = Peer{ .pin = pin, .port = port, .address = address, .seen = now };
        @memcpy(peer.name[0..name.len], name);
        return peer;
    }
};

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len >= 64 or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |ch| if (ch < 32 or ch == 127) return false;
    return true;
}

pub const Options = struct {
    address: ?[:0]const u8 = null,
    name: ?[]const u8 = null,
    port: u16 = 0,
};

pub const Service = struct {
    io: std.Io,
    env: std.process.Environ,
    engine: *net.rd_engine,
    wake: c_int,
    network: net.rd_network = std.mem.zeroes(net.rd_network),
    port: u16 = 0,
    beacon: c_int = -1,
    name: [64]u8 = @splat(0),
    announcement: [192]u8 = @splat(0),
    peers: [max_peers]Peer = undefined,
    count: usize = 0,
    next_broadcast: i64 = 0,
    expires: i64 = 0,
    url: [160]u8 = @splat(0),
    inbox: ?[:0]u8 = null,

    pub fn init(init_data: std.process.Init, listen: bool) !Service {
        const io = init_data.io;
        const env = init_data.minimal.environ;
        const state = try kit.state.path(a, env, "drop") orelse return error.NoStateDirectory;
        defer a.free(state);
        _ = try std.Io.Dir.cwd().createDirPathStatus(io, state, .fromMode(0o700));
        const path = try a.dupeSentinel(u8, state, 0);
        defer a.free(path);
        const inbox = if (listen) try inboxPath(io, env) else null;
        errdefer if (inbox) |dir| a.free(dir);
        const wake = platform.wake.create() orelse return error.NoWakeDescriptor;
        errdefer _ = c.close(wake);
        const engine = net.rd_open(path, if (inbox) |dir| dir.ptr else null, wake) orelse return error.CannotOpenPrivateIdentityOrInbox;
        return .{ .io = io, .env = env, .engine = engine, .wake = wake, .inbox = inbox };
    }

    fn inboxPath(io: std.Io, env: std.process.Environ) ![:0]u8 {
        const downloads = try platform.user_dirs.resolve(a, io, env, "XDG_DOWNLOAD_DIR") orelse
            try std.fs.path.join(a, &.{ env.getPosix("HOME") orelse return error.NoHome, "Downloads" });
        defer a.free(downloads);
        if (!std.fs.path.isAbsolute(downloads)) return error.InvalidInbox;
        const dir = try std.fs.path.joinZ(a, &.{ downloads, "RediDrop" });
        errdefer a.free(dir);
        _ = try std.Io.Dir.cwd().createDirPathStatus(io, dir, .fromMode(0o700));
        return dir;
    }

    pub fn deinit(self: *Service) void {
        if (self.beacon >= 0) _ = c.close(self.beacon);
        self.stopShare();
        net.rd_close(self.engine);
        _ = c.close(self.wake);
        if (self.inbox) |dir| a.free(dir);
    }

    pub fn fingerprint(self: *const Service) [:0]const u8 {
        return std.mem.span(@as([*:0]const u8, @ptrCast(net.rd_fingerprint(self.engine))));
    }

    pub fn bind(self: *Service, options: Options) !void {
        if (!net.rd_local(&self.network, if (options.address) |addr| addr.ptr else null)) return error.NoLocalAddress;
        self.port = net.rd_listen(self.engine, &self.network, options.port, page.ptr);
        if (self.port == 0) return error.CannotStartHttpsServer;
        var host: [256]u8 = @splat(0);
        const name: []const u8 = options.name orelse if (c.gethostname(&host, host.len) == 0) std.mem.sliceTo(&host, 0) else "Computer";
        const safe_name = if (validName(name)) name else "Computer";
        self.beacon = net.rd_discovery(&self.network);
        try self.rename(safe_name);
    }

    pub fn rename(self: *Service, name: []const u8) !void {
        if (!validName(name)) return error.InvalidDeviceName;
        _ = try std.fmt.bufPrintSentinel(&self.name, "{s}", .{name}, 0);
        _ = try std.fmt.bufPrintSentinel(&self.announcement, "REDIDROP/1 {s} {d} {s}", .{ self.fingerprint(), self.port, name }, 0);
        self.broadcast(platform.clock.monotonicMs());
    }

    pub fn rediscover(self: *Service) !void {
        if (self.beacon < 0) self.beacon = net.rd_discovery(&self.network);
        if (self.beacon < 0 or !net.rd_announce(self.beacon, &self.announcement)) return error.DiscoveryUnavailable;
    }

    fn broadcast(self: *Service, now: i64) void {
        if (self.beacon < 0) return;
        _ = net.rd_announce(self.beacon, &self.announcement);
        self.next_broadcast = now + interval_ms;
    }

    /// Offline computers must be revocable even when discovery is down.
    pub fn trustedPins(self: *Service, pins: *std.ArrayList(Pin)) !void {
        pins.clearRetainingCapacity();
        const path = try kit.state.path(a, self.env, "drop") orelse return error.NoStateDirectory;
        defer a.free(path);
        const dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(self.io);
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            const name = @import("../utility.zig").suffix(entry.name, "trust-") orelse continue;
            const pin = pinFrom(name) catch continue;
            if (net.rd_trusted(self.engine, &pin)) try pins.append(a, pin);
        }
    }

    pub fn peerByPin(self: *Service, pin: []const u8) ?*Peer {
        for (self.peers[0..self.count]) |*peer| if (eq(&peer.pin, pin)) return peer;
        return null;
    }

    pub fn peerByKey(self: *Service, key: []const u8) ?*Peer {
        var buffer: [96]u8 = undefined;
        for (self.peers[0..self.count]) |*peer| if (eq(peer.key(&buffer), key)) return peer;
        return null;
    }

    pub fn peerById(self: *Service, id: u64) ?*Peer {
        for (self.peers[0..self.count]) |*peer| if (peer.id() == id) return peer;
        return null;
    }

    pub fn readBeacons(self: *Service, now: i64) bool {
        var changed = false;
        for (0..64) |_| {
            var message: [256]u8 = undefined;
            var address: Address = @splat(0);
            const got = net.rd_beacon(self.beacon, &self.network, &address, &message, message.len);
            if (got < 0) break;
            const peer = Peer.parse(message[0..@intCast(got)], address, now) catch continue;
            if (eq(&peer.pin, self.fingerprint())) continue;
            if (self.peerById(peer.id())) |old| {
                if (!eq(&old.pin, &peer.pin) or old.port != peer.port or !eq(&old.address, &peer.address)) continue;
                if (!eq(&old.name, &peer.name)) changed = true;
                old.* = peer;
            } else if (self.count < self.peers.len) {
                self.peers[self.count] = peer;
                self.count += 1;
                changed = true;
                // Answer new arrivals once, without a beacon echo loop.
                self.broadcast(now);
            }
        }
        return changed;
    }

    pub fn tick(self: *Service, now: i64) bool {
        var changed = false;
        if (self.expires > 0 and rd_now() >= self.expires) {
            self.stopShare();
            changed = true;
        }
        if (self.beacon >= 0 and self.next_broadcast <= now) {
            self.broadcast(now);
            var kept: usize = 0;
            for (self.peers[0..self.count]) |peer| {
                if (now - peer.seen >= expire_ms) continue;
                self.peers[kept] = peer;
                kept += 1;
            }
            changed = changed or kept != self.count;
            self.count = kept;
        }
        return changed;
    }

    pub fn timeout(self: *const Service, now: i64) ?i64 {
        var next: ?i64 = if (self.beacon >= 0) @max(0, self.next_broadcast - now) else null;
        if (self.expires > 0) {
            const remaining = @max(0, self.expires - rd_now());
            next = @min(next orelse remaining, remaining);
        }
        return next;
    }

    pub fn share(self: *Service) !void {
        self.stopShare();
        var token: Pin = undefined;
        defer std.crypto.secureZero(u8, &token);
        if (!net.rd_share(self.engine, &token)) return error.InvitationFailed;
        errdefer self.stopShare();
        self.expires = rd_now() + net.RD_PHONE_SECONDS * 1000;
        _ = try std.fmt.bufPrintSentinel(&self.url, "https://{s}:{d}/#{s}", .{ std.mem.sliceTo(&self.network.address, 0), self.port, &token }, 0);
    }

    pub fn stopShare(self: *Service) void {
        net.rd_stop_share(self.engine);
        self.expires = 0;
        std.crypto.secureZero(u8, &self.url);
    }

    pub fn addFile(self: *Service, path: []const u8) !void {
        const path_z = try a.dupeSentinel(u8, path, 0);
        defer a.free(path_z);
        try check(net.rd_add_file(self.engine, path_z.ptr));
        self.stopShare();
    }

    pub fn addData(self: *Service, mime: []const u8, bytes: []const u8) !void {
        if (bytes.len == 0) return error.ClipboardUnavailable;
        const link = (std.ascii.startsWithIgnoreCase(bytes, "https://") or std.ascii.startsWithIgnoreCase(bytes, "http://")) and std.mem.indexOfAny(u8, bytes, " \t\r\n") == null;
        const name: [:0]const u8 = if (eq(mime, "image/png")) "Clipboard.png" else if (eq(mime, "image/jpeg")) "Clipboard.jpg" else if (eq(mime, "image/webp")) "Clipboard.webp" else if (link) "Link.txt" else "Clipboard.txt";
        try check(net.rd_add_bytes(self.engine, name, bytes.ptr, bytes.len));
        self.stopShare();
    }
};
