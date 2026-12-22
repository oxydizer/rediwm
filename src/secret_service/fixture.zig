//! First Secret Service milestone: bounded, volatile state for synthetic data.
//! The fixture is not installed and must never handle real credentials.
const std = @import("std");

pub const service_path = "/org/freedesktop/secrets";
pub const collection_path = service_path ++ "/collection/session";
pub const default_path = service_path ++ "/aliases/default";
pub const service_interface = "org.freedesktop.Secret.Service";
pub const collection_interface = "org.freedesktop.Secret.Collection";
const session_prefix = service_path ++ "/session/";
const item_prefix = collection_path ++ "/";
pub const max_sessions = 16;
const max_items = 16;
const max_attrs = 8;

const eq = struct {
    fn call(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
}.call;

fn Text(comptime max: usize) type {
    return struct {
        bytes: [max]u8 = @splat(0),
        len: usize = 0,

        fn set(self: *@This(), value: []const u8) !void {
            if (value.len > max) return error.LimitExceeded;
            self.clear();
            @memcpy(self.bytes[0..value.len], value);
            self.len = value.len;
        }

        fn get(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }

        fn clear(self: *@This()) void {
            std.crypto.secureZero(u8, &self.bytes);
            self.len = 0;
        }
    };
}

const Attr = struct { name: Text(96) = .{}, value: Text(192) = .{} };
const Attributes = struct {
    entries: [max_attrs]Attr = @splat(.{}),
    len: usize = 0,

    fn read(reader: anytype) !Attributes {
        var result: Attributes = .{};
        var array = try reader.array(8);
        while (array.offset < array.bytes.len) {
            if (result.len == max_attrs) return error.LimitExceeded;
            try array.alignTo(8);
            const name = try array.string();
            if (name.len == 0) return error.InvalidArguments;
            for (result.entries[0..result.len]) |*attr| {
                if (eq(attr.name.get(), name)) return error.InvalidArguments;
            }
            const attr = &result.entries[result.len];
            try attr.name.set(name);
            try attr.value.set(try array.string());
            result.len += 1;
        }
        return result;
    }

    fn contains(self: *const Attributes, query: *const Attributes) bool {
        for (query.entries[0..query.len]) |*needle| {
            for (self.entries[0..self.len]) |*entry| {
                if (eq(entry.name.get(), needle.name.get()) and eq(entry.value.get(), needle.value.get())) break;
            } else return false;
        }
        return true;
    }
};

const Session = struct { owner: Text(96) = .{}, id: u64 = 0 };
const Item = struct {
    id: u64 = 0,
    label: Text(128) = .{},
    attributes: Attributes = .{},
    value: Text(2048) = .{},
    content_type: Text(128) = .{},
};

pub fn StateType(comptime wire: type) type {
    return struct {
        const State = @This();
        sessions: [max_sessions]Session = @splat(.{}),
        items: [max_items]Item = @splat(.{}),
        next_id: u64 = 1,

        pub fn deinit(self: *State) void {
            std.crypto.secureZero(u8, std.mem.asBytes(self));
        }

        pub fn retire(self: *State, owner: []const u8) void {
            for (&self.sessions) |*session| {
                if (eq(owner, session.owner.get())) session.* = .{};
            }
        }

        fn serial(self: *State) !u64 {
            const id = self.next_id;
            self.next_id = std.math.add(u64, id, 1) catch return error.LimitExceeded;
            return id;
        }

        fn requireSession(self: *const State, owner: []const u8, path: []const u8) !void {
            const id = parseId(path, session_prefix) orelse return error.NoSession;
            for (&self.sessions) |*session| {
                if (session.id == id and eq(session.owner.get(), owner)) return;
            }
            return error.NoSession;
        }

        fn open(self: *State, owner: []const u8, reader: *wire.Reader, out: *wire.Writer) !void {
            const algorithm = try reader.string();
            const input = try reader.variant();
            if (!eq(algorithm, "plain")) return error.NotSupported;
            if (!eq(input, "s") or (try reader.string()).len != 0) return error.InvalidArguments;
            try reader.done();
            for (&self.sessions) |*session| {
                if (session.id != 0) continue;
                var next: Session = .{ .id = try self.serial() };
                try next.owner.set(owner);
                try out.variant("s");
                try out.string("");
                try writePath(out, session_prefix, next.id);
                session.* = next;
                return;
            }
            return error.LimitExceeded;
        }

        fn create(self: *State, owner: []const u8, reader: *wire.Reader, out: *wire.Writer) !void {
            var incoming: Item = .{};
            defer std.crypto.secureZero(u8, std.mem.asBytes(&incoming));
            var have_label = false;
            var have_attrs = false;
            var properties = try reader.array(8);
            while (properties.offset < properties.bytes.len) {
                try properties.alignTo(8);
                const name = try properties.string();
                const sig = try properties.variant();
                if (eq(name, "org.freedesktop.Secret.Item.Label") and eq(sig, "s") and !have_label) {
                    try incoming.label.set(try properties.string());
                    have_label = true;
                } else if (eq(name, "org.freedesktop.Secret.Item.Attributes") and eq(sig, "a{ss}") and !have_attrs) {
                    incoming.attributes = try Attributes.read(&properties);
                    have_attrs = true;
                } else return error.InvalidArguments;
            }
            if (!have_label or !have_attrs) return error.InvalidArguments;
            try reader.alignTo(8);
            try self.requireSession(owner, try reader.objectPath());
            const parameters = try reader.array(1);
            if (parameters.offset != parameters.bytes.len) return error.InvalidArguments;
            const value = try reader.array(1);
            try incoming.value.set(value.bytes[value.offset..]);
            try incoming.content_type.set(try reader.string());
            const replace = try reader.boolean();
            try reader.done();

            var empty: ?*Item = null;
            var matched: ?*Item = null;
            for (&self.items) |*item| {
                if (item.id == 0) {
                    if (empty == null) empty = item;
                } else if (replace and item.attributes.len == incoming.attributes.len and item.attributes.contains(&incoming.attributes)) {
                    matched = item;
                    break;
                }
            }
            const target = matched orelse empty orelse return error.LimitExceeded;
            incoming.id = if (matched != null) target.id else try self.serial();
            try writePath(out, item_prefix, incoming.id);
            try out.objectPath("/");
            target.value.clear();
            target.* = incoming;
        }

        fn search(self: *const State, reader: *wire.Reader, out: *wire.Writer) !void {
            const query = try Attributes.read(reader);
            try reader.done();
            const unlocked = try out.beginArray(4);
            for (&self.items) |*item| {
                if (item.id != 0 and item.attributes.contains(&query)) try writePath(out, item_prefix, item.id);
            }
            try out.endArray(unlocked);
            try out.endArray(try out.beginArray(4)); // No locked collections in this fixture.
        }

        fn get(self: *const State, owner: []const u8, reader: *wire.Reader, out: *wire.Writer) !void {
            var paths = try reader.array(4);
            const session = try reader.objectPath();
            try reader.done();
            try self.requireSession(owner, session);
            const array = try out.beginArray(8);
            var requested: usize = 0;
            var written: [max_items]bool = @splat(false);
            while (paths.offset < paths.bytes.len) {
                requested += 1;
                if (requested > max_items) return error.LimitExceeded;
                const path = try paths.objectPath();
                const id = parseId(path, item_prefix) orelse continue;
                for (&self.items, 0..) |*item, i| {
                    if (item.id != id or written[i]) continue;
                    written[i] = true;
                    try out.alignTo(8);
                    try out.objectPath(path);
                    try out.alignTo(8);
                    try out.objectPath(session);
                    try out.endArray(try out.beginArray(1)); // Plain transfer has no parameters.
                    const bytes = try out.beginArray(1);
                    try out.raw(item.value.get());
                    try out.endArray(bytes);
                    try out.string(item.content_type.get());
                    break;
                }
            }
            try out.endArray(array);
        }

        /// Called only with a fresh reply writer. No reply may be sent on error.
        pub fn handle(self: *State, request: wire.Message, out: *wire.Writer) ![]const u8 {
            const owner = request.headers.sender orelse return error.InvalidArguments;
            if (request.kind != .method_call or !wire.validUniqueName(owner)) return error.InvalidArguments;
            const path = request.headers.path orelse return error.InvalidArguments;
            const interface = request.headers.interface orelse return error.InvalidArguments;
            const member = request.headers.member orelse return error.InvalidArguments;
            var reader = request.body;
            if (eq(path, service_path) and eq(interface, service_interface)) {
                if (eq(member, "OpenSession")) {
                    try signature(request, "sv");
                    try self.open(owner, &reader, out);
                    return "vo";
                }
                if (eq(member, "ReadAlias")) {
                    try signature(request, "s");
                    const alias = try reader.string();
                    try reader.done();
                    try out.objectPath(if (eq(alias, "default")) collection_path else "/");
                    return "o";
                }
                if (eq(member, "SearchItems")) {
                    try signature(request, "a{ss}");
                    try self.search(&reader, out);
                    return "aoao";
                }
                if (eq(member, "GetSecrets")) {
                    try signature(request, "aoo");
                    try self.get(owner, &reader, out);
                    return "a{o(oayays)}";
                }
            }
            if ((eq(path, collection_path) or eq(path, default_path)) and eq(interface, collection_interface) and eq(member, "CreateItem")) {
                try signature(request, "a{sv}(oayays)b");
                try self.create(owner, &reader, out);
                return "oo";
            }
            return error.UnknownMethod;
        }
    };
}

fn signature(request: anytype, expected: []const u8) !void {
    if (!eq(expected, request.headers.signature)) return error.InvalidArguments;
}

fn parseId(path: []const u8, prefix: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const digits = path[prefix.len..];
    if (digits.len == 0 or digits[0] == '0') return null;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

fn writePath(out: anytype, prefix: []const u8, id: u64) !void {
    var buffer: [128]u8 = undefined;
    try out.objectPath(try std.fmt.bufPrint(&buffer, "{s}{d}", .{ prefix, id }));
}
